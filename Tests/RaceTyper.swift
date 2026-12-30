import AppKit
import ApplicationServices

/// Types a request into the installed Skynoob the way its owner does, for the head-to-head race (`Tests/HeadToHead.mjs`): the released copy takes no test switches.
/// Reads a command a line on stdin: `ask WORDS`, `try WORDS` (types, reads it back and closes the box; sends nothing) `stop`, `new`, `front PID`,
/// and `temporary on` or `temporary off`.
/// Prints a JSON line for each: for `ask` with the moment Return was pressed.
@main @MainActor enum RaceTyper {
    private enum Failure: String, Error {
        case closed = "Skynoob is not open", missing = "a control was not found", unread = "the box did not take the words", stuck = "the switch did not change"
    }

    static func main() async {
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                let words = line.split(separator: " ", maxSplits: 1).map(String.init), rest = words.last ?? ""
                do {
                    switch words.first {
                    case "ask": try await type(rest); let at = now; try key(36); tell(["kind": "asked", "at": at])
                    case "try": try await type(rest); try key(53); tell(["kind": "tried", "at": now])
                    case "front":
                        // macOS does not let a program in the background bring itself forward; one trusted with Accessibility may do it for it.
                        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid_t(rest) ?? 0), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                        tell(["kind": "fronted", "front": NSWorkspace.shared.frontmostApplication?.processIdentifier == pid_t(rest)])
                    case "stop":
                        try press("AXButton", name: "Stop", action: kAXPressAction)
                        _ = try await wait(or: .stuck) { try find("AXButton", "Stop") == nil ? true : nil }
                        tell(["kind": "stopped"])
                    case "new": try await fresh(); tell(["kind": "new"])
                    case "temporary": tell(["kind": "temporary", "was": try await temporary(rest == "on")])
                    default: tell(["kind": "unknown"])
                    }
                } catch { tell(["kind": "failed", "why": (error as? Failure)?.rawValue ?? "\(error)"]) }
            }
        } catch { tell(["kind": "failed", "why": "\(error)"]) }
    }

    private static var now: Double { Date().timeIntervalSince1970 * 1000 }
    private static func app() throws -> NSRunningApplication {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "local.skynoob.mac").first else { throw Failure.closed }
        return app
    }

    private static func type(_ words: String) async throws {
        if try find("AXTextField") == nil { try pressOrb(kAXPressAction) }
        let field = try await wait { try find("AXTextField") }
        for piece in stride(from: 0, to: words.utf16.count, by: 16).map({ Array(words.utf16.dropFirst($0).prefix(16)) }) { try key(0, piece) }
        _ = try await wait(or: .unread) { value(field, kAXValueAttribute) as? String == words ? true : nil }
    }

    /// Turns the temporary session on or off from its own menu, and says how it was before.
    private static func temporary(_ on: Bool) async throws -> Bool {
        try await openSessions()
        let toggle = try await wait { try find("AXCheckBox", "Temporary session") }
        guard let state = value(toggle, kAXValueAttribute) as? Int, state == 0 || state == 1 else { throw Failure.stuck }
        let was = state == 1
        if was != on {
            AXUIElementPerformAction(toggle, kAXPressAction as CFString)
            _ = try await wait(or: .stuck) { try find("AXCheckBox", "Temporary session").flatMap { (value($0, kAXValueAttribute) as? Int) == (on ? 1 : 0) ? true : nil } }
        }
        try await closeMenu()
        return was
    }

    private static func openSessions() async throws {
        try await closeMenu()
        try pressOrb(kAXShowMenuAction)
        let sessions = try await wait { try find("AXButton", "Sessions", start: true) }
        AXUIElementPerformAction(sessions, kAXPressAction as CFString)
    }
    /// Escape on a page of the menu goes back to the first page, and there it closes the menu.
    private static func closeMenu() async throws {
        for _ in 0..<4 where try find("AXScrollArea") != nil {
            try key(53)
            try await Task.sleep(for: .milliseconds(250))
        }
    }
    /// Other windows of its own, such as a card, have buttons too. The orb is named for what typing would do.
    private static func pressOrb(_ action: String) throws {
        let names = ["Type a request", "Update task", "Reply to Skynoob"]
        guard let orb = try names.lazy.compactMap({ try find("AXButton", $0) }).first else { throw Failure.missing }
        AXUIElementPerformAction(orb, action as CFString)
    }
    /// A session with nothing in it, so that a task it gave up on is not carried into the next.
    private static func fresh() async throws {
        try await openSessions()
        let new = try await wait { try find("AXButton", "New session") }
        AXUIElementPerformAction(new, kAXPressAction as CFString)
        try await Task.sleep(for: .milliseconds(250))
        try await closeMenu()
    }

    private static func wait<T>(or failure: Failure = .missing, _ look: () throws -> T?) async throws -> T {
        for _ in 0..<150 {
            if let found = try look() { return found }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw failure
    }
    private static func press(_ role: String, name: String?, action: String) throws {
        guard let element = try find(role, name) else { throw Failure.missing }
        guard AXUIElementPerformAction(element, action as CFString) == .success else { throw Failure.stuck }
    }
    private static func key(_ code: CGKeyCode, _ text: [UInt16] = []) throws {
        let pid = try app().processIdentifier
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { throw Failure.missing }
            event.flags = []
            if !text.isEmpty { event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
            event.postToPid(pid)
        }
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var found: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &found) == .success ? found : nil
    }
    private static func find(_ role: String, _ name: String? = nil, start: Bool = false) throws -> AXUIElement? {
        var queue = value(AXUIElementCreateApplication(try app().processIdentifier), kAXWindowsAttribute) as? [AXUIElement] ?? []
        while !queue.isEmpty {
            let element = queue.removeFirst()
            if value(element, kAXRoleAttribute) as? String == role {
                let called = value(element, kAXDescriptionAttribute) as? String ?? ""
                if name.map({ start ? called.hasPrefix($0) : called == $0 }) ?? true { return element }
            }
            queue += value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        return nil
    }
    private static func tell(_ body: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: .sortedKeys) else { return }
        FileHandle.standardOutput.write(data + Data([0x0A]))
    }
}
