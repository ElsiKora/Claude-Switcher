import SwiftUI
import SwitcherCore

enum SidebarItem: Hashable {
    case account(String)
    case analytics
    case chats
    case activity
    case service
    case settings
}

/// The main window, laid out like System Settings: accounts in the sidebar,
/// a grouped form on the right.
struct MainWindow: View {
    /// The scene id. "main" until 0.2.1; renamed so a window size left over
    /// from then is not restored.
    static let id = "accounts"

    @Environment(AppModel.self) private var model
    @State private var search = ""
    @AppStorage("showsInRotation") private var showsInRotation = true
    @AppStorage("showsNeedsYou") private var showsNeedsYou = true
    @AppStorage("showsLeftOut") private var showsLeftOut = false

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
            List(selection: Binding(get: { model.selection }, set: { model.selection = $0 })) {
                if search.isEmpty {
                    Section {
                        Label("Analytics", systemImage: "chart.bar.xaxis").tag(SidebarItem.analytics)
                        Label("Chats", systemImage: "bubble.left.and.bubble.right").tag(SidebarItem.chats)
                        Label("Activity", systemImage: "clock.arrow.circlepath").tag(SidebarItem.activity)
                        Label("Service Mode", systemImage: "wrench.and.screwdriver")
                            .badge(model.serviceQueue.count)
                            .tag(SidebarItem.service)
                        Label("Settings", systemImage: "gearshape").tag(SidebarItem.settings)
                    }
                }
                if let active = model.activeAccount, active.matches(search) {
                    Section("Active") { row(active) }
                }
                ForEach(AccountStatus.Group.allCases) { group in
                    let accounts = model.accounts(in: group, matching: search)
                    if !accounts.isEmpty {
                        Section(isExpanded: search.isEmpty ? shows(group) : .constant(true)) {
                            ForEach(accounts) { row($0) }
                        } header: {
                            HStack(spacing: 5) {
                                Text(group.title)
                                Text(verbatim: "\(accounts.count)").foregroundStyle(.tertiary).monospacedDigit()
                            }
                        }
                    }
                }
            }
            .searchable(text: $search, placement: .sidebar, prompt: "Find an account")
            // Below the list, not over it: rows never show through.
            AddAccountButton()
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
        } detail: {
            switch model.selection ?? defaultSelection {
            case let .account(id):
                if let account = model.state.account(id) {
                    AccountDetail(account: account)
                } else {
                    EmptyDetail()
                }
            case .analytics:
                AnalyticsView()
            case .chats:
                ChatsView()
            case .activity:
                ActivityView()
            case .service:
                ServiceView()
            case .settings:
                SettingsView()
            case nil:
                EmptyDetail()
            }
        }
        .frame(minWidth: 860, minHeight: 560)
        .task {
            // Before the refresh: its first keychain read can wait on the user.
            if model.selection == nil { model.selection = Demo.initialSelection ?? defaultSelection }
            await model.refresh()
        }
    }
}

extension MainWindow {
    private func row(_ account: Account) -> some View {
        AccountRow(account: account)
            .tag(SidebarItem.account(account.id))
            .contextMenu {
                AccountUpkeepItems(account: account)
                Divider()
                Button("Use as Reference Account", systemImage: "star") { model.setReference(model.state.seat(of: account)?.id) }
                    .disabled(model.referenceSeat?.id == model.state.seat(of: account)?.id)
                Divider()
                ChromeMenuItems(account: account)
            }
    }

    private func shows(_ group: AccountStatus.Group) -> Binding<Bool> {
        switch group {
        case .inRotation: $showsInRotation
        case .needsYou: $showsNeedsYou
        case .leftOut: $showsLeftOut
        }
    }

    /// The signed-in account, else the first one; nil only without accounts.
    var defaultSelection: SidebarItem? {
        (model.active ?? model.accounts.first?.id).map(SidebarItem.account)
    }
}

struct AccountRow: View {
    @Environment(AppModel.self) private var model
    let account: Account

    var body: some View {
        HStack(spacing: 9) {
            AccountRings(account: account, size: 30)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(account.displayName).lineLimit(1)
                    AccountMarks(usage: account.usage, resets: accountResets(account, in: model.state),
                                 subscription: accountPlan(account, in: model.state, now: model.now), now: model.now)
                }
                StatusLine(account: account)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }
}

struct EmptyDetail: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ContentUnavailableView {
            Label("No Accounts Yet", systemImage: "person.crop.circle.badge.plus")
        } description: {
            Text("Sign in to Claude as usual. The account shows up here within a minute; then add the next one.")
        } actions: {
            AddAccountButton()
        }
    }
}

/// What the switcher did, newest first, by day.
struct ActivityView: View {
    @Environment(AppModel.self) private var model

    private var days: [(day: Date, items: [Activity])] {
        Dictionary(grouping: model.activity) { Calendar.current.startOfDay(for: $0.date) }
            .map { (day: $0.key, items: $0.value) }
            .sorted { $0.day > $1.day }
    }

    var body: some View {
        Form {
            ForEach(days, id: \.day) { day in
                Section(title(day.day)) {
                    ForEach(day.items) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: item.isError ? "exclamationmark.triangle.fill" : "checkmark.circle")
                                .foregroundStyle(item.isError ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
                            Text(item.text)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 12)
                            Text(item.date.formatted(date: .omitted, time: .shortened))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .overlay {
            if model.activity.isEmpty {
                ContentUnavailableView("Nothing Yet", systemImage: "clock.arrow.circlepath",
                                       description: Text("Switches, new sign-ins and imported chats show up here."))
            }
        }
        .navigationTitle("Activity")
    }

    private func title(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return String(localized: "Today") }
        if Calendar.current.isDateInYesterday(day) { return String(localized: "Yesterday") }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }
}
