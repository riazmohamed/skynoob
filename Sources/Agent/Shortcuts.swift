import AppKit

/// Plain requests this Mac can carry out without asking a model. It never judges a request: it either knows exactly what is meant, or passes it on.
@MainActor package protocol Shortcuts: AnyObject {
    /// Whether the words alone could be one of them, before looking at the screen.
    func fits(_ request: String) -> Bool
    /// The step to take, or nil when it is not certain what is meant.
    func step(for request: String) async -> Step?
    /// Whether that step is still the right one, asked when it is about to be taken: the words may have been waited out since.
    func stands(_ step: Step) -> Bool
    /// Called just before that step is taken. What it returns is asked afterwards: did the step take effect?
    func watch(_ step: Step) async -> @Sendable () async -> Bool
}

extension Shortcuts { package func stands(_ step: Step) -> Bool { true } }

/// "Scroll down", said on its own, with an amount if they gave one.
package struct ScrollAsk: Equatable, Sendable {
    package enum Amount: Equatable, Sendable { case usual, little, pages(Double), pixels(Int), times(Int), end }
    /// +1 is down or right, -1 up or left.
    package var dx = 0, dy = 0
    package var amount = Amount.usual
    /// They said "back": with no amount named, that means as far as the scroll just before it went.
    package var back = false
    /// How far to go, in points, in a pane this tall (or wide for sideways). An amount they named is kept; otherwise most of a pane, so the last lines stay in view.
    package func distance(in extent: Double) -> Int {
        let far: Double
        switch amount {
        case .usual: far = extent * 0.7
        case .little: far = extent * 0.25
        case .pages(let count): far = extent * 0.9 * count
        case .times(let count): far = extent * 0.7 * Double(count)
        case .pixels(let count): far = Double(count)
        // All the way: further than any page is long; the app stops at its end.
        case .end: return 200_000
        }
        return Int(min(max(far, 1), 30_000).rounded())
    }
}

/// Reads a standalone scroll request. Anything it does not fully recognise is not for it: "scroll until…", "scroll to…", a named pane, or more words after it.
package enum ScrollWords {
    private static let counts = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10]
    private static let directions = ["down": (0, 1), "up": (0, -1), "left": (-1, 0), "right": (1, 0)]
    private static let polite: Set<String> = ["please", "ok", "okay", "now", "just", "can", "could", "would", "you", "hey"]
    private static let after: Set<String> = ["please", "thanks", "now", "again"]
    private static let fillers = [["on", "the", "page"], ["on", "this", "page"], ["the", "page"], ["this", "page"], ["here"], ["for", "me"]]
    private static let little: Set<String> = [
        "a bit", "a little", "a little bit", "a tad", "a touch", "slightly",
        "a bit more", "a little more", "a little bit more", "just a bit", "just a little"
    ]
    private static let usual: Set<String> = ["", "more", "some more", "some", "further"]
    private static let tops: Set<String> = [
        "to the top", "to the very top", "to top", "all the way up",
        "all the way to the top", "up to the top", "right to the top", "to the start", "to the beginning"
    ]
    private static let bottoms: Set<String> = [
        "to the bottom", "to the very bottom", "to bottom", "all the way down",
        "all the way to the bottom", "down to the bottom", "right to the bottom", "to the end"
    ]

    package static func parse(_ text: String) -> ScrollAsk? {
        var words = text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }.split(separator: " ").map { String($0) }
        while let first = words.first, polite.contains(first) { words.removeFirst() }
        // "scroll down", "go back up", "back up", "page down", "go to the top": the same request said other ways.
        var back = false, paged = false, loose = false
        switch words.first {
        case "scroll": words.removeFirst()
        case "go", "move": words.removeFirst(); loose = true
        case "page": words.removeFirst(); paged = true
        case "back": loose = true
        default: return nil
        }
        if words.first == "back", words.count > 1 { words.removeFirst(); back = true }
        // Straight to one end, with no direction said: "to the top", "all the way to the bottom".
        let whole = words.joined(separator: " ")
        if tops.contains(whole) { return ScrollAsk(dx: 0, dy: -1, amount: .end) }
        if bottoms.contains(whole) { return ScrollAsk(dx: 0, dy: 1, amount: .end) }
        guard let way = words.first.flatMap({ directions[$0] }) else { return nil }
        words.removeFirst()
        // "go up" alone can mean other things, such as the folder above; with "back", an amount or a place it can only be scrolling.
        if loose, !back, words.isEmpty { return nil }
        while let last = words.last, after.contains(last) { words.removeLast() }
        for filler in fillers {
            if Array(words.prefix(filler.count)) == filler { words.removeFirst(filler.count) }
            else if Array(words.suffix(filler.count)) == filler { words.removeLast(filler.count) }
        }
        if words.first == "by", words.count > 1 { words.removeFirst() }
        var ask = ScrollAsk(dx: way.0, dy: way.1)
        ask.back = back
        let rest = words.joined(separator: " ")
        if paged { guard rest.isEmpty else { return nil }; ask.amount = .pages(1); return ask }
        if way.1 < 0, tops.contains(rest) || rest == "all the way" { ask.amount = .end; return ask }
        if way.1 > 0, bottoms.contains(rest) || rest == "all the way" { ask.amount = .end; return ask }
        if usual.contains(rest) { return ask }
        if little.contains(rest) { ask.amount = .little; return ask }
        switch rest {
        case "a lot", "a lot more": ask.amount = .pages(2); return ask
        case "half a page", "half page": ask.amount = .pages(0.5); return ask
        case "once": ask.amount = .times(1); return ask
        case "twice": ask.amount = .times(2); return ask
        default: break
        }
        guard words.count == 2, let count = Int(words[0]) ?? counts[words[0]], count > 0 else { return nil }
        switch words[1] {
        case "page", "pages":
            guard count <= 10 else { return nil }
            ask.amount = .pages(Double(count))
        case "time", "times":
            guard count <= 10 else { return nil }
            ask.amount = .times(count)
        case "pixel", "pixels", "px", "point", "points":
            guard count <= 20_000 else { return nil }
            ask.amount = .pixels(count)
        default: return nil
        }
        return ask
    }
}

/// Works out which pane a plain "scroll" must mean, from what the app itself reports about its window. It answers only when one pane can be meant:
/// a window with a single scrolling pane, or several where the keyboard is in one of them. Panes inside panes, a page whose contents cannot be
/// read, or anything slow to answer is not certain, and is left to the model, which can see the screen.
@MainActor package enum Panes {
    package struct Target: Equatable, Sendable {
        package var point: CGPoint
        package var size: CGSize
        package var why: String
    }
    /// What was found at one sampled point: the scrolling panes it sits in, innermost first, as frames.
    /// `web` marks a point inside a web page: browsers do not report a pane inside a page, so there may be one that cannot be seen here.
    struct Sample: Equatable { var point: CGPoint; var panes: [CGRect]; var unread = false; var web = false; var bar: AXUIElement? }
    typealias Position = @MainActor @Sendable () -> Double?
    typealias Survey = (target: Target, position: Position?)

    private static func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        element.attr(name)
    }
    package static func frame(_ element: AXUIElement) -> CGRect? { element.bounds }
    /// Whether the app says this element scrolls along that axis.
    private static func scrolling(_ element: AXUIElement, role: String, vertical: Bool) -> (yes: Bool, bar: AXUIElement?) {
        if role == kAXScrollAreaRole {
            let bar = child(element, vertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute)
            return (bar != nil, bar)
        }
        if role == "AXWebArea" { return (true, nil) }
        if role == kAXApplicationRole { return (false, nil) }
        let actions = Reach.actions(element)
        let yes = vertical ? actions.contains("AXScrollDownByPage") || actions.contains("AXScrollUpByPage")
                           : actions.contains("AXScrollLeftByPage") || actions.contains("AXScrollRightByPage")
        return (yes, nil)
    }
    /// A scroll area and the page inside it report the same frame: that is one pane, not two.
    static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 8 && abs(a.minY - b.minY) <= 8 && abs(a.maxX - b.maxX) <= 24 && abs(a.maxY - b.maxY) <= 24
    }

    /// The decision, apart from reading the screen: which pane, if any, is the only one that can be meant.
    static func choose(_ samples: [Sample], focus: [CGRect]?, window: CGRect, pages: Bool = false) -> Target? {
        var panes = [CGRect]()
        for pane in samples.compactMap(\.panes.first) where !panes.contains(where: { same($0, pane) }) { panes.append(pane) }
        func target(_ pane: CGRect, _ why: String) -> Target? {
            let inside = samples.filter { $0.panes.first.map { same($0, pane) } == true }
            // A pane inside another, or a page that could not be read, anywhere in it: not certain.
            // It must also take up at least half of what was sampled: a small pane in a window of other things is not plainly what is meant.
            // With `pages`, bare paper between the parts of a page is as good as the parts, once any of them shows the page is being reported.
            let reported = inside.contains { !$0.unread }
            guard !inside.isEmpty, inside.count * 2 >= samples.count, inside.allSatisfy({ $0.panes.count == 1 && (pages ? reported : !$0.unread && !$0.web) }),
                  !samples.contains(where: { $0.panes.dropFirst().contains { same($0, pane) } }) else { return nil }
            let seen = pane.intersection(window)
            let centre = CGPoint(x: seen.midX, y: seen.midY)
            guard let at = inside.min(by: { hypot($0.point.x - centre.x, $0.point.y - centre.y) < hypot($1.point.x - centre.x, $1.point.y - centre.y) }) else { return nil }
            return Target(point: at.point, size: seen.size, why: why)
        }
        if panes.count == 1 {
            // The keyboard in some other scrolling pane, one too narrow to have been sampled: not certain.
            if let inner = focus?.first, !same(inner, panes[0]) { return nil }
            return target(panes[0], "the only scrolling pane in the window")
        }
        // Several panes: only when the keyboard is in exactly one and that one is also much the largest. Where the keyboard sits is often
        // just where the app put it, so on its own it does not say which pane is meant.
        guard let focus, focus.count == 1, let pane = panes.first(where: { same($0, focus[0]) }) else { return nil }
        func area(_ rect: CGRect) -> CGFloat { let seen = rect.intersection(window); return seen.width * seen.height }
        guard panes.allSatisfy({ same($0, pane) || area(pane) >= area($0) * 1.5 }) else { return nil }
        return target(pane, "the largest scrolling pane, and the one the keyboard is in")
    }

    /// The scrolling pane under a point, as much of it as its window shows; the window itself when the app names no pane there.
    package static func pane(at point: CGPoint) -> CGRect? {
        guard var current = Reach.meant(at: point) else { return nil }
        var found: CGRect?
        for _ in 0..<60 {
            let role = Reach.text(current, "AXRole")
            if role == "AXWindow" { return frame(current).map { found?.intersection($0) ?? $0 } }
            if found == nil, scrolling(current, role: role, vertical: true).yes {
                // A page reported at its full length sits in the scroll area that shows it: that is the part on screen.
                if role == "AXWebArea", let parent = child(current, "AXParent"), Reach.text(parent, "AXRole") == "AXScrollArea", let outer = frame(parent) { found = outer }
                else { found = frame(current) }
            }
            guard let parent = child(current, "AXParent") else { break }
            current = parent
        }
        return found
    }

    /// Reads the frontmost window. Nil when no single pane can be meant, or the app took too long to say.
    package static func target(vertical: Bool, pages: Bool = false) -> Target? {
        survey(vertical: vertical, pages: pages)?.target
    }
    static func survey(vertical: Bool, pages: Bool) -> Survey? {
        guard let seen = read(vertical: vertical), let target = choose(seen.samples, focus: seen.focus, window: seen.window, pages: pages) else { return nil }
        guard let bar = seen.samples.first(where: { $0.point == target.point })?.bar else { return (target, nil) }
        return (target, {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == Reach.owner(bar) else { return nil }
            return bar.attr(kAXValueAttribute)
        })
    }
    /// What the frontmost window reports, in plain words, for checking the choice by eye.
    package static func describe(vertical: Bool) -> String {
        guard let seen = read(vertical: vertical) else { return "the window could not be read in time" }
        func text(_ rect: CGRect) -> String { "\(Int(rect.width))x\(Int(rect.height))" }
        let chains = seen.samples.map {
            $0.panes.isEmpty ? "none" : $0.panes.map(text).joined(separator: " in ") + ($0.unread ? " (contents not reported)" : $0.web ? " (web page)" : "")
        }
        var counts = [(String, Int)]()
        for chain in chains { if let at = counts.firstIndex(where: { $0.0 == chain }) { counts[at].1 += 1 } else { counts.append((chain, 1)) } }
        return "\(seen.samples.count) points: " + counts.map { "\($0.1)× \($0.0)" }.joined(separator: ", ") + " · keyboard in " + (seen.focus.map { $0.isEmpty ? "no pane" : $0.map(text).joined(separator: " in ") } ?? "nothing")
    }
    private static func read(vertical: Bool) -> (samples: [Sample], focus: [CGRect]?, window: CGRect)? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return nil }
        let pid = app.processIdentifier, began = ProcessInfo.processInfo.systemUptime
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let window = child(root, "AXFocusedWindow") ?? child(root, "AXMainWindow"), let bounds = frame(window), bounds.width > 120, bounds.height > 120 else { return nil }
        // Siblings share the same path out of the window. Read each ancestor just once per survey, never across requests.
        typealias Part = (role: String, parent: AXUIElement?, scroll: (yes: Bool, bar: AXUIElement?), frame: CGRect?)
        var known = [AXUIElement: Part]()
        func part(_ element: AXUIElement) -> Part {
            if let saved = known[element] { return saved }
            let role: String, parent: AXUIElement?
            var result: CFArray?
            let keys = [kAXRoleAttribute, kAXParentAttribute] as CFArray
            if AXUIElementCopyMultipleAttributeValues(element, keys, [], &result) == .success,
               let values = result as? [AnyObject], values.count == 2, let kind = values[0] as? String {
                role = kind
                parent = AXUIElement.checkedAttribute(values[1], as: AXUIElement.self)
            } else {
                role = Reach.text(element, kAXRoleAttribute)
                parent = child(element, kAXParentAttribute)
            }
            let scroll = scrolling(element, role: role, vertical: vertical)
            let found: Part = (role, parent, scroll, scroll.yes ? frame(element) : nil)
            known[element] = found
            return found
        }
        func chain(from start: AXUIElement) -> (panes: [CGRect], unread: Bool, web: Bool, bar: AXUIElement?)? {
            var bar: AXUIElement?
            var frames = [CGRect](), current = start, unread = false, web = false
            for _ in 0..<60 {
                guard ProcessInfo.processInfo.systemUptime - began < 0.3 else { return nil }
                let here = part(current)
                if here.role == kAXApplicationRole { break }
                var wrapped = false
                if here.role == "AXWebArea" {
                    web = true
                    if current == start { unread = true }
                    // A full-length page and the scroll area showing it are one pane.
                    if let parent = here.parent {
                        let outer = part(parent)
                        wrapped = outer.role == kAXScrollAreaRole && outer.scroll.yes
                    }
                }
                if !wrapped, let frame = here.frame, !frames.contains(where: { same($0, frame) }) {
                    if frames.isEmpty { bar = here.scroll.bar }
                    frames.append(frame)
                }
                guard let parent = here.parent else { break }
                current = parent
            }
            return (frames, unread, web, bar)
        }
        var samples = [Sample]()
        for fy in [0.3, 0.5, 0.7] {
            // Out to the edges as well, where a narrow side pane sits.
            for fx in [0.08, 0.25, 0.5, 0.75, 0.92] {
                let point = CGPoint(x: (bounds.minX + bounds.width * fx).rounded(), y: (bounds.minY + bounds.height * fy).rounded())
                guard let hit = Reach.meant(at: point), Reach.owner(hit) == pid else { continue }
                guard let found = chain(from: hit) else { return nil }
                samples.append(Sample(point: point, panes: found.panes, unread: found.unread, web: found.web, bar: found.bar))
            }
        }
        var focus: [CGRect]?
        if let focused = child(root, "AXFocusedUIElement") {
            guard let found = chain(from: focused) else { return nil }
            focus = found.panes
        }
        return (samples, focus, bounds)
    }
}

/// One line of writing read off the screen, and where it is in screen points.
package struct SeenLine: Sendable, Equatable {
    package var text: String
    package var box: CGRect
    package init(text: String, box: CGRect) { self.text = text; self.box = box }
}

/// Experiment: scrolls a pane until given words can be read on it, reading the screen itself between scrolls instead of asking the model each time.
@MainActor package protocol Seeker: AnyObject {
    /// What happened, in words for the model. `scroll` carries out one scroll through the agent's own cursor.
    func seek(_ text: String, at point: CGPoint, scroll: @MainActor (Move) async throws -> String) async throws -> String
    /// Scrolls through that many screens (negative goes up) and returns the writing that passed, for the model to read.
    func read(_ screens: Int, at point: CGPoint, scroll: @MainActor (Move) async throws -> String) async throws -> String
}

@MainActor package final class LocalSeek: Seeker {
    private let pane: @MainActor (CGPoint) -> CGRect?
    private let read: @Sendable (CGRect) async -> [SeenLine]?
    private let look: @Sendable (CGRect) -> [UInt8]?
    private let changed: @Sendable ([UInt8]?, CGRect) async -> Bool
    private let rest: @Sendable (CGRect) async -> Void
    /// The most screens it will go through before handing back.
    package var limit = 12
    package init(pane: @escaping @MainActor (CGPoint) -> CGRect?, read: @escaping @Sendable (CGRect) async -> [SeenLine]?, look: @escaping @Sendable (CGRect) -> [UInt8]?,
                 changed: @escaping @Sendable ([UInt8]?, CGRect) async -> Bool, rest: @escaping @Sendable (CGRect) async -> Void) {
        self.pane = pane; self.read = read; self.look = look; self.changed = changed; self.rest = rest
    }

    static func plain(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
            .map { $0.isLetter || $0.isNumber ? $0 : " " }.reduce(into: "") { $0.append($1) }
            .split(separator: " ").joined(separator: " ")
    }
    /// Where the words can be read among those lines: within one line, or running on from one line to the one right below it.
    package static func places(_ text: String, in lines: [SeenLine]) -> [CGRect] {
        let want = plain(text)
        guard !want.isEmpty else { return [] }
        var found = [CGRect]()
        for line in lines where plain(line.text).contains(want) { found.append(line.box) }
        guard found.isEmpty else { return found }
        for upper in lines {
            for lower in lines where lower.box.minY > upper.box.minY && lower.box.minY - upper.box.maxY < upper.box.height && abs(lower.box.minX - upper.box.minX) < 24 {
                let joined = plain(upper.text + " " + lower.text)
                if joined.contains(want), !plain(lower.text).contains(want) { found.append(upper.box.union(lower.box)) }
            }
        }
        return found
    }

    /// What was read, put back into whole rows, top to bottom: the reader may hand over a row in pieces.
    package static func rows(_ lines: [SeenLine]) -> [SeenLine] {
        var rows = [[SeenLine]]()
        for line in lines.sorted(by: { $0.box.midY < $1.box.midY }) {
            if let first = rows.last?.first, abs(line.box.midY - first.box.midY) < max(first.box.height, line.box.height) * 0.6 { rows[rows.count - 1].append(line) }
            else { rows.append([line]) }
        }
        return rows.map { row in
            let across = row.sorted { $0.box.minX < $1.box.minX }
            return SeenLine(text: across.map(\.text).joined(separator: " "), box: across.dropFirst().reduce(across[0].box) { $0.union($1.box) })
        }
    }

    /// Which pieces of writing stand in the same place as on the screen before, though the pane moved in between: a header, a side list, a bar.
    /// They are not part of what scrolls, so they are handed over once, with the first screen, and do not count when judging how far the
    /// rest moved. (A pane that barely moved at its end shows everything in the same place: nothing new, which is also right.)
    static func fixed(_ now: [SeenLine], since before: [SeenLine]) -> [Bool] {
        var places = [String: [CGPoint]]()
        for line in before { let key = plain(line.text); if !key.isEmpty { places[key, default: []].append(line.box.origin) } }
        return now.map { line in (places[plain(line.text)] ?? []).contains { abs($0.x - line.box.minX) <= 3 && abs($0.y - line.box.minY) <= 3 } }
    }

    /// Whether a row touching the pane's edge is likely all there: about as tall as the rows around it.
    static func whole(_ row: SeenLine, among rows: [SeenLine]) -> Bool {
        let heights = rows.map(\.box.height).sorted()
        return heights.isEmpty || row.box.height >= heights[heights.count / 2] * 0.85
    }

    /// How far the writing moved from one screen to the next (where a row stood, less where it stands now), judged from rows that read the same on both.
    /// Rows found once on each screen decide. Rows that repeat can only back up the distance asked for. Nil when no row is on both.
    package static func shift(from before: [SeenLine], to now: [SeenLine], asked: CGFloat) -> CGFloat? {
        var was = [String: [CGFloat]](), new = [String: [CGFloat]]()
        for row in before { let key = plain(row.text); if key.count > 3 { was[key, default: []].append(row.box.minY) } }
        for row in now { let key = plain(row.text); if key.count > 3 { new[key, default: []].append(row.box.minY) } }
        var sure = [CGFloat](), loose = [CGFloat]()
        for (key, tops) in new {
            guard let old = was[key] else { continue }
            for top in tops {
                for stood in old {
                    // A pane at its end may move only a point or two, or not at all.
                    let moved = stood - top, along = asked < 0 ? -moved : moved
                    guard along > -3, along <= abs(asked) + 8 else { continue }
                    if tops.count == 1, old.count == 1 { sure.append(moved) } else { loose.append(moved) }
                }
            }
        }
        func agreed(_ all: [CGFloat]) -> CGFloat? {
            var best: (count: Int, off: CGFloat, mean: CGFloat)?
            for one in all {
                let near = all.filter { abs($0 - one) <= 3 }
                let off = abs(one - asked)
                if let held = best, held.count > near.count || (held.count == near.count && held.off <= off) { continue }
                best = (near.count, off, near.reduce(0, +) / CGFloat(near.count))
            }
            return best?.mean
        }
        if let found = agreed(sure) { return found }
        let backing = loose.filter { abs($0 - asked) <= 4 }
        return backing.isEmpty ? agreed(loose) : backing.reduce(0, +) / CGFloat(backing.count)
    }

    /// The most writing handed back at once, in characters: about as much as a long article.
    package var room = 14_000
    /// How long to give content that only loads, or is only laid out, once it is reached, before deciding nothing more is coming.
    package var patience = Duration.milliseconds(300)
    /// Whose window is under a point. A reading goes by place on the screen, so it stops when a window of another app comes in front of
    /// the one it began in, rather than scroll and read that one.
    package var owner: @MainActor (CGPoint) -> pid_t? = { _ in nil }
    private struct Covered: Error {}
    /// Where the last reading stopped, so the next one carries on without handing the same screen over again.
    private struct Bookmark {
        let area: CGRect, owner: pid_t?, up: Bool, texts: [String], reach: CGFloat
        let pending: [String], cut: [SeenLine], ended: Bool
    }
    private var left: Bookmark?

    // Prefer a whole row on the next call; split only a row that cannot fit even on its own.
    private func page(_ rows: [String], up: Bool) -> (text: String, pending: [String]) {
        var pending = up ? rows : Array(rows.reversed()), taken = [String](), free = max(room, 1)
        while let row = pending.last, row.count <= free {
            taken.append(pending.removeLast())
            free -= row.count + 1
        }
        if taken.isEmpty, let row = pending.popLast() {
            taken.append(String(up ? row.suffix(free) : row.prefix(free)))
            pending.append(String(up ? row.dropLast(free) : row.dropFirst(free)))
        }
        if up { taken.reverse() } else { pending.reverse() }
        return (taken.joined(separator: "\n"), pending)
    }

    /// One scroll, then what shows. `moved` is false at the end: neither the picture nor the writing changed, even after a moment for late content
    /// and one more try. The second scroll is only made when the writing is the same, so rows that look alike cannot make it skip a screen.
    private func turn(_ point: CGPoint, by far: Int, in area: CGRect, from before: [SeenLine], whose: pid_t?,
                      scroll: @MainActor (Move) async throws -> String) async throws -> (moved: Bool, lines: [SeenLine])? {
        var lines = before
        let said = Self.rows(before).map(\.text)
        for attempt in 0..<2 {
            guard owner(point) == whose else { throw Covered() }
            let was = look(area)
            _ = try await scroll(.glide(point, dx: 0, dy: far))
            let shifted = await changed(was, area)
            if shifted { await rest(area) }
            guard let seen = await read(area) else { return nil }
            guard owner(point) == whose else { throw Covered() }
            lines = seen
            if shifted || Self.rows(lines).map(\.text) != said { return (true, lines) }
            if attempt == 0 { try await Task.sleep(for: patience) }
        }
        return (false, lines)
    }

    package func read(_ screens: Int, at point: CGPoint, scroll: @MainActor (Move) async throws -> String) async throws -> String {
        guard let area = pane(point), area.height > 80 else { throw Issue("cannot tell what scrolls there; scroll and note what you see yourself") }
        let up = screens < 0, most = Int(min(max(screens.magnitude, 1), 30))
        // Nearly a whole pane each time, keeping a strip in common so a row cut in half on one screen is whole on the next.
        let far = Int((area.height - max(area.height * 0.1, min(60, area.height / 3))).rounded()) * (up ? -1 : 1)
        let whose = owner(point)
        guard let first = await read(area) else { throw Issue("the writing on the screen cannot be read here; scroll and note what you see yourself") }
        var lines = first, rows = Self.rows(first)
        var blocks = [[String]](), size = 0, passed = 0, ended = false, covered = false
        func add(_ taken: [SeenLine]) {
            let texts = taken.map(\.text)
            size += texts.reduce(0) { $0 + $1.count + 1 }
            if up { blocks.insert(texts, at: 0) } else { blocks.append(texts) }
        }
        // A row touching the edge the reading is heading for may be cut in half: it is left for the next screen, which shows it whole.
        // `reach` is the far side of the last row taken; the next screen's rows count only beyond it, by where they stand, not by what they
        // say. So rows that read alike are all kept, and a row the reader missed at the edge is still picked up.
        var cut = [SeenLine](), reach = up ? CGFloat.infinity : -CGFloat.infinity
        func sort(moved: CGFloat, _ new: (SeenLine) -> Bool) {
            let ahead: (SeenLine) -> Bool = { up ? $0.box.minY < area.minY + 3 : $0.box.maxY > area.maxY - 3 }
            let taken = rows.filter { !ahead($0) && new($0) }
            cut = rows.filter(ahead)
            add(taken)
            reach = (up ? taken.map(\.box.minY).min() : taken.map(\.box.maxY).max()) ?? reach - moved
        }
        if let left, left.area == area, left.owner == whose, left.up == up, !rows.isEmpty,
           rows.filter({ left.texts.contains($0.text) }).count * 5 >= max(rows.count, left.texts.count) * 4 {
            reach = left.reach; cut = left.cut; ended = left.ended
            blocks = [left.pending]
            size = left.pending.reduce(0) { $0 + $1.count + 1 }
        } else {
            let all = rows
            sort(moved: 0) { row in (up ? row.box.maxY > area.maxY - 3 : row.box.minY < area.minY + 3) ? Self.whole(row, among: all) : true }
        }
        left = nil
        while !ended, passed < most, size < room {
            try Task.checkCancellation()
            let next: (moved: Bool, lines: [SeenLine])
            do {
                guard let turned = try await turn(point, by: far, in: area, from: lines, whose: whose, scroll: scroll) else { break }
                next = turned
            } catch is Covered { covered = true; break }
            guard next.moved else {
                // The end: what touches the edge here is the last of it.
                let all = rows
                add(cut.filter { Self.whole($0, among: all) })
                ended = true
                break
            }
            let stayed = Self.fixed(lines, since: next.lines), stays = Self.fixed(next.lines, since: lines)
            let scrolling = zip(next.lines, stays).filter { !$0.1 }.map(\.0)
            let moved = Self.shift(from: zip(lines, stayed).filter { !$0.1 }.map(\.0), to: scrolling, asked: CGFloat(far)) ?? CGFloat(far), last = reach
            lines = next.lines
            rows = Self.rows(scrolling)
            sort(moved: moved) { up ? $0.box.midY + moved < last : $0.box.midY + moved > last }
            passed += 1
        }
        let (text, pending) = page(Array(blocks.joined()), up: up)
        if !covered, !ended || !pending.isEmpty {
            left = Bookmark(area: area, owner: whose, up: up, texts: Self.rows(lines).map(\.text), reach: reach, pending: pending, cut: cut, ended: ended)
        }
        let more = "there is more \(up ? "above" : "below"): read X,Y N at the same place carries on from here, without going back"
        let stopped = ended && pending.isEmpty ? " and reached the \(up ? "top" : "end"): that is all of it"
            : covered ? " and stopped, because another window came in front of it; this is what was read before that"
            : size >= room ? " and stopped, as that is as much as can be handed over at once; \(more)" : "; \(more)"
        return "went \(up ? "up" : "down") through \(passed) screens\(stopped). The writing on them, top to bottom:\n\(text)"
    }

    package func seek(_ text: String, at point: CGPoint, scroll: @MainActor (Move) async throws -> String) async throws -> String {
        guard let area = pane(point), area.height > 80 else { throw Issue("cannot tell what scrolls there; scroll and look yourself") }
        // Three quarters of the pane each time, so nothing between two screens is skipped.
        let far = Int((area.height * 0.75).rounded())
        let whose = owner(point)
        guard let first = await read(area) else { throw Issue("the writing on the screen cannot be read here; scroll and look yourself") }
        var lines = first, screens = 0
        while true {
            try Task.checkCancellation()
            let found = Self.places(text, in: Self.rows(lines))
            if !found.isEmpty {
                return "scrolled \(screens) screens; “\(text)” can now be read on screen\(found.count > 1 ? " in \(found.count) places" : "")"
            }
            guard screens < limit else { return "FAILED: scrolled \(screens) screens and those words did not show; stopped there" }
            let next: (moved: Bool, lines: [SeenLine])?
            do { next = try await turn(point, by: far, in: area, from: lines, whose: whose, scroll: scroll) }
            catch is Covered { throw Issue("scrolled \(screens) screens, then another window came in front of it; look again") }
            guard let next else { throw Issue("the writing on the screen cannot be read here; scroll and look yourself") }
            guard next.moved else { return "FAILED: scrolled \(screens) screens and reached the end; those words did not show" }
            lines = next.lines
            screens += 1
        }
    }
}

/// Whether the page in the frontmost window is still loading, as the browser itself reports it. Works for any app that shows a web page.
@MainActor package enum Pages {
    /// True while loading, false once loaded, nil when there is no page or the app does not say.
    package static func loading() -> Bool? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        guard let window: AXUIElement = root.attr(kAXFocusedWindowAttribute) else { return nil }
        let began = ProcessInfo.processInfo.systemUptime
        var queue = [window], seen = 0
        while !queue.isEmpty, seen < 500, ProcessInfo.processInfo.systemUptime - began < 0.2 {
            let element = queue.removeFirst()
            seen += 1
            if Reach.text(element, "AXRole") == "AXWebArea" {
                var state: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, "AXLoaded" as CFString, &state) == .success, let done = state as? Bool { return !done }
                if AXUIElementCopyAttributeValue(element, "AXLoadingProgress" as CFString, &state) == .success, let share = state as? Double { return share < 1 }
                return nil
            }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, "AXChildren" as CFString, &kids) == .success, let list = kids as? [AXUIElement] { queue.append(contentsOf: list) }
        }
        return nil
    }
    /// After something was opened: waits while a page is loading, at most `most` seconds. True when it did have to wait.
    package static func wait(most: Double = 4) async -> Bool {
        let began = ProcessInfo.processInfo.systemUptime
        var waited = false
        while !Task.isCancelled, ProcessInfo.processInfo.systemUptime - began < most {
            // A new page takes a moment to start loading: until then the old page, already loaded, is what answers.
            if loading() == true { waited = true } else if waited || ProcessInfo.processInfo.systemUptime - began > 0.4 { break }
            try? await Task.sleep(for: .milliseconds(60))
        }
        return waited
    }
}

/// Carries out a standalone scroll request when the pane is certain.
@MainActor package final class LocalScroll: Shortcuts {
    private let look: @Sendable (CGRect) -> [UInt8]?
    private let ready: @MainActor @Sendable () async -> Bool
    private let changed: @Sendable ([UInt8]?, CGRect) async -> Bool
    package var waitingForFrame: @MainActor () -> Bool = { false }
    var survey: @MainActor (Bool, Bool) -> Panes.Survey? = Panes.survey
    private var pane: (step: Step, rect: CGRect, position: Panes.Position?)?
    private enum Before { case frame([UInt8]), bar(Double) }
    private var before: Before?
    /// The last scroll made here: which way, how far, in a pane of what size, and when.
    private var last: (dx: Int, dy: Int, size: CGSize, at: Double)?
    private var size = CGSize.zero
    /// `look` reads how part of the screen looks now; `changed` says whether it has come to look different since.
    private let pages: Bool
    package init(pages: Bool = false, ready: @escaping @MainActor @Sendable () async -> Bool = { true }, look: @escaping @Sendable (CGRect) -> [UInt8]?,
                 changed: @escaping @Sendable ([UInt8]?, CGRect) async -> Bool) {
        self.pages = pages
        self.ready = ready
        self.look = look
        self.changed = changed
    }
    package func fits(_ request: String) -> Bool { ScrollWords.parse(request) != nil }
    package func step(for request: String) async -> Step? {
        guard let ask = ScrollWords.parse(request), !Task.isCancelled else { return nil }
        before = nil
        let target: Panes.Target, position: Panes.Position?
        if waitingForFrame(), let early = survey(ask.dy != 0, pages), let read = early.position, read()?.isFinite == true {
            (target, position) = (early.target, read)
        } else {
            // A window may have changed while waiting for capture to start. Choose again after the wait.
            guard await ready(), !Task.isCancelled, let found = survey(ask.dy != 0, pages) else { return nil }
            (target, position) = found
        }
        var far = ask.distance(in: ask.dy != 0 ? target.size.height : target.size.width)
        // "Back up" right after a scroll down means back to where it was: the same distance, the other way.
        if ask.back, ask.amount == .usual, let last, ProcessInfo.processInfo.systemUptime - last.at < 120, last.size == target.size,
           last.dx.signum() == -ask.dx, last.dy.signum() == -ask.dy { far = max(abs(last.dx), abs(last.dy)) }
        let step = Step(.glide(target.point, dx: ask.dx * far, dy: ask.dy * far), note: target.why)
        size = target.size
        // The middle of the pane, where its contents are: that is where a scroll shows.
        let size = CGSize(width: min(target.size.width * 0.8, 900), height: min(target.size.height * 0.8, 700))
        pane = (step, CGRect(x: target.point.x - size.width / 2, y: target.point.y - size.height / 2, width: size.width, height: size.height), position)
        return step
    }
    package func stands(_ step: Step) -> Bool {
        guard let pane, pane.step == step else { return false }
        // A spoken request may have waited since the survey. Measure just before sending the wheel event.
        before = nil
        if let patch = look(pane.rect) { before = .frame(patch) }
        else if let value = pane.position?(), value.isFinite { before = .bar(value) }
        return before != nil
    }
    package func watch(_ step: Step) async -> @Sendable () async -> Bool {
        guard let pane, pane.step == step, case .glide(_, let dx, let dy) = step.move else { return { false } }
        last = (dx, dy, size, ProcessInfo.processInfo.systemUptime)
        if case .bar(let before) = before, let position = pane.position {
            let forward = (dy == 0 ? dx : dy) > 0
            return {
                let deadline = Marks.now + 0.5
                repeat {
                    guard !Task.isCancelled, let now = await position(), now.isFinite else { return false }
                    if forward ? now > before : now < before { return true }
                    try? await Task.sleep(for: .milliseconds(10))
                } while Marks.now < deadline
                return false
            }
        }
        let rect = pane.rect, changed = changed
        guard case .frame(let patch) = before else { return { false } }
        return { await changed(patch, rect) }
    }
}

/// Experiment, off unless asked for: a click that lands on nothing may be moved onto the one control right beside it. It moves the model's point,
/// so it is never on by default and every move is reported in the step's result. A point on a control is never moved, and neither is one
/// with two controls about equally near: which was meant cannot be known.
package enum Snap {
    static func gap(_ point: CGPoint, _ frame: CGRect) -> CGFloat {
        hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY))
    }
    /// The decision, apart from reading the screen.
    package static func choose(_ point: CGPoint, among controls: [CGRect], reach: CGFloat = 14) -> CGPoint? {
        guard !controls.contains(where: { $0.contains(point) }) else { return nil }
        let near = controls.map { (frame: $0, gap: gap(point, $0)) }.filter { $0.gap <= reach }.sorted { $0.gap < $1.gap }
        guard let first = near.first else { return nil }
        if near.count > 1, near[1].gap < first.gap * 2 + 3 { return nil }
        let inner = first.frame.insetBy(dx: min(4, first.frame.width / 4), dy: min(4, first.frame.height / 4))
        return CGPoint(x: min(max(point.x, inner.minX), inner.maxX).rounded(), y: min(max(point.y, inner.minY), inner.maxY).rounded())
    }
    private static let fields: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXPopUpButton",
        "AXSlider", "AXCheckBox", "AXRadioButton", "AXLink", "AXButton", "AXMenuItem", "AXTab"
    ]
    /// The control an element is, or is part of: something the app says can be pressed or typed into.
    @MainActor package static func control(_ element: AXUIElement) -> CGRect? {
        var current = element
        for _ in 0..<3 {
            if fields.contains(Reach.text(current, "AXRole")) || Reach.actions(current).contains("AXPress") { return Panes.frame(current) }
            guard let parent: AXUIElement = current.attr(kAXParentAttribute) else { return nil }
            current = parent
        }
        return nil
    }
    /// Looks at what the app reports around the point. Nil leaves the click exactly where the model put it.
    @MainActor package static func nearby(_ point: CGPoint, reach: CGFloat = 14) -> CGPoint? {
        guard let hit = Reach.meant(at: point) else { return nil }
        if control(hit) != nil { return nil }
        let pid = Reach.owner(hit)
        var frames = [CGRect]()
        for radius in [reach / 2, reach] {
            for step in 0..<8 {
                let angle = Double(step) * .pi / 4
                let probe = CGPoint(x: point.x + CGFloat(cos(angle)) * radius, y: point.y + CGFloat(sin(angle)) * radius)
                guard let near = Reach.meant(at: probe), Reach.owner(near) == pid, let frame = control(near), !frames.contains(frame) else { continue }
                frames.append(frame)
            }
        }
        return choose(point, among: frames, reach: reach)
    }
}
