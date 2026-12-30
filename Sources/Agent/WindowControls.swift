import AppKit

struct WindowControls: Sendable {
    struct Item: Sendable, Equatable {
        var kind: String
        var name: String
        var point: CGPoint
        var enabled = true
        var selected = false
        var focused = false
        var checked: Bool?
        var bounds: CGRect?

        func describe(in frame: Shot) -> String {
            let x = Int((point.x - frame.bounds.minX) * Double(frame.width) / frame.bounds.width)
            let y = Int((point.y - frame.bounds.minY) * Double(frame.height) / frame.bounds.height)
            var text = "\(x),\(y)" + (name.isEmpty ? "" : " " + name.debugDescription)
            if selected { text += " (selected)" }
            if focused { text += " (focused)" }
            if let checked { text += checked ? " (on)" : " (off)" }
            if !enabled { text += " (disabled)" }
            return text
        }
    }

    var window: WindowKey?
    var backgroundApp: String?
    var receivesKeys = false
    var host: String?
    var title = ""
    /// The window's own title as it stands, which for a browser is that of the page.
    var heading = ""
    var items = [Item]()
    /// Whether everything in the window was read, so that a name found once really is there once.
    var whole = false

    /// How much of a window is read. The usual look takes what can be had in the time a look has; `full` finds out whether a name is the only one.
    struct Depth: Sendable {
        var nodes = 360, seconds = 0.075, children = 96
        static let full = Depth(nodes: 4_000, seconds: 0.25, children: 1_000)
    }

    var place: String? {
        let location = host ?? (title.isEmpty ? nil : title.debugDescription)
        guard let tab = items.first(where: { $0.kind == "Tab" && $0.selected && !$0.name.isEmpty }) else { return location }
        return (location.map { $0 + ", " } ?? "") + "tab \(tab.name.debugDescription)"
    }

    func label(at point: CGPoint) -> String? {
        let hits = items.filter { !$0.name.isEmpty && ($0.bounds?.contains(point) ?? ($0.point == point)) }
        guard let first = hits.first, hits.allSatisfy({ $0.name == first.name }) else { return nil }
        return first.name
    }

    func text(in frame: Shot) -> String {
        guard !frame.bounds.isEmpty, window?.bounds.intersects(frame.bounds) != false else { return "" }
        var lines = [String]()
        if let backgroundApp { lines.append("Also visible in \(backgroundApp) (background):") }
        if let host { lines.append("Current site: \(host)") }
        else if !title.isEmpty { lines.append("Window: " + title.debugDescription) }
        var kinds = [String](), groups = [String: [String]]()
        var remaining = backgroundApp == nil || receivesKeys ? 4_000 : 2_000
        for item in items where frame.bounds.contains(item.point) {
            let text = item.describe(in: frame)
            let cost = text.utf8.count + 2 + (groups[item.kind] == nil ? item.kind.utf8.count + 10 : 0)
            if cost > remaining { break }
            remaining -= cost
            if groups[item.kind] == nil { kinds.append(item.kind) }
            groups[item.kind, default: []].append(text)
        }
        for kind in kinds { lines.append(kind + " centres: " + groups[kind, default: []].joined(separator: "; ")) }
        return lines.joined(separator: "\n")
    }

    static func site(_ url: URL?) -> String? {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        return url.host
    }

    static func name(_ label: String, tab: Bool = false) -> String {
        let text = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if let host = site(URL(string: text)) { return host }
        // Tab titles often put the site after a long document title and before a status suffix.
        let tail = tab ? 80 : 20
        return text.count <= 44 + tail ? text : text.prefix(40) + "…" + text.suffix(tail)
    }

    private struct Branch {
        let element: AXUIElement
        let clip: CGRect
        var inTabs = false
        var inPage = false
    }

    private struct Attributes {
        private static let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, "AXHidden", kAXTitleAttribute,
                                   kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXEnabledAttribute, kAXSelectedAttribute, kAXFocusedAttribute]
        private let values: [String: AnyObject]

        init?(_ element: AXUIElement) {
            // One round trip per node keeps the control scan within the same time limit on large windows.
            var result: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, Self.keys as CFArray, [], &result) == .success,
                  let list = result as? [AnyObject], list.count == Self.keys.count else { return nil }
            values = Dictionary(uniqueKeysWithValues: zip(Self.keys, list))
        }

        func get<T>(_ key: String) -> T? {
            guard let value = values[key] else { return nil }
            return AXUIElement.checkedAttribute(value, as: T.self)
        }
        var bounds: CGRect? {
            guard let position: AXValue = get(kAXPositionAttribute), let size: AXValue = get(kAXSizeAttribute),
                  AXValueGetType(position) == .cgPoint, AXValueGetType(size) == .cgSize else { return nil }
            var point = CGPoint.zero, extent = CGSize.zero
            guard AXValueGetValue(position, .cgPoint, &point), AXValueGetValue(size, .cgSize, &extent) else { return nil }
            return CGRect(origin: point, size: extent)
        }
        var label: String {
            for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute] {
                if let text: String = get(key), !text.isEmpty { return text }
            }
            return ""
        }
    }

    private static let roles: Set<String> = [
        "AXButton", "AXMenuButton", "AXPopUpButton", "AXMenuItem", "AXLink", "AXCheckBox", "AXRadioButton", "AXSwitch", "AXTab",
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXColorWell",
        "AXRow", "AXCell", "AXDateField", "AXTimeField", "AXListItem", "AXSplitter"
    ]
    private static let panes: Set<String> = ["AXScrollArea", "AXWebArea", "AXTable", "AXOutline", "AXList"]

    private static func children(_ element: AXUIElement, role: String, most: Int) -> [AXUIElement] {
        let visible = role == "AXTable" || role == "AXOutline" ? kAXVisibleRowsAttribute : kAXVisibleChildrenAttribute
        var result: CFArray?
        let keys = panes.contains(role) || role == "AXTabGroup" ? [visible, kAXChildrenAttribute] : [kAXChildrenAttribute]
        for key in keys {
            if AXUIElementCopyAttributeValues(element, key as CFString, 0, most, &result) == .success, let list = result as? [AXUIElement] { return list }
        }
        return []
    }

    private static func kind(_ branch: Branch, role: String, attributes: Attributes) -> String? {
        if role == "AXTab" || (role == "AXRadioButton" && (branch.inTabs || attributes.get(kAXSubroleAttribute) == "AXTabButton")) {
            return branch.inPage ? "PageTab" : "Tab"
        }
        if roles.contains(role) { return String(role.dropFirst(2)) }
        guard !panes.contains(role), !role.isEmpty, role != "AXStaticText" else { return nil }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(branch.element, &actions) == .success, let names = actions as? [String],
              names.contains(kAXPressAction) else { return nil }
        return "Control"
    }

    /// Where to press a control: its middle, except for a switch or a choice reported together with its words. That can be a whole row wide with
    /// nothing in the middle, while the box is at one end and the words, which work as well in a page, at the other. A sliding switch comes last.
    static func spot(_ kind: String, subrole: String?, in rect: CGRect, hits: (CGPoint) -> Bool = { _ in true }) -> CGPoint {
        guard ["CheckBox", "RadioButton", "Switch"].contains(kind), rect.width > rect.height * 3 else { return CGPoint(x: rect.midX, y: rect.midY) }
        let inset = min(rect.height / 2, 10), slides = kind == "Switch" || ["AXSwitch", "AXToggle"].contains(subrole)
        let left = CGPoint(x: rect.minX + inset, y: rect.midY), right = CGPoint(x: rect.maxX - inset, y: rect.midY)
        let usual = slides ? right : left, other = slides ? left : right
        return !hits(usual) && hits(other) ? other : usual
    }

    private static func item(_ element: AXUIElement, attributes: Attributes, kind: String, point: CGPoint) -> Item {
        let label = name(attributes.label, tab: kind == "Tab")
        var item = Item(kind: kind, name: label, point: point, enabled: attributes.get(kAXEnabledAttribute) ?? true,
                        selected: attributes.get(kAXSelectedAttribute) ?? false, focused: attributes.get(kAXFocusedAttribute) ?? false)
        // Never fetch the value of a text input to identify a control.
        switch kind {
        case "Tab", "PageTab", "RadioButton": item.selected = item.selected || element.attr(kAXValueAttribute) == true
        case "CheckBox", "Switch": item.checked = element.attr(kAXValueAttribute)
        default: break
        }
        return item
    }

    static func sources(front: pid_t?, target: pid_t?, windows: [WindowKey], display: CGRect) -> [pid_t] {
        var pids = [pid_t]()
        let normal = windows.filter { $0.solid && display.intersects($0.bounds) }
        for window in normal {
            let area = window.bounds.intersection(display)
            guard !pids.contains(window.pid), !normal.prefix(while: { $0 != window }).contains(where: { $0.bounds.contains(area) }) else { continue }
            pids.append(window.pid)
        }
        // Give the active and last-used apps priority, then include other exposed windows in stacking order.
        let priority = [front, target == front ? nil : target].compactMap { $0 }.filter { pids.contains($0) }
        return Array((priority + pids.filter { !priority.contains($0) }).prefix(3))
    }

    static func visible(front: pid_t?, target: pid_t?, windows: [WindowKey], display: CGRect, wide: Bool = true, depth: Depth = Depth()) async -> [Self] {
        let pids = sources(front: front, target: target, windows: windows, display: display)
        return await withTaskGroup(of: Self.self) { group in
            for pid in pids {
                group.addTask { read(pid: pid, windows: windows, display: display, wide: wide, depth: depth) }
            }
            var results = [pid_t: Self]()
            for await var controls in group {
                guard let pid = controls.window?.pid else { continue }
                if pid != front {
                    guard !controls.items.isEmpty else { continue }
                    controls.backgroundApp = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "another app"
                }
                controls.receivesKeys = pid == (target ?? front)
                results[pid] = controls
            }
            return pids.compactMap { results[$0] }
        }
    }

    private struct Node {
        var host: String?
        var item: Item?
        var children = [Branch]()
        /// Inside a pane, or not on show: looked at once the window's own controls have been.
        var later = false
        /// Something here could not be read, or there was more than was asked for.
        var cut = false
    }
    private static func visit(_ branch: Branch, key: WindowKey, windows: [WindowKey], siteKnown: Bool, most: Int) -> Node {
        let element = branch.element
        var node = Node()
        AXUIElementSetMessagingTimeout(element, 0.05)
        guard let attributes = Attributes(element) else { node.cut = true; return node }
        guard let role: String = attributes.get(kAXRoleAttribute), attributes.get("AXHidden") != true else { return node }
        let rect = attributes.bounds?.intersection(branch.clip)
        let pane = panes.contains(role)
        if let rect, rect.isEmpty && pane { return node }
        if role == "AXWebArea", !siteKnown { node.host = site(element.url) }
        if let rect, !rect.isEmpty, let kind = kind(branch, role: role, attributes: attributes) {
            let point = spot(kind, subrole: attributes.get(kAXSubroleAttribute), in: rect) { hit(at: $0, pid: key.pid) == element }
            if key.owns(point, in: windows) {
                var control = item(element, attributes: attributes, kind: kind, point: point)
                control.bounds = rect
                if !control.name.isEmpty || !["Row", "Cell", "Control"].contains(kind) { node.item = control }
            }
        }
        let clip = pane ? rect ?? branch.clip : branch.clip
        let found = children(element, role: role, most: most)
        // A page with nothing in it is one the browser is not reporting.
        node.cut = found.count == most || (role == "AXWebArea" && found.isEmpty)
        node.children = found.map {
            Branch(element: $0, clip: clip, inTabs: role == "AXTabGroup", inPage: branch.inPage || role == "AXWebArea")
        }
        node.later = pane || rect?.isEmpty == true
        return node
    }
    /// Each element costs its app a few round trips. Several are under way at once and the answers are put back in order.
    private static func visit(_ batch: [Branch], key: WindowKey, windows: [WindowKey], siteKnown: Bool, most: Int) -> [Node] {
        guard batch.count > 1 else { return batch.map { visit($0, key: key, windows: windows, siteKnown: siteKnown, most: most) } }
        return Array(unsafeUninitializedCapacity: batch.count) { nodes, count in
            nonisolated(unsafe) let nodes = nodes, batch = batch
            DispatchQueue.concurrentPerform(iterations: batch.count) { index in
                (nodes.baseAddress.unsafelyUnwrapped + index).initialize(to: visit(batch[index], key: key, windows: windows, siteKnown: siteKnown, most: most))
            }
            count = batch.count
        }
    }

    static func read(pid: pid_t?, windows: [WindowKey], display: CGRect, wide: Bool = true, depth: Depth = Depth()) -> Self {
        guard let pid, pid != getpid(), AXIsProcessTrusted() else { return Self() }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        guard let window: AXUIElement = app.attr(kAXFocusedWindowAttribute) ?? app.attr(kAXMainWindowAttribute) else { return Self() }
        AXUIElementSetMessagingTimeout(window, 0.05)
        guard let bounds = window.bounds, bounds.intersects(display),
              let key = windows.first(where: { $0.pid == pid && $0.solid && $0.bounds.integral == bounds.integral }) else { return Self() }
        let document: String? = window.attr(kAXDocumentAttribute)
        var result = Self(window: key, host: site(document.flatMap(URL.init(string:))))
        result.heading = window.title
        if result.host == nil { result.title = name(result.heading) }
        let deadline = Marks.now + depth.seconds
        var queue = [Branch(element: window, clip: bounds.intersection(display))]
        var content = [Branch]()
        var index = 0, cut = false
        // Get the window controls first so long lists and web pages can't crowd them out.
        while index < depth.nodes, Marks.now < deadline, !Task.isCancelled {
            if index == queue.count {
                guard !content.isEmpty else { result.whole = !cut; break }
                queue += content
                content.removeAll(keepingCapacity: true)
            }
            let batch = Array(queue[index..<min(queue.count, index + (wide ? 8 : 1), depth.nodes)])
            index += batch.count
            for node in visit(batch, key: key, windows: windows, siteKnown: result.host != nil, most: depth.children) {
                cut = cut || node.cut
                if result.host == nil { result.host = node.host }
                if let item = node.item { result.items.append(item) }
                if node.later { content += node.children } else { queue += node.children }
            }
        }
        return result
    }
}

extension WindowControls {
    private static func hit(at point: CGPoint, pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &found) == .success else { return nil }
        return found
    }

    static func setting(_ item: Item, pid: pid_t) -> Bool? {
        guard let element = hit(at: item.point, pid: pid), let info = Attributes(element), let role: String = info.get(kAXRoleAttribute),
              role == "AX" + item.kind, name(info.label) == item.name else { return nil }
        if role == kAXRadioButtonRole, info.get(kAXSelectedAttribute) == true { return true }
        return element.attr(kAXValueAttribute)
    }

    static func reaches(_ pid: pid_t, at point: CGPoint, owner: pid_t, windows: @autoclosure () -> [WindowKey]) -> Bool {
        if owner > 0, owner != getpid() { return owner == pid }
        return windows().first { $0.pid != getpid() && $0.bounds.contains(point) }?.pid == pid
    }

    // A floating dialog may cover a control without appearing in the list of normal windows.
    static func onTop(_ place: CGRect, at point: CGPoint, pid: pid_t) -> Bool {
        var top: AXUIElement?, owner: pid_t = 0
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        if AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &top) == .success, let top {
            AXUIElementGetPid(top, &owner)
        }
        guard reaches(pid, at: point, owner: owner, windows: WindowKey.visible()) else { return false }
        guard let frame = hit(at: point, pid: pid)?.bounds else { return true }
        // The control itself or something inside it. Anything larger is around it or over it, and the picture is left to tell which.
        return place.insetBy(dx: -3, dy: -3).contains(frame)
    }
}

extension WindowControls {
    /// The smallest listed control a point lies on.
    func item(at point: CGPoint) -> Item? {
        items.filter { $0.bounds?.contains(point) == true }.min { ($0.bounds.map { $0.width * $0.height } ?? 0) < ($1.bounds.map { $0.width * $0.height } ?? 0) }
    }
    /// Whether a control of this name is still what its app has at a point, wherever it has moved to under it. Nil when the app does not say:
    /// browsers often answer for their own tabs and buttons with the page or a pane around them.
    static func holds(_ item: Item, at point: CGPoint, pid: pid_t) -> Bool? {
        guard !item.name.isEmpty else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &found) == .success, var element = found else { return nil }
        let around = item.bounds.flatMap { place in found?.bounds.map { $0.width * $0.height > 4 * place.width * place.height } } ?? false
        for _ in 0..<12 {
            AXUIElementSetMessagingTimeout(element, 0.05)
            guard let attributes = Attributes(element) else { return nil }
            if name(attributes.label, tab: item.kind == "Tab") == item.name { return true }
            guard let parent: AXUIElement = element.attr(kAXParentAttribute) else { break }
            element = parent
        }
        return around ? nil : false
    }
    /// Whether two titles of a window name one page: a browser puts a note of its own (“Audio playing”) behind the page's name while it makes a sound.
    static func samePage(_ one: String, _ other: String) -> Bool {
        if one == other { return true }
        let parts = [one, other].map { $0.components(separatedBy: " - ") }.sorted { $0.count < $1.count }, short = parts[0], long = parts[1]
        guard short.count > 1, long.count == short.count + 1, short[0] == long[0] else { return false }
        return long.indices.dropFirst().contains { Array(long[..<$0] + long[($0 + 1)...]) == short }
    }
    static func heading(_ pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        guard let window: AXUIElement = app.attr(kAXFocusedWindowAttribute) ?? app.attr(kAXMainWindowAttribute) else { return nil }
        return window.attr(kAXTitleAttribute)
    }
}

extension WindowKey {
    func owns(_ point: CGPoint, in windows: [WindowKey]) -> Bool {
        windows.first { $0.solid && $0.bounds.contains(point) } == self
    }
}

extension Shot {
    package func masked(jpeg: Data, keeping windows: [CGRect]) -> Shot {
        var copy = Shot(jpeg: jpeg, width: width, height: height, bounds: bounds)
        copy.controls = controls.filter { group in
            guard let window = group.window else { return false }
            return windows.contains { $0.integral == window.bounds.integral }
        }
        return copy
    }

    /// The same picture with every listed control inside one place (screen points) left off the list, as a list that missed it would be.
    package func unlisted(_ place: CGRect) -> Shot {
        var copy = self
        copy.controls = controls.map { group in
            var group = group
            group.items.removeAll { place.insetBy(dx: -2, dy: -2).contains($0.point) }
            return group
        }
        return copy
    }
    /// How many controls are listed, how many of them inside one place, and how much text the list comes to.
    package func listed(in place: CGRect? = nil) -> Int {
        controls.reduce(0) { $0 + $1.items.count(where: { place?.insetBy(dx: -2, dy: -2).contains($0.point) ?? true }) }
    }
    package var listBytes: Int { controlText(in: self).utf8.count }
    /// How many listed controls are what lies at their own point in their window (`WindowControls.onTop`), of how many that have a place.
    package var onTop: (held: Int, of: Int) {
        var held = 0, all = 0
        for group in controls {
            guard let pid = group.window?.pid else { continue }
            for item in group.items {
                guard let place = item.bounds else { continue }
                all += 1
                if WindowControls.onTop(place, at: item.point, pid: pid) { held += 1 }
            }
        }
        return (held, all)
    }

    /// How the listed controls answer to being asked for by name at their own point, for a window nothing has happened to: still there, not found, or no answer.
    package var named: (held: Int, lost: Int, silent: Int) {
        var held = 0, lost = 0, silent = 0
        for group in controls {
            guard let pid = group.window?.pid else { continue }
            for item in group.items {
                switch WindowControls.holds(item, at: item.point, pid: pid) {
                case true?: held += 1
                case false?: lost += 1
                case nil: silent += 1
                }
            }
        }
        return (held, lost, silent)
    }
    /// Where the listed controls are, for a probe to ask about each.
    package var points: [CGPoint] { controls.flatMap { $0.items.map(\.point) } }

    /// The same count, and for the controls that do not pass, their kinds and the kind of thing their app says is at their point instead
    /// (around the control, or somewhere else). For finding out why a window's controls do not pass; kinds only, never a label.
    package var onTopDetail: (held: Int, of: Int, kinds: [String: Int], found: [String: Int]) {
        var held = 0, all = 0, kinds = [String: Int](), over = [String: Int]()
        for group in controls {
            guard let pid = group.window?.pid else { continue }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.05)
            for item in group.items {
                guard let place = item.bounds else { continue }
                all += 1
                if WindowControls.onTop(place, at: item.point, pid: pid) { held += 1; continue }
                kinds[item.kind, default: 0] += 1
                var found: AXUIElement?
                guard AXUIElementCopyElementAtPosition(app, Float(item.point.x), Float(item.point.y), &found) == .success, let found else { continue }
                let role = found.attr(kAXRoleAttribute) as String? ?? "?"
                let around = found.bounds.map { $0.insetBy(dx: -3, dy: -3).contains(place) } ?? false
                over[role + (around ? " around it" : " elsewhere"), default: 0] += 1
            }
        }
        return (held, all, kinds, over)
    }

    func controlText(in frame: Shot) -> String {
        controls.map { $0.text(in: frame) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
