public import Foundation

/// claude.ai has suspended or disabled an account or one of its workspaces.
public struct Suspension: Codable, Sendable, Equatable {
    /// What claude.ai said, in its own words when it gave any.
    public var reason: String
    public var since: Date

    public init(reason: String, since: Date) {
        self.reason = reason
        self.since = since
    }

    /// Words of claude.ai's and api.anthropic.com's answers to a suspended or disabled account.
    static let words = ["suspend", "banned", "terminat", "deactivat", "violat", "account_disabled", "account disabled",
                        "account has been disabled", "disabled account", "account_blocked", "account is blocked"]

    /// Whether `text` says the account is suspended.
    public static func says(_ text: String) -> Bool {
        let lower = text.lowercased()
        return words.contains(where: lower.contains)
    }

    /// claude.ai's words for a suspension in an error answer, nil for any other error.
    public static func reason(inError body: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            let text = String(decoding: body.prefix(2000), as: UTF8.self)
            return says(text) ? String(localized: "claude.ai suspended this account.") : nil
        }
        let error = json["error"] as? [String: Any] ?? json
        let details = error["details"] as? [String: Any]
        let parts = [error["message"], error["type"], details?["error_code"], json["detail"]].compactMap { $0 as? String }
        guard parts.contains(where: says) else { return nil }
        return (error["message"] as? String) ?? String(localized: "claude.ai suspended this account.")
    }
}

/// An account's own plan on claude.ai: until when it is paid and whether
/// it renews, as claude.ai's Billing settings read it.
public struct Subscription: Codable, Sendable, Equatable {
    /// claude.ai's word for the plan's state, such as "active" or "canceled".
    public var status: String
    /// When claude.ai charges for the next period. A canceled plan keeps its
    /// date here too, with the same date in `endsAt`.
    public var renewsAt: Date?
    /// When a plan that doesn't renew ends.
    public var endsAt: Date?
    /// The store's subscriptions page for a plan bought in Google Play or the
    /// App Store. The store bills it, and claude.ai has no date for it.
    public var billedBy: URL?
    public var checkedAt: Date

    public init(status: String, renewsAt: Date? = nil, endsAt: Date? = nil, billedBy: URL? = nil, checkedAt: Date) {
        self.status = status
        self.renewsAt = renewsAt
        self.endsAt = endsAt
        self.billedBy = billedBy
        self.checkedAt = checkedAt
    }

    /// Reads claude.ai's `subscription_details`. Nil for an answer without a status.
    public init?(json: [String: Any], at now: Date) {
        guard let status = json["status"] as? String else { return nil }
        self.init(status: status, renewsAt: AnthropicAPI.date(json["next_charge_at"] as? String),
                  endsAt: AnthropicAPI.date(json["plan_ending_at"] as? String),
                  billedBy: (json["subscription_details_url"] as? String).flatMap { URL(string: $0) }, checkedAt: now)
    }

    /// The end of the time paid for: when the plan ends, else the next charge.
    public var paidThrough: Date? { endsAt ?? renewsAt }

    /// Whether the plan goes on after `paidThrough`.
    public var renews: Bool { endsAt == nil && renewsAt != nil }

    /// Whether the time paid for ends sooner than `Policy.subscriptionSoon` from `now`.
    public func endsSoon(at now: Date) -> Bool {
        guard let end = paidThrough, end > now else { return false }
        return end.timeIntervalSince(now) < Policy.subscriptionSoon
    }
}
