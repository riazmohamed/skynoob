import AppKit
import ApplicationServices

extension AXUIElement {
    static func checkedAttribute<T>(_ value: CFTypeRef, as type: T.Type) -> T? {
        // Swift casts alone don't distinguish Core Foundation objects returned by other apps.
        if type == AXUIElement.self, CFGetTypeID(value) != AXUIElementGetTypeID() { return nil }
        if type == AXValue.self, CFGetTypeID(value) != AXValueGetTypeID() { return nil }
        return value as? T
    }
    package func attr<T>(_ key: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, key as CFString, &value) == .success, let value else { return nil }
        return Self.checkedAttribute(value, as: T.self)
    }
    package var bounds: CGRect? {
        guard let position: AXValue = attr(kAXPositionAttribute), let size: AXValue = attr(kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &point), AXValueGetValue(size, .cgSize, &extent) else { return nil }
        return CGRect(origin: point, size: extent)
    }
}

/// One window of one app: where the agent's own cursor sends its input.
struct Aim: Equatable {
    let pid: pid_t
    let window: Int64
    let bounds: CGRect
}

/// Delivers input straight to an app, so the hardware cursor is never moved and focus is never taken.
@MainActor package enum Reach {
    /// Marks an event as the agent's own, so it is never taken for the owner's.
    package nonisolated static let eventTag: Int64 = 0x534B59
    // Not in the public headers. Without the window-local position another app's controls ignore a posted click.
    @TaskLocal static var deliver: @MainActor @Sendable (CGEvent, pid_t) -> Bool = { event, pid in
        guard pid > 0, pid != getpid() else { return false }
        WindowInput.post(event, to: pid)
        return true
    }
    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    private static let setWindowLocation: SetWindowLocation? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation").map { unsafeBitCast($0, to: SetWindowLocation.self) }
    private static let system: AXUIElement = {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        return system
    }()

    package static func element(at point: CGPoint) -> AXUIElement? {
        var found: AXUIElement?
        return AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success ? found : nil
    }
    /// What the agent means at `point`: whatever is there, or what lies behind when this app's own window is in the way.
    package static func meant(at point: CGPoint) -> AXUIElement? {
        let hit = element(at: point)
        if let hit, owner(hit) != getpid() { return hit }
        // Another app's floating window can have no AX hit either, and is never looked behind.
        guard let id = WindowKey.meant(at: point), hit != nil || WindowKey.hit(at: point) != id,
              let pid = WindowKey.desktop().first(where: { $0.id == id })?.pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var found: AXUIElement?
        return AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &found) == .success ? found : nil
    }
    package static func owner(at point: CGPoint) -> pid_t? { element(at: point).map(host) }
    package static func meantOwner(at point: CGPoint) -> pid_t? { meant(at: point).map(host) }
    private static func host(_ element: AXUIElement) -> pid_t { HostedControl(element)?.pid ?? owner(element) }
    package static func owner(_ element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }
    static func text(_ element: AXUIElement, _ name: String) -> String {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return value as? String ?? ""
    }
    static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        AXUIElementCopyActionNames(element, &names)
        return names as? [String] ?? []
    }

    /// The window that owns whatever is visibly at `point`.
    static func aim(at point: CGPoint, element: AXUIElement?) -> Aim? {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let me = getpid()
        let wanted = element.map(owner).flatMap { $0 > 0 && $0 != me ? $0 : nil }
        // A floating window can have no AX hit. Never click through it to a normal window behind it.
        let hit = wanted == nil ? WindowKey.meant(at: point) : nil
        for row in rows {
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t, pid != me, let id = row[kCGWindowNumber as String] as? Int64,
                  let raw = row[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: raw), bounds.contains(point),
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            if let wanted { if pid == wanted { return Aim(pid: pid, window: id, bounds: bounds) } }
            else if let hit, Int64(hit) == id { return Aim(pid: pid, window: id, bounds: bounds) }
        }
        return nil
    }

    static func mouse(_ type: CGEventType, _ point: CGPoint, to aim: Aim, right: Bool = false, clicks: Int = 1, flags: CGEventFlags = []) -> Bool {
        let middle = type == .otherMouseDown || type == .otherMouseUp
        guard let setWindowLocation, let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                                        mouseCursorPosition: point, mouseButton: middle ? .center : right ? .right : .left) else { return false }
        event.flags = flags
        if type != .mouseMoved {
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
            event.setDoubleValueField(.mouseEventPressure, value: type == .leftMouseUp || type == .rightMouseUp || type == .otherMouseUp ? 0 : 1)
        }
        return address(event, aim, point, setWindowLocation)
    }
    static func wheel(_ point: CGPoint, to aim: Aim, dx: Int32, dy: Int32, flags: CGEventFlags = []) -> Bool {
        guard let setWindowLocation, let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return false }
        event.location = point
        event.flags = flags
        return address(event, aim, point, setWindowLocation)
    }
    static func key(_ code: CGKeyCode, _ flags: CGEventFlags, text: String? = nil, to pid: pid_t, down: Bool? = nil, modifier: Bool = false, window: Int64? = nil) throws {
        for direction in down.map({ [$0] }) ?? [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: direction) else { throw Issue("could not create the key event") }
            if modifier { event.type = .flagsChanged }
            if let window, let field = CGEventField(rawValue: 51) { event.setIntegerValueField(field, value: window) }
            event.flags = flags
            if let text { event.keyboardSetUnicodeString(stringLength: text.utf16.count, unicodeString: Array(text.utf16)) }
            event.setIntegerValueField(.eventSourceUserData, value: Reach.eventTag)
            guard deliver(event, pid) else { throw Issue("Key delivery failed") }
        }
    }
    private static func address(_ event: CGEvent, _ aim: Aim, _ point: CGPoint, _ setWindowLocation: SetWindowLocation) -> Bool {
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(aim.pid))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: aim.window)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: aim.window)
        // Undocumented window-addressing fields; AppKit and Chromium both need them to route the event to the right view.
        if let field = CGEventField(rawValue: 51) { event.setIntegerValueField(field, value: aim.window) }
        if let field = CGEventField(rawValue: 58) { event.setIntegerValueField(field, value: 1) }
        setWindowLocation(event, CGPoint(x: point.x - aim.bounds.minX, y: point.y - aim.bounds.minY))
        event.setIntegerValueField(.eventSourceUserData, value: Reach.eventTag)
        return deliver(event, aim.pid)
    }

    private static let takesFirstClick: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXSliderRole, kAXScrollBarRole, kAXSplitterRole]
    /// Whether a click would be lost: macOS spends the first one on a window that is not in use on bringing it forward, unless what it lands on
    /// asks for it, as native buttons do. Nothing in a web page asks.
    private static func asleep(_ element: AXUIElement?) -> Bool {
        var next = element, takes = false
        for _ in 0..<60 {
            guard let part = next else { break }
            AXUIElementSetMessagingTimeout(part, 0.1)
            let role = text(part, kAXRoleAttribute)
            if role == "AXWebArea" { return true }
            if role == kAXWindowRole { break }
            takes = takes || takesFirstClick.contains(role) || actions(part).contains(kAXPressAction)
            next = part.attr(kAXParentAttribute)
        }
        return !takes
    }
    /// Has the window take itself for the one in use where a click would otherwise be lost. Nothing comes forward and the app in front keeps
    /// the keys. Nil when nothing had to be sent, true when the app has to be put to rest afterwards.
    static func wake(_ aim: Aim, at point: CGPoint, hovering: Bool) -> Bool? {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == aim.pid
        guard NSRunningApplication(processIdentifier: aim.pid)?.activationPolicy == .regular else { return nil }
        let app = AXUIElementCreateApplication(aim.pid), element = meant(at: point)
        AXUIElementSetMessagingTimeout(app, 0.1)
        let active = app.attr(kAXFrontmostAttribute) ?? front
        if active {
            guard !attached(element, to: aim), let window: AXUIElement = app.attr(kAXFocusedWindowAttribute), let place = window.bounds, place != aim.bounds else { return nil }
        }
        // A window that is not in use shows nothing for a cursor over it, whatever is there.
        guard hovering || asleep(element) else { return nil }
        if !active { activation(.applicationActivated, aim) }
        let outside = CGPoint(x: aim.bounds.minX - 100, y: aim.bounds.minY - 100)
        _ = mouse(.leftMouseDown, outside, to: aim); _ = mouse(.leftMouseUp, outside, to: aim)
        return !active
    }
    /// A menu, popover or list of suggestions, which a click beside it is meant to close. It is never the window in use: it names the one it hangs on.
    private static func attached(_ element: AXUIElement?, to aim: Aim) -> Bool {
        guard let top: AXUIElement = element?.attr(kAXTopLevelUIElementAttribute) else { return false }
        AXUIElementSetMessagingTimeout(top, 0.1)
        return top.bounds != aim.bounds || text(top, kAXSubroleAttribute) == kAXUnknownSubrole
    }
    static func rest(_ aim: Aim) {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != aim.pid else { return }
        activation(.applicationDeactivated, aim)
    }
    private static func activation(_ change: NSEvent.EventSubtype, _ aim: Aim) {
        guard let event = NSEvent.otherEvent(with: .appKitDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: Int(aim.window), context: nil, subtype: change.rawValue, data1: 0, data2: 0)?.cgEvent else { return }
        if let field = CGEventField(rawValue: 51) { event.setIntegerValueField(field, value: aim.window) }
        event.setIntegerValueField(.eventSourceUserData, value: eventTag)
        _ = deliver(event, aim.pid)
    }

    /// What takes an accessibility press at a point: menus, the Dock and other system chrome answer that, not a posted click.
    static func taker(of action: String, at point: CGPoint, from element: AXUIElement) -> AXUIElement? {
        var current = element
        for _ in 0..<5 {
            if actions(current).contains(action) { return current }
            guard let parent: AXUIElement = current.attr(kAXParentAttribute) else { break }
            current = parent
        }
        return control(at: point, near: element, action: action)
    }
    /// Whether a switch is on; nil for anything that is not one.
    static func isOn(_ element: AXUIElement) -> Bool? {
        guard [kAXCheckBoxRole, kAXRadioButtonRole, "AXSwitch"].contains(text(element, kAXRoleAttribute)) else { return nil }
        return element.attr(kAXValueAttribute)
    }
    static let ownControls: Set<String> = [kAXButtonRole, "AXLink", kAXPopUpButtonRole, kAXMenuButtonRole, kAXDisclosureTriangleRole]
    /// What a click can choose at a point: a switch, a tab or a row of a list, and whether it is chosen now. Nil for anything else.
    static func choice(_ element: AXUIElement?) -> (part: AXUIElement, on: Bool, row: Bool, picks: Bool)? {
        var part = element
        for _ in 0..<5 {
            guard let current = part else { return nil }
            AXUIElementSetMessagingTimeout(current, 0.1)
            if let on = isOn(current) { return (current, on, false, true) }
            let role = text(current, kAXRoleAttribute)
            // A button or link in a row does its own thing and leaves the row as it was.
            if ownControls.contains(role) { return nil }
            if role == kAXRowRole {
                return (current.attr(kAXSelectedAttribute) as Bool?).map { (current, $0, true, HostedControl.writable(current, kAXSelectedAttribute)) }
            }
            part = current.attr(kAXParentAttribute)
        }
        return nil
    }
    /// What pressing a switch did to it. One that joins or starts something can read off for a while, and a second press would call that off.
    /// Browsers call every row of a plain table unselected, so without `picks` that is no sign that a click on a link in it missed.
    nonisolated static func change(from before: Bool?, to after: Bool?, row: Bool = false, picks: Bool = true) -> String {
        guard let before, let after else { return "" }
        if row {
            if after { return before ? "; it was selected already" : "; it is now selected" }
            return before ? "; it is no longer selected" : picks ? "; it does not read as selected" : ""
        }
        let was = before ? "on" : "off", now = after ? "on" : "off"
        return before != after ? "; it was \(was) and now reads \(now)"
            : "; it was \(was) and still reads \(now): it may need a few seconds, and pressing it again may undo this press"
    }

    /// The smallest control of the same window that takes `action` and has the point inside it. System panels often answer a hit
    /// with the words or the picture on a row, which are beside its button and not within it.
    static func control(at point: CGPoint, near element: AXUIElement, action: String) -> AXUIElement? {
        var top = element
        for _ in 0..<20 {
            guard text(top, kAXRoleAttribute) != kAXWindowRole, let parent: AXUIElement = top.attr(kAXParentAttribute),
                  text(parent, kAXRoleAttribute) != kAXApplicationRole else { break }
            top = parent
        }
        var queue = [top], next = 0, best: (element: AXUIElement, area: CGFloat)?
        let end = Marks.now + 0.25
        while next < queue.count, next < 400, Marks.now < end {
            let current = queue[next]
            next += 1
            queue += current.attr(kAXChildrenAttribute) ?? []
            guard let box = current.bounds, box.contains(point), box.width * box.height < best?.area ?? .infinity, actions(current).contains(action) else { continue }
            best = (current, box.width * box.height)
        }
        return best?.element
    }
}

package enum OwnerInput: Equatable {
    case stop, takeover(pid_t), movement(pid_t)

    @MainActor package static func read(_ event: NSEvent, local: Bool = false, owner: @MainActor (CGPoint) -> pid_t? = Reach.owner(at:)) -> Self? {
        let raw = event.cgEvent
        guard raw?.getIntegerValueField(.eventSourceUserData) != Reach.eventTag else { return nil }
        if event.type == .keyDown, event.keyCode == 53 { return .stop }
        guard !local else { return nil }
        let destination = raw.flatMap { pid_t(exactly: $0.getIntegerValueField(.eventTargetUnixProcessID)) }.flatMap { $0 > 0 ? $0 : nil }
        switch event.type {
        case .keyDown:
            // A key held across an app switch isn't a new press in that app.
            guard !event.isARepeat, let pid = destination ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
            return .takeover(pid)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved:
            guard let point = raw?.location, let pid = owner(point) ?? destination ?? Reach.aim(at: point, element: nil)?.pid else { return nil }
            return event.type == .mouseMoved ? .movement(pid) : .takeover(pid)
        default: return nil
        }
    }
}
