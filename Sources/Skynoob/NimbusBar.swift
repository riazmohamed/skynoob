import Agent
import AppKit
import QuartzCore

@MainActor enum HaloInk {
    // Applying alpha directly would freeze a system colour in the first appearance used.
    private static func tint(_ color: NSColor, _ alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { _ in color.withAlphaComponent(alpha) }
    }
    static let secondary = tint(.labelColor, 0.78)
    static let rim = tint(.labelColor, 0.16)
    static let wash = tint(.textBackgroundColor, 0.18)
    static let rule = NSColor.separatorColor
    static let hover = tint(.labelColor, 0.09)
    static let pressed = tint(.labelColor, 0.16)
    // Ember on either appearance: the bright gold on dark glass, the deep amber where the glass is light.
    static let accent: NSColor = {
        let bright = Nimbus.accent, deep = Nimbus.color(0x984a1a)
        return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? bright : deep }
    }()
    // What is written on Ember: night on the bright gold, frost on the deep amber.
    static let onAccent = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? Nimbus.night : Nimbus.frost }
    static let body = NSFont.systemFont(ofSize: 14)
    static let status = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let request = NSFont.systemFont(ofSize: 15)
    static let placeholder = NSFont.systemFont(ofSize: 15, weight: .medium)
    static var animate: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var solid: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
}

@MainActor class NimbusGlass: NSGlassEffectView {
    let root = NSView()
    var focused = false { didSet { if oldValue != focused { contrast() } } }
    init(radius: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        style = .regular
        cornerRadius = radius
        root.wantsLayer = true
        root.autoresizingMask = [.width, .height]
        root.layer?.cornerRadius = radius
        root.layer?.masksToBounds = true
        contentView = root
        contrast()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(contrast), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(contrast), name: NSColor.systemColorsDidChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        contrast()
    }

    @objc private func contrast() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let solid = HaloInk.solid
            root.layer?.backgroundColor = (solid ? NSColor.windowBackgroundColor : HaloInk.wash).cgColor
            root.layer?.borderColor = (focused ? HaloInk.accent : solid ? HaloInk.rule : HaloInk.rim).cgColor
            root.layer?.borderWidth = focused ? 3 : solid ? 1 : 0.5
        }
    }

    func reveal(_ distance: CGFloat) {
        guard HaloInk.animate else { return }
        let motion = CABasicAnimation(keyPath: "transform.translation.y")
        motion.fromValue = distance; motion.toValue = 0
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0; opacity.toValue = 1
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.90; scale.toValue = 1
        let group = CAAnimationGroup()
        group.animations = [motion, opacity, scale]; group.duration = 0.28
        group.timingFunction = .init(controlPoints: 0.22, 1, 0.3, 1)
        layer?.add(group, forKey: "reveal")
    }
}

@MainActor private final class BarButton: NSButton {
    private let stop: Bool
    private var inside = false
    private var hover: NSTrackingArea?
    init(_ label: String, symbol: String? = nil, stop: Bool = false) {
        self.stop = stop
        super.init(frame: .zero)
        isBordered = false; title = ""
        setAccessibilityLabel(label); toolTip = label
        if let symbol {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?.withSymbolConfiguration(config)
            imagePosition = .imageOnly; contentTintColor = .labelColor
        }
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hover { removeTrackingArea(hover) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); hover = area
    }
    override func mouseEntered(with event: NSEvent) { inside = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { inside = false; needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        if stop {
            let circle = bounds.insetBy(dx: 4, dy: 4)
            let path = NSBezierPath(ovalIn: circle)
            let inset = circle.width * 0.31
            path.append(NSBezierPath(roundedRect: circle.insetBy(dx: inset, dy: inset), xRadius: 2, yRadius: 2))
            path.windingRule = .evenOdd
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.65 : 1).setFill()
            path.fill()
        } else {
            if isEnabled && (inside || isHighlighted) {
                (isHighlighted ? HaloInk.pressed : HaloInk.hover).setFill()
                NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
            }
            super.draw(dirtyRect)
        }
    }
}

@MainActor final class NimbusStatus: NimbusGlass {
    private let label = NSTextField(labelWithString: "")
    private let stop = BarButton("Stop", stop: true)
    private let progress = NSProgressIndicator()
    init() {
        super.init(radius: 15)
        label.font = HaloInk.status; label.textColor = .labelColor; label.alignment = .center
        stop.target = self; stop.action = #selector(halt)
        progress.style = .spinning; progress.controlSize = .small
        for view in [label, stop, progress] { root.addSubview(view) }
    }
    required init?(coder: NSCoder) { nil }

    func show(_ mode: MicMode, in rect: CGRect, animated: Bool) {
        isHidden = rect.isEmpty
        if mode != .typedWork { progress.stopAnimation(nil) }
        guard !isHidden else { return }
        frame = rect; root.frame = bounds
        let typed = mode == .typedWork
        let spinning = typed && HaloInk.animate
        stop.isHidden = typed; progress.isHidden = !spinning
        label.stringValue = mode == .listening ? "Listening" : mode == .starting ? "Starting" : "Working"
        let left: CGFloat = spinning ? 28 : 10
        label.frame = CGRect(x: left, y: 7, width: rect.width - left - (typed ? 10 : 30), height: 17)
        if spinning {
            progress.frame = CGRect(x: 11, y: 8, width: 14, height: 14)
            progress.startAnimation(nil)
        } else if !typed {
            stop.frame = CGRect(x: rect.width - 30, y: 2, width: 26, height: 26)
            stop.setAccessibilityLabel(mode == .listening ? "Stop listening" : "Stop")
        }
        if animated { reveal(5) }
    }
    @objc private func halt() { (window as? MicPanel)?.halt() }
}

@MainActor final class NimbusBar: NimbusGlass, NSTextFieldDelegate {
    let field = NSTextField()
    private let stop = BarButton("Stop", stop: true)
    private let options = BarButton("Skynoob menu", symbol: "ellipsis.circle")
    private let voice = BarButton("Start listening", symbol: "mic")
    private let send = BarButton("Send request", symbol: "arrow.up.circle.fill")
    private var panel: MicPanel? { window as? MicPanel }
    private var mode = MicMode.typing
    private var request: String { field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    init() {
        super.init(radius: 21)
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = HaloInk.request; field.textColor = .labelColor; field.usesSingleLineMode = true
        field.setAccessibilityLabel("Ask Skynoob")
        field.delegate = self
        for view in [field, options, voice, send, stop] { root.addSubview(view) }
        for button in [options, voice, send, stop] { button.target = self }
        options.action = #selector(showOptions)
        stop.action = #selector(halt); voice.action = #selector(switchToVoice); send.action = #selector(submit)
    }
    required init?(coder: NSCoder) { nil }

    func configure(_ state: MicMode, size: CGSize) {
        mode = state
        root.frame = CGRect(origin: .zero, size: size)
        updateLabel()
        updateButtons()
    }
    func updateLabel() {
        let hint = panel?.fieldLabel ?? "Type a request"
        let action = hint == "Type a request" ? "Send request" : hint
        send.setAccessibilityLabel(action); send.toolTip = action
        field.setAccessibilityLabel(hint)
        let hintColor = NSColor.labelColor.withAlphaComponent(0.9)
        field.placeholderAttributedString = NSAttributedString(string: hint, attributes: [.font: HaloInk.placeholder, .foregroundColor: hintColor])
    }
    private func updateButtons() {
        var right = root.bounds.maxX - 5
        func place(_ button: NSButton, visible: Bool, side: CGFloat) {
            button.isHidden = !visible
            guard visible else { return }
            right -= side
            button.frame = CGRect(x: right, y: (root.bounds.height - side) / 2, width: side, height: side)
        }
        place(stop, visible: mode.canStop, side: 34)
        place(send, visible: !request.isEmpty, side: 30)
        place(voice, visible: true, side: 30)
        place(options, visible: true, side: 30)
        field.frame = CGRect(x: 15, y: floor((root.bounds.height - field.intrinsicContentSize.height) / 2), width: max(0, right - 19), height: field.intrinsicContentSize.height)
    }

    @objc private func showOptions() { panel?.showMenu() }
    @objc private func halt() { panel?.halt() }
    @objc private func switchToVoice() { panel?.switchToVoice() }
    @objc private func submit() { if !request.isEmpty { panel?.submit(request) } }
    func clear() { field.stringValue = ""; updateButtons() }
    func controlTextDidChange(_ obj: Notification) {
        if field.stringValue.isEmpty { panel?.emptiedDraft() }
        updateButtons()
    }
    func controlTextDidBeginEditing(_ obj: Notification) { (field.currentEditor() as? NSTextView)?.insertionPointColor = HaloInk.accent }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline(_:)): submit(); return true
        case #selector(NSResponder.cancelOperation(_:)): panel?.endTyping(); return true
        default: return false
        }
    }
}
