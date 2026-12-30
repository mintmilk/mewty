import AppKit
import Testing
@testable import MewtyCore

@Suite("Controls")
@MainActor
struct ControlsTests {
    @Test("Return belongs to an input method while it is composing")
    func composingText() {
        let input = NativeSettingsTextField(value: "init", placeholder: "p", accessibilityLabel: "p") { _ in }
        let search = CapsuleSearchField(placeholder: "Search")
        var searchSubmitted = false
        search.onSubmit = { _ in searchSubmitted = true }

        let markedTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        markedTextView.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(markedTextView.hasMarkedText() == true)
        #expect(input.control(input, textView: markedTextView, doCommandBy: #selector(NSResponder.insertNewline(_:))) == false)
        #expect(search.control(search.textField, textView: markedTextView, doCommandBy: #selector(NSResponder.insertNewline(_:))) == false)
        #expect(searchSubmitted == false)
    }

    @Test("A slider with a single value stands on it")
    func sliderWithOneValue() {
        let singleSlider = NativeSettingsSteppedSlider(
            values: [14],
            selectedValue: 14,
            formatValue: { "\(Int($0))" },
            accessibilityLabel: "Font Size"
        ) { _ in }
        #expect(singleSlider.selectedIndex == 0)
    }

    @Test("A click on a native settings button commits the field being edited first")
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
        let input = NativeSettingsTextField(
            value: "initial",
            placeholder: "path",
            accessibilityLabel: "Path"
        ) { value in
            committedValue = value
        }
        input.frame = NSRect(x: 20, y: 80, width: 180, height: 24)
        content.addSubview(input)

        var valueObservedInClick: String?
        let button = NativeSettingsButton(title: "Apply", role: .primary) {
            valueObservedInClick = committedValue
        }
        button.frame = NSRect(x: 220, y: 80, width: 100, height: 28)
        content.addSubview(button)

        type("/custom/claude", into: input)

        // Clicking button commits active field editor before invoking click handler.
        button.performClick(nil)

        #expect(committedValue == "/custom/claude")
        #expect(valueObservedInClick == "/custom/claude")
    }

    @Test("A native settings text field commits only what was changed and reverts on Escape")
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
        let input = NativeSettingsTextField(
            value: "initial",
            placeholder: "p",
            accessibilityLabel: "Path"
        ) { _ in
            commitCount += 1
        }
        input.frame = NSRect(x: 10, y: 30, width: 200, height: 24)
        window.contentView?.addSubview(input)

        // Focus & blur with unchanged value -> 0 commits
        window.makeFirstResponder(input)
        window.makeFirstResponder(nil)
        #expect(commitCount == 0)

        // Edit & press Escape (`cancelOperation:`) -> reverts to "initial", 0 commits
        window.makeFirstResponder(input)
        if let editor = window.firstResponder as? NSTextView {
            editor.string = "discard-me"
            _ = input.control(input, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        }
        #expect(input.stringValue == "initial")
        #expect(commitCount == 0)
    }

    @Test("Choosing the segment that is already selected does nothing")
    func segmentChosenAgain() {
        var segmentCallbacks = 0
        let seg = NativeSettingsSegmentedControl(
            titles: ["One", "Two"],
            selectedIndex: 0,
            accessibilityLabel: "Choice"
        ) { _ in
            segmentCallbacks += 1
        }
        seg.select(index: 0, notify: true)
        #expect(segmentCallbacks == 0)
        seg.select(index: 1, notify: true)
        #expect(segmentCallbacks == 1)
    }

    @Test("Typed settings directories trim outer whitespace, while PathUtils.normalize and folder picker values stay untouched")
    func nativeSettingsTextFieldTrimsWhitespaceWhilePathUtilsPreservesIt() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        var committedValue = ""
        let input = NativeSettingsTextField(
            value: "",
            placeholder: "Directory",
            accessibilityLabel: "Custom Directory"
        ) { value in
            committedValue = value
        }
        input.frame = NSRect(x: 10, y: 30, width: 240, height: 24)
        window.contentView?.addSubview(input)

        type("  /tmp/my-dir  ", into: input)
        if let editor = window.firstResponder as? NSTextView {
            _ = input.control(input, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        }
        #expect(committedValue == "/tmp/my-dir")
        #expect(input.stringValue == "/tmp/my-dir")

        // PathUtils.normalize and programmatic picker selection (`setValue`) preserve literal spaces.
        #expect(PathUtils.normalize("/tmp/dir with space ") == "/tmp/dir with space ")
        input.setValue("/tmp/picked dir ", notify: true)
        #expect(committedValue == "/tmp/picked dir ")
    }

    @Test("Stepped slider readout shows the actual value instead of clamping display text to the nearest stop")
    func steppedSliderDisplaysActualValue() {
        let slider = NativeSettingsSteppedSlider(
            values: [11, 12, 13, 14, 15, 16, 18, 20],
            selectedValue: 24,
            formatValue: { "\(Int($0)) pt" },
            accessibilityLabel: "Font Size"
        ) { _ in }
        #expect(slider.valueLabel.stringValue == "24 pt")

        slider.setSelectedValue(14)
        #expect(slider.valueLabel.stringValue == "14 pt")
        slider.setSelectedValue(24)
        #expect(slider.valueLabel.stringValue == "24 pt")
    }
}
