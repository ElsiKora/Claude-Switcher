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

    /// A claude.ai session held as cookies, such as one just made in a browser.
    public init(cookies: [BrowserCookie], userAgent: String, session: URLSession = .shared) {
        cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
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
        if status == 401 || status == 403, let reason = Suspension.reason(inError: data) { return .suspended(reason) }
        return status == 401 || status == 403 ? .signedOut : .status(status)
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
        /// The workspaces claude.ai has blocked or suspended for another reason
        /// than KYC, with its words for it.
        public var blocked: [String: String] = [:]
    }

    public func organizations() async throws -> Organizations {
        try await Self.organizations(list("/api/organizations"))
    }

    static func organizations(_ list: [[String: Any]]) -> Organizations {
        var found = Organizations(withClaudeCode: [], awaitingKYC: [])
        for o in list {
            guard let id = o["uuid"] as? String else { continue }
            // claude.ai turns a workspace's API off with this reason until the identity is verified.
            let disabled = o["api_disabled_reason"] as? String
            if disabled == "kyc_pending" { found.awaitingKYC.append(id) }
            if let block = o["access_block"] as? [String: Any], block["reason"] as? String != "kyc_pending" {
                found.blocked[id] = (block["message"] as? String) ?? (block["title"] as? String) ?? (block["reason"] as? String)
                    ?? String(localized: "claude.ai blocked this account.")
            } else if let disabled, Suspension.says(disabled) {
                found.blocked[id] = disabled.replacing("_", with: " ")
            }
            let capabilities = o["capabilities"] as? [String] ?? []
            guard capabilities.contains("chat"), !Set(capabilities).isDisjoint(with: ["claude_pro", "claude_max", "raven"]) else { continue }
            let raven = o["raven_type"] as? String
            let kind: Org.Kind = raven == "enterprise" ? .enterprise : raven == nil ? .personal : .team
            found.withClaudeCode.append(Org(id: id, name: o["name"] as? String ?? "", kind: kind))
        }
        return found
    }

    /// Who the session is signed in as, and the ids of every workspace it is in.
    /// The plan is the one of workspace `org`, else of the first with a plan.
    public func account(org: String? = nil) async throws -> (profile: Profile, orgs: [String]) {
        guard let found = try await Self.account(object("/api/account"), org: org) else { throw APIError.status(200) }
        return found
    }

    static func account(_ body: [String: Any], org: String?) -> (profile: Profile, orgs: [String])? {
        guard let id = body["uuid"] as? String else { return nil }
        let orgs = (body["memberships"] as? [[String: Any]] ?? []).compactMap { $0["organization"] as? [String: Any] }
        func plan(_ o: [String: Any]) -> String {
            let capabilities = o["capabilities"] as? [String] ?? []
            if capabilities.contains("raven") { return o["raven_type"] as? String == "enterprise" ? "Enterprise" : "Team" }
            return capabilities.contains("claude_max") ? "Max" : capabilities.contains("claude_pro") ? "Pro" : ""
        }
        let open = orgs.first { $0["uuid"] as? String == org } ?? orgs.first { !plan($0).isEmpty } ?? orgs.first
        func text(_ key: String) -> String? { (body[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        return (Profile(accountID: id, organizationID: open?["uuid"] as? String ?? "",
                        name: text("display_name") ?? text("full_name") ?? "", email: text("email_address") ?? "",
                        plan: open.map(plan) ?? ""),
                orgs.compactMap { $0["uuid"] as? String })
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

    /// Mends a cookie store written by Claude Switcher up to 0.9.0. Chromium
    /// marks a cookie of no partition with `has_cross_site_ancestor` = 1;
    /// those versions wrote 0. Claude then kept its own newer cookie next to
    /// the old one, and at its next start it dropped the newer one in the
    /// file: a sign-in made in Claude was lost. The old ones go, the rest get
    /// the right mark. Claude must be closed.
    static func mendCookies(in store: URL) throws {
        guard FileManager.default.fileExists(atPath: store.path) else { return }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(store.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw SafeStorageError.unexpectedFormat }
        let sql = """
            BEGIN IMMEDIATE;
            DELETE FROM cookies WHERE top_frame_site_key = '' AND has_cross_site_ancestor = 0 AND EXISTS (
                SELECT 1 FROM cookies n WHERE n.host_key = cookies.host_key AND n.name = cookies.name AND n.path = cookies.path
                    AND n.top_frame_site_key = '' AND n.has_cross_site_ancestor = 1);
            UPDATE OR REPLACE cookies SET has_cross_site_ancestor = 1 WHERE top_frame_site_key = '' AND has_cross_site_ancestor = 0;
            COMMIT;
            """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SafeStorageError.unexpectedFormat }
    }

    /// Makes `cookies` the claude.ai cookies of a saved cookie store of
    /// Claude's, encrypted as Claude keeps them. What Cloudflare tied to
    /// Claude itself stays. Without a store yet, an emptied copy of `template`
    /// is the start. The store is replaced whole or not at all.
    static func replaceCookies(_ cookies: [BrowserCookie], in store: URL, template: URL, storage: SafeStorage) throws {
        let fm = FileManager.default
        let isNew = !fm.fileExists(atPath: store.path)
        let work = fm.temporaryDirectory.appending(path: "claude-switcher-cookies-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: work) }
        try fm.copyItem(at: isNew ? template : store, to: work)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: work.path)

        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        func run(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SafeStorageError.unexpectedFormat }
        }
        guard sqlite3_open_v2(work.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw SafeStorageError.unexpectedFormat }
        var version = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'version'", -1, &stmt, nil) == SQLITE_OK,
           sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) {
            version = Int(String(cString: text)) ?? 0
        }
        sqlite3_finalize(stmt)
        stmt = nil

        try run("BEGIN")
        let bound = ChromeSession.clientBound.map { "'\($0)'" }.joined(separator: ",")
        try run(isNew ? "DELETE FROM cookies"
                : "DELETE FROM cookies WHERE host_key IN ('claude.ai', '.claude.ai') AND name NOT IN (\(bound))")
        let sql = """
            INSERT INTO cookies (creation_utc, host_key, top_frame_site_key, name, value, encrypted_value, path, expires_utc,
                is_secure, is_httponly, last_access_utc, has_expires, is_persistent, priority, samesite, source_scheme,
                source_port, last_update_utc, source_type, has_cross_site_ancestor)
            VALUES (?1, ?2, '', ?3, '', ?4, ?5, ?6, ?7, ?8, ?1, ?9, ?9, 1, ?10, ?11, ?12, ?1, 0, 1)
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw SafeStorageError.unexpectedFormat }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        // Chromium counts microseconds from 1601-01-01 UTC.
        func chromium(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 + 11_644_473_600) * 1_000_000) }
        let now = chromium(.now)
        for (i, c) in cookies.enumerated() where !ChromeSession.clientBound.contains(c.name) {
            var plain = Data(c.value.utf8)
            // From version 24 on, the plaintext starts with a SHA-256 of the cookie's host.
            if version >= 24 { plain = Data(SHA256.hash(data: Data(c.host.utf8))) + plain }
            let encrypted = try storage.encrypt(plain)
            sqlite3_reset(stmt)
            sqlite3_bind_int64(stmt, 1, now + Int64(i))
            sqlite3_bind_text(stmt, 2, c.host, -1, transient)
            sqlite3_bind_text(stmt, 3, c.name, -1, transient)
            _ = encrypted.withUnsafeBytes { sqlite3_bind_blob(stmt, 4, $0.baseAddress, Int32($0.count), transient) }
            sqlite3_bind_text(stmt, 5, c.path, -1, transient)
            sqlite3_bind_int64(stmt, 6, c.expires.map(chromium) ?? 0)
            sqlite3_bind_int(stmt, 7, c.secure ? 1 : 0)
            sqlite3_bind_int(stmt, 8, c.httpOnly ? 1 : 0)
            sqlite3_bind_int(stmt, 9, c.expires == nil ? 0 : 1)
            sqlite3_bind_int(stmt, 10, Int32(c.sameSite))
            sqlite3_bind_int(stmt, 11, c.secure ? 2 : 1)
            sqlite3_bind_int(stmt, 12, c.secure ? 443 : 80)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw SafeStorageError.unexpectedFormat }
        }
        sqlite3_reset(stmt)
        try run("COMMIT")
        // The old store's journal does not belong to the new one.
        let journal = store.deletingLastPathComponent().appending(path: "Cookies-journal")
        if fm.fileExists(atPath: journal.path) { try fm.removeItem(at: journal) }
        try Files.writeAtomically(Data(contentsOf: work), to: store)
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
            FROM cookies WHERE host_key = 'claude.ai' OR host_key = '.claude.ai' ORDER BY rowid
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
            let cookie = BrowserCookie(
                name: name, value: value, host: String(cString: sqlite3_column_text(stmt, 3)),
                path: String(cString: sqlite3_column_text(stmt, 4)), secure: sqlite3_column_int(stmt, 5) != 0,
                httpOnly: sqlite3_column_int(stmt, 6) != 0, sameSite: Int(sqlite3_column_int(stmt, 7)), expires: expires)
            // Of two with one name the later is in effect (see `mendCookies`).
            out.removeAll { $0.name == cookie.name && $0.host == cookie.host && $0.path == cookie.path }
            out.append(cookie)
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
