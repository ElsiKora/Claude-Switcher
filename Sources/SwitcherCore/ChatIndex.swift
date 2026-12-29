public import Foundation
import CryptoKit
import Synchronization

/// What a switch needs to know of every chat entry, without reading them all.
///
/// Every account's list holds a copy of nearly every chat, so with many
/// accounts the lists are gigabytes in a hundred thousand files, and a switch
/// used to read all of it while Claude was closed. The index keeps the few
/// facts of each file with the file's stamp (change time, inode, size) and
/// reads a file again only when its stamp moved. The change time moves with
/// every write, also one that keeps the old modification date.
public final class ChatIndex: Sendable {
    struct Stamp: Equatable, Sendable {
        var changed: Int64
        var inode: UInt64
        var size: Int64
    }

    /// The facts of one `local_<id>.json`.
    struct Facts: Equatable, Sendable {
        var stamp: Stamp
        /// The file date, in nanoseconds.
        var modified: Int64
        var lastActivity: Int64
        var interrupted: Bool
        var archived: Bool
        /// What a person changes in a chat without a new turn (`ChatSync.state`).
        var state: String
        var cli: String?
        /// The chat this side session was started from, with its `local_`.
        var parent: String?

        var modifiedDate: Date { Date(timeIntervalSince1970: Double(modified) / 1e9) }
    }

    /// One account's list in one workspace.
    struct List: Sendable {
        /// `<account>/<org>`.
        var name: String
        var dir: URL
        /// By chat id, without `local_` and `.json`.
        var chats: [String: Facts] = [:]
        /// Ids with a `deleted_<id>` marker.
        var deleted: [String] = []
    }

    private struct Known {
        var loaded = false
        var changed = false
        var lists: [String: [String: Facts]] = [:]
    }

    private let file: URL?
    private let known = Mutex(Known())

    /// `file` keeps the index between runs; without one it lives in memory.
    public init(file: URL? = nil) { self.file = file }

    /// Brings the index up to date and keeps it on disk. A switch calls it
    /// before it closes Claude, so what is left to read then is what Claude
    /// wrote on its way out.
    public func warm(_ root: URL) {
        _ = scan(root)
        save()
    }

    /// Every list under `root`.
    func scan(_ root: URL) -> [List] {
        var dirs: [(String, URL)] = []
        for account in Files.subdirectories(of: root) {
            for org in Files.subdirectories(of: account) {
                dirs.append(("\(account.lastPathComponent)/\(org.lastPathComponent)", org))
            }
        }
        let all = dirs
        let found = Mutex([List?](repeating: nil, count: all.count))
        DispatchQueue.concurrentPerform(iterations: all.count) { i in
            let list = read(all[i].0, all[i].1)
            found.withLock { $0[i] = list }
        }
        let lists = found.withLock { $0.compactMap(\.self) }
        let names = Set(lists.map(\.name))
        known.withLock { k in
            for gone in k.lists.keys where !names.contains(gone) {
                k.lists[gone] = nil
                k.changed = true
            }
        }
        return lists
    }

    /// The latest copy of every chat over all lists, by its last activity,
    /// then by its file date.
    public func latestCopies(_ root: URL) -> [(id: String, url: URL)] {
        var latest: [String: (facts: Facts, dir: URL)] = [:]
        for list in scan(root) {
            for (id, facts) in list.chats {
                if let known = latest[id]?.facts,
                   (known.lastActivity, known.modified) >= (facts.lastActivity, facts.modified) { continue }
                latest[id] = (facts, list.dir)
            }
        }
        return latest.map { ($0.key, $0.value.dir.appending(path: "local_\($0.key).json")) }
    }

    /// One list, `<root>/<account>/<org>`.
    func list(_ root: URL, account: String, org: String) -> List {
        read("\(account)/\(org)", root.appending(path: account).appending(path: org, directoryHint: .isDirectory))
    }

    private func read(_ name: String, _ dir: URL) -> List {
        load()
        let old = known.withLock { $0.lists[name] } ?? [:]
        var list = List(name: name, dir: dir)
        list.chats.reserveCapacity(old.count)
        var changed = false
        let base = dir.path(percentEncoded: false)
        let prefix = base.hasSuffix("/") ? base : base + "/"
        for item in (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [] {
            if item.hasPrefix("deleted_") {
                list.deleted.append(String(item.dropFirst("deleted_".count)))
                continue
            }
            guard item.hasPrefix("local_"), item.hasSuffix(".json") else { continue }
            var info = stat()
            guard stat(prefix + item, &info) == 0 else { continue }
            let id = String(item.dropFirst("local_".count).dropLast(".json".count))
            let stamp = Stamp(changed: Self.nanoseconds(info.st_ctimespec), inode: UInt64(info.st_ino), size: Int64(info.st_size))
            if let facts = old[id], facts.stamp == stamp {
                list.chats[id] = facts
                continue
            }
            changed = true
            list.chats[id] = Self.facts(URL(filePath: prefix + item), stamp, modified: Self.nanoseconds(info.st_mtimespec))
        }
        if changed || list.chats.count != old.count {
            let chats = list.chats
            known.withLock {
                $0.lists[name] = chats
                $0.changed = true
            }
        }
        return list
    }

    private static func nanoseconds(_ t: timespec) -> Int64 { Int64(t.tv_sec) * 1_000_000_000 + Int64(t.tv_nsec) }

    /// Nil for a file that is no chat entry; it is left to Claude.
    private static func facts(_ url: URL, _ stamp: Stamp, modified: Int64) -> Facts? {
        guard let data = try? Data(contentsOf: url),
              let found = try? JSONObjectText.values(in: data, ["lastActivityAt", "interruptedByQuitAt", "isArchived", "title", "cliSessionId", "spawnedFrom"])
        else { return nil }
        func text(_ key: String) -> String? { found[key].map { String(decoding: $0, as: UTF8.self) } }
        func string(_ key: String) -> String? { found[key].flatMap { try? JSONDecoder().decode(String.self, from: $0) } }
        let interrupted = text("interruptedByQuitAt")
        let archived = text("isArchived") == "true"
        let from = found["spawnedFrom"].flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return Facts(stamp: stamp, modified: modified, lastActivity: text("lastActivityAt").flatMap { Int64($0) } ?? 0,
                     interrupted: interrupted != nil && interrupted != "null", archived: archived,
                     state: ChatSync.state(archived: archived, title: string("title")),
                     cli: string("cliSessionId"), parent: from?["sessionId"] as? String)
    }

    // MARK: - On disk

    private static let header = "chats 1"

    /// A line per list and per chat, its fields separated by tabs.
    public func save() {
        guard let file else { return }
        let lists: [String: [String: Facts]]? = known.withLock { k in
            guard k.changed else { return nil }
            k.changed = false
            return k.lists
        }
        guard let lists else { return }
        var out = Self.header + "\n"
        for (name, chats) in lists {
            out += "L\t\(name)\n"
            for (id, f) in chats {
                // A tab or a line break in an id would break the line; such a file is read again next time.
                guard !(id + (f.cli ?? "") + (f.parent ?? "")).utf8.contains(where: { $0 == 9 || $0 == 10 }) else { continue }
                out += "\(id)\t\(f.stamp.changed)\t\(f.stamp.inode)\t\(f.stamp.size)\t\(f.modified)\t\(f.lastActivity)\t"
                    + "\(f.interrupted ? 1 : 0)\t\(f.archived ? 1 : 0)\t\(f.state)\t\(f.cli ?? "")\t\(f.parent ?? "")\n"
            }
        }
        try? Files.writeAtomically(Data(out.utf8), to: file)
    }

    private func load() {
        known.withLock { k in
            guard !k.loaded else { return }
            k.loaded = true
            guard let file, let data = try? Data(contentsOf: file) else { return }
            var lists: [String: [String: Facts]] = [:]
            var name = ""
            var chats: [String: Facts] = [:]
            var first = true
            for line in data.split(separator: 10) {
                if first {
                    guard String(decoding: line, as: UTF8.self) == Self.header else { return }
                    first = false
                    continue
                }
                let f = line.split(separator: 9, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
                if f.count == 2, f[0] == "L" {
                    if !name.isEmpty { lists[name] = chats }
                    name = f[1]
                    chats = [:]
                    continue
                }
                guard f.count == 11, let changed = Int64(f[1]), let inode = UInt64(f[2]), let size = Int64(f[3]),
                      let modified = Int64(f[4]), let activity = Int64(f[5]) else { continue }
                chats[f[0]] = Facts(stamp: Stamp(changed: changed, inode: inode, size: size), modified: modified, lastActivity: activity,
                                    interrupted: f[6] == "1", archived: f[7] == "1", state: f[8],
                                    cli: f[9].isEmpty ? nil : f[9], parent: f[10].isEmpty ? nil : f[10])
            }
            if !name.isEmpty { lists[name] = chats }
            k.lists = lists
        }
    }
}
