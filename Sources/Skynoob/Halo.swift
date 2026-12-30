import Agent
import AppKit
import QuartzCore

@MainActor final class MicPanel: NSPanel {
    private let button = NimbusOrb()
    private let bar = NimbusBar()
    private let status = NimbusStatus()
    private let menuPanel = MicMenu()
    private var alerts = [HaloNotice]()
    private var held: HaloNotice?
    weak var owner: App?
    private var dragged: CGPoint?
    private var activity = MicMode.idle
    private var shown: MicMode?
    private var target: HaloLayout.Control?
    private var typing = false
    private var submittingScroll = false
    private var draft: DirectAgent.Draft?
    var fieldLabel: String { draft?.label ?? owner?.typeLabel ?? "Type a request" }
    var typeLabel: String { owner?.typeLabel ?? "Type a request" }
    func emptiedDraft() {
        draft = owner?.draft(draft?.action ?? .current)
        bar.updateLabel()
    }
    private var hovering = false
    private var hoverTask: Task<Void, Never>?
    private func cancelHover() { hoverTask?.cancel(); hoverTask = nil }
    private var transition: CADisplayLink?
    private var updateTransition: ((Double) -> Void)?
    override var canBecomeKey: Bool { typing }
    override var canBecomeMain: Bool { false }

    init(owner: App) {
        self.owner = owner
        let area = NSScreen.main?.visibleFrame ?? .zero
        let anchor = HaloLayout.home(in: area)
        super.init(contentRect: CGRect(origin: anchor, size: .zero), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Skynoob"
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isFloatingPanel = true; hidesOnDeactivate = false
        isOpaque = false; hasShadow = true; backgroundColor = .clear
        animationBehavior = .none
        let view = NSView()
        view.wantsLayer = true
        contentView = view
        for control in [bar, status, button] { view.addSubview(control) }
        view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        button.target = self; button.action = #selector(typeRequest)
        menuPanel.didHide = { [weak self] in self?.refresh() }
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(reposition), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private var area: CGRect { (screen ?? NSScreen.main)?.visibleFrame ?? frame }

    @objc private func reposition() {
        if menuPanel.isVisible { showMenu(menuPanel.page) } else { refresh() }
    }

    override func mouseEntered(with event: NSEvent) { previewOnHover() }
    override func mouseMoved(with event: NSEvent) { previewOnHover() }
    private func previewOnHover() {
        guard shown == .idle, hoverTask == nil else { return }
        hoverTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            guard let self else { return }
            self.hoverTask = nil
            guard self.shown == .idle, NSEvent.pressedMouseButtons == 0 else { return }
            // Don't open and immediately close when the pointer is on the ring beyond the field's height.
            let point = NSEvent.mouseLocation
            let editor = HaloLayout.control(.typing, at: CGPoint(x: self.frame.midX, y: self.frame.midY), in: self.area)
            guard self.frame.contains(point), editor.frame.contains(point) else { return }
            self.hovering = true; self.refresh()
        }
    }
    override func mouseExited(with event: NSEvent) {
        cancelHover()
        guard hovering else { return }
        hovering = false; refresh()
    }

    override func sendEvent(_ event: NSEvent) {
        if MicMenuGesture.opens(event.type, modifiers: event.modifierFlags, menuVisible: menuPanel.isVisible) {
            showMenu(); return
        }
        if event.type == .leftMouseDown {
            cancelHover()
            if let hit = contentView?.hitTest(event.locationInWindow), !(hit is NSButton), !typing {
                trackPress(); return
            }
        }
        super.sendEvent(event)
    }

    func trackPress() {
        finishTransition()
        let start = NSEvent.mouseLocation, origin = frame.origin
        var moving = false
        while let next = nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                if !moving { typeRequest() }
                break
            }
            let point = NSEvent.mouseLocation, dx = point.x - start.x, dy = point.y - start.y
            guard moving || hypot(dx, dy) >= 4 else { continue }
            moving = true
            move(to: CGPoint(x: origin.x + dx, y: origin.y + dy), on: NSScreen.screens.first { $0.frame.contains(point) })
        }
    }

    func move(to origin: CGPoint, on display: NSScreen?) {
        let safe = HaloLayout.clamp(CGRect(origin: origin, size: frame.size), to: display?.visibleFrame ?? area)
        let head = shown?.composer == true ? bar.frame : button.frame
        dragged = CGPoint(x: safe.midX, y: safe.minY + head.midY)
        if frame.origin != safe.origin { setFrameOrigin(safe.origin) }
        if let mode = shown, let dragged { target = HaloLayout.control(mode, at: dragged, in: display?.visibleFrame ?? area) }
        positionNotices(animated: false)
    }

    func showMenu(_ page: MicPage = .main) {
        guard let owner else { return }
        cancelHover(); hovering = false
        blur()
        display(.menu)
        menuPanel.show(page, for: owner, near: frame, in: area, avoiding: alerts.map(\.frame))
    }

    func dismissMenu() { menuPanel.hide() }

    /// Rests the control somewhere other than under the menu bar; nil puts it back. The setup uses this for its practice step.
    func rest(at center: CGPoint?) {
        dragged = center
        refresh()
    }
    /// The mark's square on screen while the control is resting as the mark alone.
    var markFrame: CGRect? {
        guard !button.isHidden, button.bounds.width > 0 else { return nil }
        return convertToScreen(button.convert(button.bounds, to: nil))
    }
    /// Comes into view where it already is, its mark in step with the one it takes over from, so nothing is seen to change.
    func arrive(after mark: OrbitMark?) {
        if let mark { button.follow(mark) }
        alphaValue = HaloInk.animate ? 0 : 1
        orderFrontRegardless()
        guard HaloInk.animate else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            animator().alphaValue = 1
        }
    }

    func render(_ mode: MicMode, hearing: Hearing? = nil) {
        activity = mode
        button.hearing = hearing
        if mode != .idle { hovering = false; cancelHover() }
        refresh()
    }

    private func refresh() {
        guard !submittingScroll else { return }
        let mode = activity.presented(editing: typing, hovering: hovering, warning: alerts.contains { $0.warning })
        display(menuPanel.isVisible ? .menu : mode)
    }

    private func display(_ mode: MicMode) {
        let visible = area
        let layout = HaloLayout.control(mode, at: dragged ?? HaloLayout.home(in: visible), in: visible)
        guard shown != mode || target != layout else {
            if mode.composer { bar.updateLabel() } else { button.updateLabel() }
            positionNotices(animated: true); return
        }
        let previous = shown, old = target
        finishTransition()
        shown = mode; target = layout
        if mode.composer { bar.configure(mode, size: layout.field.size) }
        if let previous, let old, previous.composer != mode.composer, mode != .menu, previous != .menu, HaloInk.animate, isVisible {
            morph(from: old, to: layout, mode: mode)
        } else {
            settle(mode, layout, reveal: old?.pill.isEmpty == true)
        }
        positionNotices(animated: previous != mode)
    }

    private func settle(_ mode: MicMode, _ layout: HaloLayout.Control, reveal: Bool) {
        if frame != layout.frame { setFrame(layout.frame, display: false) }
        bar.isHidden = !mode.composer; button.isHidden = mode.composer
        if mode.composer {
            bar.frame = layout.field; bar.root.frame = bar.bounds
            bar.alphaValue = 1; bar.root.alphaValue = 1
            button.show(mode, in: .zero)
        } else {
            button.show(mode, in: layout.orb); button.alphaValue = 1
        }
        status.show(mode, in: layout.pill, animated: reveal)
        // The mark stands on its own: a window shadow shows through its glow as a dark disc with a bright edge.
        hasShadow = mode.composer
        invalidateShadow()
    }

    // Use the union only during the handoff so neither the lens nor the expanding glass gets clipped.
    private func morph(from old: HaloLayout.Control, to next: HaloLayout.Control, mode: MicMode) {
        let wide = mode.composer ? next : old, compact = mode.composer ? old : next
        let stage = wide.frame.union(compact.frame)
        let field = wide.field.offsetBy(dx: wide.frame.minX - stage.minX, dy: wide.frame.minY - stage.minY)
        let orb = compact.orb.offsetBy(dx: compact.frame.minX - stage.minX, dy: compact.frame.minY - stage.minY)
        setFrame(stage, display: false)
        bar.isHidden = false; button.isHidden = false
        if mode.composer { button.frame = orb } else { button.show(mode, in: orb) }
        let pill = next.pill.offsetBy(dx: next.frame.minX - stage.minX, dy: next.frame.minY - stage.minY)
        status.show(mode, in: pill, animated: true)
        let start = CACurrentMediaTime()
        updateTransition = { [weak self] time in
            guard let self else { return }
            let t = min(1, max(0, (time - start) / 0.28))
            let fraction = mode.composer ? t : 1 - t
            let mix = fraction * fraction * (3 - 2 * fraction)
            let width = field.height + (field.width - field.height) * mix
            let x = orb.midX + (field.midX - orb.midX) * mix
            let y = orb.midY + (field.midY - orb.midY) * mix
            self.bar.frame = CGRect(x: x - width / 2, y: y - field.height / 2, width: width, height: field.height)
            self.bar.root.frame = self.bar.bounds
            self.bar.alphaValue = min(1, mix * 3)
            self.bar.root.alphaValue = max(0, (mix - 0.6) / 0.4)
            self.button.alphaValue = max(0, 1 - 2 * mix)
            self.button.fold(mix)
            if t == 1 { self.finishTransition() }
        }
        updateTransition?(start)
        transition = contentView?.displayLink(target: self, selector: #selector(advance(_:)))
        transition?.add(to: .main, forMode: .common)
    }
    @objc private func advance(_ link: CADisplayLink) { updateTransition?(link.targetTimestamp) }
    private func finishTransition() {
        guard let transition, let shown, let target else { return }
        transition.invalidate(); self.transition = nil; updateTransition = nil
        settle(shown, target, reveal: false)
    }

    @objc private func typeRequest() { owner?.typeRequest() }
    func beginTyping(busy: Bool, draft: DirectAgent.Draft) {
        if bar.field.stringValue.isEmpty || draft.action != .current { self.draft = draft }
        guard !typing else { refresh(); return }
        cancelHover(); hovering = false
        typing = true
        activity = owner?.questioning == true ? .reply : busy ? .typedWork : .idle
        refresh()
        makeKeyAndOrderFront(nil)
        makeFirstResponder(bar.field)
        bar.focused = isKeyWindow
    }
    private func blur() {
        guard typing else { return }
        typing = false; bar.focused = false
        makeFirstResponder(nil)
        if isKeyWindow { orderOut(nil); orderFrontRegardless() }
    }
    func endTyping() {
        cancelHover(); hovering = false
        blur(); draft = nil; bar.clear(); refresh()
    }
    override func resignKey() {
        super.resignKey()
        if typing { blur(); refresh() }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if typing, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, let editor = bar.field.currentEditor() {
            switch event.charactersIgnoringModifiers {
            case "a": editor.selectAll(nil)
            case "c": editor.copy(nil)
            case "x": editor.cut(nil)
            case "v": editor.paste(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    func halt() { owner?.stop() }
    func switchToVoice() {
        blur(); hovering = false
        owner?.listen()
        refresh()
    }
    func submit(_ text: String) {
        guard let owner, let draft else { return }
        // A wheel event needs no keyboard focus. Draw the latest status once, after returning the keys.
        submittingScroll = draft.startsScroll(text)
        defer { if submittingScroll { submittingScroll = false; refresh() } }
        guard owner.submit(text, for: draft) else { return }
        blur(); self.draft = nil; bar.clear()
        if !submittingScroll { render(owner.questioning ? .reply : .typedWork) }
    }

    /// `pending` is for something still going on: the next notice takes its place.
    func notice(_ text: String, detail: String = "", warning: Bool = true, pending: Bool = false, fix: MicPage? = nil) {
        show(text, detail: detail, warning: warning && !pending, pending: pending, action: fix.map { NoticeAction($0) })
    }
    /// A failure: what happened, what to do about it, and the one place to do it.
    func notice(_ issue: Issue) { show(issue.title, detail: issue.detail, warning: true, action: NoticeAction(issue.fix)) }
    /// Where the control and its notices sit, for checking that none covers another or leaves the screen.
    var noticeFrames: String {
        let all = [target?.frame ?? frame] + alerts.map(\.frame)
        let clash = all.indices.contains { i in all.indices.contains { j in j > i && all[i].intersects(all[j]) } }
        let places = all.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }.joined(separator: " | ")
        let display = (screen ?? NSScreen.main)?.frame ?? .zero
        return "notices \(alerts.count): \(places) · overlap \(clash) · on screen \(alerts.allSatisfy { area.contains($0.frame) }) · display \(Int(display.width))x\(Int(display.height))"
    }
    /// Something that is still wrong: it stays up until `text` is nil. Closed by hand, it does not come back for the same trouble.
    func hold(_ text: String?, detail: String = "") {
        guard text != held?.says else { return }
        if let held, alerts.contains(where: { $0 === held }) { dismiss(held) }
        held = text.map { show($0, detail: detail, warning: true, stays: true, action: nil) }
    }
    @discardableResult
    private func show(_ text: String, detail: String, warning: Bool, pending: Bool = false, stays: Bool = false, action: NoticeAction?) -> HaloNotice {
        // The same notice again takes the place of the one showing instead of stacking under it.
        for old in alerts where old.says == text || old.pending { old.hide() }
        alerts.removeAll { $0.says == text || $0.pending }
        if alerts.count == 2 { alerts.removeFirst().hide() }
        let pill = HaloNotice(text, detail: detail, warning: warning, pending: pending, stays: stays, action: action, panel: self)
        alerts.append(pill)
        refresh()
        pill.appear()
        if menuPanel.isVisible { showMenu(menuPanel.page) }
        return pill
    }

    func dismiss(_ pill: HaloNotice) {
        alerts.removeAll { $0 === pill }
        pill.hide()
        refresh()
    }

    private func positionNotices(animated: Bool) {
        guard !alerts.isEmpty else { return }
        let sizes = alerts.map { $0.measure(maxWidth: min(area.width - 24, 392)) }
        let stack = CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.reduce(0) { $0 + $1.height } + CGFloat(alerts.count - 1) * 8)
        let anchor = target?.frame ?? frame
        let place = HaloLayout.place(stack, near: anchor, in: area, prefer: .above)
        var y = place.frame.minY
        for i in alerts.indices.reversed() {
            let size = sizes[i]
            let next = CGRect(x: anchor.midX - size.width / 2, y: y, width: size.width, height: size.height)
            alerts[i].move(to: HaloLayout.clamp(next, to: place.frame), animated: animated)
            y += size.height + 8
        }
    }
}

@MainActor enum HaloSound {
    private static let up = make(true), down = make(false)
    static var enabled: Bool {
        get { !UserDefaults.standard.bool(forKey: "muteHalo") }
        set { UserDefaults.standard.set(!newValue, forKey: "muteHalo") }
    }
    static func play(_ on: Bool) {
        guard enabled else { return }
        let sound = on ? up : down
        sound?.stop(); sound?.play()
    }

    // Short mono PCM chimes, synthesized once so the app needs no sound files.
    private static func make(_ on: Bool) -> NSSound? {
        let rate = 44100, count = rate / 3
        var data = Data()
        func put<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8); put(UInt32(36 + 2*count)); data.append(contentsOf: "WAVEfmt ".utf8)
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(rate)); put(UInt32(2*rate)); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: "data".utf8); put(UInt32(count*2))
        func tone(_ t: Double, _ hz: Double, _ level: Double, _ duration: Double) -> Double {
            guard t > 0, t < duration else { return 0 }
            return level * min(1, t/0.005) * exp(-7*t/duration) * sin(t * 2 * .pi * hz)
        }
        for i in 0..<count {
            let t = Double(i)/Double(rate), second = on ? 785.0 : 523.25
            let attack = tone(t, 205, 0.054, 0.065) + tone(t, on ? 523.25 : 785, 0.08, 0.145)
            let tail = tone(t-0.048, second, 0.067, on ? 0.28 : 0.18) + tone(t-0.048, second*2, 0.009, 0.15)
            put(Int16((attack + tail) * 32767))
        }
        return NSSound(data: data)
    }
}
