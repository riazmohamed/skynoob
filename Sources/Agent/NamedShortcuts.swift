import AppKit

/// Several kinds of plain request, tried in order. The first that is certain what is meant carries it out.
@MainActor package final class LocalShortcuts: Shortcuts {
    private let all: [any Shortcuts]
    private var chosen: (any Shortcuts)?
    package init(_ all: [any Shortcuts]) { self.all = all }
    package func fits(_ request: String) -> Bool { all.contains { $0.fits(request) } }
    package func step(for request: String) async -> Step? {
        chosen = nil
        for one in all where one.fits(request) {
            if let step = await one.step(for: request) { chosen = one; return step }
        }
        return nil
    }
    package func stands(_ step: Step) -> Bool { chosen?.stands(step) ?? false }
    package func watch(_ step: Step) async -> @Sendable () async -> Bool {
        guard let chosen else { return { false } }
        return await chosen.watch(step)
    }
}

/// The words of a request or a label with everything but letters and digits gone, and the politeness around a request.
package enum Plain {
    private static let before: Set<String> = ["please", "ok", "okay", "now", "just", "can", "could", "would", "you", "hey"]
    private static let after = [["please"], ["thanks"], ["thank", "you"], ["now"], ["for", "me"]]
    package static func words(_ text: String) -> [String] {
        text.replacingOccurrences(of: "&", with: " and ").folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .map { $0.isLetter || $0.isNumber ? $0 : " " }.split(separator: " ").map { String($0) }
    }
    static func name(_ text: String) -> String { words(text).joined(separator: " ") }
    static func request(_ text: String) -> [String] {
        // “It’s” and the like must not fall apart into words of their own.
        var words = words(text.replacing(/['’]/, with: ""))
        while let first = words.first, words.count > 1, before.contains(first) { words.removeFirst() }
        while let tail = after.first(where: { words.count > $0.count && Array(words.suffix($0.count)) == $0 }) { words.removeLast(tail.count) }
        return words
    }
}

/// “Click the Save button”: a control named outright, and the kind of thing they called it if they did.
package struct PressAsk: Equatable, Sendable {
    /// The whole of what they said after the verb, and the same without its last word when that is a kind of control.
    package var name: String
    package var short: String?
    var kinds = Set<String>()
    /// “Turn on”, “turn off”, “choose”: only a switch or a choice that is not that way already will do.
    var wants: Bool?
}

package enum PressWords {
    private static let verbs: Set<String> = ["click", "press", "tap", "hit", "push"]
    private static let buttons: Set<String> = ["Button", "MenuButton", "PopUpButton", "Link", "Control"]
    private static let nouns: [(words: [String], kinds: Set<String>)] = [
        (["radio", "button"], ["RadioButton"]), (["button"], buttons), (["icon"], buttons), (["link"], ["Link"]), (["tab"], ["Tab", "PageTab", "RadioButton", "Link", "Button"]),
        (["check", "box"], ["CheckBox"]), (["checkbox"], ["CheckBox"]), (["switch"], ["Switch", "CheckBox"]), (["toggle"], ["Switch", "CheckBox"]),
        (["field"], fields), (["box"], fields), (["bar"], fields)
    ]
    private static let fields: Set<String> = ["TextField", "TextArea", "SearchField", "ComboBox"]
    /// Words that point at something instead of naming it.
    private static let pointing: Set<String> = [
        "it", "this", "that", "here", "there", "them", "these", "those", "one", "again", "button", "link", "tab", "icon", "ok button", "field", "the", "a", "an", "on", "my", "all"
    ]
    /// A control named with one of these may do what a model is told to ask about first: reach other people, spend money or destroy data.
    /// Whether to ask is the model's judgment and stays so. Nothing is refused: such a request is simply not one of these shortcuts.
    private static let weighed: Set<String> = [
        "send", "post", "publish", "share", "submit", "reply", "tweet", "comment", "invite", "call", "pay", "buy", "purchase", "order", "checkout",
        "book", "reserve", "subscribe", "unsubscribe", "donate", "transfer", "withdraw", "bid", "delete", "remove", "erase", "empty", "discard",
        "trash", "reset", "wipe", "uninstall", "confirm"
    ]

    private static let switches: Set<String> = ["CheckBox", "Switch"]
    /// “Turn on Wi-Fi”, “turn Wi-Fi off”, “untick Remember me”, “choose Weekly”: what is left after the verb, which way, and on what.
    private static func setting(_ words: [String]) -> (rest: [String], on: Bool, kinds: Set<String>)? {
        guard let verb = words.first, words.count > 1 else { return nil }
        let rest = Array(words.dropFirst())
        switch verb {
        case "enable", "tick": return (rest, true, switches)
        case "disable", "untick", "uncheck": return (rest, false, switches)
        // “Check my email” means something else.
        case "check": return ["box", "checkbox"].contains(rest.last) ? (rest, true, switches) : nil
        case "select", "choose", "pick": return (rest, true, ["RadioButton"])
        case "turn", "switch":
            guard rest.count > 1 else { return nil }
            if let way = ways[rest[0]] { return (Array(rest.dropFirst()), way, switches) }
            return ways[rest[rest.count - 1]].map { (rest.dropLast(), $0, switches) }
        default: return nil
        }
    }
    private static let ways = ["on": true, "off": false]

    package static func parse(_ text: String) -> PressAsk? {
        var words = Plain.request(text)
        guard let verb = words.first else { return nil }
        let setting = setting(words)
        guard setting != nil || verbs.contains(verb) else { return nil }
        words = setting?.rest ?? Array(words.dropFirst())
        if setting == nil, words.first == "on", words.count > 1 { words.removeFirst() }
        if words.first == "the", words.count > 1 { words.removeFirst() }
        guard (1...8).contains(words.count), weighed.isDisjoint(with: words) else { return nil }
        let name = words.joined(separator: " ")
        // “Press Enter” means the key, and a key sent to the wrong place is not certain.
        if setting == nil, verb != "click", verb != "tap", KeyCombo(words.joined(separator: "+")) != nil { return nil }
        var ask = PressAsk(name: name, kinds: setting?.kinds ?? [], wants: setting?.on)
        if let noun = nouns.first(where: { words.count > $0.words.count && Array(words.suffix($0.words.count)) == $0.words }) {
            ask.short = words.dropLast(noun.words.count).joined(separator: " ")
            if setting != nil {
                let kinds: Set<String> = noun.words == ["box"] ? ["CheckBox"] : noun.kinds
                ask.kinds.formIntersection(kinds)
                guard !ask.kinds.isEmpty, noun.words != ["tab"] else { return nil }
            } else { ask.kinds = noun.kinds }
        }
        // One letter is as likely to be a drawn sign, such as the × that closes something, as a name.
        func names(_ text: String) -> Bool { !pointing.contains(text) && (text.count > 1 || text.allSatisfy(\.isNumber)) }
        guard names(ask.short ?? name) else { return nil }
        return ask
    }

    enum Found: Equatable { case none, several, one(WindowControls.Item) }
    /// The one control meant, looked for in every window on show. A second one of that name anywhere, or one that is off, leaves it to the model.
    static func choose(_ ask: PressAsk, among windows: [WindowControls]) -> Found {
        func matches(_ window: WindowControls) -> [WindowControls.Item] {
            let named = window.items.filter { item in
                let name = Plain.name(item.name)
                return !name.isEmpty && (name == ask.name || (name == ask.short && ask.kinds.contains(item.kind)))
            }
            // A row and the button that fills it carry one name between them: the inner one is the control.
            return named.enumerated().filter { index, outer in
                !named.enumerated().contains { other, inner in
                    guard other != index, let a = outer.bounds, let b = inner.bounds, a.insetBy(dx: -1, dy: -1).contains(b) else { return false }
                    return a != b ? true : other > index
                }
            }.map(\.element)
        }
        let found = windows.map { (front: $0.backgroundApp == nil, items: matches($0)) }
        let all = found.flatMap(\.items)
        guard !all.isEmpty else { return .none }
        guard all.count == 1, let item = all.first, found.contains(where: { $0.front && !$0.items.isEmpty }), item.enabled, item.bounds != nil,
              !["Slider", "Splitter", "Incrementor"].contains(item.kind) else { return .several }
        if let wants = ask.wants {
            guard ask.kinds.contains(item.kind), (item.kind == "RadioButton" ? item.selected : item.checked) == !wants else { return .several }
        }
        return .one(item)
    }
}

/// Presses a control named outright, when it is the only one of that name on show and everything in its window could be read.
@MainActor package final class LocalPress: Shortcuts {
    private let list: @MainActor () async -> [WindowControls], full: @MainActor () async -> [WindowControls]
    private let holds: @MainActor (CGRect, CGPoint, pid_t) -> Bool
    private let reacted: @Sendable () async -> Bool
    private let setting: @Sendable (WindowControls.Item, pid_t) -> Bool?
    private var target: (step: Step, item: WindowControls.Item, pid: pid_t, wants: Bool?)?

    package convenience init(eyes: Eyes, target: @escaping @MainActor () -> pid_t?) {
        self.init(list: { await eyes.listed(target: target()) }, full: { await eyes.read(target: target(), depth: .full) },
                  holds: { WindowControls.onTop($0, at: $1, pid: $2) }, reacted: { await eyes.reacted() })
    }
    init(list: @escaping @MainActor () async -> [WindowControls], full: @escaping @MainActor () async -> [WindowControls],
         holds: @escaping @MainActor (CGRect, CGPoint, pid_t) -> Bool, reacted: @escaping @Sendable () async -> Bool,
         setting: @escaping @Sendable (WindowControls.Item, pid_t) -> Bool? = WindowControls.setting) {
        self.list = list; self.full = full; self.holds = holds; self.reacted = reacted; self.setting = setting
    }
    package func fits(_ request: String) -> Bool { PressWords.parse(request) != nil }
    package func step(for request: String) async -> Step? {
        target = nil
        guard let ask = PressWords.parse(request) else { return nil }
        var windows = await list()
        guard case .one(var item) = PressWords.choose(ask, among: windows) else { return nil }
        // The usual list stops when a look's time is up. Before one name is taken for the only one, the window is read to its end.
        if windows.first(where: { $0.backgroundApp == nil })?.whole != true {
            windows = await full()
            guard windows.first(where: { $0.backgroundApp == nil })?.whole == true, case .one(let again) = PressWords.choose(ask, among: windows) else { return nil }
            item = again
        }
        guard let place = item.bounds, let pid = windows.first(where: { $0.backgroundApp == nil })?.window?.pid, holds(place, item.point, pid) else { return nil }
        if let wants = ask.wants, setting(item, pid) != !wants { return nil }
        let step = Step(.click(item.point, right: false, count: 1), note: item.name)
        target = (step, item, pid, ask.wants)
        return step
    }
    /// For the read-only probe: counts and times, never a label.
    package static func survey(_ pid: pid_t) -> String {
        let display = CGDisplayBounds(CGMainDisplayID()), windows = WindowKey.desktop().filter { $0.pid == pid }
        func timed(_ depth: WindowControls.Depth) -> (WindowControls, Int) {
            let began = Marks.now, read = WindowControls.read(pid: pid, windows: windows, display: display, depth: depth)
            return (read, Marks.ms(Marks.now - began))
        }
        let (quick, quickMs) = timed(WindowControls.Depth()), (full, fullMs) = timed(.full), began = Marks.now, menu = MenuCommand.read(pid), menuMs = Marks.ms(Marks.now - began)
        let named = Set(quick.items.map { Plain.name($0.name) }.filter { $0.count > 1 })
        let sole = named.filter { if case .one = PressWords.choose(PressAsk(name: $0), among: [full]) { true } else { false } }
        let offered = CommandWords.offered(menu)
        return "\(quick.items.count) controls, \(named.count) names, \(sole.count) the only one · read \(quickMs) ms\(quick.whole ? "" : " (cut short)"), to the end \(fullMs) ms\(full.whole ? "" : " (no end)")"
            + " · \(offered) everyday commands in its menus, read in \(menuMs) ms"
    }
    package func stands(_ step: Step) -> Bool {
        guard let target, target.step == step, let place = target.item.bounds, holds(place, target.item.point, target.pid) else { return false }
        return target.wants.map { setting(target.item, target.pid) == !$0 } ?? true
    }
    package func watch(_ step: Step) async -> @Sendable () async -> Bool {
        guard let target, target.step == step, let wants = target.wants else { return reacted }
        // A blinking caret elsewhere is not evidence that a switch moved.
        return { [setting] in
            let deadline = Marks.now + 0.4
            repeat {
                if setting(target.item, target.pid) == wants { return true }
                try? await Task.sleep(for: .milliseconds(12))
            } while !Task.isCancelled && Marks.now < deadline
            return false
        }
    }
}

/// A command in an app's own menus, as the app reports it.
struct MenuCommand: Equatable, Sendable {
    var title: String
    var enabled: Bool
    /// The keys for it, as `KeyCombo` reads them.
    var keys: String?

    /// What the app reports for a shortcut: the character, and 1 for Shift, 2 for Option, 4 for Control and 8 for no Command.
    static func keys(_ character: String?, modifiers: Int) -> String? {
        guard let character, !character.isEmpty, (0..<16).contains(modifiers) else { return nil }
        let key = character == "\t" ? "tab" : character == "+" ? "plus" : character.lowercased()
        let held = [(modifiers & 8 == 0, "cmd"), (modifiers & 4 != 0, "ctrl"), (modifiers & 2 != 0, "alt"), (modifiers & 1 != 0, "shift")].filter(\.0).map(\.1)
        let keys = (held + [key]).joined(separator: "+")
        return held.isEmpty || KeyCombo(keys) == nil ? nil : keys
    }

    /// The menus of an app, one level deep, without opening any.
    static func read(_ pid: pid_t) -> [MenuCommand] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let bar: AXUIElement = app.attr(kAXMenuBarAttribute) else { return [] }
        func children(_ element: AXUIElement) -> [AXUIElement] {
            AXUIElementSetMessagingTimeout(element, 0.1)
            return element.attr(kAXChildrenAttribute) ?? []
        }
        // The first menu is the system's own.
        let items = children(bar).dropFirst().flatMap { children($0).flatMap(children) }
        let names = [kAXTitleAttribute, kAXEnabledAttribute, kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute]
        guard !items.isEmpty else { return [] }
        let read = [MenuCommand?](unsafeUninitializedCapacity: items.count) { slots, count in
            nonisolated(unsafe) let slots = slots, items = items
            DispatchQueue.concurrentPerform(iterations: items.count) { index in
                var result: CFArray?
                AXUIElementSetMessagingTimeout(items[index], 0.1)
                var command: MenuCommand?
                if AXUIElementCopyMultipleAttributeValues(items[index], names as CFArray, [], &result) == .success, let list = result as? [AnyObject],
                   list.count == names.count, let title = list[0] as? String, !title.isEmpty {
                    command = MenuCommand(title: title, enabled: list[1] as? Bool ?? false, keys: keys(list[2] as? String, modifiers: list[3] as? Int ?? 0))
                }
                (slots.baseAddress.unsafelyUnwrapped + index).initialize(to: command)
            }
            count = items.count
        }
        return read.compactMap { $0 }
    }
}

/// The everyday commands nearly every app has. Which keys do it, and whether it can be done now, is what the app in front says in its own menus.
package enum CommandWords {
    struct Ask: Equatable { var titles: Set<String>; var copies = false }
    private static let all: [(said: Set<String>, titles: Set<String>, copies: Bool)] = [
        (["new tab", "open a new tab", "open new tab", "open up a new tab", "make a new tab"], ["new tab"], false),
        (["new window", "open a new window", "open new window"], ["new window"], false),
        (["close tab", "close the tab", "close this tab"], ["close tab"], false),
        (["reopen tab", "reopen the tab", "reopen closed tab", "reopen the closed tab", "reopen the last tab", "reopen that tab"],
         ["reopen closed tab", "reopen last closed tab"], false),
        (["next tab", "go to the next tab", "switch to the next tab"], ["next tab", "show next tab", "select next tab"], false),
        (["previous tab", "go to the previous tab", "switch to the previous tab"], ["previous tab", "show previous tab", "select previous tab"], false),
        (["back", "go back", "go back a page", "go back one page", "go back to the previous page"], ["back"], false),
        (["forward", "go forward", "go forward a page", "go forward one page"], ["forward"], false),
        (["reload", "refresh", "reload the page", "refresh the page", "reload this page", "refresh this page", "reload page", "refresh page"],
         ["reload", "refresh", "reload page", "reload this page", "refresh page"], false),
        (["undo"], ["undo"], false), (["redo"], ["redo"], false),
        (["select all", "select everything"], ["select all"], false),
        (["copy"], ["copy"], true), (["cut"], ["cut"], true), (["paste"], ["paste"], false),
        (["zoom in"], ["zoom in"], false), (["zoom out"], ["zoom out"], false), (["actual size", "reset zoom", "reset the zoom"], ["actual size"], false),
        (["minimize", "minimise", "minimize the window", "minimise the window", "minimize this window", "minimise this window"], ["minimize", "minimise"], false)
    ]
    static func parse(_ text: String) -> Ask? {
        let said = Plain.request(text).joined(separator: " ")
        return all.first { $0.said.contains(said) }.map { Ask(titles: $0.titles, copies: $0.copies) }
    }
    static func offered(_ commands: [MenuCommand]) -> Int {
        all.count { row in choose(Ask(titles: row.titles), among: commands.map { MenuCommand(title: $0.title, enabled: true, keys: $0.keys) }) != nil }
    }
    /// The one command of that name that can be done now. Apps name what would be undone after it: “Undo Typing”.
    static func choose(_ ask: Ask, among commands: [MenuCommand]) -> MenuCommand? {
        let found = commands.filter { command in
            let title = Plain.name(command.title)
            return ask.titles.contains(title) || (["undo", "redo"].contains { ask.titles.contains($0) && title.hasPrefix($0 + " ") })
        }
        guard found.count == 1, let command = found.first, command.enabled, command.keys != nil else { return nil }
        return command
    }
}

/// Carries out an everyday command with the keys the app in front lists for it.
@MainActor package final class LocalCommand: Shortcuts {
    private let menus: @MainActor () async -> [MenuCommand]
    private let reacted: @Sendable () async -> Bool
    private let clipboard: @Sendable () -> Int
    private var copies = false

    package convenience init(eyes: Eyes) {
        self.init(menus: {
            guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid != getpid(), AXIsProcessTrusted() else { return [] }
            return await Task.detached(priority: .userInitiated) { MenuCommand.read(pid) }.value
        }, reacted: { await eyes.reacted() }, clipboard: { NSPasteboard.general.changeCount })
    }
    init(menus: @escaping @MainActor () async -> [MenuCommand], reacted: @escaping @Sendable () async -> Bool, clipboard: @escaping @Sendable () -> Int) {
        self.menus = menus; self.reacted = reacted; self.clipboard = clipboard
    }
    package func fits(_ request: String) -> Bool { CommandWords.parse(request) != nil }
    package func step(for request: String) async -> Step? {
        guard let ask = CommandWords.parse(request), let command = CommandWords.choose(ask, among: await menus()), let keys = command.keys else { return nil }
        copies = ask.copies
        return Step(.key(keys), note: command.title)
    }
    package func watch(_ step: Step) async -> @Sendable () async -> Bool {
        guard copies else { return reacted }
        // Copying shows nothing on the screen; the clipboard says whether it happened.
        let before = clipboard(), clipboard = clipboard
        return {
            for _ in 0..<40 {
                if clipboard() != before { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
    }
}

/// “Open Notes”, when exactly that is the name of an app here and nothing on the screen is called the same.
@MainActor package final class LocalOpen: Shortcuts {
    private let apps: [InstalledApp]
    private let list: @MainActor () async -> [WindowControls]
    private let front: @MainActor () -> URL?

    package convenience init(eyes: Eyes, target: @escaping @MainActor () -> pid_t?) {
        self.init(apps: InstalledApp.catalog, list: { await eyes.listed(target: target()) }, front: { NSWorkspace.shared.frontmostApplication?.bundleURL })
    }
    init(apps: [InstalledApp], list: @escaping @MainActor () async -> [WindowControls], front: @escaping @MainActor () -> URL?) {
        self.apps = apps; self.list = list; self.front = front
    }
    /// The app named and whether they said it was an app.
    static func parse(_ text: String) -> (name: String, told: Bool)? {
        var words = Plain.request(text)
        let starts = [["open", "up"], ["open"], ["launch"], ["switch", "to"]]
        guard let start = starts.first(where: { words.count > $0.count && Array(words.prefix($0.count)) == $0 }) else { return nil }
        words.removeFirst(start.count)
        if words.first == "the", words.count > 1 { words.removeFirst() }
        let told = words.count > 1 && ["app", "application"].contains(words[words.count - 1])
        if told { words.removeLast() }
        return (words.joined(separator: " "), told)
    }
    private func app(_ name: String) -> InstalledApp? {
        let found = apps.filter { Plain.name($0.name) == name }
        return found.count == 1 ? found[0] : nil
    }
    package func fits(_ request: String) -> Bool { Self.parse(request).flatMap { app($0.name) } != nil }
    package func step(for request: String) async -> Step? {
        guard let ask = Self.parse(request), let app = app(ask.name) else { return nil }
        if !ask.told, await list().contains(where: { $0.items.contains { Plain.name($0.name) == ask.name } }) { return nil }
        return Step(.openApp(app.name), note: app.name)
    }
    package func watch(_ step: Step) async -> @Sendable () async -> Bool {
        guard case .openApp(let name) = step.move, let url = apps.first(where: { $0.name == name })?.url.standardizedFileURL else { return { false } }
        let front = front
        return {
            for _ in 0..<75 {
                if await front()?.standardizedFileURL == url { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
    }
}
