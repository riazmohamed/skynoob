import AppKit
import ImageIO
import ScreenCaptureKit
import Synchronization
import VideoToolbox
import Vision

private final class DisplayFilter: @unchecked Sendable {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let filter: SCContentFilter
    /// This app's own windows are left out. They cannot be while it has none on screen.
    let alone: Bool
    init(id: CGDirectDisplayID, bounds: CGRect, filter: SCContentFilter, alone: Bool) {
        self.id = id; self.bounds = bounds; self.filter = filter; self.alone = alone
    }
}

/// The screen as a running stream: holds the newest frame and remembers when the picture last changed.
private final class Feed: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let alone: Bool
    private let lock = NSLock()
    private var stream: SCStream?
    private var frame: CVPixelBuffer?
    private var encoded: Shot?
    private var frameAt = 0.0, tickAt = Marks.now
    /// How much of the picture each recent frame redrew, newest last.
    private var redraws = [(at: Double, share: Double)]()
    private var dead = false
    private let queue = DispatchQueue(label: "skynoob.eyes", qos: .userInteractive)

    init(_ display: DisplayFilter, width: Int, height: Int) async throws {
        id = display.id; bounds = display.bounds; alone = display.alone
        super.init()
        let config = SCStreamConfiguration()
        config.width = width; config.height = height
        config.showsCursor = false
        config.capturesAudio = false
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let stream = SCStream(filter: display.filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        lock.withLock { self.stream = stream }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let now = Marks.now
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        let complete = (info?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) == .complete
        guard complete, let buffer = sample.imageBuffer else { lock.withLock { tickAt = now }; return }
        var share = 1.0
        if let rects = info?[.dirtyRects] as? [NSDictionary] {
            let area = rects.compactMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }.reduce(0.0) { $0 + Double($1.width * $1.height) }
            share = min(1, area / Double(max(1, CVPixelBufferGetWidth(buffer) * CVPixelBufferGetHeight(buffer))))
        }
        lock.withLock {
            frame = buffer; frameAt = now; tickAt = now; encoded = nil
            redraws.append((now, share))
            if redraws.count > 240 { redraws.removeFirst(redraws.count - 240) }
        }
    }
    func stream(_ stream: SCStream, didStopWithError error: any Error) { lock.withLock { dead = true } }

    /// The newest frame, or nil when the stream has gone quiet for too long to be trusted.
    var newest: (buffer: CVPixelBuffer, at: Double, encoded: Shot?)? {
        lock.withLock {
            guard !dead, let frame, Marks.now - tickAt < 2 else { return nil }
            return (frame, frameAt, encoded)
        }
    }
    func keep(_ shot: Shot, at time: Double) {
        // A newer frame may have arrived during JPEG encoding.
        lock.withLock { if !dead, frameAt == time { encoded = shot } }
    }
    /// The largest redraw between two moments: what the screen was already doing on its own (a video, an animation).
    func busiest(from start: Double, to end: Double) -> Double {
        lock.withLock { redraws.filter { $0.at > start && $0.at <= end }.map(\.share).max() ?? 0 }
    }
    /// When the picture last redrew more than `bar` of itself after `start`.
    func lastChange(over bar: Double, after start: Double) -> Double? {
        lock.withLock { redraws.last { $0.at > start && $0.share > bar }?.at }
    }
    var alive: Bool { lock.withLock { !dead && (frame == nil || Marks.now - tickAt < 2) } }
    func stop() {
        let stream = lock.withLock { dead = true; frame = nil; encoded = nil; let old = self.stream; self.stream = nil; return old }
        stream?.stopCapture { _ in }
    }
}

/// What the last step was, for how long the screen is given to react to it.
package enum Settle: Sendable {
    /// Anything ordinary, going back or forward in a page or a folder, and opening an app or an address.
    case step, turn, open

    /// When the wait is over: `first` seconds after a step nothing visible came of, or once nothing has changed for `calm`, and never later than `most`.
    /// A click that itself took long, on a busy Mac, does not use up the screen's time to react: that is at least 95 ms from its end (`done`).
    func due(since: Double, done: Double = 0, changed: Double?) -> Double {
        let (first, calm, most) = switch self {
        case .step: (0.15, 0.1, 0.6)
        // A page comes back in one go or in two: it gets as long to start as the slow picture used to give it, and longer to finish than a click.
        case .turn: (0.43, 0.15, 0.9)
        case .open: (0.9, 0.3, 1.5)
        }
        return min(changed.map { $0 + calm } ?? max(since + first, done + 0.095), max(since, done) + most)
    }
}

/// Looks at the display the user is working on, leaving this app's own windows out. Reads writing only when asked to (`words`).
package final class Eyes: Sendable {
    private let cache = Mutex<DisplayFilter?>(nil)
    private let feed = Mutex<Feed?>(nil)
    /// Which recogniser suited the pane last read.
    private let suited = Mutex<(rect: CGRect, careful: Bool, at: Double)?>(nil)
    private struct View { let layout: ScreenLayout, id: CGDirectDisplayID, crop: CGRect? }
    private let view = Mutex<View?>(nil)
    func resetView() { view.withLock { $0 = nil } }
    func select(_ call: ToolCall, from shot: Shot) throws -> String {
        guard let layout = shot.layout, layout == .current(), var id = shot.displayID else { throw Issue("Display layout changed") }
        if call.name == .display {
            guard let next = CGDirectDisplayID(exactly: try call.arguments.integer("id")), layout.monitor(next) != nil else { throw Issue("Display unavailable") }
            id = next
        }
        let crop = call.name == .zoom ? try call.region() : nil
        view.withLock { $0 = View(layout: layout, id: id, crop: crop) }
        return crop == nil ? "Full display \(id)" : "Zoomed display \(id)"
    }
    private let live: Bool
    private let side: Double
    private let prewarm: Bool
    private let quality: Double
    private let webp: Bool
    private let ready: Bool, wide: Bool, pause: Pause
    package init(live: Bool = true, side: Int = 1568, prewarm: Bool = true, quality: Double = 0.7, webp: Bool = false,
                 ready: Bool = false, wide: Bool = true, brisk: Bool = true) {
        self.live = live; self.side = Double(side); self.prewarm = prewarm; self.quality = quality; self.webp = webp
        self.ready = ready; self.wide = wide; pause = Pause(exact: brisk)
    }

    /// The controls read ahead of a look, with what they were read from.
    private struct Listing {
        let began: Double, front: pid_t?, target: pid_t?, display: CGRect, windows: [WindowKey], sketch: Sketch, ground: Sketch.Ground
        let controls: Task<[WindowControls], Never>
        /// The apps whose windows had moved on by the very next frame, such as one playing a video.
        let restless: Task<Set<pid_t>, Never>
    }
    private let listing = Mutex<(ahead: Listing?, acted: Double)>((nil, 0))
    /// The screen just before the last input or in the last look, whichever came later, and when each app was last seen moving on its own.
    private let motion = Mutex<(before: Task<Sketch, Never>?, restless: [pid_t: Double])>((nil, [:]))
    /// The frame just before the last input, boiled down to one number.
    private let glimpse = Mutex<(at: Double, mark: Task<UInt64, Never>)?>(nil)
    private func restless() -> Set<pid_t> { motion.withLock { Set($0.restless.filter { Marks.now - $0.value < 5 }.keys) } }
    /// These windows changed since `listing` was read. In the window being worked in that says nothing just after an input: it is what the input did.
    private func moved(_ changed: Set<pid_t>, since listing: (began: Double, front: pid_t?, target: pid_t?)) {
        let reacting = listing.began - self.listing.withLock { $0.acted } < 1
        let own = reacting ? changed.filter { $0 != listing.front && $0 != listing.target } : changed
        motion.withLock { for pid in own { $0.restless[pid] = Marks.now } }
    }
    /// Input is about to go out (`next`) or has gone out: what was read before it no longer counts.
    package func forget(next: Bool = false) {
        listing.withLock { $0 = (nil, Marks.now) }
        guard next, ready, let frame = feed.withLock({ $0 })?.newest else { return }
        let still = StillFrame(buffer: frame.buffer)
        remember(frame.buffer)
        let mark = Task.detached(priority: .userInitiated) { Self.mark(of: still.buffer) }
        glimpse.withLock { $0 = (frame.at, mark) }
    }
    @discardableResult private func remember(_ frame: CVPixelBuffer) -> Task<Sketch, Never>? {
        guard ready else { return nil }
        let still = StillFrame(buffer: frame)
        let before = Task.detached(priority: .userInitiated) { Sketch(still.buffer) }
        motion.withLock { $0.before = before }
        return before
    }
    /// Every pixel of a frame in one number: two frames with the same one look exactly the same.
    static func mark(of buffer: CVPixelBuffer) -> UInt64 {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
        let pairs = CVPixelBufferGetWidth(buffer) / 2, stride = CVPixelBufferGetBytesPerRow(buffer)
        var mark: UInt64 = 14_695_981_039_346_656_037
        for row in 0..<CVPixelBufferGetHeight(buffer) {
            let line = (base + row * stride).assumingMemoryBound(to: UInt64.self)
            for pair in 0..<pairs { mark = (mark ^ line[pair]) &* 1_099_511_628_211 }
        }
        return mark
    }
    /// Whether the screen looks any different from just before the last input: one pixel is enough, so a blinking caret or a video says yes.
    /// Nil when there is nothing to tell it by.
    package func stirred() async -> Bool? {
        guard let before = glimpse.withLock({ $0 }), let frame = feed.withLock({ $0 })?.newest else { return nil }
        guard frame.at != before.at else { return false }
        return await before.mark.value != Self.mark(of: frame.buffer)
    }
    /// The same, waiting up to `within` seconds for the difference to show. With nothing to compare against it cannot tell, and says yes.
    package func reacted(within: Double = 0.4) async -> Bool {
        let began = Marks.now
        repeat {
            guard await stirred() == false else { return true }
            try? await Task.sleep(for: .milliseconds(8))
        } while !Task.isCancelled && Marks.now - began < within
        return false
    }

    /// The controls on show, read ahead when that still stands, so a look taken straight after pays nothing for them again.
    func listed(target: pid_t?) async -> [WindowControls] {
        await prepare(target: target)
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let known = listing.withLock({ $0.ahead }), known.front == front, known.target == target, Marks.now - known.began < 1 { return await known.controls.value }
        return await read(target: target, depth: WindowControls.Depth())
    }
    func read(target: pid_t?, depth: WindowControls.Depth) async -> [WindowControls] {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, display = CGDisplayBounds(Self.display())
        let windows = WindowKey.marked(WindowKey.desktop(), apps: [front, target], display: display)
        return await WindowControls.visible(front: front, target: target, windows: windows, display: display, wide: wide, depth: depth)
    }

    /// Makes the next look ready: reads the controls and encodes the newest frame. Does nothing while what is ready still stands.
    package func prepare(target: pid_t?) async {
        guard ready, live, view.withLock({ $0 }) == nil, let feed = feed.withLock({ $0 }), let frame = feed.newest else { return }
        let began = Marks.now, front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let known = listing.withLock { $0.ahead }
        if let known, known.front == front, known.target == target, began - known.began < 1, await stands(known) { return }
        let all = WindowKey.desktop(), id = Self.activeDisplay(in: all), display = CGDisplayBounds(id)
        let windows = WindowKey.marked(all, apps: [front, target], display: display)
        let sketch = Sketch(frame.buffer), ground = Sketch.Ground(windows, display: display, over: sketch)
        let controls = Task.detached(priority: .userInitiated) { [wide] in
            await WindowControls.visible(front: front, target: target, windows: windows, display: display, wide: wide)
        }
        let restless = Task.detached(priority: .userInitiated) { [self, feed, at = frame.at] in
            while Marks.now - began < 0.08 {
                if let next = feed.newest, next.at > at {
                    let moving = sketch.changed(to: Sketch(next.buffer), on: ground) ?? []
                    moved(moving, since: (began, front, target))
                    return moving
                }
                try? await Task.sleep(for: .milliseconds(6))
            }
            return Set<pid_t>()
        }
        listing.withLock { state in
            guard began >= state.acted else { return }
            state.ahead = Listing(began: began, front: front, target: target, display: display, windows: windows, sketch: sketch, ground: ground,
                                  controls: controls, restless: restless)
        }
        if prewarm { _ = try? await capture(on: id) }
    }
    /// What was read ahead, when it was read from this same screen and is recent.
    private func ahead(front: pid_t?, target: pid_t?, windows: [WindowKey], display: CGRect) -> Listing? {
        guard ready, let known = listing.withLock({ $0.ahead }), known.front == front, known.target == target, known.display == display,
              known.windows == windows, Marks.now - known.began < 2 else { return nil }
        return known
    }
    /// Nothing has been done since, and the windows still look the same. The one in front and the one being worked in have to; one behind them
    /// that was moving on its own already says nothing by moving on.
    private func stands(_ known: Listing) async -> Bool {
        guard let frame = feed.withLock({ $0 })?.newest, listing.withLock({ $0.acted }) <= known.began,
              let changed = known.sketch.changed(to: Sketch(frame.buffer), on: known.ground) else { return false }
        if changed.isEmpty { return true }
        let before = restless()
        moved(changed, since: (known.began, known.front, known.target))
        guard !changed.contains(where: { $0 == known.front || $0 == known.target }) else { return false }
        if changed.isSubset(of: before) { return true }
        return await changed.isSubset(of: known.restless.value.union(before))
    }

    package static func display() -> CGDirectDisplayID { activeDisplay() }
    static func activeDisplay(in windows: [WindowKey] = WindowKey.desktop()) -> CGDirectDisplayID {
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let window = windows.first(where: { $0.pid == pid && $0.bounds.height > 40 }) {
            var id: CGDirectDisplayID = 0, count: UInt32 = 0
            if CGGetDisplaysWithPoint(CGPoint(x: window.bounds.midX, y: window.bounds.midY), 1, &id, &count) == .success, count == 1 { return id }
        }
        return CGMainDisplayID()
    }

    private func display(_ id: CGDirectDisplayID = Eyes.activeDisplay()) async throws -> DisplayFilter {
        let began = Marks.now
        let bounds = CGDisplayBounds(id)
        if let known = cache.withLock({ $0 }), known.id == id, known.bounds == bounds { return known }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let screen = content.displays.first(where: { $0.displayID == id }) else { throw Issue("Display unavailable") }
        let own = content.applications.filter { $0.processID == getpid() }
        let filter = SCContentFilter(display: screen, excludingApplications: own, exceptingWindows: [])
        filter.includeMenuBar = true
        let fresh = DisplayFilter(id: id, bounds: bounds, filter: filter, alone: !own.isEmpty)
        cache.withLock { $0 = fresh }
        Marks.note("find display", since: began)
        return fresh
    }
    /// One screen point per pixel is enough to read and locate controls; `side` caps the longest edge.
    private func size(_ bounds: CGRect) -> (width: Int, height: Int) {
        let scale = min(1, side / max(bounds.width, bounds.height, 1))
        return (Int((bounds.width * scale).rounded()), Int((bounds.height * scale).rounded()))
    }
    package static func keepProbe(_ image: CGImage, in folder: String?) throws -> URL? {
        guard let folder else { return nil }
        guard !folder.isEmpty, !folder.hasPrefix("--") else { throw Issue("Choose a folder for --keep") }
        let file = URL(fileURLWithPath: folder, isDirectory: true).appending(path: "skynoob-words-\(UUID().uuidString).png")
        let bytes = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil) else { throw Issue("Could not encode the picture") }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw Issue("Could not encode the picture") }
        let descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Issue("Could not create a private picture") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: bytes as Data)
        try handle.close()
        return file
    }
    private func encode(_ image: CGImage, bounds: CGRect) throws -> Shot {
        let began = Marks.now
        let light = webp ? LightPicture.start(image, quality: quality) : nil
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { throw Issue("Could not encode the screen") }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw Issue("Could not encode the screen") }
        Marks.note("encode", since: began, phase: .encode)
        var shot = Shot(jpeg: data as Data, width: image.width, height: image.height, bounds: bounds)
        shot.light = light
        return shot
    }

    /// One app's front window by itself on an empty screen, with its controls read as if it were in front: for a check on a real app that
    /// must show nothing else of the owner's. The window is photographed alone, so what lies over or beside it is never in the picture.
    /// `inside` keeps one part of the window (screen points) and leaves out the rest, picture and controls alike.
    package func alone(_ pid: pid_t, inside: CGRect? = nil) async throws -> Shot {
        guard CGPreflightScreenCaptureAccess() else { throw Issue.screenOff }
        let display = CGDisplayBounds(CGMainDisplayID()), app = AXUIElementCreateApplication(pid)
        // Every window is looked through, on this desktop or another: the check must not depend on what the owner has in front.
        let everywhere = WindowKey.visible(CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
        guard let window: AXUIElement = app.attr(kAXFocusedWindowAttribute) ?? app.attr(kAXMainWindowAttribute), let frame = window.bounds,
              display.contains(frame), let key = everywhere.first(where: { $0.pid == pid && $0.level == 0 && $0.bounds.integral == frame.integral })
        else { throw Issue("No whole window of that app on the main display") }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let source = content.windows.first(where: { $0.windowID == key.id }) else { throw Issue("That window cannot be photographed") }
        let (width, height) = size(display)
        let scale = Double(width) / display.width
        let config = SCStreamConfiguration()
        config.width = Int((frame.width * scale).rounded()); config.height = Int((frame.height * scale).rounded())
        config.showsCursor = false; config.capturesAudio = false; config.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: source), configuration: config)
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Issue("Could not draw the picture") }
        canvas.setFillColor(CGColor(gray: 0.25, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        func place(_ rect: CGRect) -> CGRect {
            CGRect(x: (rect.minX - display.minX) * scale, y: Double(height) - (rect.maxY - display.minY) * scale, width: rect.width * scale, height: rect.height * scale)
        }
        let kept = inside.map { $0.intersection(frame) } ?? frame
        canvas.clip(to: place(kept))
        canvas.draw(image, in: place(frame))
        guard let whole = canvas.makeImage() else { throw Issue("Could not draw the picture") }
        var shot = try encode(whole, bounds: display)
        var controls = WindowControls.read(pid: pid, windows: [key], display: display)
        controls.receivesKeys = true
        controls.items.removeAll { !kept.contains($0.point) }
        shot.windows = [key]; shot.controls = [controls]
        return shot
    }

    /// Starts the screen stream ahead of the first look. Does nothing when the stream is switched off.
    package func open() async {
        guard live, !Task.isCancelled, CGPreflightScreenCaptureAccess() else { return }
        // A background window-list read can stall AppKit's pending window changes for half a second.
        let id = await MainActor.run { Self.activeDisplay() }
        if prewarm { _ = try? await capture(on: id) }
        else { _ = try? await running(id) }
    }
    package func close() { feed.withLock { let old = $0; $0 = nil; return old }?.stop() }

    private func running(_ id: CGDirectDisplayID = Eyes.activeDisplay()) async throws -> Feed {
        try Task.checkCancellation()
        let display = try await display(id)
        try Task.checkCancellation()
        if let current = feed.withLock({ $0 }), current.id == display.id, current.bounds == display.bounds, current.alive { return current }
        close()
        let began = Marks.now
        let (width, height) = size(display.bounds)
        let fresh: Feed
        do { fresh = try await Feed(display, width: width, height: height) }
        catch { cache.withLock { $0 = nil }; throw Issue("Could not capture the screen") }
        // Two looks can ask at once; the first stream to start is kept.
        let kept = feed.withLock { current -> Feed? in
            guard !Task.isCancelled else { return nil }
            if let current, current.id == fresh.id, current.bounds == fresh.bounds, current.alive { return current }
            current?.stop()
            current = fresh; return fresh
        }
        if kept !== fresh { fresh.stop() }
        guard let kept else { throw CancellationError() }
        Marks.note("start stream", since: began)
        return kept
    }

    package func capture(target: pid_t? = nil, uncached: Bool = false) async throws -> Shot {
        guard CGPreflightScreenCaptureAccess() else { throw Issue.screenOff }
        let began = Marks.now
        let all = WindowKey.desktop()
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let layout = ScreenLayout.current()
        let selection = view.withLock { value in
            if value?.layout != layout { value = nil }
            return value
        }
        let id = selection?.id ?? Self.activeDisplay(in: all)
        let display = selection?.crop ?? CGDisplayBounds(id)
        let windows = WindowKey.marked(all, apps: [pid, target], display: CGDisplayBounds(id))
        let known = uncached || selection != nil ? nil : ahead(front: pid, target: target, windows: windows, display: display)
        let read: @Sendable () async -> [WindowControls] = { [wide] in
            await WindowControls.visible(front: pid, target: target, windows: windows, display: display, wide: wide)
        }
        async let listed: (controls: [WindowControls], ahead: Bool) = {
            if let known, await stands(known) { return (await known.controls.value, true) }
            return (await read(), false)
        }()
        // A failure can leave a partial effect newer than the stream's last encoded frame.
        var shot: Shot
        if selection?.crop != nil {
            guard let (image, area) = await picture(of: display, limit: side) else { throw Issue("Could not capture zoomed region") }
            shot = try encode(image, bounds: area)
        } else { shot = try await (uncached ? once(id) : capture(on: id)) }
        if uncached, selection == nil, let feed = feed.withLock({ $0 }), feed.id == id, let frame = feed.newest { shot.sketch = remember(frame.buffer) }
        // The picture, and then how much longer the look waited for the list of controls.
        let pictured = Marks.now
        Marks.current?.measure(.picture, since: began, until: pictured)
        shot.layout = layout; shot.displayID = id
        if layout.monitors.count > 1 { shot.elsewhere = layout.elsewhere(id, WindowKey.listed()) }
        shot.windows = windows.filter { $0.bounds.intersects(display) }
        var (fresh, early) = await listed
        // Something was drawn while the picture was being taken: the list has to be as new as the picture.
        if early, let known {
            if await stands(known) { Marks.remark("controls read ahead") } else { fresh = await read() }
        }
        Marks.current?.measure(.controls, since: pictured)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { shot.controls = fresh }
        return shot
    }

    private func capture(on id: CGDirectDisplayID) async throws -> Shot {
        guard live else { return try await once(id) }
        let began = Marks.now
        guard let feed = try? await running(id) else { try Task.checkCancellation(); return try await once(id) }
        var frame = feed.newest
        while frame == nil, feed.alive, Marks.now - began < 1.5 {
            try await Task.sleep(for: .milliseconds(4))
            frame = feed.newest
        }
        // A stream that stopped or never produced a frame is not trusted: take a picture the slow way and restart it next time.
        guard let frame else { close(); return try await once(id) }
        Marks.note("frame age", since: frame.at)
        let sketch = remember(frame.buffer)
        if var encoded = frame.encoded { Marks.remark("frame already encoded"); encoded.sketch = sketch; return encoded }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(frame.buffer, options: nil, imageOut: &image)
        guard let image else { return try await once(id) }
        var shot = try encode(image, bounds: feed.bounds)
        shot.sketch = sketch
        if prewarm { feed.keep(shot, at: frame.at) }
        return shot
    }

    private func once(_ id: CGDirectDisplayID) async throws -> Shot {
        let display = try await display(id)
        let (width, height) = size(display.bounds)
        let config = SCStreamConfiguration()
        config.width = width; config.height = height
        config.showsCursor = false
        config.capturesAudio = false
        let began = Marks.now
        let image: CGImage
        do { image = try await SCScreenshotManager.captureImage(contentFilter: display.filter, configuration: config) }
        catch {
            cache.withLock { $0 = nil }
            throw Issue("Could not capture the screen")
        }
        Marks.note("capture", since: began)
        return try encode(image, bounds: display.bounds)
    }

    package var waitingForFrame: Bool { live && feed.withLock({ $0 })?.newest == nil }

    // Without a scroll position or before-frame, a successful first scroll could be repeated.
    @MainActor package func readyToWatch() async -> Bool {
        guard live else { return false }
        let deadline = Marks.now + 0.3
        repeat {
            if feed.withLock({ $0 })?.newest != nil { return true }
            try? await Task.sleep(for: .milliseconds(8))
        } while !Task.isCancelled && Marks.now < deadline
        return false
    }

    /// A coarse grid of brightness over one part of the screen (in screen points), read from the newest frame. Nil when no stream is running to read from.
    package func patch(_ rect: CGRect) -> [UInt8]? {
        guard live, let feed = feed.withLock({ $0 }), let frame = feed.newest else { return nil }
        let area = rect.intersection(feed.bounds)
        guard area.width > 8, area.height > 8 else { return nil }
        let buffer = frame.buffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var cells = [UInt8]()
        cells.reserveCapacity(Self.grid * Self.grid)
        for j in 0..<Self.grid {
            for i in 0..<Self.grid {
                let px = (area.minX - feed.bounds.minX + area.width * (Double(i) + 0.5) / Double(Self.grid)) * Double(width) / feed.bounds.width
                let py = (area.minY - feed.bounds.minY + area.height * (Double(j) + 0.5) / Double(Self.grid)) * Double(height) / feed.bounds.height
                let at = pixels + min(height - 1, max(0, Int(py))) * row + min(width - 1, max(0, Int(px))) * 4
                cells.append(UInt8((Int(at[0]) + Int(at[1]) + Int(at[2])) / 3))
            }
        }
        return cells
    }
    private static let grid = 40
    /// Whether what a drawing was made on is still in its place. Nil without a running stream of that display, or with one that shows the
    /// drawing itself.
    func glance(at footing: Footing, of spot: Footing.Spot) -> Footing.Glance? {
        guard live, let feed = feed.withLock({ $0 }), feed.alone, feed.bounds == footing.display, let frame = feed.newest else { return nil }
        return footing.glance(at: frame.buffer, taken: frame.at, of: spot)
    }
    /// Whether that part of the screen now looks different from `before`, waiting a moment for the change to show. Judged on that part alone,
    /// so a video or a window appearing elsewhere does not count. With nothing to compare against it cannot tell, and says yes.
    package func changed(from before: [UInt8]?, in rect: CGRect, within: Double = 0.5) async -> Bool {
        guard let before else { return true }
        let began = Marks.now
        repeat {
            if let now = patch(rect), now.count == before.count {
                let different = zip(before, now).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 12 ? 1 : 0) }
                if different * 1000 >= before.count * 12 { return true }
            }
            try? await Task.sleep(for: .milliseconds(10))
        } while !Task.isCancelled && Marks.now - began < within
        return false
    }

    /// Whether what a picture showed at a point has gone from there since, so that a click planned from it would land on something else. A place
    /// that looks the same is taken for the same at once, and so is a listed control its app still has there, whatever moves on it. Without
    /// one to ask about, a place that looks quite different has to be in another page by now, or in an app that is not moving by itself
    /// (`first`: nothing else was done from that picture, which would explain it, and the place was not just picked again from a newer one).
    package func gone(_ point: CGPoint, since shot: Shot, first: Bool) async -> Bool {
        guard let before = await shot.sketch?.value, let feed = feed.withLock({ $0 }), feed.id == shot.displayID, let frame = feed.newest else { return false }
        let view = shot.controls.first { $0.window?.owns(point, in: shot.windows) == true }, item = view?.item(at: point)
        let near = CGRect(x: point.x - 120, y: point.y - 60, width: 240, height: 120)
        let place = item?.bounds.map { $0.intersection(near) } ?? near.insetBy(dx: 60, dy: 30)
        guard let seen = before.difference(to: Sketch(frame.buffer), in: place, of: shot.bounds), seen.cells > 6, seen.share > 0.03,
              let pid = view?.window?.pid ?? shot.windows.first(where: { $0.owns(point, in: shot.windows) })?.pid else { return false }
        let now = await Task.detached(priority: .userInitiated) {
            let held = item.flatMap { WindowControls.holds($0, at: point, pid: pid) }
            return (held, held == nil && view != nil ? WindowControls.heading(pid) : nil)
        }.value
        let elsewhere = view.flatMap { view in now.1.map { !WindowControls.samePage($0, view.heading) } } ?? false
        return Self.lost(held: now.0, share: seen.share, elsewhere: elsewhere, first: first, restless: restless().contains(pid))
    }
    /// `held` is the app's own answer, `share` how much of the place looks different, `elsewhere` that the window is on another page by its title.
    static func lost(held: Bool?, share: Double, elsewhere: Bool, first: Bool, restless: Bool) -> Bool {
        if let held { return !held }
        return share >= 0.12 && (elsewhere || (first && !restless))
    }

    /// Whether the screen has turned into something else since a picture of it: a page came in. An app that was moving by itself says nothing by it.
    package func turned(since shot: Shot) async -> Bool {
        guard let before = await shot.sketch?.value, let feed = feed.withLock({ $0 }), feed.id == shot.displayID, let frame = feed.newest,
              let seen = before.difference(to: Sketch(frame.buffer), in: shot.bounds, of: shot.bounds), seen.share >= 0.2 else { return false }
        let pid = shot.controls.first(where: \.receivesKeys)?.window?.pid
        return pid.map { !restless().contains($0) } ?? true
    }

    /// The lines of writing that can be read in one part of the screen (in screen points). A picture of just that part is taken for it at two pixels
    /// a point: the running stream is kept small for the model and is too coarse for small print. Nil when the screen cannot be captured.
    ///
    /// The quick recogniser reads close-set small writing right where the careful one garbles it (numbers upside down, words dropped), in a fifth
    /// of the time; the careful one reads scripts the quick one cannot. So the careful one is used only for a pane where it reads clearly more,
    /// which is settled on the first look at that pane and kept while it is read through.
    package func words(in rect: CGRect) async -> [SeenLine]? {
        guard let (picture, area) = await picture(of: rect) else { return nil }
        return await words(on: picture, in: area, of: rect)
    }
    func words(on picture: CGImage, in area: CGRect, of part: CGRect? = nil) async -> [SeenLine]? {
        let rect = part ?? area
        if let known = suited.withLock({ $0 }), known.rect == rect, Marks.now - known.at < 60 { return await Self.recognise(picture, in: area, careful: known.careful) }
        async let quick = Self.recognise(picture, in: area, careful: false)
        async let slow = Self.recognise(picture, in: area, careful: true)
        let (fast, careful) = await (quick, slow)
        func amount(_ lines: [SeenLine]?) -> Int { (lines ?? []).reduce(0) { $0 + $1.text.count { $0.isLetter || $0.isNumber } } }
        let better = amount(careful) * 10 > amount(fast) * 13
        suited.withLock { $0 = (rect, better, Marks.now) }
        return better ? careful : fast
    }

    /// A sharp picture of one part of the screen, and the part it really covers.
    package func picture(of rect: CGRect, limit: Double = .infinity) async -> (CGImage, CGRect)? {
        guard let screen = ScreenLayout.current().covering(rect), let display = try? await display(screen.id) else { return nil }
        let area = rect.intersection(display.bounds)
        guard area.width >= 10, area.height >= 10 else { return nil }
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: area.minX - display.bounds.minX, y: area.minY - display.bounds.minY, width: area.width, height: area.height)
        let scale = min(2, limit / max(area.width, area.height))
        config.width = max(1, Int(area.width * scale)); config.height = max(1, Int(area.height * scale))
        config.showsCursor = false
        config.capturesAudio = false
        guard let picture = try? await SCScreenshotManager.captureImage(contentFilter: display.filter, configuration: config) else {
            cache.withLock { $0 = nil }
            return nil
        }
        return (picture, area)
    }

    /// The first careful reading by a newly installed app has macOS prepare the recogniser for it: 27 s, in which no other reading gets
    /// through either. Done once at launch it is over before anything needs reading; later launches take a tenth of a second.
    package static func wakeReader() async {
        guard let canvas = CGContext(data: nil, width: 480, height: 80, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        canvas.setFillColor(.white); canvas.fill(CGRect(x: 0, y: 0, width: 480, height: 80))
        canvas.textPosition = CGPoint(x: 20, y: 28)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Ready 123", attributes: [.font: NSFont.systemFont(ofSize: 32)])), canvas)
        guard let picture = canvas.makeImage() else { return }
        for careful in [false, true] { _ = await recognise(picture, in: CGRect(x: 0, y: 0, width: 480, height: 80), careful: careful) }
    }

    package static func recognise(_ picture: CGImage, in area: CGRect, careful: Bool = false) async -> [SeenLine]? {
        await Task.detached(priority: .userInitiated) { () -> [SeenLine]? in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = careful ? .accurate : .fast
            request.usesLanguageCorrection = false
            guard (try? VNImageRequestHandler(cgImage: picture, options: [:]).perform([request])) != nil, let results = request.results else { return nil }
            return results.compactMap { seen in
                guard let best = seen.topCandidates(1).first else { return nil }
                let box = seen.boundingBox
                return SeenLine(text: best.string, box: CGRect(x: area.minX + box.minX * area.width, y: area.minY + (1 - box.maxY) * area.height,
                                                               width: box.width * area.width, height: box.height * area.height))
            }
        }.value
    }

    /// Waits until one part of the screen has stopped changing for `calm` seconds, or `most` have passed. Judged on that part alone, so
    /// something moving elsewhere on the screen does not hold it up.
    package func still(in rect: CGRect, for calm: Double, most: Double) async {
        guard var last = patch(rect) else { try? await Task.sleep(for: .milliseconds(150)); return }
        let began = Marks.now
        var since = began
        while !Task.isCancelled, Marks.now - began < most, Marks.now - since < calm {
            try? await Task.sleep(for: .milliseconds(10))
            guard let now = patch(rect), now.count == last.count else { return }
            let different = zip(last, now).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 12 ? 1 : 0) }
            if different * 1000 >= last.count * 12 { since = Marks.now; last = now }
        }
    }

    /// Waits until nothing on the screen has changed for `calm` seconds, or `most` have passed. For a page that has only just finished loading.
    package func still(for calm: Double, most: Double) async {
        guard live, let feed = feed.withLock({ $0 }), feed.alive else { return }
        let began = Marks.now
        while !Task.isCancelled, Marks.now - began < most {
            guard let changed = feed.lastChange(over: 0.004, after: began - calm), Marks.now - changed < calm else { return }
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    /// A pause the writer asked for, ended as soon as the window being worked in has changed since the last input or look and then stood still:
    /// what it was waiting for has come. It is the whole pause when nothing changes, while anything there keeps moving, and without a stream.
    /// 0.4 s on 70 clicks on 36 public sites, 23 December 2026: shorter looked at half-drawn pages more often than it saved, longer saved less.
    package func ripen(_ seconds: Double, target: pid_t?, last: @Sendable () async -> Bool = { true }) async throws {
        let end = Marks.now + seconds
        guard live, let feed = feed.withLock({ $0 }), feed.alive, var watch = await watch(target, restless: true) else {
            return try await pause(max(0, end - Marks.now))
        }
        var seen = 0.0
        while true {
            if let frame = feed.newest, frame.at > seen { seen = frame.at; _ = watch.see(Sketch(frame.buffer), at: frame.at) }
            let now = Marks.now
            if now >= end { return }
            if watch.settled(at: now, for: 0.4), await last() { return }
            try await pause(min(0.008, end - now))
        }
    }

    /// `restless` follows a window even when it was moving on its own a moment ago.
    private func watch(_ target: pid_t?, restless: Bool = false) async -> Watch? {
        guard ready, let before = motion.withLock({ $0.before }), let pid = target ?? NSWorkspace.shared.frontmostApplication?.processIdentifier,
              restless || !self.restless().contains(pid) else { return nil }
        let all = WindowKey.desktop(), display = CGDisplayBounds(Self.activeDisplay(in: all)), sketch = await before.value
        return Watch(pid, on: Sketch.Ground(WindowKey.marked(all, apps: [pid], display: display), display: display, over: sketch), from: sketch)
    }

    /// Waits for the screen to finish reacting to what was just done.
    /// Without a running stream this is the older fixed pause.
    package func settle(since: Double, after step: Settle, target: pid_t? = nil) async {
        guard live, let feed = feed.withLock({ $0 }), feed.alive else {
            try? await Task.sleep(for: .milliseconds(step == .open ? 900 : 150))
            return
        }
        // Nothing changing within a moment means nothing is coming; once it changes, a short calm means it has finished (`Settle.due`).
        // A blinking caret is not a change, and neither is motion that was already there before the step, such as a playing video:
        // on a screen that busy the step's own effect cannot be told apart, and this falls back to the older fixed wait.
        let bar = max(0.004, feed.busiest(from: since - 0.5, to: since) * 1.5 + 0.002)
        let done = listing.withLock { $0.acted }
        var early: Double?
        // Going back need not fall back to it: the window being worked in is followed by itself when the motion is in another one. A click's fixed
        // wait is already as short as following it would be.
        var watch = step == .turn && bar > 0.004 ? await watch(target) : nil, seen = 0.0, moved: Double?
        while !Task.isCancelled {
            if watch != nil, let frame = feed.newest, frame.at > seen { seen = frame.at; moved = watch?.see(Sketch(frame.buffer), at: frame.at) }
            let now = Marks.now, changed = watch == nil ? feed.lastChange(over: bar, after: since) : moved
            let due = min(step.due(since: since, done: done, changed: changed), watch == nil ? .infinity : step.due(since: since, done: done, changed: nil))
            if now >= due { return }
            // The next look is made ready while the last of the wait runs out, and again if the screen moved after that.
            if ready, due - now <= 0.06, early.map({ ($0 < changed ?? 0) }) ?? true {
                early = now
                Task { await prepare(target: target) }
            }
            try? await pause(pause.exact ? min(0.008, due - now) : 0.008)
        }
    }
}

extension Shot {
    /// The same look with fewer pixels: the picture is made smaller and everything else, the screen it shows and the controls on it, is kept,
    /// so a position read off the smaller picture is the same place on the screen. Nil when it is already that small or cannot be read.
    func scaled(to side: Int, quality: Double) -> Shot? {
        guard side > 0, side < max(width, height), let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                             kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { return nil }
        var copy = Shot(jpeg: data as Data, width: image.width, height: image.height, bounds: bounds)
        copy.windows = windows; copy.controls = controls; copy.layout = layout; copy.displayID = displayID
        return copy
    }
}

/// A finished frame from the screen stream, which nothing writes to again, so any task may read it.
struct StillFrame: @unchecked Sendable { let buffer: CVPixelBuffer }
