import SwiftUI
import SwitcherCore

/// The one thing to know about an account, worst first. Lists, the panel and
/// the account's page all say it in the same words, symbol and color.
enum AccountStatus: Equatable {
    case ready, checking, full, signingIn, banned, suspended, stale, signedOut, noSignIn, kyc, free, leftOut
    case problem(String)

    /// Which group of the account lists it belongs to.
    enum Group: String, CaseIterable, Identifiable {
        case inRotation, needsYou, leftOut
        var id: String { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .inRotation: "In Rotation"
            case .needsYou: "Needs Attention"
            case .leftOut: "Left Out"
            }
        }
    }

    var group: Group {
        switch self {
        case .ready, .checking, .full: .inRotation
        case .signingIn, .suspended, .stale, .signedOut, .noSignIn, .kyc, .problem: .needsYou
        case .banned, .free, .leftOut: .leftOut
        }
    }

    /// Nothing to say beyond the usage.
    var isQuiet: Bool { self == .ready || self == .checking || self == .full }

    var title: String {
        switch self {
        case .ready: String(localized: "Ready")
        case .checking: String(localized: "Checking usage…")
        case .full: String(localized: "Full")
        case .signingIn: String(localized: "Signing in in Chrome…")
        case .banned: String(localized: "Banned")
        case .suspended: String(localized: "Suspended")
        case .stale: String(localized: "Sign in again")
        case .signedOut: String(localized: "Signed out")
        case .noSignIn: String(localized: "No saved sign-in")
        case .kyc: String(localized: "Verify identity")
        case .free: String(localized: "Free plan")
        case .leftOut: String(localized: "Left out")
        case let .problem(text): text
        }
    }

    var symbol: String {
        switch self {
        case .ready: "checkmark.circle.fill"
        case .checking: "ellipsis.circle"
        case .full: "gauge.with.dots.needle.100percent"
        case .signingIn: "person.badge.key.fill"
        case .banned, .suspended: "nosign"
        case .stale, .signedOut, .noSignIn: "person.badge.key.fill"
        case .kyc: "person.text.rectangle.fill"
        case .free: "leaf.fill"
        case .leftOut: "pause.circle.fill"
        case .problem: "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .ready: .green
        case .checking, .banned, .free, .leftOut: .secondary
        case .signingIn: .blue
        case .suspended, .kyc, .full: .red
        case .stale, .signedOut, .noSignIn, .problem: .orange
        }
    }
}

extension AppModel {
    func status(_ a: Account) -> AccountStatus {
        if signingIn[a.id] != nil { return .signingIn }
        if a.markedBanned == true { return .banned }
        if a.suspended != nil { return .suspended }
        if a.staleSignIn != nil { return .stale }
        if a.signedOut == true { return .signedOut }
        if a.asksForKYC { return .kyc }
        if !a.runsClaudeCode { return .free }
        if !hasSignIn(a) { return .noSignIn }
        if let problem = a.problem { return .problem(problem) }
        if state.leftOut(a) { return .leftOut }
        guard let usage = a.usage?.current(at: now) else { return .checking }
        return usage.peak >= state.threshold ? .full : .ready
    }

    /// The accounts of one group besides the active one, by name: №4 before №20.
    func accounts(in group: AccountStatus.Group, matching search: String = "") -> [Account] {
        accounts.filter { $0.id != active && status($0).group == group && $0.matches(search) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }
}

extension Account {
    func matches(_ search: String) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || displayName.localizedCaseInsensitiveContains(q) || email.localizedCaseInsensitiveContains(q)
    }
}

/// The line under an account's name: its status when there is one to know,
/// else how much of its limits is used.
struct StatusLine: View {
    @Environment(AppModel.self) private var model
    let account: Account
    var size: CGFloat = 11

    var body: some View {
        let status = model.status(account)
        Group {
            if status.isQuiet {
                Text(usageSummary(account, now: model.now)).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: status.symbol).foregroundStyle(status.tint).imageScale(.small)
                    Text(status.title).foregroundStyle(.secondary)
                }
            }
        }
        .font(.system(size: size))
        .monospacedDigit()
        .lineLimit(1)
    }
}

/// What an account has beyond its limits, as small quiet marks after its
/// name: no 5-hour limit, limit resets left, a plan about to end.
struct AccountMarks: View {
    let usage: Usage?
    let resets: LimitResets?
    let subscription: Subscription?
    let now: Date

    var body: some View {
        HStack(spacing: 6) {
            if usage?.weeklyOnly == true {
                Image(systemName: "infinity")
                    .foregroundStyle(.secondary)
                    .help("No 5-hour limit: claude.ai counts only the weekly limit on this account, so it can work without a break until the week runs out.")
            }
            if let resets, let first = resets.active(at: now).first {
                let left = resets.left(at: now)
                mark("arrow.counterclockwise", "\(left)", .secondary)
                    .help(left == 1
                          ? String(localized: "1 limit reset left, to use by \(useByText(first.endsAt, now: now)). Claude offers it in its limit message when this account reaches a limit.")
                          : String(localized: "\(left) limit resets left, the first to use by \(useByText(first.endsAt, now: now)). Claude offers them in its limit message when this account reaches a limit."))
            }
            if let subscription, subscription.endsSoon(at: now), let end = subscription.paidThrough {
                mark("calendar", timeLeft(until: end, now: now), subscription.renews ? .orange : .red)
                    .help(subscriptionText(subscription, now: now))
            }
        }
        .font(.system(size: 10, weight: .medium))
        .fixedSize()
    }

    private func mark(_ symbol: String, _ text: String, _ tint: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol)
            Text(verbatim: text).monospacedDigit()
        }
        .foregroundStyle(tint)
        .accessibilityElement(children: .combine)
    }
}

/// A small capsule with a word in it: the plan, "Active".
struct Chip: View {
    let text: String
    var symbol: String?
    var tint: Color?

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol) }
            Text(verbatim: text)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.map { AnyShapeStyle($0.opacity(0.14)) } ?? AnyShapeStyle(.quaternary.opacity(0.7)), in: .capsule)
        .fixedSize()
    }
}

/// Why an account can't be used and the way out: one card with the reason and
/// its buttons. Nothing for an account that works.
struct StatusCard: View {
    @Environment(AppModel.self) private var model
    let account: Account

    private var isActive: Bool { account.id == model.active }

    var body: some View {
        let status = model.status(account)
        if !status.isQuiet {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: status.symbol)
                    .font(.system(size: 20))
                    .foregroundStyle(status.tint)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 4) {
                    Text(headline(status)).font(.headline)
                    Text(explanation(status))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) { actions(status) }
                        .padding(.top, 6)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(status.tint.opacity(0.1), in: .rect(cornerRadius: 14, style: .continuous))
        }
    }

    @ViewBuilder
    private func actions(_ status: AccountStatus) -> some View {
        switch status {
        case .signingIn:
            ProgressView().controlSize(.small)
            Button("Cancel") { model.cancelSignIn(account) }
                .disabled(model.signingIn[account.id] == .saving)
        case .stale, .signedOut, .noSignIn:
            if !isActive {
                Button("Sign In Again…") { model.signIn(account) }
                    .buttonStyle(.borderedProminent)
                    .help("Opens claude.ai\u{2019}s sign-in page in a Chrome window of this account\u{2019}s own. Claude keeps running.")
                fixButton
            }
        case .kyc:
            Button("Verify in Chrome") { Task { await model.openInChrome(account, page: .home) } }
                .buttonStyle(.borderedProminent)
                .disabled(model.chromeApp == nil || !model.hasSignIn(account))
            if !isActive { fixButton }
        case .suspended, .problem:
            Button("Check Again") { Task { await model.sync(account) } }
                .disabled(model.isBusy || model.syncing.contains(account.id))
            if !isActive { fixButton }
        case .banned:
            Button("Unmark as Banned") { model.setBanned(account, false) }
        case .ready, .checking, .full, .free, .leftOut:
            EmptyView()
        }
    }

    private var fixButton: some View {
        Button("Open in Claude to Fix") { Task { await model.switchTo(account) } }
            .disabled(model.isBusy || !model.hasSignIn(account))
            .help("Restarts Claude in this account and stays there while you fix it, for 30 minutes at most.")
    }

    private func headline(_ status: AccountStatus) -> String {
        switch status {
        case .signingIn: String(localized: "Signing in")
        case .banned: String(localized: "Marked as banned")
        case .suspended: String(localized: "Suspended by claude.ai")
        case .stale: String(localized: "Claude asks to sign in again")
        case .kyc: String(localized: "Identity verification required")
        case .leftOut: String(localized: "Left out of automatic switching")
        case .problem: String(localized: "Can\u{2019}t read this account")
        default: status.title
        }
    }

    private func explanation(_ status: AccountStatus) -> String {
        switch status {
        case .signingIn:
            switch model.signingIn[account.id] {
            case .waiting:
                account.email.isEmpty
                    ? String(localized: "Sign in in the Chrome window. It closes on its own within half a minute after.")
                    : String(localized: "Sign in as \(account.email) in the Chrome window. It closes on its own within half a minute after.")
            case .saving: String(localized: "Saving the new sign-in…")
            default: String(localized: "Opening claude.ai in Chrome…")
            }
        case .banned: String(localized: "Automatic switching skips it and its usage isn\u{2019}t read, until you unmark it.")
        case .suspended:
            String(localized: "\(account.suspended?.reason ?? "") Claude Switcher checks every half hour and puts it back when the suspension ends.")
        case .stale:
            isActive
                ? String(localized: "claude.ai calls this sign-in too old. Sign in in Claude, or switch to another account.")
                : String(localized: "claude.ai calls this sign-in too old. Sign in again here; Claude keeps working in its own account.")
        case .signedOut:
            isActive
                ? String(localized: "claude.ai ended this sign-in. Sign in in Claude, or switch to another account.")
                : String(localized: "claude.ai ended this sign-in. Sign in again here; Claude keeps working in its own account.")
        case .noSignIn: String(localized: "No sign-in of this account is saved on this Mac.")
        case .kyc: String(localized: "claude.ai keeps the account turned off until it is verified. Claude Switcher checks every half hour and puts it back on its own.")
        case .free: String(localized: "Claude Code needs Pro, Max, Team or Enterprise. The account and its chats stay here, but nothing switches to it on its own.")
        case .leftOut:
            model.state.excludeEnterprise && account.isEnterprise
                ? String(localized: "Enterprise accounts are left out in Settings. You can still switch to it by hand.")
                : String(localized: "None of its workspaces is used for automatic switching. You can still switch to it by hand.")
        case let .problem(text): text
        case .ready, .checking, .full: ""
        }
    }
}

/// One limit as a tile: how much is used in large digits, its bar, and when it resets.
struct LimitTile: View {
    @Environment(AppModel.self) private var model
    let title: LocalizedStringKey
    let symbol: String
    let percent: Double?
    let reset: Date?
    let runsOut: Date?
    let colors: [Color]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Text(percentText(percent))
                .font(.system(size: 34, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
            UsageBar(percent: percent, threshold: model.state.threshold, height: 8, colors: colors)
            VStack(alignment: .leading, spacing: 2) {
                Text(reset.map { String(localized: "Resets \($0.resetText)") } ?? String(localized: "Not started"))
                    .foregroundStyle(.secondary)
                if let runsOut {
                    Text("Runs out about \(runsOut.resetText) at this pace").foregroundStyle(.orange)
                }
            }
            .font(.callout)
        }
        .tile()
        .accessibilityElement(children: .combine)
    }
}

/// In place of the 5-hour tile for an account claude.ai sets none.
struct NoSessionLimitTile: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("5-hour limit", systemImage: "clock")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Image(systemName: "infinity")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.indigo)
                .frame(height: 41)
            Text("None. claude.ai counts only the week on this account.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .tile()
    }
}

extension View {
    /// The surface of a tile on an account's page.
    func tile() -> some View {
        padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.quinary, in: .rect(cornerRadius: 14, style: .continuous))
    }
}
