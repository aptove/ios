// Tests are Mac Catalyst-only: the UITextView path is compiled only for that target.
// On iOS, Markdown(MarkdownUI) + .textSelection(.enabled) is used instead, and
// the UITextView hierarchy checks below would vacuously fail.
#if targetEnvironment(macCatalyst)
import XCTest
import SwiftUI
@testable import Aptove

/// Guards the Mac Catalyst text-selection implementation in MessageBubble.
///
/// Background: SwiftUI `Text` with `.textSelection(.enabled)` inside a `ScrollView`
/// loses to the scroll pan gesture recogniser on Mac Catalyst, breaking click-drag
/// selection.  The fix is to use `SelectableMessageText` (a UIViewRepresentable
/// wrapping UITextView) for every bubble type whose content must be copyable:
/// regular text, thought, and toolStatus.
///
/// If a future change accidentally reverts any of these back to SwiftUI `Text`, or
/// removes the `tintColor = .white` override that makes selection visible on the blue
/// user-bubble background, the corresponding test below will fail.
final class MessageBubbleTextSelectionTests: XCTestCase {

    // MARK: - Rendering helper

    /// Renders a MessageBubble inside a UIHostingController and returns its root view
    /// after a full layout pass (which causes UIViewRepresentable to call makeUIView).
    @MainActor
    private func render(text: String, sender: MessageSender, type: MessageType) -> UIView {
        let message = Message(
            id: UUID().uuidString,
            text: text,
            sender: sender,
            type: type
        )
        let vm = ChatViewModel(agentId: "test-agent", threadId: "test-thread")
        let bubble = MessageBubble(
            message: message,
            viewModel: vm,
            chatAreaWidth: 400,
            isForwardMode: false,
            isSelected: false,
            onToggleStar: {},
            onReply: {},
            onForward: {}
        )
        let hosting = UIHostingController(rootView: bubble)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        hosting.view.layoutIfNeeded()
        return hosting.view
    }

    // MARK: - Regular text message (agent)

    @MainActor
    func testAgentTextMessageHasSelectableUITextView() {
        let view = render(text: "Hello from the agent", sender: .agent, type: .text)
        let tvs = view.allDescendants(ofType: UITextView.self)
        XCTAssertFalse(tvs.isEmpty,
            "Agent text bubble must render via UITextView on Mac Catalyst; " +
            "if this fails, SelectableMessageText was replaced with SwiftUI Text, " +
            "which breaks click-drag selection inside ScrollView.")
        XCTAssertTrue(tvs.allSatisfy(\.isSelectable),  "UITextView must be selectable")
        XCTAssertTrue(tvs.allSatisfy { !$0.isEditable }, "UITextView must not be editable")
    }

    // MARK: - Regular text message (user / blue bubble)

    @MainActor
    func testUserTextMessageHasSelectableUITextViewWithWhiteTint() {
        let view = render(text: "Hello from the user", sender: .user, type: .text)
        let tvs = view.allDescendants(ofType: UITextView.self).filter(\.isSelectable)
        XCTAssertFalse(tvs.isEmpty,
            "User text bubble must render via UITextView on Mac Catalyst.")
        XCTAssertTrue(
            tvs.allSatisfy { $0.tintColor == .white },
            "User bubble UITextView must have tintColor = .white so the selection " +
            "highlight is visible against the blue background (blue-on-blue is invisible).")
    }

    @MainActor
    func testAgentTextMessageDoesNotForceWhiteTint() {
        let view = render(text: "Agent response", sender: .agent, type: .text)
        let tvs = view.allDescendants(ofType: UITextView.self).filter(\.isSelectable)
        // Agent bubbles must inherit the app accent color, not be forced white.
        for tv in tvs {
            XCTAssertNotEqual(tv.tintColor, .white,
                "Agent bubble UITextView must NOT force tintColor = .white; " +
                "it should inherit the app accent color.")
        }
    }

    // MARK: - Thought message (purple italic internal bubble)

    @MainActor
    func testThoughtMessageHasSelectableUITextView() {
        let view = render(text: "Thinking about this…", sender: .agent, type: .thought)
        let tvs = view.allDescendants(ofType: UITextView.self)
        XCTAssertFalse(tvs.isEmpty,
            "Thought bubble must render via UITextView on Mac Catalyst; " +
            "if this fails, thoughtBubbleView was reverted to SwiftUI Text, " +
            "which breaks click-drag selection inside ScrollView.")
        XCTAssertTrue(tvs.allSatisfy(\.isSelectable),  "UITextView must be selectable")
        XCTAssertTrue(tvs.allSatisfy { !$0.isEditable }, "UITextView must not be editable")
    }

    // MARK: - Tool status message

    @MainActor
    func testToolStatusMessageHasSelectableUITextView() {
        let view = render(text: "Running: ls -la", sender: .agent, type: .toolStatus)
        let tvs = view.allDescendants(ofType: UITextView.self)
        XCTAssertFalse(tvs.isEmpty,
            "Tool status bubble must render via UITextView on Mac Catalyst; " +
            "if this fails, toolStatusBubbleView was reverted to SwiftUI Text, " +
            "which breaks click-drag selection inside ScrollView.")
        XCTAssertTrue(tvs.allSatisfy(\.isSelectable),  "UITextView must be selectable")
        XCTAssertTrue(tvs.allSatisfy { !$0.isEditable }, "UITextView must not be editable")
    }
}

// MARK: - UIView hierarchy traversal

private extension UIView {
    /// Returns all descendants in the view hierarchy that are instances of `T`.
    func allDescendants<T: UIView>(ofType type: T.Type) -> [T] {
        var result: [T] = []
        for sub in subviews {
            if let match = sub as? T { result.append(match) }
            result += sub.allDescendants(ofType: type)
        }
        return result
    }
}

// MARK: - Markdown rendering tests

/// Guards that `SelectableMessageText` applies `AttributedString(markdown:)` to produce
/// inline formatting (bold, italic, links) and that `NSDataDetector` promotes bare URLs
/// to tappable links.
///
/// Background: an earlier iteration of the Mac Catalyst bubble used plain `tv.text`,
/// which stripped all formatting.  These tests catch any regression back to plain text.
final class MessageBubbleMarkdownRenderingTests: XCTestCase {

    // MARK: - Helpers

    /// Renders an agent text bubble and returns the UITextView's attributedText.
    @MainActor
    private func attributedText(for text: String) -> NSAttributedString? {
        let message = Message(
            id: UUID().uuidString,
            text: text,
            sender: .agent,
            type: .text
        )
        let vm = ChatViewModel(agentId: "test-agent", threadId: "test-thread")
        let bubble = MessageBubble(
            message: message,
            viewModel: vm,
            chatAreaWidth: 400,
            isForwardMode: false,
            isSelected: false,
            onToggleStar: {},
            onReply: {},
            onForward: {}
        )
        let hosting = UIHostingController(rootView: bubble)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        hosting.view.layoutIfNeeded()
        return hosting.view
            .allDescendants(ofType: UITextView.self)
            .first(where: { $0.isSelectable })?
            .attributedText
    }

    /// Returns true if `word` appears in `attrStr` and has a non-nil value for `key`
    /// over that range.
    private func hasAttribute(
        _ key: NSAttributedString.Key,
        in attrStr: NSAttributedString,
        over word: String
    ) -> Bool {
        let nsStr = attrStr.string as NSString
        let range = nsStr.range(of: word)
        guard range.location != NSNotFound else { return false }
        var found = false
        attrStr.enumerateAttribute(key, in: range, options: []) { val, _, stop in
            if val != nil { found = true; stop.pointee = true }
        }
        return found
    }

    // MARK: - Bold

    @MainActor
    func testBoldMarkdownAppliesBoldFontTrait() {
        guard let attrStr = attributedText(for: "Hello **world**") else {
            XCTFail("No attributed text found in UITextView")
            return
        }
        // AttributedString(markdown:) strips the ** markers; "world" remains in the string.
        let range = (attrStr.string as NSString).range(of: "world")
        XCTAssertNotEqual(range.location, NSNotFound,
            "'world' not found — AttributedString(markdown:) may not have been applied")
        var hasBold = false
        attrStr.enumerateAttribute(.font, in: range, options: []) { val, _, stop in
            if let font = val as? UIFont,
               font.fontDescriptor.symbolicTraits.contains(.traitBold) {
                hasBold = true; stop.pointee = true
            }
        }
        XCTAssertTrue(hasBold,
            "**world** must produce a bold font trait in UITextView.attributedText. " +
            "If this fails, AttributedString(markdown:) is no longer applied in updateUIView.")
    }

    // MARK: - Italic

    @MainActor
    func testItalicMarkdownAppliesItalicFontTrait() {
        guard let attrStr = attributedText(for: "Hello *world*") else {
            XCTFail("No attributed text found in UITextView")
            return
        }
        let range = (attrStr.string as NSString).range(of: "world")
        XCTAssertNotEqual(range.location, NSNotFound,
            "'world' not found — AttributedString(markdown:) may not have been applied")
        var hasItalic = false
        attrStr.enumerateAttribute(.font, in: range, options: []) { val, _, stop in
            if let font = val as? UIFont,
               font.fontDescriptor.symbolicTraits.contains(.traitItalic) {
                hasItalic = true; stop.pointee = true
            }
        }
        XCTAssertTrue(hasItalic,
            "*world* must produce an italic font trait in UITextView.attributedText. " +
            "If this fails, AttributedString(markdown:) is no longer applied in updateUIView.")
    }

    // MARK: - Markdown link [text](url)

    @MainActor
    func testMarkdownLinkAppliesLinkAttribute() {
        guard let attrStr = attributedText(for: "Visit [docs](https://docs.example.com) now") else {
            XCTFail("No attributed text found in UITextView")
            return
        }
        XCTAssertTrue(
            hasAttribute(.link, in: attrStr, over: "docs"),
            "[docs](https://docs.example.com) must produce a .link attribute on 'docs'. " +
            "If this fails, AttributedString(markdown:) is no longer applied in updateUIView.")
    }

    // MARK: - Blockquote ("> " prefix)

    /// Verifies that lines starting with "> " are stripped of the prefix and
    /// rendered with a paragraph indent. Without this fix, AttributedString
    /// (.inlineOnlyPreservingWhitespace) treats "> " as literal text.
    @MainActor
    func testBlockquoteStripsMarkerAndAppliesIndent() {
        guard let attrStr = attributedText(for: "> Quoted text here") else {
            XCTFail("No attributed text found in UITextView")
            return
        }
        XCTAssertTrue(attrStr.string.contains("Quoted text here"),
            "Blockquote text must be present after stripping the '> ' marker")
        XCTAssertFalse(attrStr.string.hasPrefix(">"),
            "'> ' marker must be stripped from the rendered text")
        let range = (attrStr.string as NSString).range(of: "Quoted text here")
        XCTAssertNotEqual(range.location, NSNotFound)
        var hasIndent = false
        attrStr.enumerateAttribute(.paragraphStyle, in: range, options: []) { val, _, stop in
            if let ps = val as? NSParagraphStyle, ps.headIndent > 0 {
                hasIndent = true; stop.pointee = true
            }
        }
        XCTAssertTrue(hasIndent,
            "Blockquote line must have headIndent > 0 applied via NSParagraphStyle")
    }

    /// Regression guard: when bold markdown precedes a blockquote, the markdown
    /// parser strips the ** markers, making the preceding line shorter in the
    /// attributed string than in the raw text. Charoffsets must be computed from
    /// ns.string (the parsed text), not from raw processedLines, or the blockquote
    /// range shifts forward and misses the first blockquote paragraph entirely.
    @MainActor
    func testBlockquoteAfterBoldTextIsStyledCorrectly() {
        // "Yes, but use **key phrase** here." has bold markers — the parsed line
        // is 4 chars shorter than the raw markdown line. The blockquote follows.
        let text = "Yes, but use **key phrase** here.\n\n> Blockquote paragraph goes here."
        guard let attrStr = attributedText(for: text) else {
            XCTFail("No attributed text found in UITextView")
            return
        }
        XCTAssertTrue(attrStr.string.contains("Blockquote paragraph goes here."),
            "Blockquote text must be present")
        let range = (attrStr.string as NSString).range(of: "Blockquote paragraph goes here.")
        XCTAssertNotEqual(range.location, NSNotFound)
        var hasIndent = false
        attrStr.enumerateAttribute(.paragraphStyle, in: range, options: []) { val, _, stop in
            if let ps = val as? NSParagraphStyle, ps.headIndent > 0 {
                hasIndent = true; stop.pointee = true
            }
        }
        XCTAssertTrue(hasIndent,
            "Blockquote after bold text must still receive headIndent — charoffset " +
            "must be computed from ns.string, not from raw processedLines")
    }

    // MARK: - Bare URL (NSDataDetector path)

    @MainActor
    func testBareURLPromotedToLinkByDataDetector() {
        guard let attrStr = attributedText(for: "See https://example.com for details") else {
            XCTFail("No attributed text found in UITextView")
            return
        }
        XCTAssertTrue(
            hasAttribute(.link, in: attrStr, over: "https://example.com"),
            "A bare URL must receive a .link attribute via NSDataDetector. " +
            "If this fails, the NSDataDetector link-detection block was removed from updateUIView.")
    }
}
#endif
