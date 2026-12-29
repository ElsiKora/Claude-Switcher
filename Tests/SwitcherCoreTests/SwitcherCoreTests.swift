import CommonCrypto
import CResponsibility
import Foundation
import SQLite3
@testable import SwitcherCore
import Testing

private let sampleConfig = """
{
\t"darkMode": "dark",
\t"oauth:tokenCache": "abc",
\t"nested": {
\t\t"a": [1, "}", {"b": "\\"x\\""}]
\t},
\t"oauth:tokenCacheV2": "djEw",
\t"lastKnownAccountUuid": "acct-1",
\t"tail": 0
}
"""

private func tempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "switcher-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ text: String, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

@Suite struct JSONObjectTextTests {
    @Test func readsMembers() throws {
        let obj = try JSONObjectText(data: Data(sampleConfig.utf8))
        #expect(obj.keys == ["darkMode", "oauth:tokenCache", "nested", "oauth:tokenCacheV2", "lastKnownAccountUuid", "tail"])
        #expect(obj.string("lastKnownAccountUuid") == "acct-1")
        #expect(obj.raw("tail") == Data("0".utf8))
    }

    @Test func removeThenSetRestoresEveryByte() throws {
        let original = try JSONObjectText(data: Data(sampleConfig.utf8))
        var edited = original
        for key in ClaudeDesktop.authKeys { try edited.remove(key) }
        #expect(edited.keys == ["darkMode", "nested", "tail"])
        #expect(!String(decoding: edited.data, as: UTF8.self).contains("oauth"))
        // Keys come back at the end, as Claude itself appends them after a sign-in.
        for key in ClaudeDesktop.authKeys { try edited.set(key, raw: original.raw(key)!) }
        let text = String(decoding: edited.data, as: UTF8.self)
        #expect(text.hasSuffix("\t\"tail\": 0,\n\t\"oauth:tokenCache\": \"abc\",\n\t\"oauth:tokenCacheV2\": \"djEw\",\n\t\"lastKnownAccountUuid\": \"acct-1\"\n}"))
        #expect(try JSONSerialization.jsonObject(with: edited.data) is [String: Any])
    }

    @Test func setReplacesInPlace() throws {
        var obj = try JSONObjectText(data: Data(sampleConfig.utf8))
        try obj.set("lastKnownAccountUuid", raw: Data("\"acct-2\"".utf8))
        #expect(String(decoding: obj.data, as: UTF8.self) == sampleConfig.replacingOccurrences(of: "acct-1", with: "acct-2"))
    }

    @Test func removingFirstAndOnlyMembers() throws {
        var obj = try JSONObjectText(data: Data("{\n\t\"a\": 1,\n\t\"b\": 2\n}".utf8))
        try obj.remove("a")
        #expect(String(decoding: obj.data, as: UTF8.self) == "{\n\t\"b\": 2\n}")
        try obj.remove("b")
        #expect(String(decoding: obj.data, as: UTF8.self) == "{}")
        try obj.set("c", raw: Data("true".utf8))
        #expect(String(decoding: obj.data, as: UTF8.self) == "{\n\t\"c\": true\n}")
    }

    @Test func rejectsBrokenFiles() {
        #expect(throws: JSONTextError.self) { try JSONObjectText(data: Data("[1]".utf8)) }
        #expect(throws: JSONTextError.self) { try JSONObjectText(data: Data("{\"a\": 1".utf8)) }
    }
}

@Suite struct SignInTests {
    @Test func switchRoundTripIsByteIdentical() throws {
        let root = try tempDir()
        let desktop = ClaudeDesktop(root: root)
        try write(sampleConfig, desktop.configURL)
        try write("cookies-1", root.appending(path: "Cookies"))
        let store = Store(root: root.appending(path: "store"))
        let original = try Data(contentsOf: desktop.configURL)

        try desktop.saveSignIn(to: store.signInDir("acct-1"))
        try desktop.clearSignIn()
        #expect(try desktop.activeAccount() == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "Cookies").path))

        try desktop.restoreSignIn(from: store.signInDir("acct-1"))
        #expect(try desktop.activeAccount() == "acct-1")
        #expect(try String(contentsOf: root.appending(path: "Cookies"), encoding: .utf8) == "cookies-1")
        let restored = try JSONObjectText(contentsOf: desktop.configURL)
        for key in ClaudeDesktop.authKeys {
            #expect(restored.raw(key) == (try JSONObjectText(data: original)).raw(key))
        }
    }

    @Test func failedSwitchPutsFilesBack() throws {
        let root = try tempDir()
        let desktop = ClaudeDesktop(root: root)
        try write(sampleConfig, desktop.configURL)
        let engine = SwitchEngine(desktop: desktop, store: Store(root: root.appending(path: "store")))
        var target = Account(profile: Profile(accountID: "acct-2", organizationID: "org", name: "B", email: "", plan: ""))
        target.org = "org"
        #expect(throws: SwitchError.noSavedSignIn) { try engine.switchFiles(to: target) }
        #expect(try String(contentsOf: desktop.configURL, encoding: .utf8) == sampleConfig)
        #expect(FileManager.default.fileExists(atPath: engine.store.safetyBackupRoot.appending(path: "config.json").path))
    }
}

@Suite struct ChatSyncTests {
    /// A sync into `account/org`, which keeps what it saw beside the lists.
    private func sync(_ root: URL, into account: String, _ org: String) throws -> Int {
        try ChatSync.sessions(root: root, account: account, org: org, seenURL: root.appending(path: "chats-seen.json"),
                              deletedRoot: root.deletingLastPathComponent().appending(path: "\(root.lastPathComponent)-deleted"))
    }

    @Test func copiesMissingRefreshesOlderSkipsDeleted() throws {
        let root = try tempDir()
        try write(#"{"lastActivityAt": 5, "title": "new"}"#, root.appending(path: "a/o1/local_1.json"))
        try write(#"{"lastActivityAt": 9}"#, root.appending(path: "a/o1/local_2.json"))
        try write(#"{"lastActivityAt": 1}"#, root.appending(path: "a/o1/local_3.json"))
        try write("", root.appending(path: "a/o1/deleted_3"))
        try write(#"{"lastActivityAt": 2, "title": "old"}"#, root.appending(path: "b/o2/local_1.json"))
        try write(#"{"lastActivityAt": 10}"#, root.appending(path: "b/o2/local_2.json"))
        try write(#"{"lastActivityAt": 1}"#, root.appending(path: "b/o2/local_4.json"))

        let n = try sync(root, into: "b", "o2")
        #expect(n == 1)
        let target = root.appending(path: "b/o2")
        #expect(try String(contentsOf: target.appending(path: "local_1.json"), encoding: .utf8).contains("new"))
        #expect(try String(contentsOf: target.appending(path: "local_2.json"), encoding: .utf8).contains("10"))
        #expect(!FileManager.default.fileExists(atPath: target.appending(path: "local_3.json").path))
        #expect(FileManager.default.fileExists(atPath: target.appending(path: "local_4.json").path))
    }

    /// A chat deleted in one account goes from every other account's list at
    /// the next sync, also the target's own old copy, and is kept aside. One
    /// someone worked in after the deletion stays where it is.
    @Test func aDeletedChatGoesFromEveryAccount() throws {
        let root = try tempDir()
        try write("2000", root.appending(path: "a/o1/deleted_gone"))
        try write("2000", root.appending(path: "a/o1/deleted_used"))
        try write(#"{"lastActivityAt": 1000, "title": "old"}"#, root.appending(path: "b/o2/local_gone.json"))
        try write(#"{"v":1,"archived":["local_gone","local_9"]}"#, root.appending(path: "b/o2/archived-sessions.idx"))
        try write(#"{"lastActivityAt": 1500, "title": "old"}"#, root.appending(path: "c/o3/local_gone.json"))
        try write(#"{"lastActivityAt": 3000}"#, root.appending(path: "c/o3/local_used.json"))
        try write(#"{"lastActivityAt": 5, "title": "old"}"#, root.appending(path: "c/o3/local_new.json"))

        #expect(try sync(root, into: "b", "o2") == 1)
        let fm = FileManager.default
        for path in ["b/o2/local_gone.json", "c/o3/local_gone.json", "b/o2/local_used.json"] {
            #expect(!fm.fileExists(atPath: root.appending(path: path).path))
        }
        #expect(fm.fileExists(atPath: root.appending(path: "c/o3/local_used.json").path))
        #expect(fm.fileExists(atPath: root.appending(path: "b/o2/local_new.json").path))
        #expect(try archivedIDs(in: root.appending(path: "b/o2")) == ["local_9"])
        let kept = root.deletingLastPathComponent().appending(path: "\(root.lastPathComponent)-deleted/gone")
        #expect(try fm.contentsOfDirectory(atPath: kept.path).sorted() == ["b_o2.json", "c_o3.json"])
        #expect(try sync(root, into: "b", "o2") == 0)
    }

    private func setModified(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func modified(_ url: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    private func archivedIDs(in store: URL) throws -> [String] {
        let data = try Data(contentsOf: store.appending(path: "archived-sessions.idx"))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["archived"] as? [String] ?? []
    }

    /// Archiving or unarchiving rewrites an entry without new activity: the
    /// later file change wins, and the target's archived index follows.
    @Test func archiveStateTravelsAtEqualActivity() throws {
        let root = try tempDir()
        let before = Date(timeIntervalSince1970: 1_800_000_000)
        let later = before.addingTimeInterval(3600)
        let target = root.appending(path: "b/o2")
        // Chat 1 was archived in a; b still has it open.
        try write(#"{"lastActivityAt": 5, "isArchived": true}"#, root.appending(path: "a/o1/local_1.json"))
        try setModified(root.appending(path: "a/o1/local_1.json"), later)
        try write(#"{"lastActivityAt": 5, "isArchived": false}"#, target.appending(path: "local_1.json"))
        try setModified(target.appending(path: "local_1.json"), before)
        // Chat 2 was unarchived in a; b still has it archived.
        try write(#"{"lastActivityAt": 7, "isArchived": false}"#, root.appending(path: "a/o1/local_2.json"))
        try setModified(root.appending(path: "a/o1/local_2.json"), later)
        try write(#"{"lastActivityAt": 7, "isArchived": true}"#, target.appending(path: "local_2.json"))
        try setModified(target.appending(path: "local_2.json"), before)
        try write(#"{"v":1,"archived":["local_2","local_9"]}"#, target.appending(path: "archived-sessions.idx"))

        #expect(try sync(root, into: "b", "o2") == 2)
        #expect(try JSONObjectText(contentsOf: target.appending(path: "local_1.json")).raw("isArchived") == Data("true".utf8))
        #expect(try JSONObjectText(contentsOf: target.appending(path: "local_2.json")).raw("isArchived") == Data("false".utf8))
        #expect(try archivedIDs(in: target) == ["local_9", "local_1"])
        // The copies keep the date of the change, so nothing travels twice.
        #expect(try modified(target.appending(path: "local_1.json")) == later)
        #expect(try sync(root, into: "b", "o2") == 0)
    }

    /// Of all the copies of a missing chat, the one with the newest activity
    /// goes in, then the one changed last; never just the first one found.
    @Test func aMissingChatTakesTheLatestCopy() throws {
        let root = try tempDir()
        let before = Date(timeIntervalSince1970: 1_800_000_000)
        let later = before.addingTimeInterval(3600)
        func entry(_ text: String, _ path: String, _ date: Date) throws {
            try write(text, root.appending(path: path))
            try setModified(root.appending(path: path), date)
        }
        // Archived later in one account and open in the other, both ways
        // round, so whichever folder is listed first, the archived copy wins.
        try entry(#"{"lastActivityAt": 5, "isArchived": false}"#, "a/o1/local_1.json", before)
        try entry(#"{"lastActivityAt": 5, "isArchived": true}"#, "c/o3/local_1.json", later)
        try entry(#"{"lastActivityAt": 5, "isArchived": true}"#, "a/o1/local_2.json", later)
        try entry(#"{"lastActivityAt": 5, "isArchived": false}"#, "c/o3/local_2.json", before)
        // Newer activity wins over a later archive: the chat was worked in since.
        try entry(#"{"lastActivityAt": 9, "isArchived": false}"#, "a/o1/local_3.json", before)
        try entry(#"{"lastActivityAt": 5, "isArchived": true}"#, "c/o3/local_3.json", later)
        // Deleted in one account: it never comes back.
        try entry(#"{"lastActivityAt": 5, "isArchived": true}"#, "a/o1/local_4.json", later)
        try write("", root.appending(path: "c/o3/deleted_4"))

        #expect(try sync(root, into: "b", "o2") == 3)
        let target = root.appending(path: "b/o2")
        func isArchived(_ name: String) throws -> Bool {
            try JSONObjectText(contentsOf: target.appending(path: name)).raw("isArchived") == Data("true".utf8)
        }
        #expect(try isArchived("local_1.json"))
        #expect(try isArchived("local_2.json"))
        #expect(try !isArchived("local_3.json"))
        #expect(try JSONObjectText(contentsOf: target.appending(path: "local_3.json")).raw("lastActivityAt") == Data("9".utf8))
        #expect(!FileManager.default.fileExists(atPath: target.appending(path: "local_4.json").path))
        #expect(try Set(archivedIDs(in: target)) == ["local_1", "local_2"])
        #expect(try modified(target.appending(path: "local_1.json")) == later)
    }

    /// An archived index Claude could not read either is left alone; the entries still come.
    @Test func anUnreadableArchivedIndexIsLeftAlone() throws {
        let root = try tempDir()
        try write(#"{"lastActivityAt": 5, "isArchived": true}"#, root.appending(path: "a/o1/local_1.json"))
        try write("not json", root.appending(path: "b/o2/archived-sessions.idx"))
        #expect(try sync(root, into: "b", "o2") == 1)
        #expect(try String(contentsOf: root.appending(path: "b/o2/archived-sessions.idx"), encoding: .utf8) == "not json")
    }

    /// Switched to another account in Claude itself, no sync brings its list
    /// up to date, and Claude rewrites the stale copies there when they are
    /// opened, later than the person's changes elsewhere. Those changes still
    /// win: archived, unarchived and renamed chats stay that way everywhere.
    @Test func copiesClaudeOnlyRewroteKeepTheDateOfTheirLastChange() throws {
        let root = try tempDir()
        let synced = Date(timeIntervalSince1970: 1_800_000_000)
        let changed = synced.addingTimeInterval(600)
        let rewritten = synced.addingTimeInterval(1200)
        func entry(_ path: String, archived: Bool, title: String, _ more: String = "", at date: Date) throws {
            try write(#"{"lastActivityAt": 5, "isArchived": \#(archived), "title": "\#(title)"\#(more)}"#, root.appending(path: path))
            try setModified(root.appending(path: path), date)
        }
        func isArchived(_ path: String) throws -> Bool {
            try JSONObjectText(contentsOf: root.appending(path: path)).raw("isArchived") == Data("true".utf8)
        }
        func title(_ path: String) throws -> String? {
            try JSONObjectText(contentsOf: root.appending(path: path)).string("title")
        }
        // Chats 1 and 2 are open and 3 is archived in every list when the switcher syncs.
        for list in ["a/o1", "b/o2", "c/o3"] {
            try entry("\(list)/local_1.json", archived: false, title: "One", at: synced)
            try entry("\(list)/local_2.json", archived: false, title: "Two", at: synced)
            try entry("\(list)/local_3.json", archived: true, title: "Three", at: synced)
        }
        #expect(try sync(root, into: "a", "o1") == 0)
        // In a, chat 1 is archived, 2 renamed and 3 unarchived.
        try entry("a/o1/local_1.json", archived: true, title: "One", at: changed)
        try entry("a/o1/local_2.json", archived: false, title: "Two, renamed", at: changed)
        try entry("a/o1/local_3.json", archived: false, title: "Three", at: changed)
        // Then Claude is switched to b in Claude itself and rewrites b's stale copies.
        try entry("b/o2/local_1.json", archived: false, title: "One", #", "lastFocusedAt": 9"#, at: rewritten)
        try entry("b/o2/local_2.json", archived: false, title: "Two", #", "peerReceipts": {}"#, at: rewritten)
        try entry("b/o2/local_3.json", archived: true, title: "Three", #", "lastFocusedAt": 9"#, at: rewritten)

        // The next switch, into c, brings a's changes, not b's rewritten copies.
        #expect(try sync(root, into: "c", "o3") == 3)
        #expect(try isArchived("c/o3/local_1.json"))
        #expect(try title("c/o3/local_2.json") == "Two, renamed")
        #expect(try !isArchived("c/o3/local_3.json"))
        #expect(try archivedIDs(in: root.appending(path: "c/o3")) == ["local_1"])
        // b gets them too, and nothing goes back to a.
        #expect(try sync(root, into: "b", "o2") == 3)
        #expect(try isArchived("b/o2/local_1.json"))
        #expect(try title("b/o2/local_2.json") == "Two, renamed")
        #expect(try !isArchived("b/o2/local_3.json"))
        #expect(try sync(root, into: "a", "o1") == 0)
        // The copies carry the date of the change, not of Claude's rewrite.
        #expect(try modified(root.appending(path: "b/o2/local_1.json")) == changed)
    }

    /// What the person changes in an account switched to in Claude itself
    /// counts like any change, also when Claude later rewrites the stale copy
    /// of the account switched back to.
    @Test func aChangeInAListNoSyncBroughtUpToDateTravels() throws {
        let root = try tempDir()
        let synced = Date(timeIntervalSince1970: 1_800_000_000)
        func entry(_ text: String, _ path: String, _ date: Date) throws {
            try write(text, root.appending(path: path))
            try setModified(root.appending(path: path), date)
        }
        try entry(#"{"lastActivityAt": 5, "isArchived": false, "title": "One"}"#, "a/o1/local_1.json", synced)
        try entry(#"{"lastActivityAt": 5, "isArchived": false, "title": "One"}"#, "b/o2/local_1.json", synced)
        #expect(try sync(root, into: "a", "o1") == 0)
        // Archived in b, then Claude is switched back to a and opens the chat there.
        try entry(#"{"lastActivityAt": 5, "isArchived": true, "title": "One"}"#, "b/o2/local_1.json", synced.addingTimeInterval(600))
        try entry(#"{"lastActivityAt": 5, "isArchived": false, "title": "One", "lastFocusedAt": 9}"#, "a/o1/local_1.json", synced.addingTimeInterval(1200))

        #expect(try sync(root, into: "a", "o1") == 1)
        #expect(try JSONObjectText(contentsOf: root.appending(path: "a/o1/local_1.json")).raw("isArchived") == Data("true".utf8))
        #expect(try archivedIDs(in: root.appending(path: "a/o1")) == ["local_1"])
    }

    /// A record that cannot be read counts as none: copies count from their
    /// file dates, and the sync writes a new record.
    @Test func anUnreadableRecordCountsAsNone() throws {
        let root = try tempDir()
        try write("not json", root.appending(path: "chats-seen.json"))
        try write(#"{"lastActivityAt": 5, "isArchived": true}"#, root.appending(path: "a/o1/local_1.json"))
        try setModified(root.appending(path: "a/o1/local_1.json"), Date(timeIntervalSince1970: 1_800_000_600))
        try write(#"{"lastActivityAt": 5, "isArchived": false}"#, root.appending(path: "b/o2/local_1.json"))
        try setModified(root.appending(path: "b/o2/local_1.json"), Date(timeIntervalSince1970: 1_800_000_000))

        #expect(try sync(root, into: "b", "o2") == 1)
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "chats-seen.json"))) as? [String: Any]
        #expect((record?["lists"] as? [String: Any])?.keys.sorted() == ["a/o1", "b/o2"])
    }

    @Test func scheduledTasksFollowTheSwitchAndStayDeleted() throws {
        let root = try tempDir()
        let seen = root.appending(path: "seen.json")
        func tasks(_ path: String) throws -> [String] {
            let o = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: path))) as? [String: Any]
            return (o?["scheduledTasks"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }.sorted()
        }
        try write(#"{"scheduledTasks": [{"id": "daily"}, {"id": "weekly"}], "recordedSkips": {}}"#, root.appending(path: "a/o/scheduled-tasks.json"))
        try write(#"{"scheduledTasks": [{"id": "own"}], "recordedSkips": {}}"#, root.appending(path: "b/o/scheduled-tasks.json"))
        // A to B: B gets A's tasks and keeps its own.
        try ChatSync.scheduledTasks(root: root, from: ("a", "o"), to: ("b", "o"), seenURL: seen)
        #expect(try tasks("b/o/scheduled-tasks.json") == ["daily", "own", "weekly"])
        // "weekly" is deleted in B; back to A, it does not come back.
        try write(#"{"scheduledTasks": [{"id": "daily"}, {"id": "own"}]}"#, root.appending(path: "b/o/scheduled-tasks.json"))
        try ChatSync.scheduledTasks(root: root, from: ("b", "o"), to: ("a", "o"), seenURL: seen)
        #expect(try tasks("a/o/scheduled-tasks.json") == ["daily", "own"])
    }

    @Test func resumeMarkersMoveWithTheChat() throws {
        let root = try tempDir()
        let interrupted = #"{"lastActivityAt": 5, "interruptedByQuitAt": 99, "interruptedAwaitingPerson": false, "remoteMcpServersConfig": [{"uuid": "x"}]}"#
        try write(interrupted, root.appending(path: "a/o1/local_1.json"))
        // The target's copy is as new as the source, but has no marker.
        try write(#"{"lastActivityAt": 5, "remoteMcpServersConfig": []}"#, root.appending(path: "b/o2/local_1.json"))

        #expect(try sync(root, into: "b", "o2") == 1)
        let moved = try JSONObjectText(contentsOf: root.appending(path: "b/o2/local_1.json"))
        #expect(moved.raw("interruptedByQuitAt") == Data("99".utf8))
        #expect(moved.raw("remoteMcpServersConfig") == Data("[]".utf8))
        let left = try JSONObjectText(contentsOf: root.appending(path: "a/o1/local_1.json"))
        #expect(!left.contains("interruptedByQuitAt"))
        #expect(!left.contains("interruptedAwaitingPerson"))
        #expect(left.raw("lastActivityAt") == Data("5".utf8))
        // Nothing left to move the second time.
        #expect(try sync(root, into: "b", "o2") == 0)
    }

    @Test func projectsLeaveOutOtherOrgLinksAndStayDeleted() throws {
        let root = try tempDir()
        let seen = root.appending(path: "seen.json")
        try write(#"{"spaces": [{"id": "s1", "name": "P", "updatedAt": 5, "projects": ["x"], "migration": {}}]}"#,
                  root.appending(path: "a/o1/spaces.json"))

        #expect(try ChatSync.spaces(root: root, account: "b", org: "o2", seenURL: seen) == 1)
        let (_, list) = try ChatSync.readSpaces(root.appending(path: "b/o2/spaces.json"))
        #expect(list.count == 1)
        #expect(list[0]["projects"] == nil)
        #expect(list[0]["name"] as? String == "P")

        // The user deletes the project in b; it does not come back.
        try write(#"{"spaces": []}"#, root.appending(path: "b/o2/spaces.json"))
        #expect(try ChatSync.spaces(root: root, account: "b", org: "o2", seenURL: seen) == 0)
        #expect(try ChatSync.readSpaces(root.appending(path: "b/o2/spaces.json")).1.isEmpty)
    }
}

@Suite struct SettingsMirrorTests {
    @Test func copiesPerAccountSettingsOnly() throws {
        let root = try tempDir()
        let desktop = ClaudeDesktop(root: root)
        try write("""
        {"preferences": {"sidebarMode": "x",
          "bypassPermissionsOptInByAccount": {"A": true},
          "epitaxyPrefs": {
            "epitaxy-folder-permission-mode-v2.A": {"/p": "auto"},
            "epitaxy-folder-permission-mode-v2.B": {"/q": "ask", "/p": "ask"},
            "epitaxy-auto-mode-denial-count.A": 3,
            "dframe-code-sections": {"A/oa": {"sections": [1]}}}}}
        """, root.appending(path: "claude_desktop_config.json"))
        try write(#"{"byAccount": {"A": {"presets": [1]}}}"#, root.appending(path: "ccd-session-presets.json"))
        let a = Account(profile: Profile(accountID: "A", organizationID: "oa", name: "", email: "", plan: ""))
        let b = Account(profile: Profile(accountID: "B", organizationID: "ob", name: "", email: "", plan: ""))

        #expect(try SettingsMirror.mirror(in: desktop, from: a, to: b))
        let prefs = try #require(try SettingsMirror.readObject(root.appending(path: "claude_desktop_config.json"))?["preferences"] as? [String: Any])
        #expect((prefs["bypassPermissionsOptInByAccount"] as? [String: Bool])?["B"] == true)
        let epitaxy = try #require(prefs["epitaxyPrefs"] as? [String: Any])
        #expect(epitaxy["epitaxy-folder-permission-mode-v2.B"] as? [String: String] == ["/p": "auto", "/q": "ask"])
        #expect(epitaxy["epitaxy-auto-mode-denial-count.B"] == nil)
        #expect((epitaxy["dframe-code-sections"] as? [String: Any])?["B/ob"] != nil)
        let presets = try #require(try SettingsMirror.readObject(root.appending(path: "ccd-session-presets.json"))?["byAccount"] as? [String: Any])
        #expect(presets["B"] != nil)
        #expect(try !SettingsMirror.mirror(in: desktop, from: a, to: b))
    }
}

@Suite struct TokenTests {
    /// Claude leaves null for a token it dropped; the others still count.
    @Test func aDroppedTokenIsSkipped() throws {
        let key = "acct:a|c:o:aud:user:profile"
        let plain = Data(#"{"acct:a|c:x:aud:user:profile": null, "\#(key)": {"token": "t", "expiresAt": 9000000000000}}"#.utf8)
        #expect(try TokenCache.accessToken(fromPlain: plain, account: "a", now: .now) == "t")
        #expect(throws: APIError.signedOut) {
            try TokenCache.accessToken(fromPlain: Data(#"{"\#(key)": null}"#.utf8), account: "a", now: .now)
        }
    }

    @Test func picksTheNewestUnexpiredProfileToken() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let cache = """
        {"acct:A|c:o:aud:user:profile user:inference": {"token": "old", "expiresAt": 1500000},
         "acct:A|c:o:aud:user:profile": {"token": "new", "expiresAt": 1900000},
         "acct:A|c:o:aud:user:inference": {"token": "noscope", "expiresAt": 9900000},
         "acct:B|c:o:aud:user:profile": {"token": "other", "expiresAt": 9900000},
         "acct:A|c:o:aud:user:profile x": {"token": "expired", "expiresAt": 900000}}
        """
        #expect(try TokenCache.accessToken(fromPlain: Data(cache.utf8), account: "A", now: now) == "new")
        #expect(throws: APIError.signedOut) {
            try TokenCache.accessToken(fromPlain: Data(cache.utf8), account: "C", now: now)
        }
    }

    @Test func decryptsChromiumV10() throws {
        let key = try SafeStorage.derive(password: Data("peanuts".utf8))
        let plain = Data("{\"hello\": \"world\"}".utf8)
        let iv = [UInt8](repeating: UInt8(ascii: " "), count: kCCBlockSizeAES128)
        var out = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
        var moved = 0
        let status = plain.withUnsafeBytes { p in
            key.withUnsafeBytes { k in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                        k.baseAddress, k.count, iv, p.baseAddress, p.count, &out, out.count, &moved)
            }
        }
        #expect(status == kCCSuccess)
        #expect(try SafeStorage.aesCBC(kCCDecrypt, Data(out.prefix(moved)), key: key) == plain)
    }
}

@Suite struct PolicyTests {
    private func account(_ id: String, session: Double, weekly: Double = 0, weeklyReset: Date? = nil, checked: Date) -> Account {
        var a = Account(profile: Profile(accountID: id, organizationID: "o", name: id, email: "", plan: "Max"))
        a.usage = Usage(session: session, sessionReset: nil, weekly: weekly, weeklyReset: weeklyReset, checkedAt: checked)
        return a
    }

    @Test func nearlyFullMovesToTheAccountWithMostRoom() {
        let now = Date.now
        var st = SwitcherState()
        st.autoSwitch = true
        st.accounts = [account("A", session: 97, checked: now), account("B", session: 50, checked: now), account("C", session: 20, checked: now)]
        let target = Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: true, now: now))
        #expect(target?.0.account.id == "C")
        #expect(target?.1 == .nearlyFull)
        #expect(target?.2 == .soon)
        #expect(Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: false, now: now)) == nil)
        // Room that resets soon goes first: B's window ends in half an hour, C's room keeps.
        st.accounts[1].usage?.session = 40
        st.accounts[1].usage?.sessionReset = now.addingTimeInterval(1800)
        #expect(Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: true, now: now))?.0.account.id == "B")
        // A free account is never rotated to.
        st.accounts[1].plan = ""
        #expect(Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: true, now: now))?.0.account.id == "C")
        // An Enterprise account is left out only when asked.
        st.accounts[1].plan = "Enterprise"
        #expect(Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: true, now: now))?.0.account.id == "B")
        st.excludeEnterprise = true
        #expect(Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: true, now: now))?.0.account.id == "C")
        #expect(st.leftOut(st.accounts[1]))
        st.excludeEnterprise = false
        st.accounts[1].plan = "Max"
        // Paused: nothing moves.
        st.pausedUntil = now.addingTimeInterval(600)
        #expect(Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: true, now: now)) == nil)
        st.pausedUntil = nil
        st.lastSwitch = now.addingTimeInterval(-60)
        #expect(Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: true, now: now)) == nil)
    }

    @Test func spendWeeklyWaitsForIdleChats() {
        let now = Date.now
        var st = SwitcherState()
        st.spendWeekly = true
        st.accounts = [account("A", session: 10, weekly: 70, checked: now),
                       account("B", session: 0, weekly: 20, weeklyReset: now.addingTimeInterval(3600), checked: now)]
        #expect(Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: true, lastChat: now.addingTimeInterval(-60), now: now)) == nil)
        #expect(Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: true, lastChat: now.addingTimeInterval(-3600), commandRunning: true, now: now)) == nil)
        #expect(Policy.autoTarget(st, active: "A/o", context: .init(claudeRunning: true, lastChat: now.addingTimeInterval(-3600), now: now))?.1 == .spendWeekly)
    }

    @Test func suggestionNeedsClearlyMoreRoom() {
        let now = Date.now
        var st = SwitcherState()
        st.accounts = [account("A", session: 60, checked: now), account("B", session: 55, checked: now)]
        #expect(Policy.suggestion(st, active: "A/o", now: now) == nil)
        st.accounts[1].usage?.session = 10
        #expect(Policy.suggestion(st, active: "A/o", now: now)?.account.id == "B")
        // An Enterprise workspace is left out only when asked; the account's other workspace stays in.
        var personal = Org(id: "p", name: "B", kind: .personal)
        personal.usage = Usage(session: 80, sessionReset: nil, weekly: 0, weeklyReset: nil, checkedAt: now)
        var work = Org(id: "e", name: "Acme", kind: .enterprise)
        work.usage = Usage(session: 10, sessionReset: nil, weekly: 0, weeklyReset: nil, checkedAt: now)
        st.accounts[1].orgs = [personal, work]
        #expect(Policy.suggestion(st, active: "A/o", now: now)?.id == "B/e")
        st.excludeEnterprise = true
        #expect(Policy.suggestion(st, active: "A/o", now: now) == nil)
        #expect(!st.leftOut(st.accounts[1]))
    }
}

@Suite struct ChromeSessionTests {
    /// A sign-in's claude.ai cookies, read with their attributes and handed to Chrome as they were.
    @Test func cookiesKeepTheirAttributesOnTheWayToChrome() throws {
        let store = try tempDir().appending(path: "Cookies")
        var db: OpaquePointer?
        #expect(sqlite3_open(store.path, &db) == SQLITE_OK)
        let sql = """
            CREATE TABLE meta(key TEXT, value TEXT); INSERT INTO meta VALUES ('version', '24');
            CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER,
                                 is_secure INTEGER, is_httponly INTEGER, has_expires INTEGER, samesite INTEGER);
            INSERT INTO cookies VALUES ('.claude.ai', 'sessionKey', 'sk', x'', '/', 13450000000000000, 1, 1, 1, 1);
            INSERT INTO cookies VALUES ('claude.ai', '__Host-kept-build', 'b', x'', '/', 13450000000000000, 1, 0, 1, 2);
            INSERT INTO cookies VALUES ('.claude.ai', 'tab', 't', x'', '/', 0, 0, 0, 0, -1);
            INSERT INTO cookies VALUES ('.example.com', 'other', 'o', x'', '/', 0, 0, 0, 0, -1);
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let cookies = try ClaudeWeb.browserCookies(in: store).sorted { $0.name < $1.name }
        #expect(cookies.map(\.name) == ["__Host-kept-build", "sessionKey", "tab"])
        let session = try #require(cookies.first { $0.name == "sessionKey" })
        // Chromium counts microseconds from 1601-01-01 UTC.
        #expect(session.expires == Date(timeIntervalSince1970: 13_450_000_000 - 11_644_473_600))
        #expect(session.secure && session.httpOnly && session.host == ".claude.ai")

        let sent = cookies.map(ChromeSession.devTools)
        // Site-wide cookies go by domain; a host-only `__Host-` cookie goes by URL, with no Domain.
        #expect(sent[1]["domain"] as? String == ".claude.ai" && sent[1]["url"] == nil && sent[1]["sameSite"] as? String == "Lax")
        #expect(sent[0]["url"] as? String == "https://claude.ai/" && sent[0]["domain"] == nil && sent[0]["sameSite"] as? String == "Strict")
        // A session cookie stays one, and an unspecified SameSite stays unspecified.
        #expect(sent[2]["expires"] == nil && sent[2]["sameSite"] == nil)
        #expect(ChromeSession.clientBound == ["cf_clearance", "__cf_bm"])
    }

    /// A profile is open only while its `SingletonLock` names a process that
    /// runs Chrome; a lock left behind may name a number another program has.
    @Test func aLeftoverLockIsNotAnOpenProfile() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // A stand-in for Chrome.app, its program a copy of sleep.
        let app = dir.appending(path: "Chrome.app", directoryHint: .isDirectory)
        let program = app.appending(path: "Contents/MacOS/Chrome")
        try FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: program)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Chrome"], format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        let chrome = Process()
        chrome.executableURL = program
        chrome.arguments = ["30"]
        try chrome.run()
        defer {
            chrome.terminate()
            chrome.waitUntilExit()
        }

        let profile = dir.appending(path: "profile", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let session = ChromeSession(app: app, profile: profile)
        #expect(!session.isRunning)
        let lock = profile.appending(path: "SingletonLock").path
        try FileManager.default.createSymbolicLink(atPath: lock, withDestinationPath: "Mac-\(chrome.processIdentifier)")
        #expect(session.isRunning)
        // This test's own process is alive, and it isn't Chrome.
        try FileManager.default.removeItem(atPath: lock)
        try FileManager.default.createSymbolicLink(atPath: lock, withDestinationPath: "Mac-\(getpid())")
        #expect(!session.isRunning)
    }
}

/// Starts Google Chrome from /Applications, with no window.
@Suite struct RealChromeTests {
    /// A seeded profile keeps the sign-in after its Chrome closes, and Chrome
    /// answers for itself to macOS's privacy checks, not for this process.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHER_REAL_CHROME"] != nil))
    func aSeededProfileKeepsTheSignIn() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = ChromeSession(app: URL(filePath: "/Applications/Google Chrome.app"), profile: dir.appending(path: "profile"))
        let cookie = ClaudeWeb.BrowserCookie(name: "sessionKey", value: "test-\(UUID().uuidString)", host: ".claude.ai", path: "/",
                                             secure: true, httpOnly: true, sameSite: 1, expires: Date.now.addingTimeInterval(86_400))
        try session.seed([cookie])
        #expect(!session.isRunning)

        let chrome = try session.headless()
        defer { chrome.stop() }
        #expect(responsibility_get_pid_responsible_for_pid(chrome.pid) == chrome.pid)
        let kept = try chrome.call("Storage.getCookies")["cookies"] as? [[String: Any]] ?? []
        #expect(kept.contains {
            $0["name"] as? String == "sessionKey" && $0["value"] as? String == cookie.value && $0["domain"] as? String == ".claude.ai"
        })
        try chrome.closeBrowser()
    }

    /// Signing in again: an open Chrome's new session is seen from its file,
    /// the profile's Chrome quits, its cookies are taken, then forgotten.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHER_REAL_CHROME"] != nil))
    func aNewSessionIsSeenTakenAndForgotten() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = ChromeSession(app: URL(filePath: "/Applications/Google Chrome.app"), profile: dir.appending(path: "profile"))
        #expect(try session.cookies().isEmpty && !session.hasSession)
        let cookie = ClaudeWeb.BrowserCookie(name: "sessionKey", value: "test", host: ".claude.ai", path: "/", secure: true, httpOnly: true,
                                             sameSite: 1, expires: Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 + 86_400).rounded()))
        try FileManager.default.createDirectory(at: session.profile, withIntermediateDirectories: true)
        let chrome = try session.headless()
        defer { chrome.stop() }
        try chrome.call("Storage.setCookies", ["cookies": [ChromeSession.devTools(cookie)]])
        let deadline = Date.now.addingTimeInterval(60)
        while !session.hasSession, Date.now < deadline { usleep(500_000) }
        #expect(session.hasSession && session.isRunning)
        kill(chrome.pid, SIGTERM)
        chrome.stop()
        #expect(try session.cookies().map(\.value) == ["test"])
        try session.forget(session.cookies())
        #expect(try session.cookies().isEmpty && !session.hasSession)
    }
}

@Suite struct SubscriptionTests {
    /// A plan that renews is paid until its next charge, and shows as soon
    /// only with fewer than seven days left.
    @Test func aRenewingPlanIsPaidUntilItsNextCharge() throws {
        let now = try #require(AnthropicAPI.date("2026-12-12T12:00:00Z"))
        let json: [String: Any] = ["status": "active", "next_charge_at": "2026-12-16T04:11:16Z", "next_charge_date": "2026-12-16",
                                   "plan_ending_at": NSNull(), "billing_interval": "monthly"]
        let plan = try #require(Subscription(json: json, at: now))
        #expect(plan.status == "active" && plan.renews && plan.endsAt == nil)
        let end = try #require(plan.paidThrough)
        #expect(end == AnthropicAPI.date("2026-12-16T04:11:16Z"))
        #expect(plan.endsSoon(at: now))
        #expect(plan.endsSoon(at: end.addingTimeInterval(-7 * 86_400 + 1)))
        #expect(!plan.endsSoon(at: end.addingTimeInterval(-7 * 86_400)))
        #expect(!plan.endsSoon(at: end.addingTimeInterval(1)))
    }

    /// A canceled plan still paid for ends then and doesn't renew. claude.ai
    /// keeps the next charge's date on it, the same as the end.
    @Test func aCanceledPlanEndsWhenItsPaidTimeDoes() throws {
        let now = try #require(AnthropicAPI.date("2026-11-30T19:22:00Z"))
        let json: [String: Any] = ["status": "active", "next_charge_at": "2026-12-03T14:20:20Z", "next_charge_date": "2026-12-03",
                                   "plan_ending_at": "2026-12-03T14:20:20Z", "plan_ending_before": "2026-12-03"]
        let plan = try #require(Subscription(json: json, at: now))
        #expect(!plan.renews && plan.billedBy == nil)
        #expect(plan.paidThrough == AnthropicAPI.date("2026-12-03T14:20:20Z"))
        #expect(plan.endsSoon(at: now))
    }

    /// A plan bought in a store has no date on claude.ai, only the store's page.
    @Test func aStorePlanHasNoDateOnlyItsStore() throws {
        let json: [String: Any] = ["status": "active", "next_charge_at": NSNull(), "plan_ending_at": NSNull(),
                                   "subscription_details_url": "https://apps.apple.com/account/subscriptions"]
        let plan = try #require(Subscription(json: json, at: .now))
        #expect(plan.paidThrough == nil && !plan.renews && !plan.endsSoon(at: .now))
        #expect(plan.billedBy?.host() == "apps.apple.com")
    }

    /// An answer without a plan's status, such as claude.ai's refusal, is no plan.
    @Test func anAnswerWithoutAStatusIsNoPlan() {
        #expect(Subscription(json: ["type": "error", "error": ["type": "permission_error"]], at: .now) == nil)
    }
}

@Suite struct SignInAgainTests {
    /// claude.ai's `/api/account`: who is signed in, and the plan of the workspace asked for.
    @Test func readsWhoIsSignedIn() throws {
        let body: [String: Any] = ["uuid": "a", "display_name": "", "full_name": "Alex", "email_address": "a@example.com", "memberships": [
            ["organization": ["uuid": "api", "capabilities": ["api"]]],
            ["organization": ["uuid": "p", "capabilities": ["chat", "claude_max"]]],
            ["organization": ["uuid": "t", "capabilities": ["chat", "raven"], "raven_type": "team"]],
        ]]
        let max = try #require(ClaudeWeb.account(body, org: nil))
        #expect(max.profile == Profile(accountID: "a", organizationID: "p", name: "Alex", email: "a@example.com", plan: "Max"))
        #expect(max.orgs == ["api", "p", "t"])
        #expect(ClaudeWeb.account(body, org: "t")?.profile.plan == "Team")
        #expect(ClaudeWeb.account(["error": "x"], org: nil) == nil)
    }

    /// DevTools' cookies come back as they were handed over.
    @Test func devToolsCookiesReadBack() throws {
        let c = ClaudeWeb.BrowserCookie(name: "n", value: "v", host: ".claude.ai", path: "/", secure: true, httpOnly: true,
                                        sameSite: 1, expires: Date(timeIntervalSince1970: 2_000_000_000))
        #expect(ChromeSession.browserCookie(ChromeSession.devTools(c)) == c)
        #expect(ChromeSession.browserCookie(["name": "n", "value": "v", "domain": "claude.ai", "expires": -1])?.expires == nil)
    }
}

@Suite struct WebSignInTests {
    /// The `has_cross_site_ancestor` values in a store.
    private func marks(_ file: URL) throws -> Set<Int32> {
        var db: OpaquePointer?
        var stmt: OpaquePointer?
        defer {
            sqlite3_finalize(stmt)
            sqlite3_close(db)
        }
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_prepare_v2(db, "SELECT has_cross_site_ancestor FROM cookies", -1, &stmt, nil) == SQLITE_OK)
        var out: Set<Int32> = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.insert(sqlite3_column_int(stmt, 0)) }
        return out
    }

    /// A sign-in made in a browser, saved as Claude keeps one: encrypted, in
    /// Chromium's schema, over the old one or from Claude's own store, whose
    /// other cookies never come along.
    @Test func aWebSignInReadsBackFromTheSavedStore() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = SafeStorage(key: Data(repeating: 7, count: 16))
        let template = root.appending(path: "Live")
        var db: OpaquePointer?
        #expect(sqlite3_open(template.path, &db) == SQLITE_OK)
        // The schema of Claude's cookie store, version 24.
        let sql = """
            CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR); INSERT INTO meta VALUES ('version', '24');
            CREATE TABLE cookies(creation_utc INTEGER NOT NULL,host_key TEXT NOT NULL,top_frame_site_key TEXT NOT NULL,name TEXT NOT NULL,value TEXT NOT NULL,encrypted_value BLOB NOT NULL,path TEXT NOT NULL,expires_utc INTEGER NOT NULL,is_secure INTEGER NOT NULL,is_httponly INTEGER NOT NULL,last_access_utc INTEGER NOT NULL,has_expires INTEGER NOT NULL,is_persistent INTEGER NOT NULL,priority INTEGER NOT NULL,samesite INTEGER NOT NULL,source_scheme INTEGER NOT NULL,source_port INTEGER NOT NULL,last_update_utc INTEGER NOT NULL,source_type INTEGER NOT NULL,has_cross_site_ancestor INTEGER NOT NULL);
            CREATE UNIQUE INDEX cookies_unique_index ON cookies(host_key, top_frame_site_key, has_cross_site_ancestor, name, path, source_scheme, source_port);
            INSERT INTO cookies VALUES (1,'.claude.ai','','sessionKey','another account','','/',0,1,1,1,0,0,1,1,2,443,1,0,0);
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let store = Store(root: root.appending(path: "store"))
        let file = store.signInDir("a").appending(path: "Cookies")
        for value in ["first", "second"] {
            let cookies = [
                ClaudeWeb.BrowserCookie(name: "sessionKey", value: value, host: ".claude.ai", path: "/", secure: true, httpOnly: true,
                                        sameSite: 1, expires: Date(timeIntervalSince1970: 2_000_000_000)),
                ClaudeWeb.BrowserCookie(name: "tab", value: value, host: "claude.ai", path: "/", secure: true, httpOnly: false,
                                        sameSite: -1, expires: nil),
            ]
            let bound = ClaudeWeb.BrowserCookie(name: "cf_clearance", value: "chrome's", host: ".claude.ai", path: "/", secure: true,
                                                httpOnly: true, sameSite: 0, expires: nil)
            try store.saveWebSignIn(cookies + [bound], account: "a", template: template, storage: storage)
            #expect(try ClaudeWeb.browserCookies(in: file, storage: storage).sorted { $0.name < $1.name } == cookies)
        }
        #expect(try !Data(contentsOf: file).contains(Data("second".utf8)))
        // Marked as Chromium marks a cookie of no partition, or Claude keeps its own next to it.
        #expect(try marks(file) == [1])

        // A store of an older switcher, in which Claude then signed in anew: the new key counts, and only it stays.
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, """
            UPDATE cookies SET has_cross_site_ancestor = 0;
            INSERT INTO cookies SELECT creation_utc + 9, host_key, top_frame_site_key, name, 'new', x'', path, expires_utc, is_secure, is_httponly,
                last_access_utc, has_expires, is_persistent, priority, samesite, source_scheme, source_port, last_update_utc, 1, 1
                FROM cookies WHERE name = 'sessionKey';
            """, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        #expect(try StaleSignIn.sessionKey(in: file, storage: storage)?.hash == StaleSignIn.hash("new"))
        try ClaudeWeb.mendCookies(in: file)
        #expect(try marks(file) == [1])
        #expect(try ClaudeWeb.browserCookies(in: file, storage: storage).map(\.value).sorted() == ["new", "second"])
        #expect(store.hasSignIn("a"))
        let cache = try ClaudeDesktop.tokenCache(in: store.signInDir("a").appending(path: "config.json"))
        #expect(try TokenCache.keys(fromEncrypted: cache, storage: storage).isEmpty)
    }
}

@Suite struct StaleSignInTests {
    /// Claude's latch and log name the account claude.ai refused, and a refusal
    /// counts only for the key it was made with.
    @Test func latchAndLogNameTheStaleAccount() throws {
        let latch = Data(#"{"failures":{"acct:a|client:o:https://api.anthropic.com:user:inference user:profile":{"type":"session_stale_relogin","detail":"x"},"acct:b|client:p:aud:s":{"type":"other"}},"sessionKeyHash":"h","storedAt":1798543720743}"#.utf8)
        #expect(StaleSignIn.latch(latch) == [.init(account: "a", org: "o", at: Date(timeIntervalSince1970: 1_798_543_720.743), sessionKeyHash: "h")])
        let log = """
            2026-12-28 06:13:54 [info] [oauth-v2] short-circuiting fresh /authorize on latched session_stale_relogin for cacheKey=acct:a4d4bf0d-8c4d-4f42-b818-959f9df8da7f|9d1c250a-e61b-44d9-88ed-5944d1962f5e:62e3be51-0f8e-4a87-b070-4a72d24fb329:https://api.anthropic.com:user:inference
            2026-12-27 07:34:16 [info] [oauth-v2] fresh exchange failed for orgId=89104ce8-4202-4236-8745-3ca461c45ede (session_stale_relogin)
            2026-12-27 07:35:00 [info] Starting local session local_1
            """
        let found = StaleSignIn.log(Substring(log))
        #expect(found.map(\.account) == ["a4d4bf0d-8c4d-4f42-b818-959f9df8da7f", nil])
        #expect(found.map(\.org) == ["62e3be51-0f8e-4a87-b070-4a72d24fb329", "89104ce8-4202-4236-8745-3ca461c45ede"])
        let at = found[0].at
        #expect(StaleSignIn.applies(found[0], to: (hash: "x", created: at.addingTimeInterval(-60))))
        #expect(!StaleSignIn.applies(found[0], to: (hash: "x", created: at.addingTimeInterval(60))))
        let named = StaleSignIn.Evidence(account: "a", org: nil, at: .distantPast, sessionKeyHash: StaleSignIn.hash("k"))
        #expect(StaleSignIn.applies(named, to: (hash: StaleSignIn.hash("k"), created: .now)))
        #expect(!StaleSignIn.applies(named, to: (hash: StaleSignIn.hash("new"), created: .distantPast)))
    }

    /// A stale active account moves at once to one with room, and no stale account is moved to.
    @Test func aStaleAccountIsLeftAtOnce() {
        let now = Date.now
        func account(_ id: String, _ weekly: Double) -> Account {
            var a = Account(profile: Profile(accountID: id, organizationID: "o-\(id)", name: id, email: "\(id)@example.com", plan: "Max"))
            a.usage = Usage(session: 0, sessionReset: nil, weekly: weekly, weeklyReset: now.addingTimeInterval(86_400), checkedAt: now)
            return a
        }
        var stale = account("a", 10)
        stale.staleSignIn = StaleSignIn(sessionKeyHash: "h", since: now)
        var other = account("c", 5)
        other.staleSignIn = StaleSignIn(sessionKeyHash: "h2", since: now)
        var st = SwitcherState()
        st.autoSwitch = true
        st.lastSwitch = now
        st.accounts = [stale, account("b", 40), other]
        let pick = Policy.autoTarget(st, active: "a/o-a", context: .init(claudeRunning: true, now: now))
        #expect(pick?.0.id == "b/o-b" && pick?.1 == .signInAgain && pick?.2 == .now)
        // While it is being fixed it stays, and moves again once the time is over.
        st.repair = Repair(account: "a", until: now.addingTimeInterval(60), broken: true)
        #expect(Policy.autoTarget(st, active: "a/o-a", context: .init(claudeRunning: true, now: now)) == nil)
        let later = Policy.autoTarget(st, active: "a/o-a", context: .init(claudeRunning: true, now: now.addingTimeInterval(61)))
        #expect(later?.0.id == "b/o-b")
    }
}

@Suite struct ChatIndexTests {
    /// The index reads a file again when it changed, also when the change kept
    /// the file date and the size, and keeps its facts between runs.
    @Test func aChangedEntryIsReadAgain() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let lists = root.appending(path: "lists")
        let file = lists.appending(path: "a/o/local_1.json")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try Files.writeAtomically(Data(#"{"lastActivityAt": 5, "title": "x\"y", "cliSessionId": "c", "spawnedFrom": {"sessionId": "local_0"}}"#.utf8), to: file, modified: date)
        try write("no entry", lists.appending(path: "a/o/local_2.json"))
        try write("7", lists.appending(path: "a/o/deleted_3"))
        let kept = root.appending(path: "index.tsv")
        let index = ChatIndex(file: kept)
        index.warm(lists)
        let first = try #require(index.scan(lists).first)
        #expect(first.name == "a/o" && first.deleted == ["3"] && Set(first.chats.keys) == ["1"])
        let facts = try #require(first.chats["1"])
        #expect(facts.lastActivity == 5 && !facts.archived && !facts.interrupted && facts.cli == "c" && facts.parent == "local_0")
        #expect(facts.modifiedDate == date && facts.state == ChatSync.state(archived: false, title: #"x"y"#))
        // Another run knows it from disk.
        #expect(ChatIndex(file: kept).scan(lists).first?.chats == first.chats)
        // Same date, same size, other activity.
        try Files.writeAtomically(Data(#"{"lastActivityAt": 6, "title": "x\"y", "cliSessionId": "c", "spawnedFrom": {"sessionId": "local_0"}}"#.utf8), to: file, modified: date)
        #expect(ChatIndex(file: kept).scan(lists).first?.chats["1"]?.lastActivity == 6)
        #expect(index.list(lists, account: "a", org: "o").chats["1"]?.lastActivity == 6)
        try FileManager.default.removeItem(at: file)
        #expect(index.scan(lists).first?.chats.isEmpty == true)
    }
}

/// Times a switch's chat work on a copy of real chat lists:
/// SWITCHER_BENCH=<folder with claude-code-sessions and chats-seen.json>.
@Suite struct ChatSyncBenchmark {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHER_BENCH"] != nil))
    func aSwitchReadsOnlyWhatChanged() throws {
        let env = ProcessInfo.processInfo.environment
        let base = URL(filePath: env["SWITCHER_BENCH"]!, directoryHint: .isDirectory)
        let root = base.appending(path: "claude-code-sessions", directoryHint: .isDirectory)
        let clock = ContinuousClock()
        let index = ChatIndex(file: base.appending(path: "index.tsv"))
        print("BENCH first warm", clock.measure { index.warm(root) })
        print("BENCH warm again", clock.measure { index.warm(root) })
        print("BENCH from disk", clock.measure { ChatIndex(file: base.appending(path: "index.tsv")).warm(root) })
        let desktop = ClaudeDesktop(root: base)
        for target in env["SWITCHER_BENCH_TARGETS"]!.split(separator: ",") {
            let to = target.split(separator: "/").map(String.init)
            print("BENCH cut off", try clock.measure {
                _ = try CutOffTurns.mark(desktop: desktop, account: to[0], org: to[1], live: LiveConversations(), index: index)
            })
            var written = 0
            let took = try clock.measure {
                written = try ChatSync.sessions(root: root, account: to[0], org: to[1], seenURL: base.appending(path: "chats-seen.json"),
                                                deletedRoot: base.appending(path: "deleted"), index: index)
            }
            print("BENCH sync", to[0].prefix(8), written, "chats", took)
        }
    }
}

@Suite struct BannedTests {
    /// A suspension in claude.ai's error answers, and not in its other refusals.
    @Test func errorsTellASuspension() {
        let suspended = Data(#"{"type":"error","error":{"type":"permission_error","message":"Your account has been suspended."}}"#.utf8)
        #expect(Suspension.reason(inError: suspended) == "Your account has been suspended.")
        let code = Data(#"{"error":{"type":"permission_error","message":"Forbidden","details":{"error_code":"account_disabled"}}}"#.utf8)
        #expect(Suspension.reason(inError: code) == "Forbidden")
        let free = Data(#"{"type":"error","error":{"type":"permission_error","message":"OAuth authentication is currently not allowed for this organization.","details":{"error_code":"oauth_not_allowed_for_organization"}}}"#.utf8)
        #expect(Suspension.reason(inError: free) == nil)
        #expect(ClaudeWeb.failure(403, suspended) == .suspended("Your account has been suspended."))
        #expect(ClaudeWeb.failure(403, free) == .signedOut)
    }

    /// A workspace claude.ai blocked for anything but KYC is told, with its words.
    @Test func organizationsTellABlock() {
        let list: [[String: Any]] = [
            ["uuid": "kyc", "capabilities": ["chat"], "api_disabled_reason": "kyc_pending",
             "access_block": ["reason": "kyc_pending", "message": "Verify your identity to keep using Claude."]],
            ["uuid": "ban", "capabilities": ["chat", "claude_max"], "access_block": ["reason": "account_suspended", "message": "Your account was suspended."]],
            ["uuid": "off", "capabilities": ["chat", "claude_max"], "api_disabled_reason": "account_suspended"],
            ["uuid": "ok", "capabilities": ["chat", "claude_max"], "access_block": NSNull(), "api_disabled_reason": NSNull()],
        ]
        let found = ClaudeWeb.organizations(list)
        #expect(found.awaitingKYC == ["kyc"])
        #expect(found.blocked == ["ban": "Your account was suspended.", "off": "account suspended"])
    }

    /// Banned by hand or suspended, an account leaves rotation in every workspace.
    @Test func aBannedAccountIsLeftOut() {
        var banned = Account(profile: Profile(accountID: "a", organizationID: "o", name: "A", email: "a@example.com", plan: "Max"))
        banned.markedBanned = true
        var suspended = Account(profile: Profile(accountID: "b", organizationID: "p", name: "B", email: "b@example.com", plan: "Max"))
        suspended.orgs = [Org(id: "p", name: "", kind: .personal), Org(id: "t", name: "Studio", kind: .team)]
        suspended.suspended = Suspension(reason: "x", since: .now)
        let fine = Account(profile: Profile(accountID: "c", organizationID: "q", name: "C", email: "c@example.com", plan: "Max"))
        var st = SwitcherState()
        st.accounts = [banned, suspended, fine]
        #expect(st.seats.map(\.excluded) == [true, true, true, false])
        #expect(st.leftOut(banned) && st.leftOut(suspended) && !st.leftOut(fine))
    }
}

@Suite struct WeeklyOnlyTests {
    /// An answer with a week and no 5-hour window is an account with only the
    /// weekly limit; usage saved before the switcher looked for it reads as unknown.
    @Test func aWeekWithoutA5HourWindowIsWeeklyOnly() throws {
        let only = AnthropicAPI.usage(nil, nil, 41, "2026-12-12T09:00:00Z", extra: nil, weeklyOnly: true)
        #expect(only.weeklyOnly == true && only.session == 0 && only.weekly == 41)
        let both = AnthropicAPI.usage(12, "2026-12-09T09:00:00Z", 41, "2026-12-12T09:00:00Z", extra: nil, weeklyOnly: false)
        #expect(both.weeklyOnly == false)
        let back = try JSONDecoder().decode(Usage.self, from: JSONEncoder().encode(only))
        #expect(back.weeklyOnly == true)
        let old = Data(#"{"session": 3, "weekly": 9, "checkedAt": 0}"#.utf8)
        #expect(try JSONDecoder().decode(Usage.self, from: old).weeklyOnly == nil)
    }
}

@Suite struct PlansByWorkspaceTests {
    /// Plans are kept by workspace: a team's, read once by its admin, is on
    /// every member's seat in that team, and an account's own plan only on
    /// its personal seat. A saved state reads them back.
    @Test func aTeamsPlanIsOnEveryMembersSeat() throws {
        var admin = Account(profile: Profile(accountID: "a", organizationID: "p", name: "A", email: "a@example.com", plan: "Max"))
        admin.orgs = [Org(id: "p", name: "", kind: .personal), Org(id: "team", name: "Studio", kind: .team)]
        let member = Account(profile: Profile(accountID: "m", organizationID: "team", name: "M", email: "m@example.com", plan: "Team"))
        var st = SwitcherState()
        st.accounts = [admin, member]
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let renews = now.addingTimeInterval(3 * 86_400)
        let ends = now.addingTimeInterval(20 * 86_400)
        st.plans = ["team": Subscription(status: "active", renewsAt: renews, checkedAt: now),
                    "p": Subscription(status: "active", endsAt: ends, checkedAt: now)]
        #expect(admin.orgIDs == ["p", "team"] && member.orgIDs == ["team"])
        #expect(st.seats.map(\.id) == ["a/p", "a/team", "m/team"])
        #expect(st.seats.map { $0.subscription?.renewsAt } == [nil, renews, renews])
        #expect(st.seats.map { $0.subscription?.endsAt } == [ends, nil, nil])
        let back = try JSONDecoder().decode(SwitcherState.self, from: JSONEncoder().encode(st))
        #expect(back.plans == st.plans)
    }
}

@Suite struct KYCTests {
    /// claude.ai's organizations: which run Claude Code, and which wait for KYC whatever their plan.
    @Test func organizationsTellWhichWorkspacesWaitForKYC() {
        let list: [[String: Any]] = [
            ["uuid": "max", "capabilities": ["chat", "claude_max"], "api_disabled_reason": NSNull()],
            ["uuid": "kyc", "capabilities": ["chat"], "api_disabled_reason": "kyc_pending"],
            ["uuid": "team", "capabilities": ["chat", "raven"], "raven_type": "team", "name": "Studio"],
            ["uuid": "api", "capabilities": ["api"], "api_disabled_reason": "other"],
        ]
        let found = ClaudeWeb.organizations(list)
        #expect(found.withClaudeCode.map(\.id) == ["max", "team"])
        #expect(found.withClaudeCode.map(\.kind) == [.personal, .team])
        #expect(found.awaitingKYC == ["kyc"])
    }

    /// A workspace that waits for KYC is left out of automatic switching, and
    /// only that one when the account has several.
    @Test func aWorkspaceWaitingForKYCIsLeftOut() {
        var one = Account(profile: Profile(accountID: "a", organizationID: "o", name: "A", email: "a@example.com", plan: "Max"))
        one.kycPending = ["o"]
        var two = Account(profile: Profile(accountID: "b", organizationID: "p", name: "B", email: "b@example.com", plan: "Max"))
        two.orgs = [Org(id: "p", name: "", kind: .personal), Org(id: "t", name: "Studio", kind: .team)]
        two.kycPending = ["p"]
        var st = SwitcherState()
        st.accounts = [one, two]
        #expect(one.awaitsKYC && one.asksForKYC && st.leftOut(one))
        #expect(st.seats.map(\.excluded) == [true, true, false])
        #expect(st.seats.map(\.awaitsKYC) == [true, true, false])
        #expect(!st.leftOut(two))
    }
}

@Suite struct LimitResetsTests {
    /// claude.ai's `cedar_ember`, as its own client reads it.
    @Test func readsTheGrantsClaudeAiReports() throws {
        let now = try #require(AnthropicAPI.date("2033-05-18T03:30:00Z"))
        let json = """
        {"eligible": true, "at_limit": true, "exhausted": ["five_hour"], "next_grant_id": "g-session",
         "grants": [
           {"id": "g-session", "resets_total": 3, "resets_left": 2, "ends_at": "2033-05-20T00:00:00Z",
            "clears": ["five_hour"], "usable_now": true},
           {"id": "g-fable", "label": "Fable week", "resets_total": 1, "resets_left": 1, "ends_at": "2033-05-19T00:00:00Z",
            "clears": ["seven_day_opus"], "gives_back_weekly": true, "usable_now": true},
           {"id": "g-paused", "resets_total": 1, "resets_left": 1, "ends_at": "2033-05-25T00:00:00Z", "clears": ["seven_day"], "paused": true},
           {"id": "g-over", "resets_total": 1, "resets_left": 1, "ends_at": "2033-05-01T00:00:00Z", "clears": ["seven_day"]},
           {"id": "g-nodate", "resets_total": 1, "resets_left": 1, "clears": ["seven_day"]},
           {"id": "g-session", "resets_total": 9, "resets_left": 9, "ends_at": "2033-05-20T00:00:00Z", "clears": ["five_hour"]}
         ]}
        """
        let resets = try #require(LimitResets(json: JSONSerialization.jsonObject(with: Data(json.utf8))))
        #expect(resets.grants.map(\.id) == ["g-session", "g-fable", "g-paused", "g-over"])
        // Paused and past grants count for nothing; the one ending first comes first.
        #expect(resets.active(at: now).map(\.id) == ["g-fable", "g-session"])
        #expect(resets.left(at: now) == 3)
        // Only the grant Claude names next, at a limit it refills, can be used now.
        #expect(resets.grants.map(\.usableNow) == [true, false, false, false])
        #expect(resets.grants[1].refillsWeekly && !resets.grants[1].refillsFiveHour && resets.grants[1].label == "Fable week")

        // During a cooldown nothing can be used; an account that does not take part says why.
        let cooling = """
        {"eligible": true, "at_limit": true, "exhausted": ["five_hour"], "next_grant_id": "g", "cooldown_until": "2033-05-18T05:00:00Z",
         "grants": [{"id": "g", "resets_total": 1, "resets_left": 1, "ends_at": "2033-05-20T00:00:00Z", "clears": ["five_hour"], "usable_now": true}]}
        """
        #expect(try LimitResets(json: JSONSerialization.jsonObject(with: Data(cooling.utf8)))?.grants.first?.usableNow == false)
        let notIn: [String: Any] = ["eligible": false, "ineligible_reason": "not_enrolled", "grants": [["id": "x"]]]
        let out = try #require(LimitResets(json: notIn))
        #expect(out.ineligibleReason == "not_enrolled" && out.grants.isEmpty && out.left(at: now) == 0)
        #expect(LimitResets(json: ["grants": [Any]()] as [String: Any]) == nil && LimitResets(json: nil) == nil)

        // Usage saved before resets were read still loads.
        let old = Usage(session: 1, sessionReset: nil, weekly: 2, weeklyReset: nil, checkedAt: now)
        var saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any] ?? [:]
        saved["resets"] = nil
        #expect(try JSONDecoder().decode(Usage.self, from: JSONSerialization.data(withJSONObject: saved)).resets == nil)
    }
}

/// Run with SWITCHER_REAL_CONFIG=<a copy of Claude's config.json> to check the
/// editor against the file Claude writes today.
@Suite struct RealConfigTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHER_REAL_CONFIG"] != nil))
    func inPlaceSetKeepsEveryByte() throws {
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SWITCHER_REAL_CONFIG"]!)
        let data = try Data(contentsOf: url)
        var obj = try JSONObjectText(data: data)
        let parsed = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(obj.keys) == Set(parsed.keys))
        #expect(obj.keys.count == parsed.count)
        for key in ClaudeDesktop.authKeys { try obj.set(key, raw: #require(obj.raw(key))) }
        #expect(obj.data == data)
        #expect(ClaudeDesktop.signedInAccount(of: obj) != nil)
    }
}

@Suite struct AccountPrefsTests {
    @Test func settingsClaudeDroppedComeBack() throws {
        let root = try tempDir()
        let desktop = ClaudeDesktop(root: root)
        let config = root.appending(path: "claude_desktop_config.json")
        try write("""
        {"preferences": {"bypassPermissionsOptInByAccount": {"A": true}, "epitaxyPrefs": {
          "epitaxy-folder-permission-mode-v2.A": {"/p": "auto"}, "epitaxy-perm-mode-acks-v2.A": ["x"],
          "autoResumeRateLimit.A": {"local_1": {}}, "epitaxy-folder-permission-mode-v2.B": {"/q": "ask"}}}}
        """, config)
        let dir = root.appending(path: "store/A")
        try AccountPrefs.capture(in: desktop, account: "A", into: dir)

        // Claude signs A out and drops its permission settings; the user picks a new mode meanwhile.
        try write("""
        {"preferences": {"epitaxyPrefs": {"epitaxy-folder-permission-mode-v2.A": {"/r": "ask"},
          "epitaxy-folder-permission-mode-v2.B": {"/q": "ask"}}}}
        """, config)
        #expect(try AccountPrefs.restore(in: desktop, account: "A", from: dir))
        let prefs = try #require(try SettingsMirror.readObject(config)?["preferences"] as? [String: Any])
        let epitaxy = try #require(prefs["epitaxyPrefs"] as? [String: Any])
        #expect(epitaxy["epitaxy-folder-permission-mode-v2.A"] as? [String: String] == ["/p": "auto", "/r": "ask"])
        #expect(epitaxy["epitaxy-perm-mode-acks-v2.A"] as? [String] == ["x"])
        #expect(epitaxy["autoResumeRateLimit.A"] == nil)
        #expect((prefs["bypassPermissionsOptInByAccount"] as? [String: Bool])?["A"] == true)
        #expect(try !AccountPrefs.restore(in: desktop, account: "A", from: dir))
    }
}

@Suite struct CutOffTurnsTests {
    private func transcript(_ records: [String]) -> String { records.joined(separator: "\n") + "\n" }

    @Test func marksMainChatsOfWhatWasCutOff() throws {
        let root = try tempDir()
        let desktop = ClaudeDesktop(root: root.appending(path: "Claude"))
        let projects = root.appending(path: "projects")
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let at = "2033-05-18T03:30:00.000Z" // three minutes before `now`
        let working = #"{"type":"assistant","timestamp":"\#(at)","message":{"stop_reason":"tool_use"}}"#
        let done = #"{"type":"assistant","timestamp":"\#(at)","message":{"stop_reason":"end_turn"}}"#
        let limit = #"{"type":"assistant","timestamp":"\#(at)","error":"rate_limit","isApiErrorMessage":true,"message":{"model":"<synthetic>","stop_reason":"stop_sequence"}}"#
        func chat(_ id: String, _ records: [String], parent: String? = nil, active: Int = 1) throws {
            let spawned = parent.map { #", "spawnedFrom": {"sessionId": "local_\#($0)"}"# } ?? ""
            try write(#"{"cliSessionId": "\#(id)", "title": "T\#(id)", "lastActivityAt": \#(active)\#(spawned)}"#,
                      desktop.sessionsRoot.appending(path: "A/O/local_\(id).json"))
            try write(transcript(records), projects.appending(path: "-p/\(id).jsonl"))
        }
        // A lead waiting on its side sessions; one of them, and its own side session, were working,
        // and the limit stopped another, which is continued itself too.
        try chat("lead", [done], active: 5)
        try chat("side1", [working], parent: "lead")
        try chat("side2", [working, limit], parent: "lead")
        try chat("side1a", [#"{"type":"user","timestamp":"\#(at)","message":{"content":[{"type":"tool_result"}]}}"#], parent: "side1")
        // A chat on its own, waiting on an hour-long command since 01:00.
        try chat("solo", [#"{"type":"assistant","timestamp":"2033-05-18T01:00:00.000Z","message":{"stop_reason":"tool_use"}}"#], active: 9)
        // Working, but its process had already gone to sleep.
        try chat("asleep", [working])
        try chat("idle", [done])
        // Stopped by the account's limit; its process went to sleep since.
        try chat("limited", [working, limit], active: 1_999_999_820_000)

        let live = LiveConversations(ids: ["lead", "side1", "side2", "side1a", "solo", "idle"])
        let marked = try CutOffTurns.mark(desktop: desktop, account: "A", org: "O", live: live, projects: projects, now: now)
        #expect(marked.map(\.id) == ["limited", "solo", "lead", "side2"])
        #expect(marked.map(\.sideSessions) == [0, 0, 3, 0])
        let lead = try JSONObjectText(contentsOf: desktop.sessionsRoot.appending(path: "A/O/local_lead.json"))
        #expect(lead.raw("interruptedByQuitAt") == Data("2000000000000".utf8))
        #expect(lead.raw("interruptedAwaitingPerson") == Data("false".utf8))
        let side = try JSONObjectText(contentsOf: desktop.sessionsRoot.appending(path: "A/O/local_side1.json"))
        #expect(!side.contains("interruptedByQuitAt"))

        // They wait to continue until Claude takes the mark off; a mark more than a day old is left alone.
        #expect(CutOffTurns.waiting(desktop: desktop, account: "A", org: "O", now: now).map(\.id) == ["limited", "solo", "lead", "side2"])
        try write(#"{"cliSessionId": "solo", "title": "Tsolo", "lastActivityAt": 9}"#, desktop.sessionsRoot.appending(path: "A/O/local_solo.json"))
        #expect(CutOffTurns.waiting(desktop: desktop, account: "A", org: "O", among: ["solo", "lead"], now: now).map(\.id) == ["lead"])
        #expect(CutOffTurns.waiting(desktop: desktop, account: "A", org: "O", now: now.addingTimeInterval(2 * 86400)).isEmpty)
    }
}

@Suite struct BackgroundWorkTests {
    @Test func endedTurnsWithBackgroundWorkCountAsCutOff() throws {
        let root = try tempDir()
        let desktop = ClaudeDesktop(root: root.appending(path: "Claude"))
        let projects = root.appending(path: "projects")
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let done = #"{"type":"assistant","timestamp":"2033-05-18T03:30:00.000Z","message":{"stop_reason":"end_turn"}}"#
        func launch(_ id: String, at time: String) -> String {
            #"{"type":"user","timestamp":"\#(time)","toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"\#(id)"},"message":{"content":[{"type":"tool_result"}]}}"#
        }
        func report(_ id: String) -> String {
            #"{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<task-id>\#(id)</task-id>\n<status>completed</status>"}"#
        }
        func chat(_ id: String, _ records: [String]) throws {
            try write(#"{"cliSessionId": "\#(id)", "title": "T\#(id)", "lastActivityAt": 1}"#,
                      desktop.sessionsRoot.appending(path: "A/O/local_\(id).json"))
            try write(records.joined(separator: "\n") + "\n", projects.appending(path: "-p/\(id).jsonl"))
        }
        let started = Date(timeIntervalSince1970: 1_999_990_000) // 2033-05-18T00:46:40Z
        try chat("command", [done])
        try chat("agent", [launch("a1", at: "2033-05-18T03:00:00.000Z"), done])
        try chat("reported", [launch("a2", at: "2033-05-18T03:00:00.000Z"), report("a2"), done])
        try chat("earlier", [launch("a3", at: "2033-05-17T20:00:00.000Z"), done])
        try chat("idle", [done])

        let live = LiveConversations(
            ids: ["command", "agent", "reported", "earlier", "idle"], runningCommands: ["command"],
            startedAt: ["agent": started, "reported": started, "earlier": started])
        let marked = try CutOffTurns.mark(desktop: desktop, account: "A", org: "O", live: live, projects: projects, now: now)
        #expect(Set(marked.map(\.id)) == ["command", "agent"])
    }
}

/// Run with SWITCHER_REAL_CLAUDE=<a copy of Claude's data folder>, SWITCHER_REAL_ACCOUNT=<account/org>
/// and SWITCHER_REAL_NOW=<epoch seconds of a quit> to list the chats that quit cut off.
@Suite struct RealCutOffTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHER_REAL_CLAUDE"] != nil))
    func listsCutOffChats() throws {
        let env = ProcessInfo.processInfo.environment
        let desktop = ClaudeDesktop(root: URL(fileURLWithPath: env["SWITCHER_REAL_CLAUDE"]!))
        let parts = env["SWITCHER_REAL_ACCOUNT"]!.split(separator: "/").map(String.init)
        let now = Date(timeIntervalSince1970: Double(env["SWITCHER_REAL_NOW"]!)!)
        let live = LiveConversations(ids: Set((env["SWITCHER_REAL_LIVE"] ?? "").split(separator: ",").map(String.init)))
        let marked = try CutOffTurns.mark(desktop: desktop, account: parts[0], org: parts[1], live: live, now: now)
        print("CUT OFF:", marked.map { "\($0.title) [+\($0.sideSessions) side]" })
    }
}

/// Run with SWITCHER_REAL_LIVE_CHECK=1 to list the chats Claude runs a process for right now.
@Suite struct RealLiveConversationsTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHER_REAL_LIVE_CHECK"] != nil))
    func listsLiveConversations() {
        let live = ClaudeProcess.liveConversations()
        print("LIVE:", live.ids.sorted(), "COMMANDS:", live.runningCommands.sorted(), "STARTED:", live.startedAt.mapValues { $0.formatted(date: .omitted, time: .standard) })
    }
}

@Suite struct SetupCopyTests {
    @Test func toolSettingsMoveToTheNewConnector() {
        let ids = ["old": "new"]
        #expect(SetupCopy.move("old:create_issue", ids) == "new:create_issue")
        #expect(SetupCopy.move("old:create_issue-0123456789abcdef0123456789abcdef", ids) == "new:create_issue-0123456789abcdef0123456789abcdef")
        #expect(SetupCopy.move("blocked=old%3Adelete_issue", ids) == "blocked=new%3Adelete_issue")
        #expect(SetupCopy.move("other:tool", ids) == nil)
        #expect(CloudSetup.sameURL("https://mcp.linear.app/mcp/", "https://MCP.linear.app/mcp"))
    }

    @Test func gapsNameWhatToAddAndWhatToSignIn() {
        func connector(_ id: String, _ url: String, connected: Bool) -> CloudSetup.Connector {
            CloudSetup.Connector(id: id, name: id, url: url, directoryID: nil, connected: connected, customOAuth: false)
        }
        var reference = CloudSetup()
        reference.connectors = [connector("r1", "https://a", connected: true), connector("r2", "https://b", connected: true)]
        reference.plugins = [CloudSetup.Item(id: "p1", name: "P1"), CloudSetup.Item(id: "p2", name: "P2")]
        reference.skills = [CloudSetup.Item(id: "s1", name: "S1"), CloudSetup.Item(id: "s2", name: "S2")]
        var mine = CloudSetup()
        mine.offeredSkills = ["s1"]
        mine.connectors = [connector("m1", "https://a/", connected: false)]
        mine.plugins = [CloudSetup.Item(id: "p2", name: "P2")]
        let gaps = mine.gaps(from: reference)
        #expect(gaps.missingConnectors.map(\.id) == ["r2"])
        #expect(gaps.signIn.map(\.id) == ["m1"])
        #expect(gaps.plugins.map(\.id) == ["p1"])
        #expect(gaps.skills.map(\.id) == ["s1"])
        #expect(gaps.unavailableSkills.map(\.id) == ["s2"])
        #expect(gaps.copyable == 3)
    }
}

@Suite struct AnalyticsTests {
    @Test func streamedRepliesCountOnceAndSubagentsCountForTheirChat() async throws {
        let root = try tempDir()
        let projects = root.appending(path: "projects")
        let reply = #"{"type":"assistant","timestamp":"2026-10-24T10:00:00.000Z","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":100,"cache_read_input_tokens":1000,"cache_creation_input_tokens":500,"cache_creation":{"ephemeral_1h_input_tokens":200}}}}"#
        try write([reply, reply, #"{"type":"user","message":{}}"#].joined(separator: "\n") + "\n", projects.appending(path: "-p/chat1.jsonl"))
        try write(reply.replacingOccurrences(of: "m1", with: "m2") + "\n", projects.appending(path: "-p/chat1/subagents/agent-a.jsonl"))
        let index = UsageIndex(projects: projects, cacheURL: root.appending(path: "cache.json"))
        let buckets = await index.refresh()
        #expect(buckets.count == 1)
        let t = try #require(buckets.values.first)
        #expect(t.messages == 2)
        #expect(t.output == 200)
        #expect(t.write1h == 400)
        #expect(t.write5m == 600)
        #expect(buckets.keys.first?.conversation == "chat1")

        // Only what was appended is read again.
        try write([reply, reply, #"{"type":"user","message":{}}"#, reply.replacingOccurrences(of: "m1", with: "m3")].joined(separator: "\n") + "\n",
                  projects.appending(path: "-p/chat1.jsonl"))
        #expect(await index.refresh().values.first?.messages == 3)

        // $4 / $20 / $0.20 per million, writes 1.25x and 2x input.
        let cost = try #require(Pricing.cost(model: "claude-opus-5-5", input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheWrite5m: 1_000_000, cacheWrite1h: 1_000_000))
        #expect(abs(cost - (4 + 20 + 0.2 + 5 + 8)) < 0.0001)
        #expect(Pricing.displayName("claude-opus-5-5") == "Opus 5.5")
    }

    /// A reply's last record has its full output, a copy of the chat in another
    /// file adds nothing, and a deleted transcript stays counted.
    @Test func aReplyCountsOnceOverAllTranscripts() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appending(path: "projects")
        func reply(_ id: String, output: Int) -> String {
            #"{"type":"assistant","timestamp":"2026-10-24T10:00:00.000Z","message":{"id":"\#(id)","model":"claude-opus-5-6","usage":{"input_tokens":1,"output_tokens":\#(output)}}}"# + "\n"
        }
        let first = projects.appending(path: "-p/first.jsonl")
        try write(reply("m1", output: 5) + reply("m1", output: 90) + reply("m2", output: 10), first)
        let cache = root.appending(path: "cache.json")
        let index = UsageIndex(projects: projects, cacheURL: cache)
        #expect(await index.refresh().values.map(\.output) == [100])
        // The same chat goes on in another folder.
        try write(reply("m1", output: 90) + reply("m2", output: 10) + reply("m3", output: 1), projects.appending(path: "-q/second.jsonl"))
        var buckets = await index.refresh()
        #expect(buckets.values.reduce(0) { $0 + $1.output } == 101)
        #expect(buckets.values.reduce(0) { $0 + $1.messages } == 3)
        // The rest of a reply arrives after a restart of the app.
        try write(reply("m1", output: 90) + reply("m2", output: 10) + reply("m3", output: 1) + reply("m3", output: 7), projects.appending(path: "-q/second.jsonl"))
        let again = UsageIndex(projects: projects, cacheURL: cache)
        buckets = await again.refresh()
        #expect(buckets.values.reduce(0) { $0 + $1.output } == 107)
        try FileManager.default.removeItem(at: first)
        #expect(await again.refresh().values.reduce(0) { $0 + $1.output } == 107)
    }

    /// Read in parts cut anywhere, every line counts in exactly one part.
    @Test func partsOfATranscriptLoseNoLine() throws {
        let file = try tempDir().appending(path: "t.jsonl")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var text = ""
        for i in 0..<40 {
            text += #"{"type":"assistant","timestamp":"2026-10-24T10:00:00.000Z","pad":"\#(String(repeating: "x", count: i * 7 % 50))","message":{"id":"m\#(i)","model":"claude-opus-5-6","usage":{"output_tokens":1}}}"# + "\n"
        }
        try write(text + "{\"type\":\"assistant\", unfinished", file)
        let whole = try #require(UsageIndex.read(file.path, from: 0, conversation: "c"))
        #expect(whole.replies.count == 40 && whole.offset == Int64(text.utf8.count))
        for part in [50, 187, 1000, 5000] as [Int64] {
            var ids: [UInt64] = []
            var last: Int64 = 0
            for from in stride(from: Int64(0), to: Int64(text.utf8.count), by: Int64.Stride(part)) {
                let end = from + part < text.utf8.count ? from + part : .max
                let found = try #require(UsageIndex.read(file.path, from: from, to: end, midLine: from > 0, conversation: "c"))
                ids += found.replies.map(\.id)
                last = found.offset
            }
            #expect(ids == whole.replies.map(\.id) && last == whole.offset)
        }
    }

    @Test func aNewerModelIsNeverPricedAsAnOlderOne() {
        #expect(Pricing.rates(for: "claude-opus-5-6") == Pricing.Rates(input: 4, output: 20, cacheRead: 0.20))
        #expect(Pricing.rates(for: "claude-fable-5-2") == Pricing.Rates(input: 8, output: 40, cacheRead: 0.20))
        #expect(Pricing.rates(for: "claude-sonnet-5-5")?.cacheRead == 0.10)
        #expect(Pricing.rates(for: "claude-haiku-4-5-20251001")?.input == 1)
        #expect(Pricing.rates(for: "claude-opus-5-6[1m]")?.input == 4)
        #expect(Pricing.rates(for: "claude-opus-5-9") == nil)
    }

    /// Two accounts on one day are two entries of the chart, and the parts add up.
    @Test func daysAndTotalsAddUp() {
        var timeline = AccountTimeline()
        timeline.record("A", at: Date(timeIntervalSince1970: 0))
        timeline.record("B", at: Date(timeIntervalSince1970: 1_800_000_000))
        var tokens = Tokens()
        tokens.output = 1_000_000
        tokens.messages = 1
        let slot = UsageBucket.slot(Date(timeIntervalSince1970: 1_800_000_000))
        var buckets: [UsageBucket: Tokens] = [:]
        for s in [slot - 4, slot + 4] {
            buckets[UsageBucket(slot: s, model: "claude-opus-5-6", fast: false, longPrompt: false, conversation: "c")] = tokens
        }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let r = UsageReport.make(buckets, timeline: timeline, range: .distantPast ... .distantFuture, calendar: utc)
        #expect(r.daysByAccount.map(\.key) == ["A", "B"] && Set(r.daysByAccount.map(\.day)).count == 1)
        #expect(Set(r.daysByAccount.map(\.id)).count == 2)
        #expect(r.daysByAccount.reduce(0) { $0 + $1.total.cost } == r.total.cost && r.total.cost == 40)
        #expect(r.cells.reduce(0) { $0 + $1.total.cost } == 40)
    }

    @Test func usageCountsForTheAccountSignedInThen() {
        var timeline = AccountTimeline()
        timeline.native = ["old": "A"]
        timeline.record("B", at: Date(timeIntervalSince1970: 1000))
        timeline.record("C", at: Date(timeIntervalSince1970: 2000))
        #expect(timeline.account(at: Date(timeIntervalSince1970: 500), conversation: "old") == "A")
        #expect(timeline.account(at: Date(timeIntervalSince1970: 1500), conversation: "old") == "B")
        #expect(timeline.account(at: Date(timeIntervalSince1970: 2500), conversation: "x") == "C")
    }
}

/// Run with SWITCHER_REAL_USAGE=1 to index the real transcripts and print totals.
@Suite struct RealUsageTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHER_REAL_USAGE"] != nil))
    func indexesRealTranscripts() async {
        let cache = FileManager.default.temporaryDirectory.appending(path: "switcher-usage-\(UUID().uuidString).json")
        let index = UsageIndex(cacheURL: cache)
        let clock = ContinuousClock()
        let start = clock.now
        let buckets = await index.refresh()
        let first = clock.now - start
        let again = clock.now
        _ = await index.refresh()
        let second = clock.now - again
        let report = UsageReport.make(buckets, timeline: AccountTimeline(), range: Date.distantPast...Date.distantFuture)
        print("INDEX first \(first) second \(second) buckets \(buckets.count) messages \(report.total.tokens.messages) tokens \(report.total.tokens.total) cost $\(Int(report.total.cost)) unpriced \(report.total.unpriced)")
        for (model, t) in report.byModel.sorted(by: { $0.value.cost > $1.value.cost }).prefix(8) {
            print("MODEL \(model): \(t.tokens.messages) msgs, \(t.tokens.total / 1_000_000)M tokens, $\(Int(t.cost))")
        }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let days = UsageReport.make(buckets, timeline: AccountTimeline(), range: Date.distantPast...Date.distantFuture, calendar: utc)
        for day in Dictionary(grouping: days.cells, by: \.day).sorted(by: { $0.key < $1.key }).suffix(14) {
            let t = day.value.reduce(into: Tokens()) { $0 = $0 + $1.total.tokens }
            print("DAY", day.key.formatted(.iso8601.year().month().day()), t.messages, t.input + t.cacheRead + t.write5m + t.write1h, t.output)
        }
        try? FileManager.default.removeItem(at: cache)
        try? FileManager.default.removeItem(at: cache.deletingPathExtension().appendingPathExtension("replies"))
    }
}
