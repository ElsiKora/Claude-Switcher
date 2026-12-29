import SwiftUI
import SwitcherCore

/// One account: who it is, how much of its limits is used, what it lacks
/// compared with the reference account, and the switch.
struct AccountDetail: View {
    @Environment(AppModel.self) private var model
    let account: Account
    @State private var confirmingRemove = false

    private var isActive: Bool { account.id == model.active }
    private var usage: Usage? { account.usage?.current(at: model.now) }

    var body: some View {
        let seats = model.state.seats.filter { $0.account.id == account.id }
        Form {
            Section {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    if model.hasNotices { PanelNotices().padding(.horizontal, -14) }
                    StatusCard(account: account)
                    limits
                }
                .padding(.vertical, 6)
            }

            if (account.orgs?.count ?? 0) > 1 {
                WorkspacesSection(account: account)
            }
            ForEach(seats) { seat in
                if let subscription = seat.subscription {
                    SubscriptionSection(seat: seat, subscription: subscription)
                }
            }
            ForEach(seats) { ResetsSection(seat: $0) }
            ForEach(seats) { SetupSection(seat: $0) }
        }
        .formStyle(.grouped)
        .navigationTitle(account.displayName)
        .toolbar(removing: .title)
        .toolbar { toolbar }
        .confirmationDialog("Remove \(account.displayName)?", isPresented: $confirmingRemove) {
            Button("Remove", role: .destructive) { model.remove(account) }
        } message: {
            Text("Removes the saved sign-in from this Mac. The account itself and its chats stay. To use it again, add it with Add Account and sign in once more.")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarSpacer(.flexible, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            Button { Task { await model.sync(account) } } label: {
                if model.syncing.contains(account.id) {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .disabled(model.isBusy || model.syncing.contains(account.id))
            .help("Reads the name, email, plan, workspaces and limits from claude.ai now.")
            Menu { ChromeMenuItems(account: account) } label: { Label("Open in Chrome", systemImage: "globe") }
                .help("Opens claude.ai in Google Chrome, signed in as \(account.displayName), in a Chrome profile of its own.")
            Menu {
                AccountUpkeepItems(account: account)
                Divider()
                Button("Use as Reference Account", systemImage: "star") { model.setReference(model.state.seat(of: account)?.id) }
                    .disabled(model.referenceSeat?.id == model.state.seat(of: account)?.id)
                if !isActive {
                    Divider()
                    Button("Remove Account…", systemImage: "trash", role: .destructive) { confirmingRemove = true }
                }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .help("More for this account")
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Avatar(account: account, size: 56)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(account.displayName).font(.title.weight(.semibold)).lineLimit(1)
                    if !account.plan.isEmpty { Chip(text: account.plan) }
                }
                if !account.email.isEmpty, account.email != account.displayName {
                    Text(account.email).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Spacer(minLength: 12)
            if isActive {
                Label("Active in Claude", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
            } else if !account.needsRepair {
                // An account that can't work has its buttons in the card below.
                SwitchButton(account: account)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
    }

    private var limits: some View {
        let forecast = model.forecast(account)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if usage?.weeklyOnly == true {
                    NoSessionLimitTile()
                } else {
                    LimitTile(title: "5-hour limit", symbol: "clock", percent: usage?.session, reset: usage?.sessionReset, runsOut: forecast?.session,
                              colors: LimitStyle.session(usage?.session ?? 0, threshold: model.state.threshold))
                }
                LimitTile(title: "Weekly limit", symbol: "calendar", percent: usage?.weekly, reset: usage?.weeklyReset, runsOut: forecast?.weekly,
                          colors: LimitStyle.week(usage?.weekly ?? 0, threshold: model.state.threshold))
            }
            .fixedSize(horizontal: false, vertical: true)
            if let checked = account.usage?.checkedAt {
                let ago = checked.formatted(.relative(presentation: .named))
                Group {
                    if let org = account.orgs?.first(where: { $0.id == account.org }), (account.orgs?.count ?? 0) > 1 {
                        Text("Usage in \(org.label), checked \(ago).")
                    } else {
                        Text("Checked \(ago).")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.tertiary)
            }
        }
    }
}

/// The plan of one of the account's workspaces on claude.ai: until when it
/// is paid and whether it renews. Its own plan, or the team's.
struct SubscriptionSection: View {
    @Environment(AppModel.self) private var model
    let seat: Seat
    let subscription: Subscription

    /// A Team or Enterprise workspace, whose plan the team pays for.
    private var isTeam: Bool {
        seat.org.map { $0.kind != .personal } ?? ["team", "enterprise"].contains(seat.account.plan.lowercased())
    }

    var body: some View {
        Section {
            LabeledContent {
                if let end = subscription.paidThrough {
                    Text(end.formatted(.dateTime.day().month(.abbreviated).year()))
                        .monospacedDigit()
                        .foregroundStyle(subscription.endsSoon(at: model.now)
                                         ? AnyShapeStyle(subscription.renews ? Color.orange : Color.red) : AnyShapeStyle(.primary))
                }
            } label: {
                Label {
                    Text(title)
                    Text(subscriptionText(subscription, now: model.now))
                } icon: {
                    SettingsIcon(systemName: "creditcard.fill", color: iconColor)
                }
            }
        } header: {
            if let org = seat.org {
                Text("Subscription in \(org.label)")
            } else if isTeam {
                Text("Team Subscription")
            } else {
                Text("Subscription")
            }
        } footer: {
            let checked = subscription.checkedAt.formatted(.relative(presentation: .named))
            if isTeam {
                Text("The team\u{2019}s plan, from claude.ai\u{2019}s Billing settings as one of your accounts that is the team\u{2019}s admin sees them, read every half hour. Checked \(checked).")
            } else {
                Text("From claude.ai\u{2019}s Billing settings, read every half hour. Checked \(checked).")
            }
        }
    }

    private var title: String {
        if subscription.paidThrough != nil {
            return subscription.renews ? String(localized: "Paid until the next charge") : String(localized: "Paid until the plan ends")
        }
        if let store = subscription.billedBy { return String(localized: "Billed by \(storeName(store))") }
        return subscription.status == "canceled" ? String(localized: "Canceled") : String(localized: "No date on claude.ai")
    }

    private var iconColor: Color {
        if subscription.paidThrough == nil { return subscription.billedBy == nil ? .gray : .blue }
        return subscription.renews ? .green : .orange
    }
}

/// The limit resets claude.ai gave the account in one workspace: what each
/// refills, how many are left and by when to use them. They are used in
/// Claude itself; the switcher never uses one.
struct ResetsSection: View {
    @Environment(AppModel.self) private var model
    let seat: Seat

    private var resets: LimitResets? { seat.usage?.resets }
    private var grants: [LimitResets.Grant] {
        (resets?.grants ?? []).filter { $0.endsAt > model.now }.sorted { $0.endsAt < $1.endsAt }
    }

    var body: some View {
        if !grants.isEmpty {
            Section {
                ForEach(grants) { grant in
                    let active = grant.isActive(at: model.now)
                    LabeledContent {
                        Text(grant.left == 0 ? String(localized: "None left") : String(localized: "\(grant.left) of \(grant.total) left"))
                            .monospacedDigit()
                            .foregroundStyle(active ? .primary : .secondary)
                    } label: {
                        Label {
                            Text(grant.label ?? resetKind(grant))
                            Text(detail(grant))
                        } icon: {
                            SettingsIcon(systemName: "arrow.counterclockwise", color: active ? .mint : .gray)
                        }
                    }
                }
            } header: {
                if let org = seat.org {
                    Text("Limit Resets in \(org.label)")
                } else {
                    Text("Limit Resets")
                }
            } footer: {
                if let cooldown = resets?.cooldownUntil, cooldown > model.now {
                    Text("The next reset can be used from \(useByText(cooldown, now: model.now)). Use resets in Claude: when the account reaches a limit, Claude's limit message offers one. Claude Switcher never uses one, and automatic switching does not count on them.")
                } else {
                    Text("Use resets in Claude: when the account reaches a limit, Claude's limit message offers one. Claude Switcher never uses one, and automatic switching does not count on them.")
                }
            }
        }
    }

    private func detail(_ grant: LimitResets.Grant) -> String {
        var parts: [String] = []
        if grant.label != nil { parts.append(resetKind(grant)) }
        parts.append(String(localized: "Use by \(useByText(grant.endsAt, now: model.now))"))
        if grant.givesBackWeekly {
            parts.append(grant.refillsFiveHour
                         ? String(localized: "refills the 5-hour limit and gives back what Fable used of the week")
                         : String(localized: "gives back what Fable used of the week"))
        }
        if grant.paused { parts.append(String(localized: "paused")) }
        // Claude offers a reset in its limit message, so "now" holds only while the account is at a limit.
        if grant.usableNow, !(resets?.atLimit.isEmpty ?? true) { parts.append(String(localized: "can be used now")) }
        return parts.joined(separator: " · ")
    }
}

/// The account's claude.ai setup compared with the reference account, read
/// live from claude.ai, and the copy that brings it up to date.
struct SetupSection: View {
    @Environment(AppModel.self) private var model
    let seat: Seat
    @State private var confirming = false

    private var account: Account { seat.account }

    var body: some View {
        if let reference = model.referenceSeat, model.state.seats.count > 1 {
            Section {
                LabeledContent {
                    if reference.id != seat.id {
                        Button("Use as Reference") { model.setReference(seat.id) }
                    }
                } label: {
                    Label {
                        if reference.id == seat.id {
                            Text("Reference account")
                            Text("The other accounts and workspaces are compared with this one.")
                        } else {
                            Text("Compared with \(reference.displayName)")
                            Text("Connectors, plugins and skills live on claude.ai in each account and workspace.")
                        }
                    } icon: {
                        SettingsIcon(systemName: "star.fill", color: .yellow)
                    }
                }
                if let error = model.cloudErrors[seat.id] {
                    Label("Could not read claude.ai: \(error)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                if let mine = model.cloudSetups[seat.id] {
                    let gaps = model.setupGaps(seat)
                    connectorsRow(mine, gaps)
                    pluginsRow(mine, gaps)
                    skillsRow(mine, gaps)
                    if let gaps, reference.id != seat.id { copyRow(reference, gaps) }
                } else if model.cloudErrors[seat.id] == nil {
                    LabeledContent("Reading claude.ai\u{2026}") { ProgressView().controlSize(.small) }
                }
                LabeledContent {
                    Text(model.state.mirrorSettings ? "Kept in sync" : "Off")
                        .foregroundStyle(.secondary)
                } label: {
                    Label {
                        Text("Claude Code settings")
                        Text("Session presets, folder permissions, sidebar sections")
                    } icon: {
                        SettingsIcon(systemName: "terminal.fill", color: .gray)
                    }
                }
            } header: {
                if let org = seat.org { Text("Setup in \(org.label)") } else { Text("Setup") }
            } footer: {
                if (model.cloudSetups[seat.id]?.connectors.contains { !$0.connected } ?? false) {
                    Text("Connectors are signed in to in Claude: Customize \u{2192} Connectors, under Yours.")
                }
            }
            .task(id: seat.id) { await model.refreshCloudSetups() }
            .confirmationDialog("Set up \(seat.displayName) like \(reference.displayName)?", isPresented: $confirming) {
                Button("Copy Setup") { Task { await model.copySetup(to: seat) } }
            } message: {
                Text("Adds \(reference.displayName)\u{2019}s missing connectors to \(seat.displayName) on claude.ai with their tool switches, approvals and permissions, and turns on the same plugins and skills, the way claude.ai\u{2019}s Settings do. Nothing is removed or turned off. Afterwards the switcher reads claude.ai again and shows what is there. You then sign in to each new connector.")
            }
        }
    }

    /// One kind of setup: icon, title and count on the left, its state and
    /// action on the right, and what it concerns in a line of names below.
    @ViewBuilder
    private func setupRow(_ title: LocalizedStringKey, subtitle: String, icon: String, color: Color,
                          state: String?, attention: Bool, action: LocalizedStringKey?, path: String,
                          notes: [(LocalizedStringKey, [String])]) -> some View {
        LabeledContent {
            HStack(spacing: 10) {
                if let state {
                    Text(state).foregroundStyle(attention ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                } else {
                    Image(systemName: "checkmark").foregroundStyle(.secondary)
                }
                if let action, seat.id == model.activeSeatID {
                    Button(action) { model.openInClaude(path) }
                }
            }
        } label: {
            Label {
                Text(title)
                Text(subtitle)
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    if !note.1.isEmpty {
                        Text("\(Text(note.0)): \(note.1.joined(separator: ", "))")
                    }
                }
            } icon: {
                SettingsIcon(systemName: icon, color: color)
            }
        }
    }

    @ViewBuilder
    private func connectorsRow(_ mine: CloudSetup, _ gaps: CloudSetup.Gaps?) -> some View {
        let missing = gaps?.missingConnectors ?? []
        let signIn = gaps?.signIn ?? mine.connectors.filter { !$0.connected }
        setupRow("Connectors", subtitle: String(localized: "\(mine.connectors.count - signIn.count) of \(mine.connectors.count) signed in"),
                 icon: "point.3.connected.trianglepath.dotted", color: .blue,
                 state: missing.isEmpty && signIn.isEmpty ? nil : summary(missing: missing.count, signIn: signIn.count),
                 attention: !missing.isEmpty || !signIn.isEmpty,
                 action: nil, path: "/customize/connectors",
                 notes: [("Missing", missing.map(\.name)), ("Needs sign-in", signIn.map(\.name))])
    }

    private func summary(missing: Int, signIn: Int) -> String {
        let sign = signIn == 1 ? String(localized: "1 needs sign-in") : String(localized: "\(signIn) need sign-in")
        switch (missing, signIn) {
        case (0, _): return sign
        case (let m, 0): return String(localized: "\(m) missing")
        case let (m, _): return String(localized: "\(m) missing") + ", " + sign
        }
    }

    @ViewBuilder
    private func pluginsRow(_ mine: CloudSetup, _ gaps: CloudSetup.Gaps?) -> some View {
        let missing = gaps?.plugins ?? []
        setupRow("Plugins", subtitle: String(localized: "\(mine.plugins.count) on"),
                 icon: "puzzlepiece.extension.fill", color: .green,
                 state: missing.isEmpty ? nil : String(localized: "\(missing.count) missing"), attention: !missing.isEmpty,
                 action: nil, path: "/customize/plugins", notes: [("Missing", missing.map(\.name))])
    }

    @ViewBuilder
    private func skillsRow(_ mine: CloudSetup, _ gaps: CloudSetup.Gaps?) -> some View {
        let missing = gaps?.skills ?? []
        let custom = gaps?.customSkills ?? []
        let unavailable = gaps?.unavailableSkills ?? []
        setupRow("Skills", subtitle: String(localized: "\(mine.skills.count) on"),
                 icon: "sparkles", color: .orange,
                 state: missing.count + custom.count == 0 ? nil : String(localized: "\(missing.count + custom.count) missing"),
                 attention: missing.count + custom.count > 0,
                 action: custom.isEmpty ? nil : "Upload\u{2026}", path: "/customize/skills",
                 notes: [("Missing", missing.map(\.name)), ("Upload by hand", custom.map(\.name)),
                         ("Not offered to this account", unavailable.map(\.name))])
    }

    private func copyRow(_ reference: Seat, _ gaps: CloudSetup.Gaps) -> some View {
        LabeledContent {
            if model.copyingSetupTo == seat.id {
                ProgressView().controlSize(.small)
            } else {
                Button("Copy Setup\u{2026}") { confirming = true }
                    .disabled(model.copyingSetupTo != nil || gaps.copyable == 0 || !model.hasSignIn(account) || !model.hasSignIn(reference.account))
            }
        } label: {
            Label {
                Text("Set up like \(reference.displayName)")
                if let verified = model.setupVerified[seat.id] {
                    Text(verified)
                } else if let result = model.setupCopies[seat.id] {
                    Text(copySummary(result))
                } else if gaps.copyable == 0 {
                    Text("Nothing left to copy.")
                } else {
                    Text("Adds missing connectors with their tool settings and turns on the same plugins and skills.")
                }
            } icon: {
                SettingsIcon(systemName: "square.and.arrow.down.on.square.fill", color: .blue)
            }
        }
    }

    private func copySummary(_ r: SetupCopy.Result) -> String {
        var text = String(localized: "Copied \(r.connectors.count) connectors, \(r.plugins.count) plugins, \(r.skills.count) skills and \(r.toolSettings) tool settings.")
        if !r.failed.isEmpty { text += " " + String(localized: "Not done: \(r.failed.joined(separator: ", ")).") }
        if !r.needOAuthClient.isEmpty { text += " " + String(localized: "Enter the OAuth client again for \(r.needOAuthClient.joined(separator: ", ")).") }
        return text
    }
}

/// Switches to an account. Chats at work are continued after the restart.
struct SwitchButton: View {
    @Environment(AppModel.self) private var model
    let account: Account
    var title: LocalizedStringKey = "Switch to This Account"

    var body: some View {
        Button(account.needsRepair ? "Open in Claude to Fix" : title) { Task { await model.switchTo(account) } }
        .disabled(model.isBusy || !model.hasSignIn(account))
        .help(!model.hasSignIn(account) ? "Sign in again first"
              : account.needsRepair ? "Restarts Claude in \(account.displayName) and stays there while you fix it, for 30 minutes at most"
              : "Restarts Claude signed in as \(account.displayName)")
    }
}

/// The workspaces of an account that has several (its own plan and its
/// teams): each one's limits, the switch between them, and whether
/// automatic switching may use it.
struct WorkspacesSection: View {
    @Environment(AppModel.self) private var model
    let account: Account

    var body: some View {
        Section {
            ForEach(model.state.seats.filter { $0.account.id == account.id }) { seat in
                if let org = seat.org {
                    row(seat, org)
                    let leftOutAsEnterprise = model.state.excludeEnterprise && org.kind == .enterprise
                    Toggle(isOn: Binding(get: { !seat.excluded }, set: { model.setExcluded(seat, !$0) })) {
                        Group {
                            if leftOutAsEnterprise {
                                Text("Left out with every Enterprise workspace in Settings")
                            } else {
                                Text("Use for automatic switching")
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                    .disabled(leftOutAsEnterprise)
                    .padding(.leading, 34)
                }
            }
        } header: {
            Text("Workspaces")
        } footer: {
            Text("Each workspace has limits of its own, and the switcher counts all of them; the checkmark marks the one open in Claude. Switch workspaces in Claude itself, and the switcher follows. Automatic switching may also move between them when one runs low, unless you leave a workspace out.")
        }
    }

    private func row(_ seat: Seat, _ org: Org) -> some View {
        let u = seat.usage?.current(at: model.now)
        let isOpen = seat.orgID == account.org
        let signedIn = account.id == model.active
        let kind = switch org.kind {
        case .personal: ""
        case .team: " · " + String(localized: "Team")
        case .enterprise: " · " + String(localized: "Enterprise")
        }
        return LabeledContent {
            HStack(spacing: 8) {
                if isOpen {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(signedIn ? .green : .secondary)
                        .help(signedIn ? "Claude has this workspace open" : "The workspace this account opens in")
                }
                AccountRings(account: seat.inWorkspace, size: 28)
            }
        } label: {
            Label {
                Text(org.kind == .personal ? String(localized: "Personal") : org.name)
                Text(seat.problem ?? String(localized: "5-hour \(percentText(u?.session)) · Week \(percentText(u?.weekly))\(kind)"))
            } icon: {
                switch org.kind {
                case .personal: SettingsIcon(systemName: "person.fill", color: .blue)
                case .team: SettingsIcon(systemName: "person.3.fill", color: .indigo)
                case .enterprise: SettingsIcon(systemName: "building.2.fill", color: .teal)
                }
            }
        }
    }
}
