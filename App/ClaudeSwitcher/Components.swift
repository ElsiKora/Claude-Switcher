import SwiftUI
import SwitcherCore

/// Green while there is room, orange from 75 %, red at the switch threshold.
func usageColor(_ percent: Double, threshold: Double) -> Color {
    switch percent {
    case threshold...: .red
    case 75...: .orange
    default: .green
    }
}

/// A System Settings style icon: a white symbol on a small colored rounded square.
struct SettingsIcon: View {
    let systemName: String
    let color: Color
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: .rect(cornerRadius: size * 0.24, style: .continuous))
    }
}

/// A round badge with the account's initials, tinted by the account id.
struct Avatar: View {
    let account: Account
    var size: CGFloat = 22

    private static let tints: [Color] = [.blue, .indigo, .teal, .purple, .pink, .orange, .mint, .cyan]

    var tint: Color { Self.tint(for: account.id) }

    /// The account's color, the same in its avatar and in charts.
    static func tint(for id: String) -> Color {
        let sum = id.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return tints[sum % tints.count]
    }

    var initials: String {
        let words = account.displayName.split(whereSeparator: { $0 == " " || $0 == "@" || $0 == "." })
        return words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }

    var body: some View {
        Text(verbatim: initials.isEmpty ? "?" : initials)
            .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint.gradient, in: .circle)
    }
}

/// A thin bar for one limit.
struct UsageBar: View {
    let percent: Double?
    let threshold: Double
    var height: CGFloat = 5
    /// The limit's own colors (see LimitStyle); green-to-red when not given.
    var colors: [Color]?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(colors.map { AnyShapeStyle(LinearGradient(colors: $0, startPoint: .leading, endPoint: .trailing)) }
                        ?? AnyShapeStyle(usageColor(percent ?? 0, threshold: threshold).gradient))
                    .frame(width: max(height, geo.size.width * min(max((percent ?? 0) / 100, 0), 1)))
                    .opacity(percent == nil ? 0 : 1)
            }
        }
        .frame(height: height)
    }
}

extension Date {
    /// "18:00" today, "Tue 18:00" later.
    var resetText: String {
        Calendar.current.isDateInToday(self)
            ? formatted(date: .omitted, time: .shortened)
            : formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}

func percentText(_ value: Double?) -> String {
    value.map { "\(Int($0.rounded()))%" } ?? "–"
}

/// One line under an account name: both limits, or why there are none.
func usageSummary(_ account: Account, now: Date) -> String {
    if account.markedBanned == true { return String(localized: "Banned · not in rotation") }
    if account.staleSignIn != nil { return String(localized: "Claude asks to sign in again · not in rotation") }
    if account.suspended != nil { return String(localized: "Suspended by claude.ai · not in rotation") }
    if account.awaitsKYC { return String(localized: "Waiting for KYC on claude.ai") }
    if let problem = account.problem { return problem }
    guard let u = account.usage?.current(at: now) else { return String(localized: "Checking usage…") }
    if u.weeklyOnly == true { return String(localized: "Weekly \(percentText(u.weekly)) · no 5-hour limit") }
    return String(localized: "5-hour \(percentText(u.session)) · Weekly \(percentText(u.weekly))")
}

/// "Weekly": claude.ai sets this account no 5-hour limit, only the weekly one.
struct WeeklyOnlyBadge: View {
    let usage: Usage?
    var size: CGFloat = 10

    var body: some View {
        if usage?.weeklyOnly == true {
            Label { Text("Weekly") } icon: { Image(systemName: "infinity") }
                .labelStyle(.titleAndIcon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.indigo)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    LinearGradient(colors: [.indigo.opacity(0.18), .purple.opacity(0.18)], startPoint: .leading, endPoint: .trailing),
                    in: .capsule)
                .help("No 5-hour limit: claude.ai counts only the weekly limit on this account, so it can work without a break until the week runs out.")
        }
    }
}

/// "↺ 2": the limit resets an account has left. Nothing when it has none.
struct ResetsBadge: View {
    let resets: LimitResets?
    let now: Date
    var size: CGFloat = 10

    var body: some View {
        if let resets, let first = resets.active(at: now).first {
            let left = resets.left(at: now)
            Label { Text(verbatim: "\(left)") } icon: { Image(systemName: "arrow.counterclockwise") }
                .labelStyle(.titleAndIcon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.mint)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(.mint.opacity(0.15), in: .capsule)
                .help(left == 1
                      ? String(localized: "1 limit reset left, to use by \(useByText(first.endsAt, now: now)). Claude offers it in its limit message when this account reaches a limit.")
                      : String(localized: "\(left) limit resets left, the first to use by \(useByText(first.endsAt, now: now)). Claude offers them in its limit message when this account reaches a limit."))
        }
    }
}

/// A calendar and "3d": how long is left of an account's paid plan, once that
/// is less than `Policy.subscriptionSoon`. Orange for a plan that renews then,
/// red for one that ends.
struct SubscriptionBadge: View {
    let subscription: Subscription?
    let now: Date
    var size: CGFloat = 10

    var body: some View {
        if let subscription, subscription.endsSoon(at: now), let end = subscription.paidThrough {
            let tint: Color = subscription.renews ? .orange : .red
            Label { Text(timeLeft(until: end, now: now)) } icon: { Image(systemName: "calendar") }
                .labelStyle(.titleAndIcon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(tint.opacity(0.15), in: .capsule)
                .help(subscriptionText(subscription, now: now))
        }
    }
}

/// "KYC": claude.ai asks the account to verify its identity.
struct KYCBadge: View {
    var size: CGFloat = 10

    var body: some View {
        Text(verbatim: "KYC")
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(.red)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.red.opacity(0.15), in: .capsule)
            .help("claude.ai asks this account to verify its identity and keeps it turned off until then. Automatic switching leaves it out.")
    }
}

/// Which accounts the lists show; kept between launches.
enum AccountFilter: String, CaseIterable, Identifiable {
    case all, inRotation, outOfRotation

    static let storageKey = "accountFilter"
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .all: "All"
        case .inRotation: "In Rotation"
        case .outOfRotation: "Not in Rotation"
        }
    }
}

/// The filter of the account lists, with how many accounts each choice shows.
struct AccountFilterMenu: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AccountFilter.storageKey) private var filter: AccountFilter = .all

    var body: some View {
        Menu {
            Picker("Show", selection: $filter) {
                ForEach(AccountFilter.allCases) { f in
                    Text("\(Text(f.title)) (\(count(f)))").tag(f)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label {
                Text(filter.title)
            } icon: {
                Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
            }
            .labelStyle(.titleAndIcon)
            .font(.system(size: 11, weight: .medium))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .fixedSize()
        .help("Shows all accounts, only those automatic switching can move to, or only those it leaves out.")
    }

    private func count(_ f: AccountFilter) -> Int {
        switch f {
        case .all: model.accounts.count
        case .inRotation: model.accounts.filter(model.inRotation).count
        case .outOfRotation: model.accounts.filter { !model.inRotation($0) }.count
        }
    }
}

/// "Banned" for an account marked so by hand, "Suspended" for one claude.ai suspended.
struct BannedBadge: View {
    let account: Account
    var size: CGFloat = 10

    var body: some View {
        if account.isBanned {
            let byHand = account.markedBanned == true
            Label { Text(byHand ? "Banned" : "Suspended") } icon: { Image(systemName: "nosign") }
                .labelStyle(.titleAndIcon)
                .font(.system(size: size, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.red.gradient, in: .capsule)
                .help(byHand ? String(localized: "Marked banned by hand. Automatic switching leaves it out and its usage isn\u{2019}t read.")
                      : String(localized: "claude.ai suspended this account: \(account.suspended?.reason ?? ""). Automatic switching leaves it out; Claude Switcher checks claude.ai every half hour."))
        }
    }
}

/// "3d" for days left, "18h" in the last day.
func timeLeft(until end: Date, now: Date) -> String {
    let seconds = max(0, end.timeIntervalSince(now))
    let days = Int(seconds / 86_400)
    if days >= 1 { return String(localized: "\(days)d") }
    return String(localized: "\(max(1, Int((seconds / 3600).rounded(.up))))h")
}

/// The store that bills a plan bought outside claude.ai, by its subscriptions page.
func storeName(_ page: URL) -> String {
    switch page.host() {
    case "play.google.com": "Google Play"
    case "apps.apple.com": String(localized: "the App Store")
    case let host: host ?? page.absoluteString
    }
}

/// "Renews on 16 Dec 2026, in 3 days." and the like, from what claude.ai says of the plan.
func subscriptionText(_ subscription: Subscription, now: Date) -> String {
    guard let end = subscription.paidThrough else {
        if let store = subscription.billedBy {
            return String(localized: "Bought in \(storeName(store)), which bills it and keeps its renewal date. claude.ai doesn\u{2019}t show the date.")
        }
        return subscription.status == "canceled"
            ? String(localized: "Canceled on claude.ai, with no paid time left.")
            : String(localized: "claude.ai says the plan is \(subscription.status.replacing("_", with: " ")), with no date.")
    }
    let day = end.formatted(.dateTime.day().month(.abbreviated).year())
    let when = end.formatted(.relative(presentation: .named))
    if end <= now { return String(localized: "The paid time ended on \(day).") }
    return subscription.renews
        ? String(localized: "Renews on \(day), \(when).")
        : String(localized: "Ends on \(day), \(when). It doesn\u{2019}t renew.")
}

/// Reads an account again now, and signs a saved one in again without
/// touching the account Claude works in.
struct AccountUpkeepItems: View {
    @Environment(AppModel.self) private var model
    let account: Account

    var body: some View {
        Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { Task { await model.sync(account) } }
            .disabled(model.isBusy || model.syncing.contains(account.id))
        if account.markedBanned == true {
            Button("Unmark as Banned", systemImage: "checkmark.circle") { model.setBanned(account, false) }
        } else {
            Button("Mark as Banned", systemImage: "nosign") { model.setBanned(account, true) }
        }
        if account.id != model.active {
            if model.signingIn[account.id] == nil {
                Button("Sign In Again…", systemImage: "person.badge.key") { model.signIn(account) }
            } else {
                Button("Cancel Sign-In", systemImage: "xmark") { model.cancelSignIn(account) }
            }
        }
    }
}

/// The claude.ai pages an account opens at in Chrome, signed in as it.
struct ChromeMenuItems: View {
    @Environment(AppModel.self) private var model
    let account: Account

    var body: some View {
        let ready = model.chromeApp != nil && model.hasSignIn(account)
        Button("Manage Subscription in Chrome") { Task { await model.openInChrome(account, page: .billing) } }
            .disabled(!ready)
        Button("Usage in Chrome") { Task { await model.openInChrome(account, page: .usage) } }
            .disabled(!ready)
        Button("Open claude.ai in Chrome") { Task { await model.openInChrome(account, page: .home) } }
            .disabled(!ready)
        Divider()
        if model.chromeApp == nil {
            Text("Google Chrome isn't installed")
        } else {
            // The window shares this account's sign-in with Claude.
            Text("Logging out there signs this account out of Claude too")
        }
    }
}

/// What a limit reset refills, in a few words.
func resetKind(_ grant: LimitResets.Grant) -> String {
    if grant.givesBackWeekly { return String(localized: "Fable reset") }
    return switch (grant.refillsFiveHour, grant.refillsWeekly) {
    case (true, true): String(localized: "5-hour and weekly reset")
    case (true, false): String(localized: "5-hour reset")
    case (false, true): String(localized: "Weekly reset")
    case (false, false): String(localized: "Limit reset")
    }
}

/// "Fri 18:00" within the week, "14 Nov, 18:00" further out.
func useByText(_ date: Date, now: Date) -> String {
    date.timeIntervalSince(now) < 6 * 86_400 ? date.resetText : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
}

/// All limit resets of an account's workspaces together, for counting.
func accountResets(_ account: Account, in state: SwitcherState) -> LimitResets? {
    let all = state.seats.filter { $0.account.id == account.id }.compactMap { $0.usage?.resets }
    return all.isEmpty ? nil : LimitResets(eligible: all.contains(where: \.eligible), grants: all.flatMap(\.grants))
}

/// Of the plans of the account's workspaces (its own, a team's it is in),
/// the one whose paid time ends next.
func accountPlan(_ account: Account, in state: SwitcherState, now: Date) -> Subscription? {
    state.seats.filter { $0.account.id == account.id }.compactMap(\.subscription)
        .filter { ($0.paidThrough ?? .distantFuture) > now }
        .min { ($0.paidThrough ?? .distantFuture) < ($1.paidThrough ?? .distantFuture) }
}
