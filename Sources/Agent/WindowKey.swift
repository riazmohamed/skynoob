import AppKit

struct WindowKey: Sendable, Equatable {
    let pid: pid_t
    let id: CGWindowID
    let bounds: CGRect
    var level: CGWindowLevel = 0
    /// Floats above the ordinary windows and is worked in all the same: an alert, a palette or a panel of an app in use (`marked`).
    var raised = false

    /// Whether it can be worked in and hides what is behind it. Anything else that floats may be see-through, so it is not believed to be in the way.
    var solid: Bool { level == 0 || raised }
    /// Menu bars and the icons in them belong to apps too, and are not windows to work in.
    private static let bars = [CGWindowLevelForKey(.mainMenuWindow), CGWindowLevelForKey(.statusWindow)]
    var floats: Bool { level > 0 && !Self.bars.contains(level) }

    /// The same windows, with those that `apps` float above the ordinary ones marked. A sheet of glass over the whole display is left out,
    /// unless that is the only window its app has there.
    static func marked(_ windows: [WindowKey], apps: [pid_t?], display: CGRect) -> [WindowKey] {
        windows.map { window in
            var window = window
            window.raised = window.floats && apps.contains(window.pid) && (!window.bounds.contains(display)
                || !windows.contains { $0.pid == window.pid && $0.level == 0 && $0.bounds.intersects(display) })
            return window
        }
    }

    static func listed() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }
    static func visible() -> [WindowKey] { visible(listed()) }
    static func visible(_ info: [[String: Any]]) -> [WindowKey] {
        // WindowServer's cursor sprite follows the pointer but never owns the target.
        let cursor = CGWindowLevelForKey(.cursorWindow)
        return info.compactMap { row in
            guard row[kCGWindowLayer as String] as? CGWindowLevel != cursor, let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let raw = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw), !bounds.isEmpty,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            return WindowKey(pid: pid, id: id, bounds: bounds, level: row[kCGWindowLayer as String] as? CGWindowLevel ?? 0)
        }
    }
    /// Whether the window is still there, on screen or not: hidden, minimised and in another space all count.
    var exists: Bool {
        var ids = [UnsafeRawPointer(bitPattern: UInt(id))]
        guard let list = CGWindowListCreateDescriptionFromArray(CFArrayCreate(nil, &ids, 1, nil)) as? [[String: Any]] else { return true }
        return list.contains { $0[kCGWindowOwnerPID as String] as? pid_t == pid }
    }
    @MainActor static func hit(at point: CGPoint) -> CGWindowID? {
        let cocoa = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        return CGWindowID(exactly: NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: 0))
    }
    /// The window the agent means at `point`. Its pictures leave this app's own windows out, so what it aims at lies behind them.
    @MainActor static func meant(at point: CGPoint) -> CGWindowID? {
        let cocoa = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        return behind(Set(NSApplication.shared.windows.map(\.windowNumber))) { NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: $0) }
    }
    /// The first window from the top that is not one of `own`; `next` names the one below another.
    static func behind(_ own: Set<Int>, next: (Int) -> Int) -> CGWindowID? {
        var number = 0
        for _ in 0...own.count {
            number = next(number)
            if !own.contains(number) { return number > 0 ? CGWindowID(exactly: number) : nil }
        }
        return nil
    }
    static func desktop() -> [WindowKey] {
        visible().filter { $0.pid != getpid() }
    }
    /// Whether what lies at `point` now is the window that lay there in the picture, and has not moved. Growing at the bottom or the right is no move.
    static func same(at point: CGPoint, in picture: [WindowKey], as now: [WindowKey]) -> Bool {
        let then = picture.first { $0.bounds.contains(point) }, now = now.first { $0.bounds.contains(point) }
        guard let then, let now else { return then == nil && now == nil }
        // Some apps put up a new window in place of the old one and show the same thing in it.
        return then.pid == now.pid && (then.id == now.id || (then.level == now.level && then.bounds == now.bounds))
            && abs(then.bounds.minX - now.bounds.minX) < 1 && abs(then.bounds.minY - now.bounds.minY) < 1
    }
    func exposed(_ rect: CGRect, in windows: [WindowKey]) -> Bool {
        guard bounds.contains(rect), let i = windows.firstIndex(of: self) else { return false }
        return !windows[..<i].contains { $0.bounds.intersects(rect) }
    }
}
