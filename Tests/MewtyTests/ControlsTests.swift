import AppKit
import Testing
@testable import MewtyCore

@Suite("Controls")
@MainActor
struct ControlsTests {
    private let palette = SurfacePalette(theme: ThemeManager.fallbackOneDark)

    @Test("Return belongs to an input method while it is composing")
    func composingText() {
        let input = TextInputView(value: "init", placeholder: "p", palette: palette) { _ in }
        let search = CapsuleSearchField(placeholder: "Search")
        var searchSubmitted = false
        search.onSubmit = { _ in searchSubmitted = true }

        let markedTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        markedTextView.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(markedTextView.hasMarkedText() == true)
        #expect(input.control(input.textField, textView: markedTextView, doCommandBy: #selector(NSResponder.insertNewline(_:))) == false)
        #expect(search.control(search.textField, textView: markedTextView, doCommandBy: #selector(NSResponder.insertNewline(_:))) == false)
        #expect(searchSubmitted == false)
    }

    @Test("A slider with a single value stands on it")
    func sliderWithOneValue() {
        let singleSlider = SteppedSliderControl(values: [14], selectedValue: 14, formatValue: { "\(Int($0))" }, palette: palette) { _ in }
        #expect(singleSlider.selectedIndex == 0)
    }

    @Test("A click on a button commits the field being edited first")
    func buttonCommitsField() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        window.contentView = content

        var committedValue = "initial"
        let input = TextInputView(value: "initial", placeholder: "path", palette: palette) { value in
            committedValue = value
        }
        input.frame = NSRect(x: 20, y: 80, width: 180, height: 30)
        content.addSubview(input)

        var valueObservedInClick: String?
        let button = CapsuleButton(title: "Apply", palette: palette, style: .accent)
        button.frame = NSRect(x: 220, y: 80, width: 100, height: 30)
        button.onClick = {
            valueObservedInClick = committedValue
        }
        content.addSubview(button)

        type("/custom/claude", into: input.textField)

        // Click the CapsuleButton directly; mouseDown must resign the field editor first!
        let clickPoint = button.convert(NSPoint(x: 50, y: 15), to: nil)
        let downEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let upEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0.05,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ))

        button.mouseDown(with: downEvent)
        button.mouseUp(with: upEvent)

        #expect(committedValue == "/custom/claude")
        #expect(valueObservedInClick == "/custom/claude")
    }

    @Test("A field commits only what was changed and not taken back")
    func fieldCommitsChanges() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        var commitCount = 0
        let input = TextInputView(value: "initial", placeholder: "p", palette: palette) { _ in
            commitCount += 1
        }
        input.frame = NSRect(x: 10, y: 30, width: 200, height: 30)
        window.contentView?.addSubview(input)

        // Focus & blur with unchanged value -> 0 commits
        window.makeFirstResponder(input.textField)
        window.makeFirstResponder(nil)
        #expect(commitCount == 0)

        // Edit & press Escape (`cancelOperation:`) -> reverts to "initial", 0 commits
        window.makeFirstResponder(input.textField)
        if let editor = window.firstResponder as? NSTextView {
            editor.string = "discard-me"
            _ = input.control(input.textField, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        }
        #expect(input.stringValue == "initial")
        #expect(commitCount == 0)
    }

    @Test("Choosing the segment that is chosen does nothing")
    func segmentChosenAgain() {
        var segmentCallbacks = 0
        let seg = SegmentedPillControl(
            titles: ["One", "Two"],
            selectedIndex: 0,
            palette: palette
        ) { _ in
            segmentCallbacks += 1
        }
        seg.select(index: 0, notify: true)
        #expect(segmentCallbacks == 0)
        seg.select(index: 1, notify: true)
        #expect(segmentCallbacks == 1)
    }
}
