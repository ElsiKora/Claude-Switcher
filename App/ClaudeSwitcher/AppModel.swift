import AppKit
import Observation
import OSLog
import ServiceManagement
import SwitcherCore

let log = Logger(subsystem: "com.elsikora.ClaudeSwitcher", category: "switcher")

/// One line of what the switcher did, newest first in the window.
struct Activity: Identifiable, Equatable, Codable {
    var id = UUID()
    let date: Date
    let text: String
    let isError: Bool
}

/// A restart of Claude in progress.
enum Phase: Equatable {
    case switching(to: String)
    case adding
    case waitingForSignIn
    case importing
    /// Adding several accounts is over: held chats continue.
    case continuing

    var steps: [Step] {
        switch self {
        case .switching: [.quit, .swap, .chats, .launch]
        case .adding: [.quit, .swap, .launch]
        case .waitingForSignIn: [.signIn]
        case .importing, .continuing: [.quit, .chats, .launch]
        }
    }

    enum Step: Equatable {
        case quit, swap, chats, launch, signIn
    }
}

@MainActor
@Observable
final class AppModel {
    /// The one model of the app; App Intents reach it here.
    static let shared = AppModel(demo: ClaudeSwitcherApp.isDemo)

    private(set) var state: SwitcherState
    private(set) var active: String?
    private(set) var claudeRunning = false
    /// Whether macOS lets the switcher answer Claude's "Claude is still working" prompt.
    private(set) var quitPromptAllowed = true
    private var askedForAccessibility = false
    private(set) var lastChat: Date?
    private(set) var phase: Phase?
    private(set) var step: Phase.Step?
    private(set) var error: String?
    private(set) var activity: [Activity] = []
    private(set) var startsAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var now = Date.now
    /// The account being brought up to the reference account's setup right now.
    private(set) var copyingSetupTo: String?
    /// What the last Copy Setup into each account did.
    private(set) var setupCopies: [String: SetupCopy.Result] = [:]
    /// How the last restart ended, shown by the HUD.
    private(set) var outcome: Outcome?
    let hud = SwitchHUD()
    /// Chats the last restart cut off mid-turn, which Claude continues.
    private(set) var cutOff: [CutOffTurns.Chat] = []
    /// What each account has set up on claude.ai, read live.
    private(set) var cloudSetups: [String: CloudSetup] = [:]
    /// Why an account's claude.ai setup could not be read.
    private(set) var cloudErrors: [String: String] = [:]
    private var cloudReadAt: [String: Date] = [:]
    /// When each account's limit resets were last asked for on claude.ai.
    private var resetsAskedAt: [String: Date] = [:]
    /// Seats ("<account>/<org>") whose plan claude.ai refused: a Team member's,
    /// or a workspace on the free plan.
    private var planRefused: Set<String> = []
    /// Accounts being read again on request (Sync Now).
    private(set) var syncing: Set<String> = []
    /// Accounts being signed in again in a Chrome window, and how far each is.
    private(set) var signingIn: [String: SignInStep] = [:]
    private var signInTasks: [String: Task<Void, Never>] = [:]

    enum SignInStep { case opening, waiting, saving }

    /// Service mode: the accounts that need a new sign-in, one after another
    /// in Chrome, while nothing switches on its own.
    struct Service: Equatable {
        var since: Date
        /// The account being signed in, or whose sign-in just failed.
        var current: String?
        var done: [String] = []
        var skipped: Set<String> = []
        /// A pause that was there before, put back at the end.
        var pausedBefore: Date?
    }
    private(set) var service: Service?
    /// Why the last sign-in of an account in service mode did not work out.
    private(set) var signInErrors: [String: String] = [:]

    let engine: SwitchEngine
    let api = AnthropicAPI(userAgent: "ClaudeSwitcher/\(AppInfo.version)")
    let updates = UpdateChecker(repository: AppInfo.updateRepository)

    private var addingSince: Date?
    /// The account that was signed in when Add Account started; a new
    /// account gets its Claude Code settings.
    private var addingFrom: Account?
    private var backoff: [String: Date] = [:]
    /// When each account's profile was last read; names and plans change on claude.ai.
    private var profileRead: [String: Date] = [:]
    private var strikes: [String: Int] = [:]
    private var loop: Task<Void, Never>?
    /// The refresh under way; the loop, the window and the menu panel all
    /// ask for one, and they share it.
    private var refreshing: Task<Void, Never>?
    /// Opening the chats a restart cut off that Claude left for later.
    private var resuming: Task<Void, Never>?

    /// Sample accounts and no access to Claude, for screenshots of the design.
    let isDemo: Bool

    init(demo: Bool = false) {
        isDemo = demo
        if demo {
            engine = SwitchEngine(store: Store(root: FileManager.default.temporaryDirectory.appending(path: "claude-switcher-demo")))
            state = Demo.state
            active = Demo.state.accounts.first?.id
            claudeRunning = true
            activity = Demo.activity
            cloudSetups = Demo.cloudSetups
            if CommandLine.arguments.contains("--service") {
                service = Service(since: .now, current: "a7", done: ["a6"])
                signingIn["a7"] = .waiting
            }
        } else {
            engine = SwitchEngine()
            state = Self.seatKeyed(engine.store.loadState())
            // Read from Claude's config, no keychain: the window opens on the signed-in account.
            active = try? engine.desktop.activeAccount()
            activity = Self.loadActivity(engine.store)
        }
    }

    // MARK: - Derived

    var accounts: [Account] { state.accounts }

    /// The active account first, then the others as added.
    var sortedAccounts: [Account] {
        accounts.filter { $0.id == active } + accounts.filter { $0.id != active }
    }

    /// Every account in every workspace, the active account's first.
    var sortedSeats: [Seat] {
        sortedAccounts.flatMap { a in state.seats.filter { $0.account.id == a.id } }
    }

    var hasNotices: Bool {
        error != nil || phase != nil || autoNote != nil || availableUpdate != nil || !cutOff.isEmpty || state.holdChats || (state.repair != nil && !isBusy) || service != nil
    }
    var activeAccount: Account? { state.account(active) }
    /// The account Claude is signed in to, in the workspace it has open.
    var activeSeatID: String? { activeAccount.map { Seat.key($0.id, $0.org) } }
    var activeSeat: Seat? { state.seat(activeSeatID) }
    var isBusy: Bool { phase != nil && phase != .waitingForSignIn }
    var suggestion: Seat? { Policy.suggestion(state, active: activeSeatID, now: now) }

    /// The account and workspace with the most of its limits left, signed in or not.
    var roomiest: Seat? {
        state.seats.filter { $0.problem == nil && !$0.excluded && $0.runsClaudeCode && hasSignIn($0.account) && $0.usage != nil }
            .min { ($0.usage!.current(at: now).peak) < ($1.usage!.current(at: now).peak) }
    }

    var availableUpdate: String? {
        guard state.checkForUpdates, updates.isConfigured, let latest = state.latestVersion,
              UpdateChecker.isNewer(latest, than: AppInfo.version) else { return nil }
        return latest
    }

    /// How long the last restart kept Claude closed, from its last process gone to its start.
    private var closedFor: Duration?

    /// Why the last switch happened, when the switcher made it on its own, for 12 hours.
    var autoNote: String? {
        guard let at = state.lastSwitch, now.timeIntervalSince(at) < 12 * 3600 else { return nil }
        let time = at.formatted(date: .omitted, time: .shortened)
        switch state.lastCause {
        case .nearlyFull:
            let from = state.account(state.lastFrom)?.displayName ?? String(localized: "the last account")
            return String(localized: "Switched at \(time): \(from) was nearly full.")
        case .signInAgain:
            let from = state.account(state.lastFrom)?.displayName ?? String(localized: "the last account")
            return String(localized: "Switched at \(time): Claude asked to sign in to \(from) again.")
        case .spendWeekly:
            let reset = state.spendUntil?.formatted(.dateTime.weekday().hour().minute()) ?? ""
            return String(localized: "Switched at \(time) to use this account\u{2019}s week before it resets \(reset).")
        case .byHand, nil:
            return nil
        }
    }

    /// The account and workspace the others are set up like: the chosen
    /// one, else the one with the most connectors, skills and plugins.
    /// Connectors, plugins and skills live in a workspace on claude.ai, so
    /// the reference is a workspace, and so is every comparison and copy.
    var referenceSeat: Seat? {
        if let chosen = state.seat(state.reference) { return chosen }
        return state.seats.max { (cloudSetups[$0.id]?.count ?? 0) < (cloudSetups[$1.id]?.count ?? 0) }
    }

    /// What `seat` lacks compared with the reference.
    func setupGaps(_ seat: Seat) -> CloudSetup.Gaps? {
        guard let reference = referenceSeat, reference.id != seat.id,
              let mine = cloudSetups[seat.id], let theirs = cloudSetups[reference.id] else { return nil }
        return mine.gaps(from: theirs)
    }

    /// Reads the claude.ai setup of every account in every workspace, at most every five minutes unless forced.
    func refreshCloudSetups(force: Bool = false) async {
        guard !isDemo else { return }
        let ua = AppInfo.webUserAgent
        for seat in state.seats where hasSignIn(seat.account) {
            if !force, let at = cloudReadAt[seat.id], now.timeIntervalSince(at) < 300 { continue }
            cloudReadAt[seat.id] = now
            let store = cookieStore(for: seat.account)
            let org = seat.orgID
            do {
                cloudSetups[seat.id] = try await Task.detached {
                    try await CloudSetup.read(ClaudeWeb(cookieStore: store, userAgent: ua), org: org)
                }.value
                cloudErrors[seat.id] = nil
            } catch {
                cloudErrors[seat.id] = error.localizedDescription
            }
        }
    }

    func hasSignIn(_ account: Account) -> Bool {
        isDemo || account.id == active || engine.store.hasSignIn(account.id)
    }

    /// What the last restart left for Claude to continue.
    var cutOffSummary: String {
        let sides = cutOff.reduce(0) { $0 + $1.sideSessions }
        return sides > 0
            ? String(localized: "Claude continues \(cutOff.count) chats cut off by the restart; they check on \(sides) side sessions.")
            : String(localized: "Claude continues \(cutOff.count) chats cut off by the restart.")
    }

    // MARK: - Loop

    let notifier = Notifier()
    @ObservationIgnored lazy var insights = Insights(store: engine.store)

    /// Which account was signed in when; built once from the switcher's
    /// backups and the chat lists as they were before the first switch.
    var timeline: AccountTimeline {
        if let t = state.timeline { return t }
        var t = AccountTimeline()
        let before = engine.store.safetyBackupRoot.appending(path: "claude-code-sessions")
        t.native = AccountTimeline.native(from: FileManager.default.fileExists(atPath: before.path) ? before : engine.desktop.sessionsRoot)
        for s in AccountTimeline.fromBackups(engine.store.backupsRoot, current: active) { t.record(s.account, at: s.date) }
        return t
    }

    /// From now on, usage counts for the account signed in now.
    private func noteSignIn() {
        var t = timeline
        t.record(active, at: now)
        if t != state.timeline {
            state.timeline = t
            save()
        }
    }
    /// Set by the menu bar label, which can open windows.
    var showMainWindow: (() -> Void)?
    var showWelcome: (() -> Void)?

    /// `--demo --hud`: the switch HUD mid-switch, then finished, for screenshots.
    func showDemoHUD() {
        guard isDemo else { return }
        phase = .switching(to: "Studio")
        step = .chats
        hud.show(self)
        Task {
            try? await Task.sleep(for: .seconds(6))
            phase = nil
            step = nil
            outcome = Outcome(succeeded: true, title: "Signed in as Studio", detail: "2 chats continue and check on 6 side sessions.")
            Feedback.success(sound: false)
            hud.finish(after: 8)
        }
    }

    func start() {
        guard loop == nil, !isDemo else { return }
        notifier.start()
        // The first switch finds the chat lists read already.
        let (chats, lists) = (engine.chats, engine.desktop.sessionsRoot)
        Task.detached(priority: .utility) { chats.warm(lists) }
        if !state.onboarded {
            if accounts.count >= 2 { finishOnboarding() } else { showWelcome?() }
        }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    /// Notices sign-ins, keeps usage current and runs the automatic switch.
    /// Callers that ask while one runs wait for that one, so a new sign-in
    /// is added once.
    func refresh() async {
        if let refreshing { return await refreshing.value }
        let task = Task { await performRefresh() }
        refreshing = task
        await task.value
        refreshing = nil
    }

    private func performRefresh() async {
        now = .now
        guard !isDemo else { return }
        claudeRunning = ClaudeProcess.isRunning
        quitPromptAllowed = QuitPrompt.isAllowed
        guard !isBusy else { return }
        if let service, now.timeIntervalSince(service.since) > Self.serviceFor { endService() }
        let desktop = engine.desktop
        let current = try? desktop.activeAccount()
        active = current
        if current != nil { noteSignIn() }
        // Thousands of transcripts: read off the main thread, or the window stutters.
        let root = desktop.sessionsRoot
        lastChat = await Task.detached { ChatSync.lastChatActivity(root: root, account: current, projects: UsageIndex.defaultProjects) }.value

        await noteActiveOrg()
        readRepairedSooner()

        // One job per account, or per workspace for an account with several:
        // those read every workspace's limits through claude.ai.
        struct Job {
            var id: String
            var isNew: Bool
            var org: String?
            var key: String { org.map { Seat.key(id, $0) } ?? id }
        }
        var jobs: [Job] = []
        if let current, state.account(current) == nil, now > backoff[current, default: .distantPast] {
            jobs.append(Job(id: current, isNew: true))
        }
        // A workspace claude.ai keeps turned off until KYC has no usage to read:
        // api.anthropic.com only answers 403 there.
        // A banned account is not asked for usage; a suspended one is checked with its workspaces below.
        for a in state.accounts where hasSignIn(a) && !a.isBanned {
            if let orgs = a.orgs, orgs.count > 1 {
                for o in orgs where a.kycPending?.contains(o.id) != true {
                    let job = Job(id: a.id, isNew: false, org: o.id)
                    if syncing.contains(a.id) || isDue(o.usage, active: a.id == current && o.id == a.org), now > backoff[job.key, default: .distantPast] { jobs.append(job) }
                }
            } else if !a.awaitsKYC, syncing.contains(a.id) || isDue(a.usage, active: a.id == current), now > backoff[a.id, default: .distantPast] {
                jobs.append(Job(id: a.id, isNew: false))
            }
        }

        // What the person asked for first.
        jobs = jobs.filter { syncing.contains($0.id) } + jobs.filter { !syncing.contains($0.id) }

        var added: Account?
        for (i, job) in jobs.enumerated() {
            defer { if !jobs[(i + 1)...].contains(where: { $0.id == job.id }) { syncing.remove(job.id) } }
            do {
                let usage: Usage
                if let org = job.org, let account = state.account(job.id) {
                    let store = cookieStore(for: account)
                    let ua = AppInfo.webUserAgent
                    usage = try await Task.detached { try await ClaudeWeb(cookieStore: store, userAgent: ua).usage(org: org) }.value
                    state.update(job.id) { a in
                        if let i = a.orgs?.firstIndex(where: { $0.id == org }) { a.orgs?[i].usage = usage; a.orgs?[i].problem = nil }
                        if a.org == org { a.usage = usage; a.problem = nil }
                        a.signedOut = nil
                    }
                    await refreshProfile(job.id, token: nil)
                } else {
                    if job.isNew {
                        let token = try await token(for: job.id, active: current)
                        let profile = try await api.profile(token: token)
                        let account = Account(profile: profile)
                        state.accounts.append(account)
                        added = account
                        record(String(localized: "Added \(account.displayName)."))
                    }
                    usage = try await readUsage(job.id, active: current)
                }
                guard let account = state.account(job.id) else { continue }
                let seat = Seat.key(job.id, job.org ?? account.org)
                let before = job.org == nil || job.org == account.org ? state.history[seat]?.readings.last : nil
                if job.org == nil { state.update(job.id) { $0.usage = usage; $0.problem = nil; $0.signedOut = nil } }
                state.history[seat, default: UsageHistory()].add(usage)
                if let extra = usage.extra, extra.enabled, let used = extra.usedCents {
                    // claude.ai reports the month so far; keeping the last amount of each day gives the days.
                    state.extraByDay[seat, default: [:]][ExtraLedger.dayKey(now)] = used
                    if state.extraTracks[seat] == nil {
                        state.extraTracks[seat] = ExtraTrack(at: now, amount: used)
                    } else {
                        state.extraTracks[seat]?.record(used, at: now)
                    }
                    if let alert = state.extraAlert, let named = state.seat(seat),
                       let today = ExtraLedger.daily(state.extraByDay[seat] ?? [:])[Calendar.current.startOfDay(for: now)],
                       today >= alert * 100 {
                        notifier.extraToday(named, amount: today / 100, currency: extra.currency, day: ExtraLedger.dayKey(now))
                    }
                }
                if let named = state.seat(seat) {
                    notifier.usageChanged(named, from: before.map { Usage(session: $0.session, sessionReset: nil, weekly: $0.weekly, weeklyReset: nil, checkedAt: $0.date) },
                                          to: usage, model: self)
                }
                strikes[job.key] = nil
            } catch let APIError.rateLimited(after) {
                let n = strikes[job.key, default: 0] + 1
                strikes[job.key] = n
                let wait = after ?? min(Policy.activeEvery * pow(2, Double(n - 1)), Policy.maxBackoff)
                backoff[job.key] = .now.addingTimeInterval(wait)
                log.info("usage \(job.key.prefix(8)): rate limited, next try in \(wait)s")
            } catch let APIError.suspended(reason) {
                suspend(job.id, reason)
            } catch APIError.signedOut {
                setProblem(job.id, org: job.org, String(localized: "Signed out. Sign in again."))
                state.update(job.id) { $0.signedOut = true }
                backoff[job.key] = .now.addingTimeInterval(Policy.idleEvery)
            } catch {
                // Usage that cannot be read stays due: without a pause it would be asked for every 15 seconds.
                backoff[job.key] = .now.addingTimeInterval(job.id == current ? Policy.hotEvery : Policy.idleEvery)
                setProblem(job.id, org: job.org, error.localizedDescription)
                log.error("usage \(job.key.prefix(8)): \(error.localizedDescription)")
            }
        }
        // An account read no usage for still has its workspaces read every half
        // hour: that is how the switcher learns claude.ai's KYC is done.
        for a in state.accounts where (a.asksForKYC || a.suspended != nil) && a.markedBanned != true && hasSignIn(a)
            && !jobs.contains(where: { $0.id == a.id }) {
            await refreshProfile(a.id, token: nil)
            syncing.remove(a.id)
        }
        await noteStaleSignIns()
        endRepairIfDue()
        save()

        if let added, addingSince != nil {
            addingSince = nil
            phase = nil
            // A fresh sign-in: restart once so the chats of the other accounts show up.
            await importChats(into: added, mirrorFrom: state.mirrorSettings ? addingFrom : nil)
            addingFrom = nil
            return
        }
        if addingSince.map({ now.timeIntervalSince($0) > 15 * 60 }) == true {
            addingSince = nil
            phase = nil
        }
        await switchIfDue()
        summarizeYesterdayIfDue()
        await checkForUpdate()
    }

    /// Since when a "soon" switch has been waiting for a pause between replies.
    private var waitingSince: Date?

    /// Runs the automatic switch when the policy calls for one: at once when
    /// the limit runs out within minutes, else at the next pause between
    /// replies, waiting at most `Policy.pauseWait`.
    private func switchIfDue() async {
        // Only what waits for idle chats needs the process list: "use up
        // expiring weeks" and the end of adding several accounts.
        let live = state.spendWeekly || state.holdChats ? await Task.detached { ClaudeProcess.liveConversations() }.value : LiveConversations()
        var context = Policy.Context(claudeRunning: claudeRunning, lastChat: lastChat,
                                     commandRunning: !live.runningCommands.isEmpty, now: now)
        // In the middle of adding an account, nothing moves on its own.
        if state.holdChats, addingSince != nil || phase != nil { return }
        guard var decision = Policy.autoTarget(state, active: activeSeatID, context: context) else {
            waitingSince = nil
            if state.repair != nil { return }
            warnIfBillingWithoutRoom()
            noteNoRoom()
            if Policy.finishAdding(state, context: context) {
                record(String(localized: "Done adding accounts on its own: no account was added for 30 minutes."))
                await setHoldChats(false)
            }
            return
        }
        if decision.1 == .spendWeekly {
            // Worth it only if the week it would use is clearly more than re-reading every open chat.
            let ids = live.ids
            context.switchCost = await Task.detached { SwitchCost.estimate(conversations: ids, projects: UsageIndex.defaultProjects) }.value
            context.dollarsPerWeeklyPercent = await dollarsPerWeeklyPercent()
            guard let again = Policy.autoTarget(state, active: activeSeatID, context: context) else { return }
            decision = again
        }
        if decision.2 == .soon, let last = lastChat, now.timeIntervalSince(last) < Policy.pause {
            let since = waitingSince ?? now
            waitingSince = since
            if now.timeIntervalSince(since) < Policy.pauseWait { return }
        }
        waitingSince = nil
        await switchTo(decision.0, cause: decision.1)
    }

    /// The no-room moment already told, so each is told once.
    private var noRoomTold: Policy.NoRoom?

    /// The active account has run out and no account has room: says so,
    /// which account has room again first, and which accounts still have
    /// limit resets to use by hand.
    private func noteNoRoom() {
        guard state.autoSwitch, let stuck = Policy.noRoom(state, active: activeSeatID, now: now) else {
            noRoomTold = nil
            return
        }
        guard stuck != noRoomTold else { return }
        noRoomTold = stuck
        var text = if let next = stuck.next {
            String(localized: "\(stuck.seat.displayName) is nearly full and no account has room to switch to. \(next.seat.displayName) has room again at \(next.at.formatted(date: .omitted, time: .shortened)).")
        } else {
            String(localized: "\(stuck.seat.displayName) is nearly full and no account has room to switch to.")
        }
        let withResets = state.seats.compactMap { seat -> String? in
            let left = seat.usage?.resets?.left(at: now) ?? 0
            return left > 0 && seat.runsClaudeCode && hasSignIn(seat.account) ? "\(seat.displayName) (\(left))" : nil
        }
        if !withResets.isEmpty {
            text += " " + String(localized: "Limit resets left: \(withResets.joined(separator: ", ")). Use one in Claude once that account reaches its limit.")
        }
        record(text)
        notifier.noRoom(stuck, text: text)
    }

    /// What a percent of the signed-in account's weekly limit cost lately at
    /// API prices, from its last three hours: the API value of its usage
    /// against how far its week moved. Nil until the week has moved a percent.
    private func dollarsPerWeeklyPercent() async -> Double? {
        guard let id = active, let seat = activeSeatID, let readings = state.history[seat]?.readings, let last = readings.last,
              let first = readings.first(where: { now.timeIntervalSince($0.date) <= Forecast.weeklyWindow }),
              last.weekly - first.weekly >= 1 else { return nil }
        await insights.updateBuckets()
        let spent = UsageReport.make(insights.buckets, timeline: timeline, range: first.date...last.date,
                                     filter: UsageFilter(accounts: [id])).total.cost
        return spent / (last.weekly - first.weekly)
    }

    /// With extra usage on and no account to move to, running out costs
    /// money: say so once an hour.
    private func warnIfBillingWithoutRoom() {
        guard state.autoSwitch, let account = activeAccount, let usage = account.usage?.current(at: now),
              account.usage?.extra?.enabled == true, usage.peak >= 100 else { return }
        notifier.billingWithoutRoom(account, hour: Int(now.timeIntervalSince1970 / 3600))
    }

    // MARK: - Pause

    var isPaused: Bool { state.pausedUntil.map { now < $0 } ?? false }

    /// When an account's limits run out at the pace of its last checks.
    func forecast(_ account: Account) -> Forecast? {
        state.seat(of: account).flatMap(forecast)
    }

    func forecast(_ seat: Seat) -> Forecast? {
        seat.usage.map { Forecast(usage: $0, history: state.history[seat.id], now: now) }
    }

    /// Leaves a workspace out of automatic switching, or takes it back in.
    func setExcluded(_ seat: Seat, _ excluded: Bool) {
        state.update(seat.account.id) { a in
            if let i = a.orgs?.firstIndex(where: { $0.id == seat.orgID }) { a.orgs?[i].excluded = excluded }
        }
        save()
    }

    func pauseAutoSwitch(for duration: TimeInterval = 2 * 3600) {
        state.pausedUntil = .now.addingTimeInterval(duration)
        save()
        record(String(localized: "Automatic switching paused until \(state.pausedUntil!.formatted(date: .omitted, time: .shortened))."))
    }

    func resumeAutoSwitch() {
        state.pausedUntil = nil
        save()
        record(String(localized: "Automatic switching resumed."))
    }

    // MARK: - Morning summary

    /// After 8 in the morning, once a day: the day before in one notification.
    private func summarizeYesterdayIfDue() {
        let cal = Calendar.current
        guard state.notify, state.morningSummary, !isDemo, cal.component(.hour, from: now) >= 8,
              let yesterday = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now)) else { return }
        let key = ExtraLedger.dayKey(yesterday)
        guard state.summaryDay != key else { return }
        state.summaryDay = key
        save()
        Task {
            await insights.updateBuckets()
            let day = yesterday...cal.startOfDay(for: now).addingTimeInterval(-1)
            let total = UsageReport.make(insights.buckets, timeline: timeline, range: day).total
            let switches = timeline.signIns.filter { day.contains($0.date) }.count
            var billed: [String] = []
            for seat in state.seats {
                if let minor = ExtraLedger.daily(state.extraByDay[seat.id] ?? [:])[yesterday], minor > 0 {
                    billed.append("\(seat.displayName) \(money(minor / 100, seat.usage?.extra?.currency))")
                }
            }
            notifier.morningSummary(apiValue: total.cost, replies: total.tokens.messages, switches: switches, billed: billed)
        }
    }

    /// An access token for an account: from Claude's live config when it is
    /// signed in, otherwise from its saved sign-in. Decrypted off the main
    /// thread, because the first keychain read waits for the user.
    private func token(for id: String, active: String?) async throws -> String {
        let url = id == active ? engine.desktop.configURL : engine.store.signInDir(id).appending(path: "config.json")
        return try await Task.detached {
            try TokenCache.accessToken(fromEncrypted: ClaudeDesktop.tokenCache(in: url), account: id)
        }.value
    }

    /// The limits of an account's open workspace. Claude's token reads them;
    /// when it is missing, expired or revoked, or the person asked for a sync,
    /// the account's claude.ai session does, as for accounts with several
    /// workspaces. An account with a problem starts with the session: for a
    /// revoked token the usage endpoint answers "rate limited", which says
    /// nothing about the sign-in. Signed out only when neither works.
    private func readUsage(_ id: String, active: String?) async throws -> Usage {
        let tokenFirst = !syncing.contains(id) && state.account(id)?.problem == nil
        if tokenFirst {
            do {
                let token = try await token(for: id, active: active)
                await refreshProfile(id, token: token)
                var read = try await api.usage(token: token)
                read.resets = await resets(of: id)
                return read
            } catch APIError.signedOut, SwitchError.noSavedSignIn {
                profileRead[id] = nil
            }
        }
        do {
            return try await readWebUsage(id)
        } catch APIError.signedOut where !tokenFirst {
            // The profile endpoint does tell a revoked token.
            let token: String
            do { token = try await self.token(for: id, active: active) } catch { throw APIError.signedOut }
            _ = try await api.profile(token: token)
            return try await api.usage(token: token)
        }
    }

    private func readWebUsage(_ id: String) async throws -> Usage {
        guard let account = state.account(id) else { throw APIError.signedOut }
        let (store, ua, org) = (cookieStore(for: account), AppInfo.webUserAgent, account.org)
        guard FileManager.default.fileExists(atPath: store.path) else { throw APIError.signedOut }
        await refreshProfile(id, token: nil)
        return try await Task.detached {
            let web = try ClaudeWeb(cookieStore: store, userAgent: ua)
            do {
                return try await web.usage(org: org)
            } catch APIError.signedOut {
                // claude.ai also refuses usage where there is no plan; then the sign-in itself still works.
                _ = try await web.organizations()
                throw APIError.status(403)
            }
        }.value
    }

    private func isDue(_ usage: Usage?, active: Bool) -> Bool {
        let every = Policy.interval(usage: usage, active: active, now: now)
        return usage.map { now.timeIntervalSince($0.checkedAt) >= every - 5 } ?? true
    }

    private func setProblem(_ id: String, org: String?, _ problem: String) {
        state.update(id) { a in
            if let org, let i = a.orgs?.firstIndex(where: { $0.id == org }) { a.orgs?[i].problem = problem } else { a.problem = problem }
        }
    }

    /// An account's limit resets, asked for on claude.ai with its own session
    /// at most every `Policy.resetsEvery`: the limits come from Claude's
    /// sign-in, which claude.ai does not tell resets to. In between, and when
    /// claude.ai cannot be asked, the last ones read.
    private func resets(of id: String) async -> LimitResets? {
        guard let account = state.account(id) else { return nil }
        let last = account.usage?.resets
        if let asked = resetsAskedAt[id], now.timeIntervalSince(asked) < Policy.resetsEvery { return last }
        resetsAskedAt[id] = now
        let store = cookieStore(for: account)
        guard FileManager.default.fileExists(atPath: store.path) else { return last }
        let (ua, org) = (AppInfo.webUserAgent, account.org)
        do {
            return try await Task.detached { try await ClaudeWeb(cookieStore: store, userAgent: ua).resets(org: org) }.value ?? last
        } catch {
            log.info("resets \(id.prefix(8)): \(error.localizedDescription)")
            return last
        }
    }

    /// Every half hour: the name Claude calls you, the email and the plan
    /// (from the profile, when there is a token), and from claude.ai the
    /// account's workspaces, whether it waits for KYC in any, and until when
    /// its own plan is paid.
    private func refreshProfile(_ id: String, token: String?) async {
        guard profileRead[id].map({ now.timeIntervalSince($0) > 30 * 60 }) ?? true, let account = state.account(id) else { return }
        profileRead[id] = now
        if let profile = await readProfile(of: account, token: token),
           account.name != profile.name || account.email != profile.email || account.plan != profile.plan {
            state.update(id) { $0.name = profile.name; $0.email = profile.email; $0.plan = profile.plan }
            if account.name != profile.name, let renamed = state.account(id) {
                record(String(localized: "\(account.displayName) is now called \(renamed.displayName), as on claude.ai."))
            }
        }
        let store = cookieStore(for: account)
        let ua = AppInfo.webUserAgent
        let found: ClaudeWeb.Organizations
        do {
            found = try await Task.detached(operation: { try await ClaudeWeb(cookieStore: store, userAgent: ua).organizations() }).value
        } catch let APIError.suspended(reason) {
            return suspend(id, reason)
        } catch {
            return
        }
        // Blocked in the workspace it opens, or in every one it has: claude.ai suspended the account.
        let ids = account.orgIDs
        if let reason = found.blocked[account.org] ?? (ids.allSatisfy { found.blocked[$0] != nil } ? found.blocked[ids[0]] : nil) {
            suspend(id, reason)
        } else if account.suspended != nil {
            state.update(id) { $0.suspended = nil; $0.problem = nil }
            backoff[id] = nil
            record(String(localized: "claude.ai no longer suspends \(account.displayName). It is back in rotation."))
        }
        let orgs = found.withClaudeCode
        state.update(id) { a in
            a.kycPending = found.awaitingKYC.isEmpty ? nil : found.awaitingKYC
            guard orgs.count > 1 else { a.orgs = nil; return }
            // Keep what is known of each workspace: its limits and whether it is left out.
            a.orgs = orgs.map { o in
                var merged = o
                if let old = a.orgs?.first(where: { $0.id == o.id }) {
                    merged.usage = old.usage
                    merged.problem = old.problem
                    merged.excluded = old.excluded
                } else if o.id == a.org {
                    merged.usage = a.usage
                }
                return merged
            }
        }
        if (state.account(id)?.orgs?.count ?? 0) > 1, account.orgs == nil {
            record(String(localized: "\(account.displayName) has \(orgs.count) workspaces: \(orgs.map(\.label).joined(separator: ", ")). Each one\u{2019}s limits count."))
        }
        switch (account.asksForKYC, state.account(id)?.asksForKYC == true) {
        case (false, true):
            record(String(localized: "claude.ai asks \(account.displayName) to verify its identity (KYC). Until then the switcher leaves it out and doesn\u{2019}t read its usage."))
        case (true, false):
            record(String(localized: "claude.ai no longer waits for KYC on \(account.displayName)."))
        default:
            break
        }
        await refreshPlans(id)
    }

    /// Claude's log, read as it grows; nil until the first refresh reads the whole of it.
    private var staleLog: LogFollower?

    /// Accounts whose sign-in claude.ai called too old for Claude, from
    /// Claude's latch and its log. One is marked while its `sessionKey` is
    /// the refused one, and cleared once it changes: a new sign-in.
    private func noteStaleSignIns() async {
        let logs = engine.desktop.root.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Logs/Claude", directoryHint: .isDirectory)
        var follower = staleLog ?? LogFollower(url: logs.appending(path: "main.log"))
        let first = staleLog == nil
        let config = engine.desktop.configURL
        let (evidence, after) = await Task.detached { [follower] in
            var f = follower
            var found = (try? StaleSignIn.latch(config: config)) ?? []
            // The first time, the rotated logs too: what happened before the switcher started.
            if first {
                for name in ["main3.log", "main2.log", "main1.log"] {
                    var old = LogFollower(url: logs.appending(path: name))
                    found += StaleSignIn.log(old.read())
                }
            }
            found += StaleSignIn.log(f.read())
            return (found, f)
        }.value
        follower = after
        staleLog = follower
        // A line that names only a workspace counts for an account only if no other account here has it.
        var owners: [String: Int] = [:]
        for a in state.accounts { for org in Set(a.orgIDs) { owners[org, default: 0] += 1 } }
        for account in state.accounts {
            let mine = evidence.filter { e in
                e.account == account.id || (e.account == nil && e.org.map { account.orgIDs.contains($0) && owners[$0] == 1 } == true)
            }
            guard !mine.isEmpty || account.staleSignIn != nil else { continue }
            let store = cookieStore(for: account)
            guard let key = await Task.detached(operation: { try? StaleSignIn.sessionKey(in: store) }).value else { continue }
            if let stale = mine.filter({ StaleSignIn.applies($0, to: key) }).max(by: { $0.at < $1.at }) {
                guard account.staleSignIn?.sessionKeyHash != key.hash else { continue }
                state.update(account.id) { $0.staleSignIn = StaleSignIn(sessionKeyHash: key.hash, since: stale.at) }
                // The person came here by hand and finds it broken: let them fix it.
                if account.id == active, state.repair == nil, state.lastCause == .byHand,
                   state.lastSwitch.map({ now.timeIntervalSince($0) < Policy.repairFor }) == true {
                    beginRepair(account.id, broken: true)
                }
                record(String(localized: "Claude asks to sign in to \(account.displayName) again: claude.ai calls its sign-in too old, so chats can\u{2019}t start there. Automatic switching leaves it out until it is signed in anew."), isError: true)
                notifier.signInAgain(account, active: account.id == active, repairing: state.repair?.account == account.id)
            } else if first, mine.isEmpty, account.staleSignIn?.sessionKeyHash == key.hash {
                // Read again from everything Claude kept, nothing says this key is stale any more.
                state.update(account.id) { $0.staleSignIn = nil }
            } else if let stale = account.staleSignIn, stale.sessionKeyHash != key.hash {
                state.update(account.id) { $0.staleSignIn = nil }
                record(String(localized: "\(account.displayName) is signed in anew. It is back in rotation."))
            }
        }
    }

    // MARK: - Repair

    /// The account being fixed in Claude now.
    var repairing: Account? { state.repair.flatMap { state.account($0.account) } }

    /// Only while something switches on its own: there is nothing to hold off otherwise.
    private func beginRepair(_ id: String, broken: Bool) {
        guard state.autoSwitch || state.spendWeekly, let account = state.account(id) else { return }
        state.repair = Repair(account: id, until: .now.addingTimeInterval(Policy.repairFor), broken: broken)
        repairReadAt = nil
        record(String(localized: "Fixing \(account.displayName): automatic switching stays here until it works, for 30 minutes at most."))
    }

    /// Ends the repair by hand; automatic switching decides again.
    func endRepair() {
        guard let account = repairing else { return state.repair = nil }
        if account.needsSignIn, account.id == active, state.repair?.checking != true {
            state.repair?.checking = true
            state.repair?.until = .now.addingTimeInterval(90)
            save()
            Task { await refresh() }
            return
        }
        state.repair = nil
        save()
        record(String(localized: "Done fixing \(account.displayName). Automatic switching is back on."))
        Task { await refresh() }
    }

    func extendRepair() {
        guard let repair = state.repair else { return }
        state.repair?.until = (repair.checking == true ? .now : max(repair.until, .now)).addingTimeInterval(Policy.repairFor)
        state.repair?.checking = nil
        save()
    }

    /// When the account being fixed was last read again on purpose.
    private var repairReadAt: Date?

    /// The account being fixed is read every minute, not every ten or thirty,
    /// so the repair ends soon after it works.
    private func readRepairedSooner() {
        guard let repair = state.repair, repair.broken, repair.account == active,
              repairReadAt.map({ now.timeIntervalSince($0) >= 60 }) ?? true else { return }
        repairReadAt = now
        profileRead[repair.account] = nil
        backoff[repair.account] = nil
        for org in state.account(repair.account)?.orgIDs ?? [] { backoff[Seat.key(repair.account, org)] = nil }
    }

    /// Ends the repair once the account works, the time is over, or Claude is
    /// signed in to another account. On Claude's sign-in screen it goes on.
    private func endRepairIfDue() {
        guard let repair = state.repair else { return }
        guard let account = repairing, active == nil || active == repair.account else { return state.repair = nil }
        if repair.broken, active == repair.account, !account.needsRepair {
            state.repair = nil
            record(String(localized: "\(account.displayName) works again. Automatic switching is back on."))
            // Chats that could not start here continue now.
            continueRest(account: account.id, org: account.org)
        } else if now >= repair.until {
            state.repair = nil
            if repair.checking == true {
                record(String(localized: "\(account.displayName) still asks to sign in again. Automatic switching is back on."))
                return
            }
            record(String(localized: "30 minutes of fixing \(account.displayName) are over. Automatic switching is back on."))
        }
    }

    /// claude.ai suspended the account: it leaves rotation, and its usage is no
    /// longer read; its workspaces are checked every half hour.
    private func suspend(_ id: String, _ reason: String) {
        guard let account = state.account(id) else { return }
        let first = account.suspended == nil
        state.update(id) { a in
            if a.suspended == nil { a.suspended = Suspension(reason: reason, since: now) } else { a.suspended?.reason = reason }
            a.problem = String(localized: "Suspended by claude.ai")
            a.signedOut = nil
        }
        backoff[id] = now.addingTimeInterval(30 * 60)
        if first {
            record(String(localized: "claude.ai suspended \(account.displayName): \(reason) Automatic switching leaves it out."), isError: true)
            notifier.suspended(account, reason: reason)
        }
    }

    /// Marks an account banned by hand, or takes the mark off. A banned account
    /// is never rotated to and its usage is not read.
    func setBanned(_ account: Account, _ banned: Bool) {
        state.update(account.id) { $0.markedBanned = banned ? true : nil }
        if !banned { backoff[account.id] = nil }
        save()
        record(banned ? String(localized: "Marked \(account.displayName) banned. Automatic switching leaves it out.")
               : String(localized: "\(account.displayName) is no longer marked banned."))
    }

    /// Name, email and plan, with Claude's token or from the account's claude.ai session.
    private func readProfile(of account: Account, token: String?) async -> Profile? {
        if let token { return try? await api.profile(token: token) }
        let (store, ua, org) = (cookieStore(for: account), AppInfo.webUserAgent, account.org)
        let read = try? await Task.detached { try await ClaudeWeb(cookieStore: store, userAgent: ua).account(org: org).profile }.value
        // Claude's own store can be another account's for a moment, right after a switch.
        return read?.accountID == account.id ? read : nil
    }

    /// The plans of the account's workspaces: until when claude.ai has each
    /// paid. Read with the workspaces, every half hour. A Team or Enterprise
    /// plan is billed to its workspace, which claude.ai shows only to its
    /// admins: one admin's read serves every member's seat. A workspace that
    /// refuses (a member's, one on the free plan) isn't asked again while the
    /// switcher runs, and one that waits for KYC isn't asked; either keeps the
    /// plan last read.
    private func refreshPlans(_ id: String) async {
        guard let account = state.account(id) else { return }
        let store = cookieStore(for: account)
        let ua = AppInfo.webUserAgent
        for org in account.orgIDs where account.kycPending?.contains(org) != true && !planRefused.contains(Seat.key(id, org)) {
            do {
                let read = try await Task.detached { try await ClaudeWeb(cookieStore: store, userAgent: ua).subscription(org: org) }.value
                state.plans[org] = read
            } catch APIError.signedOut {
                planRefused.insert(Seat.key(id, org))
            } catch {
                log.info("plan \(org.prefix(8)): \(error.localizedDescription)")
            }
        }
    }

    /// The workspace Claude has open: claude.ai's `lastActiveOrg` cookie in
    /// Claude's own cookie store. A switch made in Claude itself shows up
    /// here too, also for an account with one workspace the switcher counts
    /// (its chats live in that workspace's folder).
    private func noteActiveOrg() async {
        guard let account = activeAccount else { return }
        let store = engine.desktop.cookieFiles[0]
        guard let org = try? await Task.detached(operation: { try ClaudeWeb.cookie("lastActiveOrg", in: store) }).value,
              org != account.org, account.orgs.map({ $0.contains { $0.id == org } }) ?? true else { return }
        state.update(account.id) { a in
            a.org = org
            // With several workspaces, each one's limits are known; with one,
            // the next check reads the newly open workspace's.
            if let orgs = a.orgs { a.usage = orgs.first { $0.id == org }?.usage } else { a.usage = nil }
        }
        save()
    }

    // MARK: - Actions

    /// Switches to an account in the workspace it last had open.
    func switchTo(_ target: Account, cause: SwitchCause = .byHand) async {
        guard let seat = state.seat(of: target) else { return }
        await switchTo(seat, cause: cause)
    }

    /// Switches Claude to an account, or to another workspace of the signed-in
    /// account (which only changes the workspace claude.ai has open).
    func switchTo(_ target: Seat, cause: SwitchCause = .byHand) async {
        let from = activeSeatID
        guard target.id != from else { return }
        // Running out while adding several accounts ends the mode: the held
        // chats continue on the account switched to.
        let finishing = state.holdChats && cause == .nearlyFull
        let held = finishing ? state.heldChats : []
        if finishing {
            state.holdChats = false
            save()
        }
        let accounts = state.accounts
        let mirror = state.mirrorSettings
        let name = target.displayName
        let done: (SwitchReport) -> Void = { [weak self] report in
            if finishing { self?.record(String(localized: "Done adding accounts on its own: the active account was nearly full.")) }
            self?.record(Self.describe(switchTo: name, cause: cause, report: report, closedFor: self?.closedFor))
            self?.cutOff = report.cutOff
            self?.continueRest(account: target.account.id, org: target.orgID)
        }
        let ok: Bool
        if target.account.id == active {
            let org = target.orgID
            ok = await restart(.switching(to: name)) { engine in try engine.switchOrg(to: org, accounts: accounts, held: held) } done: { done($0) }
        } else {
            let org = target.org == nil ? nil : target.orgID
            ok = await restart(.switching(to: name)) { engine in
                try engine.switchFiles(to: target.account, org: org, accounts: accounts, mirrorSettings: mirror, held: held)
            } done: { done($0) }
        }
        guard ok else {
            if finishing {
                state.holdChats = true
                save()
            }
            return
        }
        if finishing {
            state.heldChats = []
            state.holdSince = nil
        }
        state.update(target.account.id) { a in
            a.org = target.orgID
            if let org = a.orgs?.first(where: { $0.id == target.orgID }) { a.usage = org.usage }
        }
        state.lastSwitch = .now
        state.lastCause = cause
        state.lastFrom = from
        switch cause {
        case .byHand:
            state.handSwitch = .now
            state.spending = nil
            state.spendUntil = nil
        case .spendWeekly:
            state.spending = target.id
            state.spendUntil = target.usage?.weeklyReset
        case .nearlyFull, .signInAgain:
            break
        }
        active = target.account.id
        state.repair = nil
        if cause == .byHand, let now = state.seat(target.id) {
            // Gone to by hand though it can't work, or is so full that automatic
            // switching would leave it: the person has something to do there.
            let full = now.usage.map { $0.current(at: .now).peak >= state.threshold } ?? false
            if now.account.needsRepair || full { beginRepair(now.account.id, broken: now.account.needsRepair) }
        }
        save()
    }

    func addAccount() async {
        addingFrom = activeAccount
        if state.holdChats { state.holdSince = .now }
        let accounts = state.accounts
        let ok = await restart(.adding) { engine in try engine.prepareAdd(accounts: accounts) } done: { [weak self] chats in
            self?.cutOff = chats
            self?.record(String(localized: "Claude is on its sign-in screen. Sign in with the other account."))
        }
        if ok {
            addingSince = .now
            phase = .waitingForSignIn
            step = .signIn
        }
    }

    /// Adding several accounts: chats wait from now on, and the first one is added.
    func addSeveralAccounts() async {
        await setHoldChats(true)
        await addAccount()
    }

    func cancelAdding() {
        addingSince = nil
        phase = nil
        step = nil
    }

    func importChats(into account: Account, mirrorFrom source: Account? = nil) async {
        await restart(.importing) { engine in try engine.importChats(into: account, mirrorFrom: source) } done: { [weak self] report in
            guard let self else { return }
            self.record(String(localized: "Brought \(report.chats) chats and \(report.projects) projects into \(account.displayName)."))
            // Chats Add Account cut off continue in the new account.
            self.continueRest(account: account.id, org: account.org)
        }
    }

    /// Reads an account again now: its name, email, plan, workspaces, KYC and
    /// limits, as claude.ai has them this minute. Claude keeps running.
    func sync(_ account: Account) async {
        let id = account.id
        guard !isDemo, !isBusy, !syncing.contains(id) else { return }
        syncing.insert(id)
        profileRead[id] = nil
        resetsAskedAt[id] = nil
        for key in [id] + account.orgIDs.map({ Seat.key(id, $0) }) {
            backoff[key] = nil
            strikes[key] = nil
            planRefused.remove(key)
        }
        // A refresh already under way may be past this account.
        if let refreshing { await refreshing.value }
        if syncing.contains(id) { await refresh() }
        syncing.remove(id)
        guard let now = state.account(id) else { return }
        record(now.problem.map { String(localized: "Synced \(now.displayName): \($0)") }
               ?? String(localized: "Synced \(now.displayName) with claude.ai."))
    }

    /// Signs a saved account in again in a Chrome window of its own, while
    /// Claude keeps working in the account it has. The window is this
    /// account's Chrome profile (see `openInChrome`); once claude.ai is signed
    /// in there, the window closes and the new sign-in replaces the saved one.
    func signIn(_ account: Account) {
        let id = account.id
        guard !isDemo, id != active, signingIn[id] == nil else { return }
        guard let app = chromeApp else {
            fail(ChromeSessionError.noChrome.localizedDescription)
            return
        }
        signingIn[id] = .opening
        signInErrors[id] = nil
        signInTasks[id] = Task {
            let session = ChromeSession(app: app, profile: engine.store.browserDir(id))
            do {
                try await runSignIn(account, session)
                record(String(localized: "Signed \(account.displayName) in again."))
                signingIn[id] = nil
                signInTasks[id] = nil
                // The key is a new one (see runSignIn).
                state.update(id) { $0.staleSignIn = nil }
                if service != nil {
                    service?.done.append(id)
                    if service?.current == id { nextInService() }
                }
                if let fresh = state.account(id) { await sync(fresh) }
                return
            } catch is CancellationError {
                await Task.detached { try? session.quit() }.value
            } catch {
                if service?.current == id {
                    signInErrors[id] = error.localizedDescription
                } else {
                    fail(String(localized: "Could not sign \(account.displayName) in: \(error.localizedDescription)"))
                }
            }
            signingIn[id] = nil
            signInTasks[id] = nil
        }
    }

    func cancelSignIn(_ account: Account) { signInTasks[account.id]?.cancel() }

    // MARK: - Service mode

    /// Accounts only a new sign-in brings back; the one Claude has open is signed in there.
    func needsNewSignIn(_ a: Account) -> Bool {
        a.id != active && !a.isBanned && (a.needsSignIn || !hasSignIn(a))
    }

    /// The accounts service mode still has to go through, by name.
    var serviceQueue: [Account] {
        accounts.filter { a in
            needsNewSignIn(a) && service?.done.contains(a.id) != true && service?.skipped.contains(a.id) != true
        }
        .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private static let serviceFor: TimeInterval = 2 * 3600

    func startService() {
        guard service == nil else { return }
        service = Service(since: .now, pausedBefore: state.pausedUntil)
        if state.autoSwitch || state.spendWeekly {
            state.pausedUntil = max(state.pausedUntil ?? .now, .now.addingTimeInterval(Self.serviceFor))
            save()
        }
        record(String(localized: "Service mode is on: nothing switches on its own until you press Done, for 2 hours at most."))
        nextInService()
    }

    func endService() {
        guard let service else { return }
        if let account = service.current.flatMap(state.account), signingIn[account.id] != nil { cancelSignIn(account) }
        self.service = nil
        signInErrors = [:]
        state.pausedUntil = service.pausedBefore.flatMap { $0 > .now ? $0 : nil }
        save()
        record(String(localized: "Service mode is over: \(service.done.count) accounts signed in again."))
        Task { await refresh() }
    }

    func skipInService() {
        guard let id = service?.current else { return }
        if let account = state.account(id) { cancelSignIn(account) }
        service?.skipped.insert(id)
        nextInService()
    }

    /// Signs in the account of the queue the person picked, or tries it again.
    func signInForService(_ account: Account) {
        if let id = service?.current, id != account.id, let before = state.account(id) { cancelSignIn(before) }
        service?.skipped.remove(account.id)
        service?.current = account.id
        signIn(account)
    }

    private func nextInService() {
        let next = serviceQueue.first { signingIn[$0.id] == nil }
        service?.current = next?.id
        if let next { signIn(next) }
    }

    private func runSignIn(_ account: Account, _ session: ChromeSession) async throws {
        let ua = AppInfo.webUserAgent
        // The keys this account had: Open in Chrome leaves them in the profile,
        // claude.ai still takes them there, and Claude may not.
        let saved = cookieStore(for: account)
        let known = await Task.detached { [stale = account.staleSignIn?.sessionKeyHash] in
            Set([stale, (try? StaleSignIn.sessionKey(in: saved))?.hash].compactMap(\.self))
        }.value
        /// The profile's new sign-in when claude.ai takes it; nil when it does not.
        let working: @Sendable () async throws -> (cookies: [ClaudeWeb.BrowserCookie], profile: Profile, orgs: [String])? = {
            let cookies = try session.cookies()
            guard let key = cookies.first(where: { $0.name == "sessionKey" }), !known.contains(StaleSignIn.hash(key.value)) else { return nil }
            do {
                let (profile, orgs) = try await ClaudeWeb(cookies: cookies, userAgent: ua).account()
                return (cookies, profile, orgs)
            } catch APIError.signedOut {
                return nil
            }
        }
        // The person may have signed in anew in the profile before: then no window is needed.
        var found = try await Task.detached {
            try session.quit()
            let found = try await working()
            if found?.profile.accountID == account.id { return found }
            try session.forget(session.cookies())
            return nil
        }.value
        try Task.checkCancellation()
        if found == nil {
            try await Task.detached { try session.open(URL(string: "https://claude.ai/login")!) }.value
            signingIn[account.id] = .waiting
            let opened = Date.now
            while await !Task.detached(operation: { session.hasSession }).value {
                try await Task.sleep(for: .seconds(2))
                if !session.isRunning, Date.now.timeIntervalSince(opened) > 20 { break }
            }
            signingIn[account.id] = .saving
            found = try await Task.detached {
                try session.quit()
                return try await working()
            }.value
        }
        signingIn[account.id] = .saving
        guard var found else { throw ChromeSessionError.noSession }
        guard found.profile.accountID == account.id else {
            let p = found.profile
            throw ChromeSessionError.otherAccount(state.account(p.accountID)?.displayName ?? (p.email.isEmpty ? p.name : p.email))
        }
        try Task.checkCancellation()
        // Claude's own files hold the sign-in of the account it has open.
        guard account.id != active, !isBusy else { throw SwitchError.busy }
        // Claude opens the workspace the account had open here, not the one the browser chose.
        if found.orgs.contains(account.org), let i = found.cookies.firstIndex(where: { $0.name == "lastActiveOrg" }) {
            found.cookies[i].value = account.org
        }
        let (store, template, cookies) = (engine.store, engine.desktop.cookieFiles[0], found.cookies)
        try await Task.detached { try store.saveWebSignIn(cookies, account: account.id, template: template) }.value
    }

    func remove(_ account: Account) {
        guard account.id != active else { return }
        cancelSignIn(account)
        try? FileManager.default.removeItem(at: engine.store.signInDir(account.id))
        // Its Chrome profile holds the same sign-in.
        try? FileManager.default.removeItem(at: engine.store.browserDir(account.id))
        state.accounts.removeAll { $0.id == account.id }
        // Plans of workspaces no account here is in any more.
        let kept = Set(state.accounts.flatMap(\.orgIDs))
        state.plans = state.plans.filter { kept.contains($0.key) }
        save()
        record(String(localized: "Removed \(account.displayName)."))
    }

    func setAutoSwitch(_ on: Bool) { state.autoSwitch = on; save() }
    func setSpendWeekly(_ on: Bool) { state.spendWeekly = on; save() }
    func setExcludeEnterprise(_ on: Bool) { state.excludeEnterprise = on; save() }
    func setThreshold(_ t: Double) { state.threshold = t; save() }
    func setCheckForUpdates(_ on: Bool) { state.checkForUpdates = on; save() }
    func setPlaySounds(_ on: Bool) { state.playSounds = on; save() }
    func setMorningSummary(_ on: Bool) { state.morningSummary = on; save() }
    func setExtraAlert(_ amount: Double?) { state.extraAlert = amount; save() }

    func setNotify(_ on: Bool) async {
        let allowed = on ? await notifier.requestPermission() : false
        state.notify = allowed
        save()
    }

    func finishOnboarding() {
        state.onboarded = true
        save()
        if state.notify { Task { _ = await notifier.requestPermission() } }
    }
    func setMirrorSettings(_ on: Bool) { state.mirrorSettings = on; save() }
    func setReference(_ id: String?) { state.reference = id; save() }

    /// The page the main window shows; the app menu's Settings… opens it on Settings.
    var selection: SidebarItem?

    /// Claude Switcher → Settings… (⌘,): the window's own Settings page, not a second window.
    func showService() {
        selection = .service
        showMainWindow?()
    }

    func showSettings() {
        selection = .settings
        showMainWindow?()
    }

    /// Opens a claude.ai page inside Claude, in the account it is signed in with.
    func openInClaude(_ path: String) {
        if let url = URL(string: "claude://claude.ai\(path)") { NSWorkspace.shared.open(url) }
    }
    func dismissError() { error = nil }

    /// The cookie store with an account's claude.ai session: Claude's own for
    /// the signed-in account, the saved copy for the others.
    private func cookieStore(for account: Account) -> URL {
        account.id == active
            ? engine.desktop.cookieFiles[0]
            : engine.store.signInDir(account.id).appending(path: "Cookies")
    }

    /// Brings a workspace up to the reference's claude.ai setup, then reads
    /// it back from claude.ai to tell what is really there.
    func copySetup(to seat: Seat) async {
        guard let reference = referenceSeat, reference.id != seat.id, copyingSetupTo == nil else { return }
        copyingSetupTo = seat.id
        defer { copyingSetupTo = nil }
        let from = cookieStore(for: reference.account)
        let to = cookieStore(for: seat.account)
        let (fromOrg, toOrg) = (reference.orgID, seat.orgID)
        let ua = AppInfo.webUserAgent
        do {
            let result = try await Task.detached {
                try await SetupCopy(
                    reference: ClaudeWeb(cookieStore: from, userAgent: ua), referenceOrg: fromOrg,
                    target: ClaudeWeb(cookieStore: to, userAgent: ua), targetOrg: toOrg
                ).run()
            }.value
            setupCopies[seat.id] = result
            var text = String(localized: "Set up \(seat.displayName) like \(reference.displayName): \(result.connectors.count) connectors, \(result.plugins.count) plugins, \(result.skills.count) skills, \(result.toolSettings) tool settings.")
            if !result.failed.isEmpty { text += " " + String(localized: "Not done: \(result.failed.joined(separator: ", ")).") }
            record(text)
        } catch {
            fail(String(localized: "Could not copy the setup: \(error.localizedDescription)"))
        }
        await refreshCloudSetups(force: true)
        // What claude.ai says now, not what the copy meant to do.
        if let gaps = setupGaps(seat) {
            let left = gaps.missingConnectors.map(\.name) + gaps.plugins.map(\.name) + gaps.skills.map(\.name)
            setupVerified[seat.id] = left.isEmpty
                ? String(localized: "Checked on claude.ai: everything \(reference.displayName) has is in \(seat.displayName) now.")
                : String(localized: "Checked on claude.ai: still missing \(left.joined(separator: ", ")).")
            record(setupVerified[seat.id]!)
        }
    }

    /// What claude.ai showed after the last copy into each workspace.
    private(set) var setupVerified: [String: String] = [:]

    func dismissCutOff() { cutOff = [] }

    /// Asks macOS for Accessibility, which answers Claude's quit prompt during
    /// a switch; once asked, opens the Accessibility list in System Settings.
    func allowQuitPrompt() {
        if askedForAccessibility || QuitPrompt.isAllowed {
            let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
        } else {
            QuitPrompt.requestAccess()
        }
        askedForAccessibility = true
        quitPromptAllowed = QuitPrompt.isAllowed
    }

    /// Claude continues some marked chats on its own when it starts: up to
    /// four, fewer when its Claude Code processes are near their limit or a
    /// start fails. The rest wait until they are opened. So once Claude's own
    /// pass is over, each chat still marked in the workspace Claude started
    /// in is opened, one at a time, the next only once the last one has
    /// started. Claude's own marks count too, not only the switcher's.
    private func continueRest(account id: String, org: String) {
        resuming?.cancel()
        guard !state.holdChats else { return }
        let (desktop, index) = (engine.desktop, engine.chats)
        resuming = Task { [weak self] in
            @Sendable func waiting(_ among: [String]? = nil) async -> [CutOffTurns.Chat] {
                await Task.detached { CutOffTurns.waiting(desktop: desktop, account: id, org: org, among: among, index: index) }.value
            }
            // Claude's own pass is over once no chat has started for 15 seconds, or after two minutes.
            try? await Task.sleep(for: .seconds(12))
            var left = await waiting().map(\.id)
            var quiet = 0, waited = 0
            while quiet < 15, waited < 120 {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, ClaudeProcess.isRunning else { return }
                let now = await waiting(left).map(\.id)
                quiet = now == left ? quiet + 2 : 0
                waited += 2
                left = now
            }
            var opened = 0, stuck = 0
            for chat in await waiting(left) {
                guard let self, !Task.isCancelled, ClaudeProcess.isRunning, !self.isBusy else { return }
                self.open(chat)
                var started = false
                for _ in 0..<60 where !started {
                    try? await Task.sleep(for: .milliseconds(500))
                    started = await waiting([chat.id]).isEmpty
                }
                if started { opened += 1 } else { stuck += 1 }
                // Two that do not start: Claude has no room for more right now.
                if stuck == 2 { break }
            }
            guard let self, !Task.isCancelled else { return }
            if opened > 0 { self.record(String(localized: "Opened \(opened) chats Claude had left for later; they continue now.")) }
            let still = await waiting(left)
            if !still.isEmpty {
                self.record(String(localized: "\(still.count) chats still wait to continue: \(still.map(\.title).joined(separator: ", ")). Open them in Claude."))
            }
        }
    }

    /// Adding several accounts: while on, restarts keep cut-off chats waiting
    /// and nothing switches on its own. Turning it off continues them all in
    /// the account Claude is signed in with, which takes one more restart.
    func setHoldChats(_ on: Bool) async {
        guard on != state.holdChats, !isBusy else { return }
        state.holdChats = on
        state.holdSince = on ? .now : nil
        save()
        if on {
            record(String(localized: "Adding several accounts: chats wait until you press Done, or until the limit runs out or 30 minutes pass without a new account."))
            return
        }
        let ids = state.heldChats
        guard !ids.isEmpty else { return }
        let accounts = state.accounts
        let ok = await restart(.continuing) { engine in try engine.continueHeld(ids, accounts: accounts) } done: { [weak self] report in
            guard let self else { return }
            self.cutOff = report.cutOff
            self.record(String(localized: "Done adding accounts: \(report.cutOff.count) waiting chats continue in \(self.activeAccount?.displayName ?? "")."))
            if let active = self.activeAccount { self.continueRest(account: active.id, org: active.org) }
        }
        if ok {
            state.heldChats = []
            save()
        } else {
            // Nothing was continued: keep holding, so the chats are not lost.
            state.holdChats = true
            state.holdSince = .now
            save()
        }
    }

    /// Opens a chat in Claude; opening a chat whose turn was cut off continues it.
    func open(_ chat: CutOffTurns.Chat) {
        if let url = URL(string: "claude://code/continue?session=local_\(chat.id)") { NSWorkspace.shared.open(url) }
    }

    func setStartsAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            fail(String(localized: "Start at login: \(error.localizedDescription)"))
        }
        startsAtLogin = SMAppService.mainApp.status == .enabled
    }

    func openDataFolder() { NSWorkspace.shared.open(engine.store.root) }

    /// claude.ai pages an account can be opened at in Chrome.
    enum ClaudePage: Sendable {
        case home, billing, usage

        var url: URL {
            switch self {
            case .home: URL(string: "https://claude.ai/new")!
            case .billing: URL(string: "https://claude.ai/settings/billing")!
            case .usage: URL(string: "https://claude.ai/settings/usage")!
            }
        }
    }

    var chromeApp: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") }

    /// Opens claude.ai in Google Chrome signed in as `account`, in a Chrome
    /// profile of its own (see `ChromeSession`). The profile gets the
    /// account's saved sign-in each time Chrome does not have it open.
    func openInChrome(_ account: Account, page: ClaudePage) async {
        guard !isDemo else { return }
        guard let app = chromeApp else {
            fail(ChromeSessionError.noChrome.localizedDescription)
            return
        }
        let session = ChromeSession(app: app, profile: engine.store.browserDir(account.id))
        let store = cookieStore(for: account)
        let (url, name) = (page.url, account.displayName)
        do {
            try await Task.detached {
                if !session.isRunning {
                    let cookies = try ClaudeWeb.browserCookies(in: store)
                    guard cookies.contains(where: { $0.name == "sessionKey" }) else { throw ChromeSessionError.notSignedIn }
                    try session.seed(cookies)
                }
                try session.open(url)
            }.value
        } catch {
            fail(String(localized: "Could not open \(name) in Chrome: \(error.localizedDescription)"))
        }
    }

    // MARK: - Restart

    /// Closes Claude, runs `change` on its files and starts Claude again. A
    /// failed change has already put Claude's files back.
    @discardableResult
    private func restart<R: Sendable>(
        _ phase: Phase,
        change: @escaping @Sendable (SwitchEngine) throws -> R,
        done: (R) -> Void
    ) async -> Bool {
        guard !isBusy else { return false }
        self.phase = phase
        error = nil
        outcome = nil
        hud.show(self)
        defer {
            if self.phase == phase { self.phase = nil }
            step = nil
        }
        let appURL = ClaudeProcess.appURL
        let holding = state.holdChats
        do {
            step = .quit
            // Everything that can be read while Claude still runs is read now.
            let (chats, lists) = (engine.chats, engine.desktop.sessionsRoot)
            await Task.detached(priority: .userInitiated) { chats.warm(lists) }.value
            let live = try await ClaudeProcess.quit(desktop: engine.desktop)
            let closed = ContinuousClock.now
            step = phase.steps.contains(.swap) ? .swap : .chats
            var engine = engine
            engine.liveConversations = live
            let result: R
            let held: [String]
            do {
                (result, held) = try await Task.detached {
                    let result = try change(engine)
                    // Adding several accounts: what this restart cut off waits.
                    return (result, holding ? try engine.holdChats() : [])
                }.value
            } catch {
                try? await ClaudeProcess.launch(appURL)
                throw error
            }
            step = .launch
            try await ClaudeProcess.launch(appURL)
            closedFor = ContinuousClock.now - closed
            done(result)
            Task.detached(priority: .utility) { chats.warm(lists) }
            if holding {
                state.heldChats += held.filter { !state.heldChats.contains($0) }
                cutOff = []
                save()
            }
            outcome = Outcome(succeeded: true, title: Self.doneTitle(phase, signedIn: activeAccount),
                              detail: holding ? Self.heldDetail(state.heldChats.count) : Self.doneDetail(phase, cutOff: cutOff))
            Feedback.success(sound: state.playSounds)
            hud.finish()
            return true
        } catch {
            fail(error.localizedDescription)
            outcome = Outcome(succeeded: false, title: String(localized: "The switch did not go through"), detail: error.localizedDescription)
            Feedback.failure(sound: state.playSounds)
            hud.finish(after: 5)
            return false
        }
    }

    private static func doneTitle(_ phase: Phase, signedIn: Account?) -> String {
        switch phase {
        case let .switching(name): String(localized: "Signed in as \(name)")
        case .adding: String(localized: "Ready for the next account")
        case .importing: String(localized: "Chats brought along")
        case .continuing: String(localized: "Chats continue")
        case .waitingForSignIn: ""
        }
    }

    private static func heldDetail(_ count: Int) -> String {
        count == 0
            ? String(localized: "No chats were cut off.")
            : String(localized: "\(count) chats wait until you are done adding accounts.")
    }

    private static func doneDetail(_ phase: Phase, cutOff: [CutOffTurns.Chat]) -> String {
        if case .adding = phase { return String(localized: "Sign in to Claude with the other account.") }
        guard !cutOff.isEmpty else { return String(localized: "Claude is starting.") }
        let sides = cutOff.reduce(0) { $0 + $1.sideSessions }
        return sides > 0
            ? String(localized: "\(cutOff.count) chats continue and check on \(sides) side sessions.")
            : String(localized: "\(cutOff.count) chats continue where they stopped.")
    }

    // MARK: - Updates

    private func checkForUpdate() async {
        guard state.checkForUpdates, updates.isConfigured,
              state.updateChecked.map({ now.timeIntervalSince($0) > 24 * 3600 }) ?? true else { return }
        state.updateChecked = .now
        if let release = try? await updates.latest() { state.latestVersion = release.version }
        save()
    }

    /// Claude Switcher → Check for Updates…: asks GitHub now and says what it found.
    func checkForUpdatesNow() async {
        let alert = NSAlert()
        do {
            guard updates.isConfigured else { throw APIError.status(0) }
            let release = try await updates.latest()
            state.latestVersion = release.version
            state.updateChecked = .now
            save()
            if UpdateChecker.isNewer(release.version, than: AppInfo.version) {
                alert.messageText = String(localized: "Claude Switcher \(release.version) is available")
                alert.informativeText = String(localized: "You have \(AppInfo.version). Download the new version from its release page and drag it onto Applications; your accounts stay.")
                alert.addButton(withTitle: String(localized: "Download"))
                alert.addButton(withTitle: String(localized: "Later"))
            } else {
                alert.messageText = String(localized: "Claude Switcher is up to date")
                alert.informativeText = String(localized: "\(AppInfo.version) is the latest version.")
            }
        } catch {
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Could not check for updates")
            alert.informativeText = String(localized: "GitHub did not answer. Try again in a moment.")
        }
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn, alert.buttons.count == 2 { openReleasePage() }
    }

    func openReleasePage() {
        NSWorkspace.shared.open(URL(string: "https://github.com/\(updates.repository)/releases/latest")!)
    }

    // MARK: - Helpers

    private func save() {
        do { try engine.store.save(state) } catch { log.error("save state: \(error.localizedDescription)") }
    }

    private func record(_ text: String, isError: Bool = false) {
        log.notice("\(text, privacy: .public)")
        add(Activity(date: .now, text: text, isError: isError))
    }

    /// The journal is kept on disk, so it outlives a restart of this app.
    private func add(_ item: Activity) {
        activity.insert(item, at: 0)
        activity = Array(activity.prefix(200))
        guard !isDemo else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(activity) {
            try? Files.writeAtomically(data, to: engine.store.root.appending(path: "activity.json"))
        }
    }

    /// History, extra usage and the spending mark are kept per account and
    /// workspace ("<account>/<org>"); state from before workspaces had them
    /// per account.
    private static func seatKeyed(_ state: SwitcherState) -> SwitcherState {
        var s = state
        func key(_ k: String) -> String { k.contains("/") ? k : s.account(k).map { Seat.key($0.id, $0.org) } ?? k }
        s.history = Dictionary(s.history.map { (key($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
        s.extraTracks = Dictionary(s.extraTracks.map { (key($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
        s.extraByDay = Dictionary(s.extraByDay.map { (key($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
        s.spending = s.spending.map(key)
        s.reference = s.reference.map(key)
        s.lastFrom = s.lastFrom.map(key)
        return s
    }

    private static func loadActivity(_ store: Store) -> [Activity] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: store.root.appending(path: "activity.json")) else { return [] }
        return (try? decoder.decode([Activity].self, from: data)) ?? []
    }

    private func fail(_ text: String) {
        log.error("\(text, privacy: .public)")
        error = text
        add(Activity(date: .now, text: text, isError: true))
    }

    private static func describe(switchTo name: String, cause: SwitchCause, report: SwitchReport, closedFor: Duration?) -> String {
        let base = switch cause {
        case .byHand: String(localized: "Switched to \(name).")
        case .nearlyFull: String(localized: "Switched to \(name) on its own: the active account was nearly full.")
        case .signInAgain: String(localized: "Switched to \(name) on its own: Claude asked to sign in to the active account again.")
        case .spendWeekly: String(localized: "Switched to \(name) on its own to use its week before it resets.")
        }
        var text = base + (closedFor.map { " " + String(localized: "Claude was closed for \($0.formatted(.units(allowed: [.minutes, .seconds], width: .narrow))).") } ?? "")
            + " " + String(localized: "\(report.chats) chats and \(report.projects) projects brought along.")
        if report.settingsMirrored { text += " " + String(localized: "Claude Code settings copied over.") }
        if !report.cutOff.isEmpty { text += " " + String(localized: "\(report.cutOff.count) chats cut off mid-reply continue there.") }
        return text
    }
}

enum AppInfo {
    /// claude.ai answers browsers; the probe that read connectors used this one.
    static let webUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    /// `owner/name` of the GitHub repository with releases; empty turns the check off.
    static var updateRepository: String {
        Bundle.main.object(forInfoDictionaryKey: "SwitcherUpdateRepository") as? String ?? ""
    }
}
