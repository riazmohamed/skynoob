import Foundation

package enum WorkState: String, Codable, Sendable { case queued, running, waiting, asking, reconnecting, paused, finished }

struct MemoryTask: Codable, Sendable {
    let id: String
    var revision = 0
    var updated = Date.now
    var started: Date?
    var queue: String?
    var order: Int?
    var state: WorkState?
    var nextCheck: Date?
    var watching: Bool?
    var source: String
    var request: String
    var steps = [String]()
    var places = [String]()
    var notes = [Int]()
    var pending: String?
    /// Steps it had planned and not begun when it was stopped, without the words they would have typed.
    var left: String?
    var idleCount: Int?
    var outcome = "paused after interruption"
    var reply = ""

    init(_ request: String, source: String) {
        id = String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12))
        self.request = request
        self.source = source
    }
    var resumable: Bool { outcome != "finished" && outcome != "no answer to its question" }
    private var heading: [String] {
        ["#\(id) \(source) request: \(request)", "Outcome: \(outcome)"] + (reply.isEmpty ? [] : ["Assistant: \(reply)"])
    }
    var transcript: String {
        (heading + steps + (pending.map { ["No receipt; may already have run: \($0)"] } ?? [])).joined(separator: "\n")
    }
    /// What it did, a line a step: text it read is left out, and so are the steps that only looked, moved the view or waited.
    var deeds: [String] {
        steps.indices.compactMap { index in
            let line = steps[index].prefix { !$0.isNewline }, words = line.drop { $0 != " " }.dropFirst()
            let idle = ["read ", "scroll", "wait ", "hover", "looked up ", "stuck → ", "You wrote done", "You wrote stuck", "You went back and forth",
                        "That is the third click"]
            guard notes.contains(index) || !idle.contains(where: words.hasPrefix) else { return nil }
            return line.replacingOccurrences(of: " → ATTEMPTED: ", with: " → ").clipped(notes.contains(index) ? 300 : 160)
        }
    }
    /// The transcript with what was done first, so that one page of it answers a question about the job.
    var record: String {
        let deeds = deeds
        guard deeds.count < steps.count else { return transcript }
        let unsure: [String] = pending.map { ["No receipt; may already have run: \($0)"] } ?? []
        var lines: [String] = heading + ["What it did:"]
        lines += deeds
        lines += ["Every step in full:"]
        lines += steps
        lines += unsure
        return lines.joined(separator: "\n")
    }
}

struct Preferences: Codable {
    var revision = 0
    var facts = [String: String]()
    var lines: [String] { facts.keys.sorted().map { "\($0): \(facts[$0, default: ""])" } }
}

@MainActor package final class SessionMemory {
    package struct Entry {
        package let id: String
        package let title: String
        package let updated: Date
        init(id: String, last: MemoryTask) {
            self.id = id
            title = String(last.request.prefix(100)).replacingOccurrences(of: "\n", with: " ")
            updated = last.updated
        }
    }
    package struct WorkItem {
        package let id: String
        package let title: String
        package let state: WorkState
        package let nextCheck: Date?
        package let group: String
    }
    private(set) var unfinished = [String: MemoryTask]()
    package var workItems: [WorkItem] {
        unfinished.values.sorted {
            if $0.order != $1.order { return ($0.order ?? .max) < ($1.order ?? .max) }
            return $0.updated > $1.updated
        }.map { WorkItem(id: $0.id, title: String($0.request.prefix(100)), state: $0.state ?? .paused, nextCheck: $0.nextCheck, group: $0.queue ?? $0.id) }
    }
    func order(first: Bool = false) -> Int {
        let ranks = unfinished.values.compactMap(\.order)
        return first ? (ranks.min() ?? 0) - 1 : (ranks.max() ?? 0) + 1
    }
    // A saved schedule is information, not permission to run after opening an archive.
    private struct Loaded {
        var recent = [MemoryTask](), unfinished = [String: MemoryTask](), files: Workspace? = Workspace(), unreadable = 0
    }
    private static func load(_ store: MemoryStore?, session: String) throws -> Loaded {
        var loaded = Loaded()
        guard let store else { return loaded }
        var cursor = Int64.max
        while true {
            let page = try store.page(session, before: cursor)
            for row in page.tasks {
                var task = row.task
                if task.resumable { task.state = .paused; loaded.unfinished[task.id] = task }
                if cursor == .max { loaded.recent.append(task) }
            }
            loaded.unreadable += page.unreadable
            guard let next = page.next else { break }
            cursor = next
        }
        loaded.files = try? store.workspace(session)
        if loaded.files == nil { loaded.unreadable += 1 }
        return loaded
    }
    private func take(_ loaded: Loaded) {
        (recent, unfinished, unreadable) = (loaded.recent, loaded.unfinished, loaded.unreadable)
        workspace = loaded.files ?? Workspace(); filesLost = loaded.files == nil
    }
    /// How much of this session was damaged and left out. It stays in the archive as it is.
    package private(set) var unreadable = 0
    private var filesLost = false
    private let store: MemoryStore?
    private var preferences = Preferences()
    private var workspace = Workspace()
    package var files: [Workspace.File] { workspace.sorted }
    package func editFile(_ args: [String: Any]) throws {
        var next = workspace
        _ = try next.apply(args, bytes: 512)
        guard next.revision != workspace.revision else { return }
        try commit(next, receipt: nil)
        workspace = next
        snapshot()
    }
    func file(_ args: [String: Any], bytes: Int, task: inout MemoryTask) throws -> String {
        var next = workspace
        let result = try next.apply(args, bytes: bytes)
        guard next.revision != workspace.revision else { return result }
        var saved = task
        saved.revision += 1; saved.updated = .now; saved.pending = nil
        saved.steps.append("\(saved.steps.count + 1). tool file \(result); do not replay")
        try commit(next, receipt: saved)
        workspace = next
        task = saved
        unsaved.remove(saved.id)
        unfinished[saved.id] = saved
        recent.removeAll { $0.id == saved.id }
        recent.insert(saved, at: 0)
        return result
    }
    private func commit(_ next: Workspace, receipt: MemoryTask?) throws {
        guard !filesLost else { throw Issue("This session’s files can’t be read.", advice: "Start a new session to keep files.") }
        try store?.commit(next, session: selected, receipt: receipt)
    }
    private(set) var recent = [MemoryTask]()
    private var unsaved = Set<String>()
    package private(set) var selected = UUID().uuidString
    package var warning: ((String) -> Void)?
    package var shared: [String] { preferences.lines }
    package var lastCompletedID: String? { recent.first(where: { $0.outcome == "finished" })?.id }
    var pausedTask: MemoryTask? { unfinished.values.filter { $0.state == .paused || $0.state == nil }.max { $0.updated < $1.updated } }
    package var lastPaused: String? { pausedTask?.request }
    package var temporary: Bool { store == nil }
    package init() { store = nil }
    init(store: MemoryStore) throws {
        self.store = store
        let kept = try? store.preferences()
        preferences = kept ?? Preferences()
        if let id = try store.selected() {
            selected = id
            take(try Self.load(store, session: id))
            if kept == nil { unreadable += 1 }
            if unreadable > 0, recent.isEmpty, try !store.opens() { throw MemoryStore.failure }
        } else { try store.select(selected) }
    }
    package static func local() throws -> SessionMemory { try SessionMemory(store: .local()) }

    package func sessions() throws -> [Entry] { try store?.sessions() ?? [] }
    package func select(_ id: String? = nil) throws {
        guard unsaved.isEmpty else { throw Issue("Some work is still only in memory.") }
        let next = id ?? UUID().uuidString
        let loaded = try Self.load(store, session: next)
        try store?.select(next)
        selected = next
        take(loaded)
        if temporary { preferences = Preferences() }
    }
    @discardableResult func checkpoint(_ task: inout MemoryTask) -> Bool {
        if let known = unfinished[task.id] ?? recent.first(where: { $0.id == task.id }), known.revision > task.revision {
            warning?("Task changed. Reopen this session before resuming it.")
            return false
        }
        task.revision += 1
        task.updated = .now
        var saved = true
        do {
            try store?.save(task, in: selected)
            unsaved.remove(task.id)
        } catch {
            task.revision -= 1
            if let newer = try? store?.page(selected, id: task.id).tasks.first?.task, newer.revision > task.revision {
                warning?("Task changed elsewhere. Reopen this session before resuming it.")
                return false
            }
            saved = false
            if unsaved.insert(task.id).inserted { warning?("Couldn’t save this task. Its latest steps are only in memory.") }
        }
        unfinished[task.id] = task.resumable ? task : nil
        if let index = recent.firstIndex(where: { $0.id == task.id }) { recent.remove(at: index) }
        recent.insert(task, at: 0)
        if store != nil, recent.count > 32 { recent = Array(recent.prefix(32)) + recent.dropFirst(32).filter { unsaved.contains($0.id) } }
        return saved
    }
    func snapshot() {
        do { try store?.snapshotIfDue(damaged: unreadable > 0) }
        catch { warning?("Couldn’t update the local session backup.") }
    }
    func remember(_ words: String) -> String {
        let parts = words.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard parts.count == 2, parts[0].utf8.count <= 48 else { return "FAILED: use remember KEY VALUE with a short key" }
        let key = parts[0].lowercased()
        var next = preferences
        next.facts[key] = parts[1] == "-" ? nil : String(parts[1])
        guard next.lines.joined(separator: "\n").utf8.count <= 1_600 else { return "FAILED: shared preferences full; shorten or replace an existing preference" }
        next.revision += 1
        do { try store?.save(next) }
        catch {
            warning?("Couldn’t save that preference.")
            return "FAILED: could not save that preference"
        }
        preferences = next
        return "updated preference \(key)" + (temporary ? " for this temporary session only" : "")
    }

    /// An earlier request of this session by its number, or the latest that is not waiting its turn when none is given.
    func earlier(_ number: String, than id: String) -> MemoryTask? {
        let key = number.split(whereSeparator: \.isWhitespace).first.map { $0.drop { $0 == "#" }.lowercased() } ?? ""
        guard !key.isEmpty else { return recent.first { $0.id != id && $0.state != .queued && $0.state != .waiting } }
        guard key != id else { return nil }
        return recent.first { $0.id == key } ?? (try? store?.page(selected, id: key))?.tasks.first?.task
    }

    func recall(_ query: String, bytes: Int, excluding activeID: String? = nil, deedsFirst: Bool = false) async throws -> String {
        let parts = query.split(whereSeparator: \.isWhitespace)
        let session = selected
        if let first = parts.first, first.first == "#" {
            let id = first.dropFirst().lowercased()
            let offset = parts.count == 1 ? 0 : Int(parts[1]) ?? -1
            guard let found = try recent.first(where: { $0.id == id }) ?? store?.page(session, id: id).tasks.first?.task else { return "No such task in this session." }
            let text = (deedsFirst ? found.record : found.transcript).unicodeScalars
            guard offset >= 0, offset < text.count else { return "Offset outside this task." }
            var page = "", next = offset
            let reserve = "\nMore: recall #\(id) \(text.count)".utf8.count
            for scalar in text.dropFirst(offset) {
                if page.utf8.count + scalar.utf8.count > bytes - reserve { break }
                page.unicodeScalars.append(scalar)
                next += 1
            }
            if next < text.count { page += "\nMore: recall #\(id) \(next)" }
            return page
        }
        var matches = [String]()
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matchesPage(_ tasks: [MemoryTask]) -> Bool {
            for task in tasks {
                let text = task.transcript
                guard term.isEmpty || text.localizedCaseInsensitiveContains(term) else { continue }
                var item = "#\(task.id) \(task.outcome) · \(task.request.prefix(100))"
                if !term.isEmpty, let range = text.range(of: term, options: .caseInsensitive) {
                    let start = text.index(range.lowerBound, offsetBy: -50, limitedBy: text.startIndex) ?? text.startIndex
                    item += " · …" + text[start...].prefix(180)
                }
                matches.append(item)
                if matches.count == 6 { return true }
            }
            return false
        }
        if !matchesPage(recent.filter { $0.id != activeID }), let store {
            let seen = Set(recent.map(\.id))
            var cursor = Int64.max
            while selected == session {
                await Task.yield()
                try Task.checkCancellation()
                let page = try store.page(session, before: cursor)
                if matchesPage(page.tasks.map(\.task).filter { !seen.contains($0.id) }) { break }
                guard let next = page.next else { break }
                cursor = next
            }
        }
        return matches.isEmpty ? "No matches in this session." : matches.joined(separator: "\n").clipped(bytes)
    }
}
