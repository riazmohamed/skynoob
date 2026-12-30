import AppKit
import ApplicationServices

/// Carries out one move with the agent's own cursor: input goes straight to the app under the point, the hardware cursor is never touched.
/// It never decides whether a move is allowed. When a move cannot be delivered this way it fails; it does not fall back to the real cursor.
@MainActor package final class Hands: Acting {
    private let pointer = AgentPointer()
    private lazy var input = HeldInput(pointer)
    private var lastAim: Aim?
    package var heldState: String { input.status }
    package func releaseInputs() { input.releaseAll() }
    /// The app behind the front one that was woken for a click. It stays awake while it is worked in: a page closes its menus when put to rest.
    private var woken: Aim?
    private var sleeping: Task<Void, Never>?
    private func wake(_ aim: Aim, at point: CGPoint, hovering: Bool = false) async throws {
        let token = input.epoch
        guard let activated = Reach.wake(aim, at: point, hovering: hovering) else { return }
        if activated {
            if let woken, woken.pid != aim.pid { Reach.rest(woken) }
            woken = aim
        }
        // Waking redraws the window, and that must not pass for something the click did.
        try await pause(0.1)
        try input.check(token)
        acted?(true)
    }
    private func sleep() {
        sleeping?.cancel(); sleeping = nil
        if let woken { Reach.rest(woken) }
        woken = nil
    }
    /// The request is over. A menu it opened stays up for a while, to be read or for the next request to choose from.
    package func finish() {
        releaseInputs()
        guard woken != nil else { return }
        sleeping?.cancel()
        sleeping = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { self?.sleep() }
        }
    }
    /// The app the agent last worked in; typing and keys go there.
    private var destinationPID: pid_t?
    private var opening: ((NSRunningApplication) -> Bool)?
    package private(set) var target: pid_t? {
        get { destinationPID ?? opening.flatMap { NSWorkspace.shared.runningApplications.first(where: $0)?.processIdentifier } }
        set { destinationPID = newValue; opening = nil }
    }
    func changeTask(to pid: pid_t?) {
        rest()
        target = pid; lastAim = nil
    }
    /// Experiment, off unless asked for: see `Snap`.
    private let snap: Bool
    private let cursor: Bool
    private var previewing = false
    private let pause: Pause
    /// Whether typing is read back, and where the last of it began.
    private let proofs: Bool
    private var proof: Proof?
    var prove: @MainActor (pid_t, CGPoint?) -> Proof? = { Proof(in: $0, clicked: $1) }
    /// Where the last click went, and in which app: the field typed into, when the app does not say which one that is.
    private var clicked: (pid: pid_t, point: CGPoint)?
    /// The wait after each typed character, in seconds.
    private let stroke: Double
    /// Whether long text goes in a few letters at a time, and the apps where that came out wrong.
    private let bunch: Bool
    private var single = Set<pid_t>(), bunched: pid_t?
    /// When the last shortcut or scroll will have been taken in, and more input may follow it.
    private var clear = 0.0
    /// Input is going out: what was read off the screen before it no longer counts.
    package var acted: ((_ next: Bool) -> Void)?
    package init(snap: Bool = false, cursor: Bool = true, brisk: Bool = true, keys: Double = 0.6, proofs: Bool = false, bunch: Bool = false) {
        self.bunch = bunch; self.snap = snap; self.cursor = cursor; self.proofs = proofs; pause = Pause(exact: brisk); stroke = keys / 1000
    }
    private func gap(_ seconds: Double) async throws {
        if pause.exact { clear = Marks.now + seconds } else { try await pause(seconds) }
    }
    private func cleared() async throws {
        try Task.checkCancellation()
        let remaining = clear - Marks.now
        if remaining > 0 { try await pause(remaining) }
    }
    /// Keeps a hover alive: pages hide what the cursor revealed when it stops moving.
    private var resting: Task<Void, Never>?
    package func rest() {
        opening = nil
        releaseInputs(); sleep(); resting?.cancel(); resting = nil; previewing = false; pointer.hide()
    }

    package func preview(_ point: CGPoint?) {
        guard cursor, !input.dragging else { return }
        if let point { pointer.show(at: point.whole) }
        else if previewing { pointer.hide() }
        previewing = point != nil
    }

    private var keyboard: pid_t? {
        if let aim = input.aim { return aim.pid }
        if let target, NSRunningApplication(processIdentifier: target)?.isTerminated == false { return target }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return front == getpid() ? nil : front
    }
    private func name(_ pid: pid_t) -> String { NSRunningApplication(processIdentifier: pid)?.localizedName ?? "the app" }
    /// What was under the point, in the app's own words, so the model knows what has already been clicked and does not repeat it.
    private func what(_ element: AXUIElement?) -> String {
        guard let element else { return "" }
        let label = ["AXTitle", "AXDescription", "AXPlaceholderValue"].lazy.map { Reach.text(element, $0) }.first { !$0.isEmpty } ?? ""
        let kind = Reach.text(element, "AXRoleDescription")
        let quoted = label.isEmpty ? "" : "“\(label.prefix(40))” "
        return quoted.isEmpty && kind.isEmpty ? "" : " on " + (quoted + kind).trimmingCharacters(in: .whitespaces)
    }

    private func find(_ point: CGPoint) throws -> (aim: Aim?, element: AXUIElement?, hosted: HostedControl?) {
        let element = Reach.meant(at: point)
        let hosted = element.flatMap(HostedControl.init)
        let aim = Reach.aim(at: point, element: hosted?.window ?? element)
        guard aim != nil || element != nil else { throw Issue("nothing is there to act on") }
        if let aim { lastAim = aim }
        target = hosted?.pid ?? aim?.pid ?? element.map(Reach.owner)
        if !previewing || pointer.position != point { pointer.show(at: point) }
        previewing = false
        return (aim, element, hosted)
    }
    /// System chrome and menus take an accessibility press; ordinary app content takes posted events.
    private func pressable(_ element: AXUIElement?, aim: Aim?) -> Bool {
        guard let element else { return false }
        let role = Reach.text(element, "AXRole")
        if role.hasPrefix("AXMenu") || role.hasPrefix("AXDock") { return true }
        guard let aim else { return true }
        return NSRunningApplication(processIdentifier: aim.pid)?.activationPolicy != .regular
    }

    /// One character at a time, each with the spaces behind it. macOS can take a space sent alone for the second of two and type a full stop,
    /// and of two events in a row that begin with a space it holds the second back while the letters after it go in: “a safeguard” came out as “aafeguard”.
    nonisolated static func pieces(_ text: String) -> [String] {
        var pieces = [String](), spaces = ""
        for character in text {
            let lone = character == "\n" || character == "\t"
            if character == " " {
                if let last = pieces.last, last != "\n", last != "\t" { pieces[pieces.count - 1] += " " } else { spaces += " " }
                continue
            }
            if lone, !spaces.isEmpty { pieces.append(spaces); spaces = "" }
            pieces.append(spaces + String(character)); spaces = ""
        }
        if !spaces.isEmpty { pieces.append(spaces) }
        return pieces
    }
    /// What of a fragment can go in now. One that ends on a space and a letter waits for the next, which may begin with a space too.
    nonisolated static func ready(_ text: String) -> (now: String, later: String) {
        guard let last = pieces(text).last, last.hasPrefix(" ") else { return (text, "") }
        return (String(text.dropLast(last.count)), last)
    }

    /// From the 41st letter on, a few at a time: a web page works on every keystroke, so a long message took seconds to land.
    nonisolated static func bunches(_ pieces: [String], typed: Int) -> [String] {
        var bunches = [String](), count = typed
        for piece in pieces {
            let lone = piece == "\n" || piece == "\t"
            // One that begins with a space stays short, so that the next to begin with one never comes straight after it.
            if !lone, count >= 40, let last = bunches.last, last != "\n", last != "\t", !last.hasPrefix(" "), last.utf16.count + piece.utf16.count <= 16 {
                bunches[bunches.count - 1] += piece
            } else { bunches.append(piece) }
            count += piece.count
        }
        return bunches
    }

    package func typist() throws -> TypeText {
        guard let pid = keyboard, let app = NSRunningApplication(processIdentifier: pid) else { throw Issue("no app to type into") }
        resting?.cancel(); resting = nil; sleeping?.cancel()
        target = pid
        let receipt = "typed into \(name(pid))"
        let editor = input.aim == nil ? HostedControl.editor(in: pid) : nil
        let input = self.input, token = input.epoch, pause = self.pause, stroke = self.stroke
        var begun = false, count = 0
        proof = nil; bunched = nil
        return { [weak self] text in
            try input.check(token)
            try await self?.cleared()
            // Only now has a shortcut before it, such as select all, moved the caret.
            if !begun, let self, proofs { proof = prove(pid, clicked?.pid == pid ? clicked?.point : nil) }
            begun = true
            self?.acted?(true)
            defer { self?.acted?(false) }
            guard !app.isTerminated else { throw Issue("the app being typed into closed") }
            if let editor {
                guard editor.attr(kAXFocusedAttribute) == true,
                      AXUIElementSetAttributeValue(editor, kAXSelectedTextAttribute as CFString, text as CFString) == .success else {
                    throw Issue("the focused field did not take the text")
                }
                return receipt
            }
            var pieces = Self.pieces(text)
            // Only where it can be read back, so that an app which takes one letter of each few is found out.
            if let self, bunch, proof != nil, !single.contains(pid) {
                let whole = pieces.count
                pieces = Self.bunches(pieces, typed: count)
                if pieces.count < whole { bunched = pid }
            }
            count += text.count
            for piece in pieces {
                try input.check(token)
                if piece == "\n" { try Reach.key(36, input.flags, to: pid, window: input.aim?.window) }
                else if piece == "\t" { try Reach.key(48, input.flags, to: pid, window: input.aim?.window) }
                else { try Reach.key(0, input.flags, text: piece, to: pid, window: input.aim?.window) }
                try await pause(stroke)
            }
            return receipt
        }
    }

    package func misread(_ text: String) async -> String? {
        defer { proof = nil; bunched = nil }
        guard let reads = await proof?.differs(from: text) else { return nil }
        if let bunched { single.insert(bunched) }
        return reads
    }

    package func perform(_ move: Move) async throws -> String {
        try Task.checkCancellation()
        let token = input.epoch
        if case .wait = move {} else {
            try await cleared()
            acted?(true)
        }
        defer { acted?(false) }
        do { return try await deliver(move) }
        catch { if token == input.epoch { releaseInputs() }; throw error }
    }
    private func deliver(_ move: Move) async throws -> String {
        if case .wait = move {} else { resting?.cancel(); resting = nil; sleeping?.cancel() }
        if let aim = input.aim {
            target = aim.pid
            try input.begin(aim)
            switch move {
            case .hover(let point) where input.dragging: try await input.path([point]); return "dragged"
            case .click(let at, let right, let count): return try await gesture([at.whole], right: right, count: count)
            case .scroll(let at, let dx, let dy): return try scroll(at.whole, dx: dx, dy: dy, modifiers: [])
            case .openURL, .openApp: releaseInputs()
            case .hover(let at) where !aim.bounds.contains(at), .glide(let at, _, _) where !aim.bounds.contains(at): throw Issue("Outside held window")
            default: break
            }
        }
        let token = input.epoch
        switch move {
        case .hover(let raw): return try await hover(raw, token: token)
        case .click(let raw, let right, let count): return try await click(raw, right: right, count: count)
        case .drag(let start, let finish): return try await gesture([start.whole, finish.whole])
        case .type(let text): return try await typist()(text)
        case .key(let keys): return try await press(keys)
        case .scroll(let raw, let dx, let dy): return try await notch(raw, dx: dx, dy: dy, token: token)
        case .glide(let raw, let dx, let dy): return try await glide(raw, dx: dx, dy: dy, token: token)
        case .openURL(let url): return try await visit(url, token: token)
        case .openApp(let name): return try await openApp(name, token: token)
        case .wait(let seconds):
            try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            return "waited"
        case .seek, .read: throw Issue("reading the screen while scrolling is not available; scroll and note what you see yourself")
        case .tool(let call):
            if call.name == .inspect { return try inspect(call.arguments.string("op")) }
            return try await advanced(call)
        case .ink: throw Issue("Annotations belong to the screen overlay")
        case .note: return "noted"
        case .remember, .recall, .resume: throw Issue("Memory belongs to the current session")
        case .unread: throw Issue("that is not a whole command")
        case .confirm, .done: return "done"
        }
    }

    private func hover(_ raw: CGPoint, token: Int) async throws -> String {
        let point = raw.whole
        let (found, element, _) = try find(point)
        guard let aim = found else { throw Issue("its own cursor cannot hover there") }
        if input.aim != nil { try input.begin(aim) } else if !pressable(element, aim: aim) { try await wake(aim, at: point, hovering: true) }
        // Arrive with a little movement: pages react to the cursor moving, not to where it sits.
        for offset in [6, 3, 1, 0] {
            guard Reach.mouse(.mouseMoved, CGPoint(x: point.x - CGFloat(offset), y: point.y), to: aim, flags: input.flags) else {
                throw Issue("its own cursor is unavailable on this macOS")
            }
            try await pause(0.012)
            try input.check(token)
        }
        if input.aim != nil { return "hovering" }
        resting = Task { [weak self] in
            var nudge: CGFloat = 1
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let self else { return }
                _ = Reach.mouse(.mouseMoved, CGPoint(x: point.x + nudge, y: point.y), to: aim)
                if !self.previewing { self.pointer.show(at: point) }
                nudge = -nudge
            }
        }
        // macOS asks where the real cursor is before it tells anything that one is over it, and that cursor is never moved.
        let real = CGEvent(source: nil).flatMap { WindowKey.hit(at: $0.location) }
        return "hovering\(what(element)) in \(name(aim.pid))"
            + (real.map(Int64.init) == aim.window ? "" : "; the owner's own cursor is not on that window, so macOS may show nothing for this: if nothing new shows, click instead")
    }

    private func click(_ raw: CGPoint, right: Bool, count: Int) async throws -> String {
        var point = raw.whole, shifted = ""
        if snap, let better = Snap.nearby(point) {
            shifted = " (the point given, \(Int(point.x)),\(Int(point.y)), was on nothing; moved \(Int(hypot(better.x - point.x, better.y - point.y))) points onto the one control beside it)"
            point = better
        }
        let (aim, element, hosted) = try find(point)
        if let hosted {
            let destination = "\(what(element)) in \(name(hosted.pid))"
            if let delivery = try hosted.click(right: right, count: count) {
                pointer.press(); pointer.release()
                target = hosted.pid
                let gesture = right ? "right-click" : count == 2 ? "double-click" : "click"
                let check = delivery == .unconfirmed ? "; no reply from the control, check the next picture" : ""
                return "sent a \(gesture)" + destination + shifted + check
            }
        }
        if pressable(element, aim: aim), let element {
            let action = right ? "AXShowMenu" : "AXPress"
            if let taker = Reach.taker(of: action, at: point, from: element) {
                let before = right ? nil : Reach.isOn(taker), result = AXUIElementPerformAction(taker, action as CFString)
                // A lost reply does not mean nothing happened. A click sent after it could undo the press.
                if [.success, .cannotComplete, .attributeUnsupported].contains(result) {
                    pointer.press(); pointer.release()
                    target = Reach.owner(taker)
                    var after = before == nil ? nil : Reach.isOn(taker)
                    for _ in 0..<4 where before != nil && after == before {
                        try await pause(0.04)
                        after = Reach.isOn(taker)
                    }
                    return "pressed\(what(taker)) in \(name(Reach.owner(taker)))" + shifted + Reach.change(from: before, to: after)
                        + (result == .success ? "" : "; no reply from the control, check the next picture")
                }
            }
        }
        guard let aim else { throw Issue("its own cursor cannot reach that, so nothing was clicked") }
        let place = what(element), before = proofs && !right && count == 1 ? Reach.choice(element) : nil
        _ = try await gesture([point], right: right, count: count, target: aim)
        clicked = (aim.pid, point)
        guard let before else { return "clicked\(place) in \(name(aim.pid))" + shifted }
        // The app takes the click in its own time. A page that is replaced by it has nothing left to read.
        var after = before.row ? before.part.attr(kAXSelectedAttribute) as Bool? : Reach.isOn(before.part)
        for _ in 0..<5 where after == before.on && !(before.row && before.on) {
            try await pause(0.03)
            after = before.row ? before.part.attr(kAXSelectedAttribute) as Bool? : Reach.isOn(before.part)
        }
        return "clicked\(place) in \(name(aim.pid))" + shifted + Reach.change(from: before.on, to: after, row: before.row, picks: before.picks)
    }

    private func press(_ keys: String) async throws -> String {
        guard let combo = KeyCombo(keys) else { throw Issue("unknown key “\(keys)”") }
        guard let pid = keyboard else { throw Issue("no app to send the key to") }
        target = pid
        if input.aim == nil, combo == KeyCombo("select_all"), let editor = HostedControl.editor(in: pid) {
            try HostedControl.selectAll(in: editor)
            return "selected the text in \(name(pid))"
        }
        let background = !combo.flags.isEmpty && NSWorkspace.shared.frontmostApplication?.processIdentifier != pid
        try Reach.key(combo.code, combo.flags.union(input.flags), to: pid, window: input.aim?.window)
        // A shortcut needs a moment to be taken in: a character typed in the same instant can be lost or read as part of it.
        if !combo.flags.isEmpty { try await gap(0.04) }
        return "sent to \(name(pid))" + (background ? " in the background; check the next picture because the app may ignore shortcuts there" : "")
    }

    private func notch(_ raw: CGPoint, dx: Int, dy: Int, token: Int) async throws -> String {
        let point = raw.whole
        let (found, _, hosted) = try find(point)
        guard let aim = found else { throw Issue("its own cursor cannot scroll that") }
        let x = Int32(-dx.signum() * Move.pointsPerNotch), y = Int32(-dy.signum() * Move.pointsPerNotch)
        let ticks = max(min(max(abs(dx), abs(dy)), 30), 1)
        if try hosted?.scroll(dx: -Int(x) * ticks, dy: -Int(y) * ticks) == true {
            target = aim.pid
            return "scrolled in \(name(aim.pid))"
        }
        for tick in 1...ticks {
            guard Reach.wheel(point, to: aim, dx: x, dy: y) else { throw Issue("its own cursor is unavailable on this macOS") }
            if tick < ticks { try await pause(0.008) } else { try await gap(0.008) }
            try input.check(token)
        }
        return "scrolled in \(name(aim.pid))"
    }

    /// Fast at first and slowing down, like a flick: what they asked to see comes at once, and it still glides to its place.
    nonisolated static func moves(dx: Int, dy: Int) -> [(dx: Int, dy: Int)] {
        let count = max(1, min(60, max(abs(dx), abs(dy)) / 96))
        func gone(_ far: Int, _ index: Int) -> Int { far - far * (count - index) * (count - index) / (count * count) }
        return (1...count).map { (gone(dx, $0) - gone(dx, $0 - 1), gone(dy, $0) - gone(dy, $0 - 1)) }
    }
    private func glide(_ raw: CGPoint, dx: Int, dy: Int, token: Int) async throws -> String {
        let point = raw.whole
        let (found, _, hosted) = try find(point)
        guard let aim = found else { throw Issue("its own cursor cannot scroll that") }
        if input.aim != nil { try input.begin(aim) }
        if input.aim == nil, try hosted?.scroll(dx: dx, dy: dy) == true {
            target = aim.pid
            return "scrolled in \(name(aim.pid))"
        }
        // The whole distance in small moves, the way a trackpad sends it, so the app scrolls exactly that far.
        let moves = Self.moves(dx: dx, dy: dy)
        for (index, move) in moves.enumerated() {
            guard Reach.wheel(point, to: aim, dx: Int32(-move.dx), dy: Int32(-move.dy), flags: input.flags) else { throw Issue("its own cursor is unavailable on this macOS") }
            if index < moves.count - 1 { try await pause(0.006) } else { try await gap(0.006) }
            try input.check(token)
        }
        return "scrolled in \(name(aim.pid))"
    }

    private func visit(_ url: URL, token: Int) async throws -> String {
        target = nil
        if let app = NSWorkspace.shared.urlForApplication(toOpen: url) { opening = { $0.bundleURL == app } }
        defer { if token == input.epoch { opening = nil } }
        guard let taker = try? await Self.open(address: url) else { throw Issue("could not open “\(url.absoluteString.prefix(80))”") }
        try input.check(token)
        target = taker
        return "opened"
    }

    private func openApp(_ name: String, token: Int) async throws -> String {
        let apps = InstalledApp.catalog
        target = nil
        func launch(_ app: InstalledApp) async throws -> String {
            opening = { $0.bundleURL == app.url }
            let pid = try await Self.open(app.url)
            try input.check(token)
            target = pid
            return "opened \(app.name)"
        }
        defer { if token == input.epoch { opening = nil } }
        if let exact = apps.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return try await launch(exact) }
        opening = { $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame }
        let launched = await Self.launch(name)
        try input.check(token)
        if launched { destinationPID = target; return "opened" }
        // A short spoken name such as “Chrome” for “Google Chrome”.
        guard let close = apps.filter({ $0.name.localizedCaseInsensitiveContains(name) }).min(by: { $0.name.count < $1.name.count }) else {
            throw Issue("no app named “\(name)”. Installed: “" + apps.map(\.name).prefix(150).joined(separator: ", ") + "”")
        }
        return try await launch(close)
    }

    private static func launch(_ name: String) async -> Bool {
        await withCheckedContinuation { done in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", name]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { done.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch { done.resume(returning: false) }
        }
    }

    private nonisolated static func open(_ app: URL) async throws -> pid_t {
        try await NSWorkspace.shared.openApplication(at: app, configuration: .init()).processIdentifier
    }
    private nonisolated static func open(address: URL) async throws -> pid_t {
        try await NSWorkspace.shared.open(address, configuration: .init()).processIdentifier
    }
}

extension CGPoint {
    var whole: CGPoint { CGPoint(x: x.rounded(), y: y.rounded()) }
}

extension Hands {
    private func destination(_ point: CGPoint) throws -> Aim {
        if let held = input.aim {
            guard held.bounds.contains(point) else { throw Issue("Outside the held window") }
            pointer.show(at: point)
            return held
        }
        guard let aim = try find(point).aim else { throw Issue("No window at that point") }
        return aim
    }
    private func inspect(_ op: String) throws -> String {
        guard let pid = keyboard, target == nil || target == pid else { throw Issue("Keyboard target unavailable") }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let field: AXUIElement = app.attr(kAXFocusedUIElementAttribute) else { throw Issue("No accessible focused control") }
        if op == "selection" {
            guard let text: String = field.attr(kAXSelectedTextAttribute) else { throw Issue("Selection unavailable") }
            return text.isEmpty ? "No selection" : text
        }
        guard op == "focus" else { throw Issue("Use selection or focus") }
        var details = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXValueAttribute].compactMap { key -> String? in
            let text = Reach.text(field, key)
            return text.isEmpty ? nil : key + ": " + text.clipped(512)
        }
        if let enabled: Bool = field.attr(kAXEnabledAttribute) { details.append(enabled ? "enabled" : "disabled") }
        if let bounds = field.bounds { details.append("Mac points: " + NSStringFromRect(bounds)) }
        guard !details.isEmpty else { throw Issue("Focused control details unavailable") }
        return details.joined(separator: "; ")
    }
    private func advanced(_ call: ToolCall) async throws -> String {
        let args = call.arguments, op = try args.string("op")
        let modifiers = try KeyCombo.flags(args["modifiers"] == nil ? "" : args.string("modifiers"))
        let button = try args["button"] == nil ? "left" : args.string("button")
        if op == "click", button == "middle" {
            let point = try call.point(args["at"]).whole
            let aim = try destination(point)
            target = aim.pid
            let flags = input.flags.union(modifiers)
            if input.aim == nil { try await wake(aim, at: point) }
            guard Reach.mouse(.otherMouseDown, point, to: aim, flags: flags) else { throw Issue("Middle button down failed") }
            pointer.press(); pointer.release()
            guard Reach.mouse(.otherMouseUp, point, to: aim, flags: flags) else { throw Issue("Middle button up failed") }
            return "middle-clicked in " + name(aim.pid)
        }
        guard button == "left" || button == "right" else { throw Issue("Unknown button") }
        let right = button == "right"
        switch op {
        case "volume": return try OutputVolume.apply(args.string("change"))
        case "release": releaseInputs(); guard input.reason.isEmpty else { throw Issue(input.reason) }
        case "keydown", "keyup":
            guard let pid = keyboard, let aim = input.aim ?? (lastAim?.pid == pid ? lastAim : nil) ?? Aim.window(pid) else { throw Issue("No keyboard target window") }
            target = pid
            try input.begin(aim)
            try input.key(args.string("key"), down: op == "keydown")
        case "up": try input.up(right)
        case "move", "drag":
            guard let raw = args["path"] as? [Any], (1...1024).contains(raw.count) else { throw Issue("Expected a path of 1–1024 points") }
            let path = try raw.map { try call.point($0).whole }
            if op == "move" { try await input.path(path) }
            else {
                guard path.count > 1 else { throw Issue("Drag needs at least two points") }
                return try await gesture(path, right: right, modifiers: modifiers)
            }
        case "click", "long", "down", "scroll":
            let point = try call.point(args["at"]).whole
            if op == "scroll" { return try scroll(point, dx: args.integer("dx", default: 0), dy: args.integer("dy", default: 0), modifiers: modifiers) }
            let ms = op == "long" ? try args.integer("ms") : 30
            guard (1...15_000).contains(ms) else { throw Issue("Use 1–15000 milliseconds") }
            return try await gesture([point], right: right, modifiers: modifiers, duration: op == "down" ? nil : ms)
        default: throw Issue("Unknown input operation")
        }
        return input.status.isEmpty ? "released" : input.status
    }
    private func gesture(_ path: [CGPoint], right: Bool = false, count: Int = 1, modifiers: CGEventFlags = [],
                         duration: Int? = 30, target existing: Aim? = nil) async throws -> String {
        let point = path[0], token = input.epoch, aim = try existing ?? destination(point)
        target = aim.pid
        if !right, input.aim == nil { try await wake(aim, at: point) }
        guard Reach.mouse(.mouseMoved, point, to: aim, flags: input.flags.union(modifiers)) else { throw Issue("Could not reach the window") }
        // A plain click in the foreground already has an ordered event queue. Keep the delays for drags, holds and background windows.
        let quick = pause.exact && existing != nil && !right && count == 1 && NSWorkspace.shared.frontmostApplication?.processIdentifier == aim.pid
        if !quick { try await pause(path.count > 1 ? pointer.arrival : 0.02) }
        for click in 1...count {
            try input.check(token)
            try input.begin(aim)
            try input.down(point, right: right, modifiers: modifiers, count: click)
            guard let duration else { return input.status }
            if path.count > 1 { try await input.path(Array(path.dropFirst())) }
            if !quick { try await pause(Double(duration) / 1000) }
            try input.check(token)
            try input.up(right)
            if quick { try await gap(Double(duration) / 1000) }
            if click < count { try await pause(0.07) }
        }
        return "sent gesture to " + name(aim.pid)
    }
    private func scroll(_ point: CGPoint, dx: Int, dy: Int, modifiers: CGEventFlags) throws -> String {
        guard (-30...30).contains(dx), (-30...30).contains(dy) else { throw Issue("Scroll up to 30 notches") }
        let aim = try destination(point)
        target = aim.pid
        try input.post(.wheel(point, Int32(-dx * Move.pointsPerNotch), Int32(-dy * Move.pointsPerNotch)), aim, input.flags.union(modifiers))
        return "scrolled in " + name(aim.pid)
    }
}
