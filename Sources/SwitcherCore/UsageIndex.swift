public import Foundation
import Synchronization

/// Token counts of a set of messages.
public struct Tokens: Codable, Sendable, Equatable {
    public var input = 0
    public var output = 0
    public var cacheRead = 0
    public var write5m = 0
    public var write1h = 0
    public var messages = 0

    public init() {}

    public var total: Int { input + output + cacheRead + write5m + write1h }

    public static func + (a: Tokens, b: Tokens) -> Tokens {
        var t = a
        t.input += b.input
        t.output += b.output
        t.cacheRead += b.cacheRead
        t.write5m += b.write5m
        t.write1h += b.write1h
        t.messages += b.messages
        return t
    }
}

/// A quarter of an hour of one model's use in one conversation. A quarter,
/// not an hour, so a switch mid-hour counts each side for its own account.
public struct UsageBucket: Codable, Sendable, Hashable {
    public static let length: TimeInterval = 15 * 60

    /// Quarter hours since 1970.
    public var slot: Int
    public var model: String
    public var fast: Bool
    /// Requests priced as long prompts (`Pricing.isLongPrompt`).
    public var longPrompt: Bool
    /// The Claude Code conversation (the transcript's session id; a
    /// subagent's work counts for the conversation that ran it).
    public var conversation: String

    public init(slot: Int, model: String, fast: Bool, longPrompt: Bool, conversation: String) {
        self.slot = slot
        self.model = model
        self.fast = fast
        self.longPrompt = longPrompt
        self.conversation = conversation
    }

    public static func slot(_ date: Date) -> Int { Int(date.timeIntervalSince1970 / length) }

    public var date: Date { Date(timeIntervalSince1970: Double(slot) * Self.length) }
}

/// Reads token usage out of the Claude Code transcripts in
/// `~/.claude/projects`, the same records Claude Code writes for every
/// reply, and keeps it in a cache so later reads only parse what was added.
///
/// A reply counts once, by its message id, over all transcripts: Claude Code
/// writes one record per part of a reply, and a chat continued in another
/// folder or forked carries its earlier replies along in a new file. The last
/// record of a reply has its full output. What was counted stays counted when
/// Claude Code deletes an old transcript.
public actor UsageIndex {
    /// A counted reply whose later records may still raise its output.
    struct Counted: Codable {
        var id: UInt64
        var bucket: UsageBucket
        var output: Int
    }

    struct FileState: Codable {
        var size: Int64 = 0
        var offset: Int64 = 0
        var recent: [Counted] = []
        var buckets: [UsageBucket: Tokens] = [:]
    }

    struct Cache: Codable {
        var version = 4
        var files: [String: FileState] = [:]
    }

    /// One record of a transcript.
    struct Reply: Sendable {
        /// 0 for a record without a message id, which always counts.
        var id: UInt64
        var bucket: UsageBucket
        var tokens: Tokens
    }

    let projects: URL
    let cacheURL: URL
    private var cache: Cache
    private var counted: CountedReplies
    private var loaded = false

    /// Where Claude Code keeps its transcripts.
    public static let defaultProjects = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects")

    public init(projects: URL = UsageIndex.defaultProjects, cacheURL: URL) {
        self.projects = projects
        self.cacheURL = cacheURL
        cache = Cache()
        counted = CountedReplies(cacheURL.deletingPathExtension().appendingPathExtension("replies"))
    }

    /// Transcripts are read this many bytes at a time, then kept on disk.
    private static let batch: Int64 = 16_000_000_000
    static let part: Int64 = 256_000_000
    private static let workers = 8

    /// Brings the index up to date and returns every bucket. `progress`
    /// gets the bytes read so far and the bytes to read.
    public func refresh(progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) -> [UsageBucket: Tokens] {
        if !loaded {
            loaded = true
            if let data = try? Data(contentsOf: cacheURL), let c = try? JSONDecoder().decode(Cache.self, from: data), c.version == Cache().version {
                cache = c
                counted.load()
            } else {
                counted.reset()
            }
        }
        struct Job {
            var path: String
            var size: Int64
            var start: Int64
            var conversation: String
            /// A large file is read in parts, side by side: this one's lines start in `start..<end`.
            var end: Int64
            var isFirst = true
            var bytes: Int64 { min(end, size) - start }
        }
        // The oldest file first: a reply counts for the chat it was made in, not for a later copy.
        var jobs: [Job] = []
        for file in transcripts().sorted(by: { ($0.created, $0.path) < ($1.created, $1.path) }) {
            let state = cache.files[file.path]
            // A file that got shorter was written anew: read it all, what it repeats is known.
            let start = state.map { $0.size <= file.size ? $0.offset : 0 } ?? 0
            if file.size > start, file.size != state?.size {
                let conversation = conversation(of: file.path)
                for from in stride(from: start, to: file.size, by: Int(Self.part)) {
                    let end = from + Self.part < file.size ? from + Self.part : .max
                    jobs.append(Job(path: file.path, size: file.size, start: from, conversation: conversation, end: end, isFirst: from == start))
                }
            }
        }
        let pending = jobs.reduce(0) { $0 + $1.bytes }
        let done = Mutex(Int64(0))
        var next = 0
        while next < jobs.count {
            var part: [Job] = []
            var bytes: Int64 = 0
            while next < jobs.count, part.isEmpty || bytes + jobs[next].bytes <= Self.batch {
                part.append(jobs[next])
                bytes += jobs[next].bytes
                next += 1
            }
            let batch = part
            let results = Mutex([(replies: [Reply], offset: Int64)?](repeating: nil, count: batch.count))
            let turn = Mutex(0)
            DispatchQueue.concurrentPerform(iterations: min(Self.workers, batch.count)) { _ in
                while true {
                    let i = turn.withLock { t in defer { t += 1 }; return t }
                    guard i < batch.count else { return }
                    let job = batch[i]
                    let found = Self.read(job.path, from: job.start, to: job.end, midLine: !job.isFirst, conversation: job.conversation)
                    results.withLock { $0[i] = found }
                    let sum = done.withLock { d in d += job.bytes; return d }
                    progress(sum, pending)
                }
            }
            let read = results.withLock { r in defer { r = [] }; return r }
            for (job, found) in zip(batch, read) {
                guard let found else { continue }
                var state = cache.files[job.path] ?? FileState()
                if job.start == 0 { state.recent = [] }
                count(found.replies, into: &state)
                // Between the parts of a file the next read starts where this one ended.
                state.size = job.end == .max ? job.size : found.offset
                state.offset = found.offset
                cache.files[job.path] = state
            }
            if let data = try? JSONEncoder().encode(cache), (try? Files.writeAtomically(data, to: cacheURL)) != nil {
                counted.save()
            }
        }
        var all: [UsageBucket: Tokens] = [:]
        for state in cache.files.values {
            for (bucket, tokens) in state.buckets { all[bucket, default: Tokens()] = all[bucket, default: Tokens()] + tokens }
        }
        return all
    }

    private func count(_ replies: [Reply], into state: inout FileState) {
        for reply in replies {
            if reply.id != 0 {
                if let i = state.recent.lastIndex(where: { $0.id == reply.id }) {
                    let more = reply.tokens.output - state.recent[i].output
                    if more > 0 {
                        state.buckets[state.recent[i].bucket]?.output += more
                        state.recent[i].output = reply.tokens.output
                    }
                    continue
                }
                guard counted.insert(reply.id) else { continue }
                state.recent.append(Counted(id: reply.id, bucket: reply.bucket, output: reply.tokens.output))
                if state.recent.count > 16 { state.recent.removeFirst() }
            }
            state.buckets[reply.bucket, default: Tokens()] = state.buckets[reply.bucket, default: Tokens()] + reply.tokens
        }
    }

    func transcripts() -> [(path: String, size: Int64, created: Date)] {
        let root = projects.path(percentEncoded: false)
        let base = root.hasSuffix("/") ? root : root + "/"
        var out: [(path: String, size: Int64, created: Date)] = []
        for case let name as String in FileManager.default.enumerator(atPath: base) ?? .init() where name.hasSuffix(".jsonl") {
            var info = stat()
            guard stat(base + name, &info) == 0 else { continue }
            out.append((base + name, Int64(info.st_size), Date(timeIntervalSince1970: TimeInterval(info.st_birthtimespec.tv_sec))))
        }
        return out
    }

    /// The conversation a transcript belongs to: its own name, or for a
    /// subagent's transcript (`<session>/subagents/…`) the session folder.
    func conversation(of path: String) -> String {
        let root = projects.path(percentEncoded: false)
        let relative = path.dropFirst(root.hasSuffix("/") ? root.count : root.count + 1).split(separator: "/")
        if relative.count >= 3 { return String(relative[1]) }
        return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }

    /// Parses the complete lines that start in `offset..<end`, a few megabytes
    /// at a time: transcripts grow to many gigabytes. With `midLine` the
    /// first line may have started before `offset` and is left to the part
    /// before. Returns where the next read starts.
    static func read(_ path: String, from start: Int64, to end: Int64 = .max, midLine: Bool = false,
                     conversation: String) -> (replies: [Reply], offset: Int64)? {
        // From the byte before, so a line that starts right at `start` is seen to.
        let offset = midLine ? start - 1 : start
        var skipping = midLine
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard lseek(fd, off_t(offset), SEEK_SET) >= 0 else { return nil }
        var replies: [Reply] = []
        var buffer = [UInt8](repeating: 0, count: 4 << 20)
        var filled = 0
        var consumed = offset
        while true {
            if filled == buffer.count { buffer.append(contentsOf: [UInt8](repeating: 0, count: buffer.count)) }
            let got = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + filled, $0.count - filled) }
            guard got > 0 else { break }
            let searchFrom = filled
            filled += got
            let used = buffer.withUnsafeBytes { bytes -> Int in
                var start = 0
                var from = searchFrom
                while consumed + Int64(start) < end, let newline = memchr(bytes.baseAddress! + from, 10, filled - from) {
                    let stop = bytes.baseAddress!.distance(to: UnsafeRawPointer(newline))
                    if skipping {
                        skipping = false
                    } else if let reply = reply(UnsafeRawBufferPointer(rebasing: bytes[start..<stop]), conversation) { replies.append(reply) }
                    start = stop + 1
                    from = start
                }
                return start
            }
            if used > 0 {
                buffer.withUnsafeMutableBytes { _ = memmove($0.baseAddress!, $0.baseAddress! + used, filled - used) }
                filled -= used
                consumed += Int64(used)
            }
            if consumed >= end { break }
        }
        return (replies, consumed)
    }

    private static let marker = Array(#""type":"assistant""#.utf8)
    /// How far the search may move on for each byte under the marker's end
    /// (Horspool). `memmem` stops at every quote, and JSON is full of them.
    private static let skips: [Int] = {
        var skips = [Int](repeating: marker.count, count: 256)
        for (i, byte) in marker.dropLast().enumerated() { skips[Int(byte)] = marker.count - 1 - i }
        return skips
    }()

    private static func isReply(_ line: UnsafeRawBufferPointer) -> Bool {
        marker.withUnsafeBufferPointer { marker in
            skips.withUnsafeBufferPointer { skips in
                let last = marker.count - 1
                var end = last
                while end < line.count {
                    let byte = line[end]
                    if byte == marker[last], memcmp(line.baseAddress! + end - last, marker.baseAddress!, last) == 0 { return true }
                    end += skips[Int(byte)]
                }
                return false
            }
        }
    }

    private static func reply(_ line: UnsafeRawBufferPointer, _ conversation: String) -> Reply? {
        guard let base = line.baseAddress, isReply(line) else { return nil }
        return autoreleasepool {
            guard let record = try? JSONSerialization.jsonObject(with: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: line.count, deallocator: .none)) as? [String: Any],
                  let message = record["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let model = message["model"] as? String, model.hasPrefix("claude"),
                  let stamp = record["timestamp"] as? String, let date = AnthropicAPI.date(stamp) else { return nil }
            var t = Tokens()
            t.messages = 1
            t.input = usage["input_tokens"] as? Int ?? 0
            t.output = usage["output_tokens"] as? Int ?? 0
            t.cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
            let writes = usage["cache_creation_input_tokens"] as? Int ?? 0
            let split = usage["cache_creation"] as? [String: Any]
            t.write1h = min(split?["ephemeral_1h_input_tokens"] as? Int ?? 0, writes)
            t.write5m = writes - t.write1h
            let bucket = UsageBucket(slot: UsageBucket.slot(date), model: model,
                                     fast: usage["speed"] as? String == "fast",
                                     longPrompt: Pricing.isLongPrompt(model: model, promptTokens: t.input + t.cacheRead + writes),
                                     conversation: conversation)
            return Reply(id: (message["id"] as? String).map(CountedReplies.hash) ?? 0, bucket: bucket, tokens: t)
        }
    }
}

/// The message ids counted so far, as 8-byte hashes: millions of them fit in
/// tens of megabytes. On disk they are appended as they come.
struct CountedReplies {
    private let url: URL
    private var sorted: [UInt64] = []
    private var fresh: Set<UInt64> = []
    private var unsaved: [UInt64] = []

    init(_ url: URL) { self.url = url }

    /// FNV-1a; never 0.
    static func hash(_ id: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in id.utf8 { h = (h ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return max(h, 1)
    }

    /// False for one counted before.
    mutating func insert(_ id: UInt64) -> Bool {
        var low = 0, high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if sorted[mid] < id { low = mid + 1 } else { high = mid }
        }
        if low < sorted.count, sorted[low] == id { return false }
        guard fresh.insert(id).inserted else { return false }
        unsaved.append(id)
        if fresh.count > 400_000 {
            sorted.append(contentsOf: fresh)
            sorted.sort()
            fresh = []
        }
        return true
    }

    mutating func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        sorted = [UInt64](unsafeUninitializedCapacity: data.count / 8) { to, count in
            count = data.copyBytes(to: to) / 8
        }
        sorted.sort()
    }

    mutating func reset() {
        try? FileManager.default.removeItem(at: url)
        (sorted, fresh, unsaved) = ([], [], [])
    }

    mutating func save() {
        guard !unsaved.isEmpty else { return }
        let data = unsaved.withUnsafeBytes { Data($0) }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            guard (try? handle.seekToEnd()) != nil, (try? handle.write(contentsOf: data)) != nil else { return }
        } else if (try? Files.writeAtomically(data, to: url)) == nil {
            return
        }
        unsaved = []
    }
}
