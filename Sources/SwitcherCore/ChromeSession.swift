import CResponsibility
public import Foundation
import SQLite3

/// Opens claude.ai in Google Chrome signed in as an account. Each account
/// gets a Chrome profile of its own, apart from the person's own Chrome,
/// and the profile gets the account's claude.ai cookies before it opens: a
/// headless Chrome with the profile takes them over its DevTools pipe and
/// closes, so the window that opens next has no debugging port.
public struct ChromeSession: Sendable {
    /// Google Chrome.app.
    public let app: URL
    /// The account's Chrome profile (`--user-data-dir`).
    public let profile: URL

    public init(app: URL, profile: URL) {
        self.app = app
        self.profile = profile
    }

    /// Cookies Cloudflare ties to the browser that passed its check; Chrome passes its own.
    static let clientBound: Set<String> = ["cf_clearance", "__cf_bm"]

    /// Whether Chrome has the profile open: its `SingletonLock` names a
    /// process that runs Chrome. A Chrome that was ended leaves its lock
    /// behind, and the process number in it may be another program's by now.
    public var isRunning: Bool {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: profile.appending(path: "SingletonLock").path),
              let last = target.split(separator: "-").last, let pid = pid_t(last),
              let binary = Bundle(url: app)?.executableURL else { return false }
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &path, UInt32(path.count))
        guard n > 0 else { return false }
        return URL(filePath: String(decoding: path.prefix(Int(n)), as: UTF8.self)).resolvingSymlinksInPath().path
            == binary.resolvingSymlinksInPath().path
    }

    /// Gives the profile the account's claude.ai `cookies`, as Chrome keeps
    /// them. Chrome must not have the profile open.
    public func seed(_ cookies: [ClaudeWeb.BrowserCookie]) throws {
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let chrome = try headless()
        defer { chrome.stop() }
        try chrome.call("Storage.setCookies", ["cookies": cookies.filter { !Self.clientBound.contains($0.name) }.map(Self.devTools)])
        // Chrome writes its cookies into the profile as it closes.
        try chrome.closeBrowser()
    }

    // MARK: - Signing in

    /// The claude.ai cookies the profile has. Chrome must not have it open.
    public func cookies() throws -> [ClaudeWeb.BrowserCookie] {
        guard FileManager.default.fileExists(atPath: profile.path) else { return [] }
        let chrome = try headless()
        defer { chrome.stop() }
        let all = try chrome.call("Storage.getCookies")["cookies"] as? [[String: Any]] ?? []
        try chrome.closeBrowser()
        return all.compactMap(Self.browserCookie).filter { $0.host == "claude.ai" || $0.host == ".claude.ai" }
    }

    /// Takes `cookies` out of the profile, so claude.ai opens on its sign-in
    /// page. It never signs out on claude.ai. Chrome must not have the profile open.
    public func forget(_ cookies: [ClaudeWeb.BrowserCookie]) throws {
        guard !cookies.isEmpty else { return }
        let chrome = try headless()
        defer { chrome.stop() }
        // Chrome removes a cookie that is set already expired.
        try chrome.call("Storage.setCookies", ["cookies": cookies.map { c in
            var past = c
            past.expires = Date(timeIntervalSince1970: 1)
            return Self.devTools(past)
        }])
        try chrome.closeBrowser()
    }

    /// Whether the profile holds a claude.ai session, read from a copy of its
    /// cookie file while Chrome has it open. Only names are read, never a
    /// value. Chrome writes a new cookie to the file within half a minute.
    public var hasSession: Bool {
        let fm = FileManager.default
        for name in ["Default/Cookies", "Default/Network/Cookies"] {
            let file = profile.appending(path: name)
            guard fm.fileExists(atPath: file.path) else { continue }
            let dir = fm.temporaryDirectory.appending(path: "claude-switcher-chrome-\(UUID().uuidString)", directoryHint: .isDirectory)
            defer { try? fm.removeItem(at: dir) }
            guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil,
                  (try? fm.copyItem(at: file, to: dir.appending(path: "Cookies"))) != nil else { continue }
            try? fm.copyItem(atPath: file.path + "-wal", toPath: dir.appending(path: "Cookies-wal").path)
            var db: OpaquePointer?
            var stmt: OpaquePointer?
            defer {
                sqlite3_finalize(stmt)
                sqlite3_close(db)
            }
            let sql = "SELECT 1 FROM cookies WHERE name = 'sessionKey' AND host_key IN ('claude.ai', '.claude.ai')"
            if sqlite3_open_v2(dir.appending(path: "Cookies").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
               sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW { return true }
        }
        return false
    }

    /// Closes the Chrome that has the profile open, as quitting it would, and
    /// waits until it has. The person's own Chrome is never touched: the
    /// process must run with this very profile.
    public func quit() throws {
        guard isRunning,
              let target = try? FileManager.default.destinationOfSymbolicLink(atPath: profile.appending(path: "SingletonLock").path),
              let last = target.split(separator: "-").last, let pid = pid_t(last),
              ClaudeProcess.arguments(of: pid).contains("--user-data-dir=\(profile.path)") else { return }
        kill(pid, SIGTERM)
        let deadline = Date.now.addingTimeInterval(20)
        while isRunning {
            guard Date.now < deadline else { throw ChromeSessionError.didNotClose }
            usleep(100_000)
        }
    }

    /// A cookie as DevTools' `Storage.getCookies` gives it.
    static func browserCookie(_ o: [String: Any]) -> ClaudeWeb.BrowserCookie? {
        guard let name = o["name"] as? String, let value = o["value"] as? String, let host = o["domain"] as? String else { return nil }
        let sameSite = switch o["sameSite"] as? String {
        case "None": 0
        case "Lax": 1
        case "Strict": 2
        default: -1
        }
        let expires = (o["expires"] as? NSNumber)?.doubleValue ?? -1
        return ClaudeWeb.BrowserCookie(
            name: name, value: value, host: host, path: o["path"] as? String ?? "/", secure: o["secure"] as? Bool ?? false,
            httpOnly: o["httpOnly"] as? Bool ?? false, sameSite: sameSite,
            expires: expires > 0 ? Date(timeIntervalSince1970: expires) : nil)
    }

    /// A Chrome with the profile and no window, driven over its DevTools pipe.
    func headless() throws -> DevToolsPipe {
        guard let binary = Bundle(url: app)?.executableURL else { throw ChromeSessionError.noChrome }
        return try DevToolsPipe(binary: binary, arguments: [
            "--headless=new", "--user-data-dir=\(profile.path)", "--no-first-run", "--no-default-browser-check", "about:blank",
        ])
    }

    /// Opens `url` with the profile: in a window of its own, or in a new tab
    /// when Chrome has the profile open already.
    public func open(_ url: URL) throws {
        let open = Process()
        open.executableURL = URL(filePath: "/usr/bin/open")
        open.arguments = ["-n", "-a", app.path, "--args", "--user-data-dir=\(profile.path)", "--no-first-run",
                          "--no-default-browser-check", url.absoluteString]
        try open.run()
        open.waitUntilExit()
        guard open.terminationStatus == 0 else { throw ChromeSessionError.openFailed(open.terminationStatus) }
    }

    /// A cookie as DevTools' `Storage.setCookies` takes it.
    static func devTools(_ c: ClaudeWeb.BrowserCookie) -> [String: Any] {
        var o: [String: Any] = ["name": c.name, "value": c.value, "path": c.path, "secure": c.secure, "httpOnly": c.httpOnly]
        // A cookie of one host only (every `__Host-` one among them) is set by URL, so it gets no Domain.
        if c.host.hasPrefix(".") { o["domain"] = c.host } else { o["url"] = "https://\(c.host)\(c.path)" }
        switch c.sameSite {
        case 0: o["sameSite"] = "None"
        case 1: o["sameSite"] = "Lax"
        case 2: o["sameSite"] = "Strict"
        default: break
        }
        if let expires = c.expires { o["expires"] = expires.timeIntervalSince1970 }
        return o
    }
}

public enum ChromeSessionError: LocalizedError {
    case noChrome
    case notSignedIn
    case spawn(Int32)
    case devTools(String, String)
    case timedOut(String)
    case closed(String)
    case didNotClose
    case openFailed(Int32)
    case noSession
    case otherAccount(String)

    public var errorDescription: String? {
        switch self {
        case .noChrome: String(localized: "Google Chrome isn't installed.")
        case .notSignedIn: String(localized: "This account has no claude.ai sign-in saved. Switch to it once, then try again.")
        case let .spawn(code): String(localized: "Chrome did not start (\(code)).")
        case let .devTools(method, message): String(localized: "Chrome refused \(method): \(message)")
        case let .timedOut(method): String(localized: "Chrome did not answer \(method) in time.")
        case let .closed(method): String(localized: "Chrome closed before \(method) was done.")
        case .didNotClose: String(localized: "Chrome did not close after taking the sign-in.")
        case let .openFailed(code): String(localized: "Chrome did not open (\(code)).")
        case .noSession: String(localized: "The Chrome window closed before claude.ai was signed in.")
        case let .otherAccount(name): String(localized: "That was another account, \(name). Nothing was changed.")
        }
    }
}

/// Chrome's remote debugging pipe (`--remote-debugging-pipe`, which this
/// passes): commands go to the child's descriptor 3 and answers come back
/// on 4, each a JSON object ended by a NUL byte.
final class DevToolsPipe {
    let pid: pid_t
    private let commands: Int32
    private let answers: Int32
    private var buffer = Data()
    private var nextID = 1
    private var reaped = false

    init(binary: URL, arguments: [String]) throws {
        var toChrome: [Int32] = [-1, -1]
        var fromChrome: [Int32] = [-1, -1]
        guard pipe(&toChrome) == 0 else { throw ChromeSessionError.spawn(errno) }
        guard pipe(&fromChrome) == 0 else {
            toChrome.forEach { _ = Darwin.close($0) }
            throw ChromeSessionError.spawn(errno)
        }
        // Moved above 4 first, so placing them at 3 and 4 never overwrites one with the other.
        let ends = (toChrome + fromChrome).map { fd -> Int32 in
            let high = fcntl(fd, F_DUPFD_CLOEXEC, 10)
            _ = Darwin.close(fd)
            return high
        }
        guard !ends.contains(-1) else {
            ends.filter { $0 >= 0 }.forEach { _ = Darwin.close($0) }
            throw ChromeSessionError.spawn(errno)
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, ends[0], 3)
        posix_spawn_file_actions_adddup2(&actions, ends[3], 4)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Nothing else this app has open goes to Chrome.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        // Chrome answers for itself to macOS's privacy checks, as it does
        // started from the Dock. Otherwise this app answers for it, and macOS
        // stops Chrome changing its own app as this app modifying apps.
        let disclaimed = responsibility_spawnattrs_setdisclaim(&attributes, 1)
        guard disclaimed == 0 else {
            ends.forEach { _ = Darwin.close($0) }
            throw ChromeSessionError.spawn(disclaimed)
        }
        let argv = ([binary.path, "--remote-debugging-pipe"] + arguments).map { strdup($0) } + [nil]
        let env = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + env).forEach { free($0) } }
        var pid: pid_t = 0
        let started = posix_spawn(&pid, binary.path, &actions, &attributes, argv, env)
        _ = Darwin.close(ends[0])
        _ = Darwin.close(ends[3])
        guard started == 0 else {
            _ = Darwin.close(ends[1])
            _ = Darwin.close(ends[2])
            throw ChromeSessionError.spawn(started)
        }
        self.pid = pid
        commands = ends[1]
        answers = ends[2]
        // A Chrome that went away answers a write with an error, not a signal.
        _ = fcntl(commands, F_SETNOSIGPIPE, 1)
    }

    /// Sends a command and waits for its answer.
    @discardableResult
    func call(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 20) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        try send(["id": id, "method": method, "params": params])
        let deadline = Date.now.addingTimeInterval(timeout)
        while true {
            while let end = buffer.firstIndex(of: 0) {
                let line = Data(buffer[buffer.startIndex..<end])
                buffer.removeSubrange(buffer.startIndex...end)
                guard let answer = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      answer["id"] as? Int == id else { continue }
                if let error = answer["error"] as? [String: Any] {
                    throw ChromeSessionError.devTools(method, error["message"] as? String ?? "")
                }
                return answer["result"] as? [String: Any] ?? [:]
            }
            try receive(until: deadline, waitingFor: method)
        }
    }

    /// Asks Chrome to close and waits until it has.
    func closeBrowser() throws {
        let id = nextID
        nextID += 1
        try? send(["id": id, "method": "Browser.close"])
        guard waitForExit(upTo: 20) else { throw ChromeSessionError.didNotClose }
    }

    /// Ends Chrome if it still runs, and lets go of the pipe.
    func stop() {
        if !reaped, !waitForExit(upTo: 0.1) {
            kill(pid, SIGKILL)
            _ = waitForExit(upTo: 5)
        }
        _ = Darwin.close(commands)
        _ = Darwin.close(answers)
    }

    private func send(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0)
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(commands, base + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ChromeSessionError.closed("write")
                }
                offset += written
            }
        }
    }

    private func receive(until deadline: Date, waitingFor method: String) throws {
        let left = deadline.timeIntervalSinceNow
        guard left > 0 else { throw ChromeSessionError.timedOut(method) }
        var ready = pollfd(fd: answers, events: Int16(POLLIN), revents: 0)
        let count = poll(&ready, 1, Int32(min(left, 1) * 1000))
        if count < 0, errno != EINTR { throw ChromeSessionError.closed(method) }
        guard count > 0 else { return }
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        let read = Darwin.read(answers, &bytes, bytes.count)
        guard read > 0 else { throw ChromeSessionError.closed(method) }
        buffer.append(contentsOf: bytes[0..<read])
    }

    private func waitForExit(upTo seconds: TimeInterval) -> Bool {
        let deadline = Date.now.addingTimeInterval(seconds)
        repeat {
            var status: Int32 = 0
            let done = waitpid(pid, &status, WNOHANG)
            if done == pid || (done < 0 && errno == ECHILD) {
                reaped = true
                return true
            }
            usleep(50_000)
        } while Date.now < deadline
        return false
    }
}
