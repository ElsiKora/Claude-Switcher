public import Foundation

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
