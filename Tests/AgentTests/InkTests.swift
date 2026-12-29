import AppKit
import Testing
@testable import Agent

@Suite struct InkTests {
    private let shot = Shot(jpeg: Data(), width: 400, height: 200, bounds: CGRect(x: -800, y: 60, width: 800, height: 400))
    private let front = WindowKey(pid: 12, id: 3, bounds: CGRect(x: -800, y: 60, width: 400, height: 400))
    private let other = WindowKey(pid: 14, id: 4, bounds: CGRect(x: -400, y: 60, width: 400, height: 400))

    /// Hidden, minimised or in another space: its drawings wait for it.
    @Test @MainActor func aWindowOffTheScreenStillExists() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 40, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        let key = WindowKey(pid: getpid(), id: CGWindowID(window.windowNumber), bounds: window.frame)
        #expect(key.exists)
        window.orderOut(nil)
        #expect(key.exists)
        #expect(!WindowKey(pid: getpid() + 1, id: key.id, bounds: key.bounds).exists && !WindowKey(pid: getpid(), id: .max, bounds: key.bounds).exists)
    }

    @Test func everyPenAndShapeUsesTheSamePictureCoordinatesAsClicks() throws {
        #expect(Ink.Pen.allCases.count == 7)
        for (index, shape) in Ink.Shape.allCases.enumerated() {
            let input = "draw m pen\(index + 1)@3 \(shape.rawValue) 75,90 35,12" + (shape == .shape ? " 40,80" : "")
            guard case .ink(.put(let mark)) = Reply.line(input, shot: shot)?.move,
                  case .path(let kind, let nib, let width, let points) = mark.content else { Issue.record("Could not read \(input)"); continue }
            #expect(kind == shape && nib == Ink.Pen.allCases[index] && width == 6)
            #expect(points[0] == CGPoint(x: -649, y: 241) && points[1] == CGPoint(x: -729, y: 85))
            let path = try #require(mark.content.path)
            #expect(!path.isEmpty && path.boundingBoxOfPath.isFiniteRect)
            if kind == .arrow { #expect(mark.content.anchor == points[1]) }
        }
        let frame = Briefing.frame(shot, .thousand)
        #expect(Reply.line(#"label title 500,500 Two  words\nnext"#, shot: frame)?.move ==
                .ink(.put(.init(id: "title", content: .label(frame.point(500, 500), "Two  words\nnext")))))
        #expect(Briefing.instructions(.pixels).contains("appear silently on screen"))
    }

    @Test func brokenDrawingCommandsCannotCreateInvalidGeometryOrTypeAnything() {
        for text in ["draw", "draw test pen8 box 1,2 4,5", "draw x pen1@nan line 1,2 3,4",
                     "draw x pen1 stroke 1,2 nan,4", "draw x pen1 circle 1,1 1,5", "draw x pen1 line 1,2 1,2",
                     "draw x pen1 shape 1,1 2,2", "label a 3,inf Bad", "label selected 5,5 a", "erase", "select all extra"] {
            #expect(Reply.line(text, shot: shot)?.move == .ink(.invalid))
        }
    }

    @Test func windowAttachmentUsesIdentityAndOcclusionNotCurrentFocus() throws {
        let mark = Ink.Mark(id: "field", content: .label(CGPoint(x: -550, y: 200), "Here"))
        let item = Annotation(mark, over: [front, other])
        #expect(item.window == front)
        let moved = WindowKey(pid: front.pid, id: front.id, bounds: front.bounds.offsetBy(dx: 170, dy: -20))
        #expect(item.offset(in: [moved, other]) == CGPoint(x: 170, y: -20))
        #expect(item.offset(in: [other, moved]) == nil)
        #expect(item.offset(in: [other]) == nil)
        #expect(item.offset(in: [WindowKey(pid: 50, id: front.id, bounds: front.bounds)]) == nil)
        #expect(!item.exposed(other.bounds, in: [other, front]))
        #expect(item.exposed(front.bounds, in: [front, other]))
        #expect(Annotation(mark, over: []).offset(in: []) == .zero)
    }

    @Test func idsReplaceInPlaceAndEraseRespectsSelectionAndWindow() throws {
        var board = InkBoard()
        let windows = [front, other]
        for entry in ["one 10,15 A", "two 210,15 B", "one 20,15 Changed"] {
            try board.apply(Ink.parse("label", entry, shot: shot), over: windows)
        }
        #expect(board.items.count == 2 && board.inventory.contains("Changed"))
        try board.apply(.select("two"), over: windows)
        #expect(board.inventory.contains("selected"))
        try board.apply(.erase("window"), over: windows)
        #expect(board.items.map(\.mark.id) == ["two"] && board.selection == "two")
        try board.apply(.erase("selected"), over: windows)
        #expect(board.items.isEmpty && board.selection == nil)
        // Quoted, so that the run log leaves the name out.
        #expect(throws: Agent.Issue("No drawing named “unknown”")) { try board.apply(.erase("unknown"), over: windows) }
    }

    @Test func labelsStayOnTheRightDisplayClearOfTargetAndOtherMarks() {
        let area = shot.bounds
        for point in [CGPoint(x: -799, y: 63), CGPoint(x: -5, y: 455), CGPoint(x: -500, y: 260)] {
            let rect = InkLayout.place(CGSize(width: 170, height: 46), near: point, in: area, avoiding: [])
            let next = InkLayout.place(rect.size, near: point, in: area, avoiding: [rect])
            #expect(area.contains(rect) && !rect.contains(point) && !rect.intersects(next))
            #expect(InkLayout.flip(InkLayout.flip(rect, height: 900), height: 900) == rect)
        }
    }

    @Test @MainActor func glassFitsOneLineAndLongAnswersArePageable() {
        _ = NSApplication.shared
        let label = GlassText()
        let area = CGRect(x: 0, y: 0, width: 700, height: 480)
        let small = label.fit("Start here", in: area, reply: false, asking: false)
        #expect(small.height < 45 && small.width > 75)
        let long = label.fit(String(repeating: "A line of text here.\n", count: 80), in: area, reply: true, asking: false)
        #expect(long.height <= area.height && label.hasNext && !label.hasPrevious)
        label.turn(1)
        #expect(label.hasPrevious)
        label.turn(-1)
        #expect(!label.hasPrevious)
        let short = label.fit("Is this right?", in: area, reply: true, asking: true)
        #expect(short.height < 55 && !label.hasNext && !label.hasPrevious)
    }
}

private extension CGRect {
    var isFiniteRect: Bool { [minX, minY, width, height].allSatisfy(\.isFinite) }
}

extension InkTests {
    @Test func targetPointerAndDisplayFallbackInThatOrder() {
        let area = shot.bounds
        let point = shot.point(320, 100), pointer = shot.point(45, 134)
        #expect(InkLayout.anchor(near: point, pointer: pointer, in: area) == point)
        #expect(InkLayout.anchor(near: .zero, pointer: pointer, in: area) == pointer)
        #expect(InkLayout.anchor(near: nil, pointer: .zero, in: area) == CGPoint(x: area.midX, y: area.midY))
        for width: CGFloat in [80, 200, 310] {
            let size = CGSize(width: width, height: 60)
            let left = InkLayout.place(size, near: point, in: area, avoiding: [], reply: true)
            let right = InkLayout.place(size, near: pointer, in: area, avoiding: [], reply: true)
            #expect(left.maxX < point.x && left.midY == point.y)
            #expect(!left.intersects(CGRect(x: point.x - 68, y: point.y - 20, width: 136, height: 40)))
            #expect(right.minX > pointer.x && right.midY == pointer.y)
            let other = InkLayout.place(size, near: pointer, in: area, avoiding: [right], reply: true)
            #expect(!other.intersects(right) && area.contains(other) && !other.contains(pointer))
        }
        let edge = InkLayout.closeBox(for: area, in: area)
        #expect(edge.origin == area.origin && area.contains(edge))
    }

    @Test func coordinatesAreNotAnswerTextOrPointerCommands() throws {
        let frame = Briefing.frame(shot, .thousand)
        let target = frame.point(720, 212)
        #expect(Reply.line("done @720,212 Here", shot: frame)?.move == .done("Here", near: target))
        #expect(Reply.line("confirm @720,212 Proceed?", shot: frame)?.move == .confirm("Proceed?", near: target))
        #expect(Reply.line("done 1,240 entries", shot: frame)?.move == .done("1,240 entries"))
        #expect(Reply.line("done @reader is right", shot: frame)?.move == .done("@reader is right"))
        #expect(Reply.line("done @nan,12 words", shot: frame)?.move == .done("@nan,12 words"))
        #expect(Reply.preview("done @720,212 Here", shot: frame) == nil)
        #expect(try Reply.steps(#"{"do":"done","say":"Here","x":720,"y":212}"#, shot: frame) == [Step(.done("Here", near: target))])
        for fragment in ["done @", "done @72", "done @720,", "done @720,21", "done @720,212 "] {
            #expect(Reply.draft(fragment, shot: frame) == nil)
        }
    }

    @Test @MainActor func closeButtonIsOnlyVisibleOnHoverAndDismissalSurvivesTheStream() throws {
        _ = NSApplication.shared
        let display = CGDisplayBounds(CGMainDisplayID())
        let point = CGPoint(x: display.midX * 0.6, y: display.midY)
        let screen = ScreenInk()
        defer { screen.clear() }
        // One line shows once it is whole, so the draft that is closed here is a longer one.
        screen.draft(.done(String(repeating: "Hello ", count: 40), near: point), on: display, over: [])
        let frame = try #require(screen.replyFrame)
        screen.hover(at: .zero)
        #expect(screen.closeControl?.isVisible != true)
        screen.hover(at: CGPoint(x: frame.midX, y: frame.midY))
        let close = try #require(screen.closeControl)
        #expect(close.item == .reply && close.isVisible && !close.canBecomeKey && !close.canBecomeMain)
        #expect(close.frame.minX < frame.minX && close.frame.maxY > frame.maxY)
        screen.hover(at: CGPoint(x: close.frame.minX + 2, y: close.frame.maxY - 2))
        #expect(close.isVisible)
        let control = try #require(close.contentView as? NSButton)
        #expect(control.sendAction(control.action, to: control.target))
        #expect(!close.isVisible && !screen.hasReply)
        screen.draft(.done("Hello again", near: point), on: display, over: [])
        screen.answer("Hello again", on: display, near: point, asking: false)
        #expect(!screen.hasReply)
        screen.resetReply()
        screen.answer("Next", on: display, near: point, asking: false)
        #expect(screen.hasReply)
        screen.hover(at: CGPoint(x: frame.minX + 10, y: frame.midY))
        screen.hover(at: .zero)
        #expect(!close.isVisible && screen.hasReply)
        screen.clear()
        #expect(!screen.hasReply && !close.isVisible)
    }

    @Test @MainActor func theModelHearsThatItsAnswerWasClosedUntilTheNextOneShows() {
        _ = NSApplication.shared
        let screen = ScreenInk()
        defer { screen.clear() }
        let display = CGDisplayBounds(CGMainDisplayID())
        screen.answer("Three left", on: display, asking: false)
        #expect(screen.inventory.isEmpty)
        screen.dismissReply()
        screen.resetReply()
        #expect(screen.inventory == "the user closed your last answer")
        screen.answer("Two left", on: display, asking: false)
        #expect(screen.inventory.isEmpty)
        screen.answer("Send it?", on: display, asking: true)
        screen.dismissReply()
        #expect(screen.inventory.isEmpty)
    }

    @Test func onlyAQuestionThatYesAnswersTakesOne() {
        for question in ["Send it?", "Unfollow these 12 accounts?", "Should I send “What's up, now or later?” to Sam?", "All 3 are ready. Post them?"] {
            #expect(question.takesYes, "\(question)")
        }
        // The first two are from the owner's log, each shown with “Tab for yes”.
        for question in ["What makes an account worth following for you—for example, should I prioritize AI and developer content?",
                         "What criteria should I use to decide whom to unfollow?", "I found two Sams. Which one?", "Delete it or archive it?", "Tell me the address."] {
            #expect(!question.takesYes, "\(question)")
        }
    }

    @Test @MainActor func onlyAQuestionNamesTheKeyThatSaysYes() {
        _ = NSApplication.shared
        let screen = ScreenInk()
        defer { screen.clear() }
        let display = CGDisplayBounds(CGMainDisplayID())
        screen.answer("Send it?", on: display, asking: true)
        #expect(screen.replyText == "Send it?")
        screen.yesKey = "Tab"
        screen.answer("Send it?", on: display, asking: true)
        #expect(screen.replyText?.hasPrefix("Send it?") == true && screen.replyText?.hasSuffix("Tab for yes") == true)
        screen.answer("Sent", on: display, asking: false)
        #expect(screen.replyText == "Sent")
        screen.answer("Which Sam?", on: display, asking: true)
        #expect(screen.replyText == "Which Sam?")
        // Only the key's own name is drawn as one.
        let caption = KeyLayout.caption("tab", "for yes", font: InkStyle.replyFont)
        var keys = [String]()
        caption.enumerateAttribute(KeyLayout.mark, in: NSRange(location: 0, length: caption.length)) { mark, range, _ in
            if mark != nil { keys.append((caption.string as NSString).substring(with: range)) }
        }
        #expect(caption.string == "\ntab for yes" && keys == ["tab"])
        screen.quiet = true
        screen.answer("Send it?", on: display, asking: true)
        #expect(screen.replyText == "Send it?")
    }

    @Test @MainActor func anAnswerBeingWrittenKeepsItsPlaceAndOneLineShowsOnceItIsWhole() throws {
        _ = NSApplication.shared
        let screen = ScreenInk()
        defer { screen.clear() }
        let display = CGDisplayBounds(CGMainDisplayID()), point = CGPoint(x: display.midX * 0.6, y: display.midY)
        screen.draft(.done("It is four", near: point), on: display, over: [])
        #expect(!screen.hasReply)
        screen.answer("It is four degrees", on: display, near: point, asking: false)
        #expect(screen.replyText == "It is four degrees")
        screen.resetReply()
        let text = String(repeating: "one two three ", count: 30)
        var frames = [CGRect]()
        for length in [120, 200, 300, 400] {
            screen.draft(.done(String(text.prefix(length)), near: point), on: display, over: [])
            frames.append(try #require(screen.replyFrame))
            #expect(screen.replyText.map { text.hasPrefix($0 + " ") } == true)
        }
        screen.answer(text, on: display, near: point, asking: false)
        frames.append(try #require(screen.replyFrame))
        #expect(Set(frames.map(\.minX)).count == 1 && Set(frames.map(\.maxY)).count == 1 && Set(frames.map(\.width)).count == 1)
        #expect(try #require(frames.last).height > frames[0].height)
    }

    /// Set to a corner and back, it was seen jumping there for a frame with nearly every word.
    @Test @MainActor func aCardIsNeverPutAnywhereElseInItsWindowWhileItGrows() {
        _ = NSApplication.shared
        let label = GlassText(), area = CGRect(x: 0, y: 0, width: 700, height: 480)
        label.setFrameOrigin(CGPoint(x: 40, y: 40))
        for count in 1...40 {
            _ = label.fit(String(repeating: "one two ", count: count), in: area, reply: true, asking: false, streaming: true, full: true)
            #expect(label.frame.origin == CGPoint(x: 40, y: 40))
        }
    }

    @Test @MainActor func anotherAnswerTakesThePlaceOfAWholeOneOnlyOnceItHasSomethingToShow() throws {
        _ = NSApplication.shared
        let screen = ScreenInk()
        defer { screen.clear() }
        let display = CGDisplayBounds(CGMainDisplayID()), first = "Two of the three are done", next = String(repeating: "and then some ", count: 20)
        screen.answer(first, on: display, asking: false)
        screen.draft(.done("and then ", near: nil), on: display, over: [])
        #expect(screen.replyText == first)
        screen.draft(nil, on: display, over: [])
        #expect(screen.replyText == first)
        screen.draft(.done(next, near: nil), on: display, over: [])
        #expect(screen.replyText.map { next.hasPrefix($0) } == true)
        screen.answer("Done", on: display, asking: false)
        #expect(screen.replyText == "Done")
        // Closing the old one says nothing about the one being written.
        screen.draft(.done("and then ", near: nil), on: display, over: [])
        screen.dismissReply()
        screen.answer("All three", on: display, asking: false)
        #expect(screen.replyText == "All three")
    }

    @Test @MainActor func aCardIsTheOppositeOfWhatLiesBehindItAndAQuestionIsGold() {
        #expect(InkLook.over([20, 30, 90], asking: false) == .light)
        #expect(InkLook.over([240, 250, 90], asking: false) == .dark)
        #expect(InkLook.over([20], asking: true) == .question && InkLook.over(nil, asking: true) == .question)
        for look in [InkLook.dark, .light, .question] {
            let values = [look.fill, look.text].compactMap { $0.usingColorSpace(.sRGB) }.map { color in
                zip([color.redComponent, color.greenComponent, color.blueComponent], [0.2126, 0.7152, 0.0722]).reduce(0.05) { (sum: Double, part: (CGFloat, Double)) -> Double in
                    let value = Double(part.0)
                    let linear: Double = value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
                    return sum + part.1 * linear
                }
            }
            #expect(values.count == 2 && (values.max() ?? 0) / (values.min() ?? 1) > 7)
        }
    }

    @Test @MainActor func closingAStreamingLabelDoesNotClearOthersOrBringItBack() throws {
        _ = NSApplication.shared
        let screen = ScreenInk()
        defer { screen.clear() }
        let windows = WindowKey.desktop(), display = CGDisplayBounds(CGMainDisplayID())
        let mark = Ink.Mark(id: "live", content: .label(CGPoint(x: display.midX, y: display.midY), "Preview"))
        try screen.apply(.put(.init(id: "existing", content: .label(CGPoint(x: 50, y: 120), "Keep"))), over: windows)
        screen.draft(.ink(.put(mark)), on: display, over: windows)
        screen.erase("live")
        screen.draft(.ink(.put(mark)), on: display, over: windows)
        try screen.apply(.put(mark), over: windows)
        #expect(screen.drawings.map(\.id) == ["existing"])
        screen.resetReply()
        try screen.apply(.put(mark), over: windows)
        #expect(screen.drawings.map(\.id) == ["existing", "live"])
        screen.erase("all")
        #expect(screen.drawings.isEmpty)
    }
}

@MainActor @Suite struct InkMarkdownTests {
    private func font(in text: NSAttributedString, at word: String) throws -> NSFont {
        let span = (text.string as NSString).range(of: word)
        try #require(span.location != NSNotFound)
        return try #require(text.attribute(.font, at: span.location, effectiveRange: nil) as? NSFont)
    }

    @Test func summaryHasRealBulletsWithHangingIndentsAndBoldLeadIns() throws {
        let source = "Your feed today:\n- **New models:** Comparing costs and results.\n- **Code:** Faster builds."
        let value = InkMarkdown.render(source, font: InkStyle.replyFont)
        #expect(value.string == "Your feed today:\n•\tNew models: Comparing costs and results.\n•\tCode: Faster builds.")
        let bold = try font(in: value, at: "New models:"), regular = try font(in: value, at: "Comparing")
        #expect(bold.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(!regular.fontDescriptor.symbolicTraits.contains(.bold))
        let index = (value.string as NSString).range(of: "New models").location
        let style = try #require(value.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle)
        #expect(style.headIndent > style.firstLineHeadIndent && style.paragraphSpacing > 0)
        #expect(style.tabStops.first?.location == style.headIndent)
    }

    @Test func richTextIsLocalPreservesCodeAndDoesNotActivateLinksOrImages() throws {
        let source = "## Notes\n1. *One* and ~~two~~\n2. `**literal**`\n\n> Quoted\n\n```swift\n    print(42)\n```\n\n[Read more](https://example.invalid) ![Chart](https://example.invalid/image)"
        let value = InkMarkdown.render(source, font: InkStyle.replyFont)
        #expect(value.string == "Notes\n1.\tOne and two\n2.\t**literal**\nQuoted\n    print(42)\nRead more Chart")
        #expect(try font(in: value, at: "Notes").pointSize > InkStyle.replyFont.pointSize)
        #expect(try font(in: value, at: "One").fontDescriptor.symbolicTraits.contains(.italic))
        #expect(try font(in: value, at: "**literal**").isFixedPitch)
        let crossed = (value.string as NSString).range(of: "two").location
        #expect(value.attribute(.strikethroughStyle, at: crossed, effectiveRange: nil) != nil)
        value.enumerateAttributes(in: NSRange(location: 0, length: value.length)) { attributes, _, _ in
            #expect(attributes[.link] == nil && attributes[.attachment] == nil)
        }
    }

    @Test func labelsAndDraftsUseTheSameFormatterWithoutChangingLiteralText() {
        let label = GlassText(), area = CGRect(x: 0, y: 0, width: 600, height: 400)
        for partial in ["- **Item", "- **Item*", "- **Item**"] {
            _ = label.fit(partial, in: area, reply: true, asking: false, streaming: true)
            #expect(label.text == "•\tItem")
        }
        _ = label.fit("**Look** here", in: area, reply: false, asking: false)
        #expect(label.text == "Look here")
        _ = label.fit("Send **now**?", in: area, reply: true, asking: true)
        #expect(label.text == "Send now?")
        let source = "🤓 2 * 3 = 6, $4.99\nfile_name and **unfinished"
        _ = label.fit(source, in: area, reply: true, asking: false)
        #expect(label.text == source)
    }

    @Test func nothingAlreadyShownMovesOrChangesItsLookWhileTheRestIsWritten() throws {
        let sources = [
            "Here is what is left:\n- **Garden:** water the tomatoes and tie up the beans before the wind arrives on Thursday.\n- **Post:** two parcels.",
            "Two things to do\n1. Close the *upper window* and check that `heating is` low.\n2. Take the key.\n   - The spare one\n\nThen go.",
            "## Before you leave\nThe [opening times](https://example.invalid/a) are on ![the door](https://example.invalid/b) and 2 * 3 is 6.\n\n---\n\n> Quoted *words* here",
            "The prices\n\n| Item | Price |\n| --- | --- |\n| Tea | 2.40 |\n| Rye bread | 3.10 |\n\nThat is all.",
            "Run this\n```swift\n- let a = b[1]\n```\nand it **prints one** line.\n* Next\n* Last"
        ]
        let area = CGRect(x: 0, y: 0, width: 420, height: 900)
        for source in sources {
            let label = GlassText()
            _ = label.fit("x", in: area, reply: true, asking: false)
            let clip = try #require(label.contentView?.subviews.compactMap { $0 as? NSClipView }.first)
            let view = try #require(clip.documentView as? NSTextView), layout = try #require(view.layoutManager)
            struct Spot: Equatable { var letter: String, font: NSFont?, at: CGPoint }
            func look() -> [Spot] {
                let text = label.text as NSString
                return (0..<text.length).map { index in
                    let glyph = layout.glyphIndexForCharacter(at: index), at = layout.location(forGlyphAt: glyph)
                    let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                    let font = view.textStorage?.attribute(.font, at: index, effectiveRange: nil) as? NSFont
                    return Spot(letter: text.substring(with: NSRange(location: index, length: 1)), font: font,
                                at: CGPoint(x: line.minX + at.x, y: line.minY + at.y))
                }
            }
            // A line that so far holds only code sits one point higher.
            func same(_ a: Spot, _ b: Spot) -> Bool { a.letter == b.letter && a.font == b.font && a.at.x == b.at.x && abs(a.at.y - b.at.y) <= 1 }
            var before = [Spot]()
            for end in source.indices.filter({ source[$0].isWhitespace }) + [source.endIndex] {
                let part = String(source[..<end]), last = end == source.endIndex
                _ = label.fit(part, in: area, reply: true, asking: false, streaming: !last, full: true)
                let now = look()
                let moved = zip(before, now).first { !same($0, $1) }
                #expect(now.count >= before.count && moved == nil, "after “\(part.suffix(40))”: \(moved.map { "\($0)" } ?? "shorter")")
                before = now
            }
        }
    }

    @Test func pagingPreservesEveryListItemAndShrinksTheLastPage() throws {
        let label = GlassText(), area = CGRect(x: 0, y: 0, width: 480, height: 400)
        let source = (1...9).map { "- **Item \($0):** This sentence should wrap onto the next line, along with this ending." }.joined(separator: "\n")
        let initial = label.fit(source, in: area, reply: true, asking: false)
        let clip = try #require(label.contentView?.subviews.compactMap { $0 as? NSClipView }.first)
        let view = try #require(clip.documentView as? NSTextView)
        let layout = try #require(view.layoutManager), container = try #require(view.textContainer)
        var seen = ""
        for _ in 0...9 {
            let range = layout.glyphRange(forBoundingRect: clip.bounds, in: container)
            let characters = layout.characterRange(forGlyphRange: range, actualGlyphRange: nil)
            let visible = (label.text as NSString).substring(with: characters)
            #expect(visible.hasPrefix("•\tItem"))
            seen += visible
            guard label.hasNext else { break }
            label.turn(1)
        }
        #expect(seen == label.text)
        #expect(!label.hasNext && label.hasPrevious && label.frame.height < initial.height)
        while label.hasPrevious { label.turn(-1) }
        #expect(label.frame.size == initial)
    }
}

@Suite struct InkGroundTests {
    private let columns = 40
    /// Whether there is ink at a spot: scattered, and the same each time.
    private static func inked(_ row: Int, _ column: Int, _ seed: Int = 1) -> Bool {
        var mix = UInt64(bitPattern: Int64(row &* 1_000_003 &+ column &* 10_007 &+ seed &* 100_000_007)) &* 0x9E37_79B9_7F4A_7C15
        mix = (mix ^ (mix >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mix = (mix ^ (mix >> 27)) &* 0x94D0_49BB_1331_11EB
        return (mix ^ (mix >> 31)) % 3 == 0
    }
    /// Made-up writing: rows of uneven strokes, further down by `by` cells.
    private func page(_ by: Int = 0, seed: Int = 1, bright: (UInt8, UInt8) = (240, 30)) -> Sketch {
        Sketch(columns: columns, cells: (0..<columns * 20).map { index in
            Self.inked(index / columns + by, index % columns, seed) ? bright.1 : bright.0
        })
    }
    private func alike(_ now: Sketch, _ then: Sketch) -> Double {
        var tally = Likeness()
        for index in now.cells.indices where index % columns + 1 < columns {
            tally.add((now.cells[index], now.cells[index + 1]), (then.cells[index], then.cells[index + 1]))
        }
        return tally.value
    }
    private func seen(_ now: Sketch, around: Double = 1, at: Double = 0, find: @escaping () -> CGFloat? = { nil }) -> Footing.Glance {
        Footing.Glance(likeness: alike(now, page()), around: around, now: now.cells, at: at, find: find)
    }

    @Test func aPlaceIsKnownByItsWritingAndNotByItsBrightness() {
        #expect(alike(page(), page()) > 0.99)
        // A row picked out in another colour, and one whose writing went from dark to light.
        #expect(seen(page(bright: (200, 20))).likeness > 0.9 && seen(page(bright: (90, 250))).likeness > 0.9)
        for by in [1, 2, 5, 11] { #expect(seen(page(by)).likeness < 0.45, "\(by) cells further") }
        #expect(seen(page(seed: 8)).likeness < 0.45)
        func plain(_ value: UInt8) -> Sketch { Sketch(columns: columns, cells: [UInt8](repeating: value, count: columns * 20)) }
        let bare = plain(240), dark = plain(40)
        #expect(alike(bare, bare) == 1 && alike(bare, dark) == 0 && alike(bare, page()) == 0)
    }

    @Test func aDrawingGoesWithAScrollOrAChangeAtRestAndComesBack() {
        var hold = Hold()
        #expect(hold.shows)
        hold.judge(seen(page()), scrolling: false)
        #expect(hold.shows && !hold.gone)
        hold.judge(seen(page(3)), scrolling: true)
        #expect(!hold.shows && hold.gone)
        // Nothing to compare with says nothing.
        hold.judge(nil, scrolling: false)
        #expect(hold.gone)
        hold.judge(seen(page()), scrolling: false)
        #expect(hold.shows)
        // Another tab: gone once it has stood still for a look.
        hold.judge(seen(page(seed: 8)), scrolling: false)
        #expect(hold.shows)
        hold.judge(seen(page(seed: 8)), scrolling: false)
        #expect(hold.gone)
    }

    @Test func aVideoUnderADrawingDoesNotHideItAndAPageThatLeftBeforeItCameDoes() {
        var video = Hold(), late = Hold()
        for frame in 2...9 {
            video.judge(seen(page(seed: frame)), scrolling: false)
            #expect(!video.gone && video.shows == (frame > 2))
        }
        for _ in 0..<2 {
            late.judge(seen(page(6)), scrolling: false)
            #expect(!late.shows)
        }
        #expect(late.gone)
    }

    @Test func theSameButtonInAnotherRowIsNotTheOneThatWasMarked() {
        var hold = Hold(), searches = 0
        hold.judge(seen(page()), scrolling: false)
        // Nothing went by, so what changed round it is no reason to hide: a side bar beside a page that scrolls.
        hold.judge(seen(page(), around: 0.1, at: 1), scrolling: false); hold.judge(seen(page(), around: 0.1, at: 2), scrolling: false)
        #expect(hold.shows)
        hold.judge(seen(page(3)), scrolling: true)
        let other = { seen(page(), around: 0.1, at: 7) { searches += 1; return -44 } }
        hold.judge(other(), scrolling: false)
        #expect(hold.gone && hold.drift == 0)
        // At rest its own row is looked for, once a picture, and it shows when the next look finds it there.
        hold.judge(other(), scrolling: false)
        #expect(hold.gone && hold.drift == -44 && searches == 1)
        hold.judge(seen(page(5), at: 7), scrolling: false); hold.judge(seen(page(5), at: 7) { searches += 1; return 0 }, scrolling: false)
        #expect(hold.gone && searches == 1)
        hold.judge(seen(page(), at: 8), scrolling: false)
        #expect(hold.shows && hold.drift == -44)
        // A list that jumped by whole rows between two looks: the same button lies there, and its own row is found elsewhere.
        hold.judge(seen(page(), around: 0.1, at: 9) { -88 }, scrolling: false)
        #expect(hold.gone && hold.drift == -88)
        hold.lose()
        #expect(hold.gone && hold.drift == 0)
    }

    @Test func aMovedWindowIsReadWhereItIsNow() throws {
        let display = CGRect(x: 100, y: 50, width: 800, height: 400)
        let window = display
        /// With `every`, the right half is the same every so many pixels down, like the buttons of a list.
        func frame(_ x: Int, _ y: Int, every: Int? = nil, right: Int = 0) throws -> CVPixelBuffer {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 800, 400, kCVPixelFormatType_32BGRA, nil, &made)
            let buffer = try #require(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self), stride = CVPixelBufferGetBytesPerRow(buffer)
            for row in 0..<400 {
                for column in 0..<800 {
                    let line = row - y + 400 + (column < 400 ? 0 : right), ink = Self.inked((every.map { column - x < 400 ? line : line % $0 } ?? line) / 5, (column - x + 100) / 5)
                    for part in 0..<4 { base[row * stride + column * 4 + part] = ink ? 30 : 240 }
                }
            }
            return buffer
        }
        let footing = Footing(sketch: Sketch(try frame(0, 0)), display: display), place = CGRect(x: 300, y: 150, width: 160, height: 80)
        func look(_ footing: Footing, _ frame: CVPixelBuffer, _ place: CGRect, _ x: CGFloat = 0, _ y: CGFloat = 0) -> Footing.Glance? {
            footing.glance(at: frame, taken: 0, of: .init(place: place, home: window, moved: CGPoint(x: x, y: y), drift: 0, window: window))
        }
        #expect(try #require(look(footing, try frame(0, 0), place)).likeness > 0.99)
        let moved = try #require(look(footing, try frame(37, 21), place, 37, 21))
        #expect(moved.likeness > 0.99 && moved.around > 0.99)
        #expect(look(footing, try frame(0, 0), place, 600) == nil)
        #expect(look(footing, try frame(0, 0), CGRect(x: 2000, y: 0, width: 50, height: 50)) == nil)
        // The whole window, or all but half a point of it, is on the display beside this one.
        for x in [2000, 799.5] as [CGFloat] {
            let away = Footing.Spot(place: place, home: window, moved: CGPoint(x: x, y: 0), drift: 0, window: window.offsetBy(dx: x, dy: 0))
            #expect(footing.glance(at: try frame(0, 0), taken: 0, of: away) == nil)
        }
        // Scrolled: not there any more, and found where it went, unless it has left the window.
        let scrolled = try #require(look(footing, try frame(0, -35), place))
        #expect(scrolled.likeness < 0.45 && scrolled.find() == -35)
        #expect(try #require(look(footing, try frame(0, -300), place)).find() == nil)
        // What lay beside its window then says nothing: that window may be wider now.
        let half = CGRect(x: 100, y: 50, width: 400, height: 400), edge = CGRect(x: 380, y: 200, width: 100, height: 60)
        let wider = Footing.Spot(place: edge, home: half, moved: .zero, drift: 0, window: window)
        #expect(try #require(footing.glance(at: try frame(0, 0, right: 90), taken: 0, of: wider)).around == 1)
        // The button of the next row looks the same in every way but for the row it is in.
        let list = Footing(sketch: Sketch(try frame(0, 0, every: 60)), display: display), button = CGRect(x: 540, y: 220, width: 96, height: 48)
        let next = try #require(look(list, try frame(0, -60, every: 60), button))
        #expect(next.likeness > 0.99 && next.around < Hold.known && next.find() == -60)
        // Back at the top, the row above is not taken for it, however alike.
        let above = try #require(list.glance(at: try frame(0, 0, every: 60), taken: 0, of: .init(place: button, home: window, moved: .zero, drift: -60, window: window)))
        #expect(above.likeness > 0.99 && above.around < Hold.known && above.find() == 0)
    }

    @Test @MainActor func theModelHearsWhichDrawingsAreHidden() async throws {
        _ = NSApplication.shared
        let screen = ScreenInk(), display = CGDisplayBounds(CGMainDisplayID()), first = page()
        defer { screen.clear() }
        var now = first
        screen.glance = { _, _ in seen(now) }
        var shot = Shot(jpeg: Data(), width: 400, height: 200, bounds: display)
        shot.sketch = Task { first }
        let mark = Ink.Mark(id: "spot", content: .label(CGPoint(x: display.midX, y: display.midY), "Here"))
        // Over no window, so that what is open on this Mac does not matter.
        try screen.apply(.put(mark), over: [], from: shot)
        let item = try #require(screen.ground("spot"))
        let footing = Footing(sketch: first, display: display), spot = Footing.Spot(place: .zero, home: .zero, moved: .zero, drift: 0, window: .zero)
        func look(_ page: Sketch) { now = page; item.hold.judge(screen.glance?(footing, spot), scrolling: false) }
        look(first)
        #expect(!screen.inventory.contains("hidden"))
        look(page(4)); look(page(4))
        #expect(screen.inventory.contains("spot") && screen.inventory.hasSuffix("not in that place now: spot"))
        #expect(screen.drawings.map(\.id) == ["spot"])
        look(first)
        #expect(!screen.inventory.contains("hidden"))
    }

    @Test func thePlaceADrawingIsAboutIsWhatItGoesRoundOrPointsAt() {
        func path(_ shape: Ink.Shape, _ points: [CGPoint], width: CGFloat = 4) -> CGRect { Ink.Content.path(shape, .pen1, width, points).place }
        let ends = [CGPoint(x: 100, y: 100), CGPoint(x: 400, y: 300)]
        #expect(path(.box, ends) == CGRect(x: 90, y: 90, width: 320, height: 220))
        #expect(path(.arrow, ends) == CGRect(x: 356, y: 276, width: 88, height: 48))
        #expect(path(.line, [CGPoint(x: 100, y: 100), CGPoint(x: 400, y: 100)]) == CGRect(x: 90, y: 76, width: 320, height: 48))
        #expect(Ink.Content.label(ends[0], "Here").place == CGRect(x: 56, y: 76, width: 88, height: 48))
        let window = WindowKey(pid: 1, id: 1, bounds: CGRect(x: 0, y: 95, width: 300, height: 900))
        let item = Annotation(Ink.Mark(id: "a", content: .path(.box, .pen1, 4, [CGPoint(x: 100, y: 100), CGPoint(x: 290, y: 300)])), over: [window])
        #expect(item.place == CGRect(x: 90, y: 95, width: 210, height: 215))
    }
}

extension InkTests {
    @MainActor @Test func everyPenIsDrawnInTheColourTheModelIsTold() throws {
        for pen in Ink.Pen.allCases {
            let ink = try #require(InkStyle.color(pen).usingColorSpace(.sRGB)), hue = ink.hueComponent * 360
            let seen = switch hue {
            case _ where ink.saturationComponent < 0.1: "white"
            case ..<15, 345...: "red"
            case ..<38: "orange"
            case ..<60: "gold"
            case ..<170: "green"
            case ..<230: "sky blue"
            default: "purple"
            }
            #expect(pen.colour == seen)
            #expect(Briefing.instructions(.pixels).contains("\(pen.rawValue) \(seen)"))
        }
    }
}
