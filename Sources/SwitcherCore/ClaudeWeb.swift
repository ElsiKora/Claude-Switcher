public import Foundation
import CryptoKit
import SQLite3

/// Talks to claude.ai with an account's own web session, the way claude.ai's
/// Settings page does, for what lives only on claude.ai: workspaces and
/// whether claude.ai waits for KYC in them, limit resets, the plan's billing,
/// connectors and the permissions of their tools. The session is the
/// `sessionKey` cookie Claude keeps in its cookie store, encrypted with
/// "Claude Safe Storage" like the sign-in; it is sent to claude.ai and
/// nowhere else.
public struct ClaudeWeb: Sendable {
    public static let base = URL(string: "https://claude.ai")!

    let cookieHeader: String
    let session: URLSession
    let userAgent: String

    /// Reads the claude.ai cookies of a cookie store (Claude's live one, or a
    /// saved sign-in's copy). The file is copied first: Claude may hold it open.
    public init(cookieStore: URL, storage: SafeStorage = .shared, userAgent: String, session: URLSession = .shared) throws {
        cookieHeader = try Self.cookies(in: cookieStore, storage: storage)
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
        self.userAgent = userAgent
        self.session = session
    }

    // MARK: - Requests

    public func get(_ path: String) async throws -> (status: Int, body: Data) {
        try await send("GET", path, body: nil)
    }

    /// A GET that must answer a JSON array.
    public func list(_ path: String) async throws -> [[String: Any]] {
        let (status, data) = try await get(path)
        guard status == 200, let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw Self.failure(status, data)
        }
        return list
    }

    /// A GET that must answer a JSON object.
    public func object(_ path: String) async throws -> [String: Any] {
        let (status, data) = try await get(path)
        guard status == 200, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Self.failure(status, data)
        }
        return object
    }

    public func send(_ method: String, _ path: String, json: [String: Any]) async throws -> (status: Int, body: Data) {
        try await send(method, path, body: JSONSerialization.data(withJSONObject: json))
    }

    static func failure(_ status: Int, _ data: Data) -> APIError {
        status == 401 || status == 403 ? .signedOut : .status(status)
    }

    public func send(_ method: String, _ path: String, body: Data?) async throws -> (status: Int, body: Data) {
        guard let url = URL(string: path, relativeTo: Self.base) else { throw APIError.status(0) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.httpShouldHandleCookies = false
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    // MARK: - Cookies

    struct Cookie {
        var name: String
        var value: String
    }

    /// A claude.ai cookie with what a browser needs to keep it as it was.
    public struct BrowserCookie: Sendable, Equatable {
        public var name: String
        public var value: String
        /// `.claude.ai` for the whole site, `claude.ai` for a cookie of that host only.
        public var host: String
        public var path: String
        public var secure: Bool
        public var httpOnly: Bool
        /// Chromium's `samesite` column: -1 unspecified, 0 none, 1 lax, 2 strict.
        public var sameSite: Int
        /// Nil for a cookie that ends with the browser session.
        public var expires: Date?
    }

    // MARK: - Workspaces

    /// What claude.ai lists for an account's session.
    public struct Organizations: Sendable, Equatable {
        /// The workspaces with a plan Claude Code runs on: the account's own
        /// Pro or Max plan and the Team or Enterprise workspaces it belongs
        /// to. A free personal workspace and API-only organizations are left
        /// out: Claude Code has no limits there to use.
        public var withClaudeCode: [Org]
        /// The workspaces claude.ai keeps turned off until the account
        /// verifies its identity (KYC), whatever their plan.
        public var awaitingKYC: [String]
    }

    public func organizations() async throws -> Organizations {
        try await Self.organizations(list("/api/organizations"))
    }

    static func organizations(_ list: [[String: Any]]) -> Organizations {
        var found = Organizations(withClaudeCode: [], awaitingKYC: [])
        for o in list {
            guard let id = o["uuid"] as? String else { continue }
            // claude.ai turns a workspace's API off with this reason until the identity is verified.
            if o["api_disabled_reason"] as? String == "kyc_pending" { found.awaitingKYC.append(id) }
            let capabilities = o["capabilities"] as? [String] ?? []
            guard capabilities.contains("chat"), !Set(capabilities).isDisjoint(with: ["claude_pro", "claude_max", "raven"]) else { continue }
            let raven = o["raven_type"] as? String
            let kind: Org.Kind = raven == "enterprise" ? .enterprise : raven == nil ? .personal : .team
            found.withClaudeCode.append(Org(id: id, name: o["name"] as? String ?? "", kind: kind))
        }
        return found
    }

    /// The plan claude.ai bills a workspace for, as its Billing settings read it.
    /// Nil when the answer names no plan.
    public func subscription(org: String) async throws -> Subscription? {
        try await Subscription(json: object("/api/organizations/\(org)/subscription_details"), at: .now)
    }

    /// A workspace's limits and its limit resets, as claude.ai's usage page reads them.
    public func usage(org: String) async throws -> Usage {
        let body = try await object("/api/organizations/\(org)/usage?cedar_ember=1")
        func window(_ key: String) -> (Double?, String?) {
            let w = body[key] as? [String: Any]
            return ((w?["utilization"] as? NSNumber)?.doubleValue, w?["resets_at"] as? String)
        }
        let (session, sessionReset) = window("five_hour")
        let (weekly, weeklyReset) = window("seven_day")
        let e = body["extra_usage"] as? [String: Any]
        var usage = AnthropicAPI.usage(session, sessionReset, weekly, weeklyReset, extra: e.map {
            (($0["is_enabled"] as? NSNumber)?.boolValue, ($0["used_credits"] as? NSNumber)?.doubleValue,
             ($0["monthly_limit"] as? NSNumber)?.doubleValue, $0["currency"] as? String)
        }, weeklyOnly: body["five_hour"] as? [String: Any] == nil && body["seven_day"] as? [String: Any] != nil)
        usage.resets = LimitResets(json: body["cedar_ember"])
        return usage
    }

    /// A workspace's limit resets alone, as claude.ai's Settings ask for them.
    /// Nil when claude.ai says nothing about them.
    public func resets(org: String) async throws -> LimitResets? {
        try await LimitResets(json: object("/api/organizations/\(org)/usage?cedar_ember=1&skip_spend=1")["cedar_ember"])
    }

    /// Sets the workspace claude.ai and Claude open: the `lastActiveOrg`
    /// cookie, which Claude reads when it starts and mints its sign-in for.
    /// Claude must be closed. The cookie has to exist: Claude writes it the
    /// first time the account opens a workspace.
    public static func setActiveOrg(_ org: String, in store: URL, storage: SafeStorage = .shared) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(store.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw SafeStorageError.unexpectedFormat }
        defer { sqlite3_close(db) }
        var version = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'version'", -1, &stmt, nil) == SQLITE_OK,
           sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) {
            version = Int(String(cString: text)) ?? 0
        }
        sqlite3_finalize(stmt)
        let sql = "SELECT host_key FROM cookies WHERE name = 'lastActiveOrg' AND (host_key = '.claude.ai' OR host_key = 'claude.ai')"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW,
              let hostText = sqlite3_column_text(stmt, 0) else {
            sqlite3_finalize(stmt)
            throw ClaudeWebError.noActiveOrgCookie
        }
        let host = String(cString: hostText)
        sqlite3_finalize(stmt)
        // From version 24 on, the plaintext starts with a SHA-256 of the cookie's host.
        var plain = Data(org.utf8)
        if version >= 24 { plain = Data(SHA256.hash(data: Data(host.utf8))) + plain }
        let encrypted = try storage.encrypt(plain)
        let update = "UPDATE cookies SET encrypted_value = ?, value = '' WHERE name = 'lastActiveOrg' AND host_key = ?"
        guard sqlite3_prepare_v2(db, update, -1, &stmt, nil) == SQLITE_OK else { throw SafeStorageError.unexpectedFormat }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = encrypted.withUnsafeBytes { sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32($0.count), transient) }
        sqlite3_bind_text(stmt, 2, host, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw SafeStorageError.unexpectedFormat }
    }

    /// One claude.ai cookie's value, decrypted.
    public static func cookie(_ name: String, in store: URL, storage: SafeStorage = .shared) throws -> String? {
        try cookies(in: store, storage: storage).first { $0.name == name }?.value
    }

    /// The claude.ai cookies, decrypted.
    static func cookies(in store: URL, storage: SafeStorage) throws -> [Cookie] {
        try browserCookies(in: store, storage: storage).map { Cookie(name: $0.name, value: $0.value) }
    }

    /// The claude.ai cookies with their attributes, decrypted. Chromium
    /// prefixes each value with a SHA-256 of its host from cookie database
    /// version 24 on.
    public static func browserCookies(in store: URL, storage: SafeStorage = .shared) throws -> [BrowserCookie] {
        let copy = FileManager.default.temporaryDirectory.appending(path: "claude-switcher-cookies-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: store, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }

        var db: OpaquePointer?
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw SafeStorageError.unexpectedFormat }
        defer { sqlite3_close(db) }

        var version = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'version'", -1, &stmt, nil) == SQLITE_OK,
           sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) {
            version = Int(String(cString: text)) ?? 0
        }
        sqlite3_finalize(stmt)

        let sql = """
            SELECT name, value, encrypted_value, host_key, path, is_secure, is_httponly, samesite, has_expires, expires_utc
            FROM cookies WHERE host_key = 'claude.ai' OR host_key = '.claude.ai'
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw SafeStorageError.unexpectedFormat }
        defer { sqlite3_finalize(stmt) }
        var out: [BrowserCookie] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let name = String(cString: sqlite3_column_text(stmt, 0))
            var value = String(cString: sqlite3_column_text(stmt, 1))
            let count = Int(sqlite3_column_bytes(stmt, 2))
            if value.isEmpty, count > 0, let bytes = sqlite3_column_blob(stmt, 2) {
                var plain = try storage.decrypt(Data(bytes: bytes, count: count))
                if version >= 24, plain.count >= 32 { plain = plain.dropFirst(32) }
                value = String(decoding: plain, as: UTF8.self)
            }
            // Chromium counts microseconds from 1601-01-01 UTC.
            let expiresUTC = sqlite3_column_int64(stmt, 9)
            let expires = sqlite3_column_int(stmt, 8) != 0 && expiresUTC > 0
                ? Date(timeIntervalSince1970: Double(expiresUTC) / 1_000_000 - 11_644_473_600) : nil
            out.append(BrowserCookie(
                name: name, value: value, host: String(cString: sqlite3_column_text(stmt, 3)),
                path: String(cString: sqlite3_column_text(stmt, 4)), secure: sqlite3_column_int(stmt, 5) != 0,
                httpOnly: sqlite3_column_int(stmt, 6) != 0, sameSite: Int(sqlite3_column_int(stmt, 7)), expires: expires))
        }
        return out
    }
}

public enum ClaudeWebError: LocalizedError {
    case noActiveOrgCookie

    public var errorDescription: String? {
        String(localized: "Claude has not opened a workspace of this account yet. Open it once in Claude, then switch here.")
    }
}
