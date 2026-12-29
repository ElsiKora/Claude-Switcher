public import Foundation
import CryptoKit
import SQLite3

/// claude.ai keeps a sign-in's web session working, but past some age its
/// server refuses to mint Claude a new token from it ("session_stale_relogin"):
/// Claude then shows "Sign in again" and its chats can't start until the person
/// does. Claude remembers the refusal in `oauth:staleSessionLatch` (the accounts
/// and a hash of the stale `sessionKey`) and writes it to its log.
public struct StaleSignIn: Codable, Sendable, Equatable {
    /// SHA-256 of the `sessionKey` claude.ai called too old. A new sign-in has another one.
    public var sessionKeyHash: String
    public var since: Date

    public init(sessionKeyHash: String, since: Date) {
        self.sessionKeyHash = sessionKeyHash
        self.since = since
    }

    /// The hex SHA-256 Claude keeps of a `sessionKey`.
    public static func hash(_ sessionKey: String) -> String {
        SHA256.hash(data: Data(sessionKey.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// One sign the server called an account's sign-in too old, and when.
    public struct Evidence: Sendable, Equatable {
        public var account: String?
        public var org: String?
        public var at: Date
        /// The hash of the refused `sessionKey`, when Claude kept one.
        public var sessionKeyHash: String?
    }

    /// Claude's latch, decrypted: `{"failures": {"acct:<account>|<client>:<org>:…": {"type": …}}, "sessionKeyHash": …, "storedAt": ms}`.
    public static func latch(_ plain: Data) -> [Evidence] {
        guard let json = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              let failures = json["failures"] as? [String: Any] else { return [] }
        let at = (json["storedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? .distantPast
        let hash = json["sessionKeyHash"] as? String
        return failures.compactMap { key, value in
            guard (value as? [String: Any])?["type"] as? String == "session_stale_relogin" else { return nil }
            let (account, org) = cacheKey(key)
            return Evidence(account: account, org: org, at: at, sessionKeyHash: hash)
        }
    }

    /// Claude's latch in a config file, nil when there is none.
    public static func latch(config: URL, storage: SafeStorage = .shared) throws -> [Evidence] {
        guard let value = try JSONObjectText(contentsOf: config).string("oauth:staleSessionLatch"),
              let data = Data(base64Encoded: value) else { return [] }
        return try latch(storage.decrypt(data))
    }

    /// `acct:<account>|<client>:<org>:<audience>:<scopes>` → account and org.
    static func cacheKey(_ key: String) -> (String?, String?) {
        guard key.hasPrefix("acct:") else { return (nil, nil) }
        let parts = key.dropFirst(5).split(separator: "|", maxSplits: 1)
        let account = parts.first.map(String.init)
        let rest = parts.count > 1 ? parts[1].split(separator: ":") : []
        return (account, rest.count > 1 ? String(rest[1]) : nil)
    }

    /// Refusals in lines of Claude's log (`main.log`): each names the account
    /// (`acct:<id>|…`) or the workspace (`orgId=<id>`), at the line's local time.
    public static func log(_ text: Substring) -> [Evidence] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var found: [Evidence] = []
        for line in text.split(separator: "\n") where line.contains("session_stale_relogin") {
            guard line.count > 19, let at = formatter.date(from: String(line.prefix(19))) else { continue }
            let account = uuid(after: "acct:", in: line)
            let org = uuid(after: "orgId=", in: line) ?? account.flatMap { _ in
                line.range(of: "|").flatMap { r in cacheKey("acct:x" + line[r.lowerBound...]).1 }
            }
            guard account != nil || org != nil else { continue }
            found.append(Evidence(account: account, org: org, at: at, sessionKeyHash: nil))
        }
        return found
    }

    static func uuid(after marker: String, in line: Substring) -> String? {
        guard let r = line.range(of: marker) else { return nil }
        let id = line[r.upperBound...].prefix(36)
        return id.count == 36 && id.allSatisfy({ $0.isHexDigit || $0 == "-" }) ? String(id) : nil
    }

    /// The hash and creation time of the `sessionKey` in a cookie store.
    public static func sessionKey(in store: URL, storage: SafeStorage = .shared) throws -> (hash: String, created: Date)? {
        guard let cookie = try ClaudeWeb.browserCookies(in: store, storage: storage).first(where: { $0.name == "sessionKey" }) else {
            return nil
        }
        let copy = FileManager.default.temporaryDirectory.appending(path: "claude-switcher-cookies-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: store, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        var db: OpaquePointer?
        var stmt: OpaquePointer?
        defer {
            sqlite3_finalize(stmt)
            sqlite3_close(db)
        }
        var created = Date.distantPast
        let sql = "SELECT MAX(creation_utc) FROM cookies WHERE name = 'sessionKey' AND host_key IN ('claude.ai', '.claude.ai')"
        if sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
           sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
            // Chromium counts microseconds from 1601-01-01 UTC.
            created = Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 0)) / 1_000_000 - 11_644_473_600)
        }
        return (hash(cookie.value), created)
    }

    /// Whether `evidence` says a sign-in whose key is `key` is stale: the latch
    /// names that very key, or the refusal came after the key was made.
    public static func applies(_ evidence: Evidence, to key: (hash: String, created: Date)) -> Bool {
        if let hash = evidence.sessionKeyHash { return hash == key.hash }
        return evidence.at >= key.created
    }
}

/// Reads Claude's log as it grows, from where the last read stopped.
public struct LogFollower: Sendable {
    public let url: URL
    public private(set) var offset: UInt64 = 0

    public init(url: URL) { self.url = url }

    /// What was written since the last read; all of it the first time, and
    /// again from the start once the log has been rotated.
    public mutating func read(limit: Int = 16 << 20) -> Substring {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < offset { offset = 0 }
        let start = max(offset, size > UInt64(limit) ? size - UInt64(limit) : 0)
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        offset = size
        return Substring(String(decoding: data, as: UTF8.self))
    }
}
