import XCTest
@testable import Aptove

/// Guards the fix where code blocks with language "markdown" or "md" are rendered
/// as formatted markdown instead of raw source code.
///
/// Regression: an AI agent wrapping its response in ```markdown ... ``` caused
/// CodeBlockView to display raw markdown characters (#, ##, |---|, >) instead of
/// rendered headings, tables, and blockquotes.
final class CodeBlockMarkdownRenderingTests: XCTestCase {

    // MARK: - isMarkdownLanguage detection

    func testMarkdownLanguageDetected() {
        XCTAssertTrue(CodeBlockView.isMarkdownLanguage("markdown"),
            "Language 'markdown' must be detected as markdown")
    }

    func testMdLanguageDetected() {
        XCTAssertTrue(CodeBlockView.isMarkdownLanguage("md"),
            "Language 'md' must be detected as markdown")
    }

    func testMarkdownLanguageCaseInsensitive() {
        XCTAssertTrue(CodeBlockView.isMarkdownLanguage("Markdown"),
            "Detection must be case-insensitive")
        XCTAssertTrue(CodeBlockView.isMarkdownLanguage("MARKDOWN"),
            "Detection must be case-insensitive")
        XCTAssertTrue(CodeBlockView.isMarkdownLanguage("MD"),
            "Detection must be case-insensitive")
    }

    func testNonMarkdownLanguagesNotDetected() {
        XCTAssertFalse(CodeBlockView.isMarkdownLanguage("swift"))
        XCTAssertFalse(CodeBlockView.isMarkdownLanguage("python"))
        XCTAssertFalse(CodeBlockView.isMarkdownLanguage("rust"))
        XCTAssertFalse(CodeBlockView.isMarkdownLanguage("json"))
        XCTAssertFalse(CodeBlockView.isMarkdownLanguage("html"))
        XCTAssertFalse(CodeBlockView.isMarkdownLanguage("code"))
    }

    func testNilLanguageNotDetected() {
        XCTAssertFalse(CodeBlockView.isMarkdownLanguage(nil),
            "nil language must not be detected as markdown")
    }

    func testEmptyLanguageNotDetected() {
        XCTAssertFalse(CodeBlockView.isMarkdownLanguage(""),
            "Empty language must not be detected as markdown")
    }

    // MARK: - unwrapMarkdownFence

    func testUnwrapMarkdownFenceBasic() {
        let text = "```markdown\n# Hello\n## World\n```"
        let result = MessageBubble.unwrapMarkdownFence(text)
        XCTAssertEqual(result, "# Hello\n## World",
            "Must strip outer ```markdown and ``` fences and return inner content")
    }

    func testUnwrapMdFence() {
        let text = "```md\n# Title\n```"
        let result = MessageBubble.unwrapMarkdownFence(text)
        XCTAssertEqual(result, "# Title",
            "Must detect ```md fence variant")
    }

    func testUnwrapMarkdownFenceCaseInsensitive() {
        let text = "```Markdown\n# Title\n```"
        let result = MessageBubble.unwrapMarkdownFence(text)
        XCTAssertEqual(result, "# Title",
            "Must be case-insensitive for the language tag")
    }

    func testUnwrapPreservesNestedCodeBlocks() {
        let text = "```markdown\n# Title\n```bash\ncargo test\n```\n## More\n```"
        let result = MessageBubble.unwrapMarkdownFence(text)
        XCTAssertNotNil(result, "Must unwrap even when inner code fences exist")
        XCTAssertTrue(result!.contains("```bash"),
            "Inner code fences must be preserved in the unwrapped content")
        XCTAssertTrue(result!.contains("## More"),
            "Content after inner code fence must be included")
    }

    func testUnwrapReturnsNilForNonMarkdownFence() {
        let text = "```swift\nlet x = 1\n```"
        XCTAssertNil(MessageBubble.unwrapMarkdownFence(text),
            "Must return nil for non-markdown code fences")
    }

    func testUnwrapReturnsNilForPlainText() {
        let text = "Hello, this is a regular message"
        XCTAssertNil(MessageBubble.unwrapMarkdownFence(text),
            "Must return nil for plain text without fences")
    }

    func testUnwrapReturnsNilForUnclosedFence() {
        let text = "```markdown\n# Hello\nNo closing fence"
        XCTAssertNil(MessageBubble.unwrapMarkdownFence(text),
            "Must return nil when the closing ``` is missing")
    }

    func testUnwrapReturnsNilForMixedContent() {
        let text = "Some text before\n```markdown\n# Hello\n```\nSome text after"
        XCTAssertNil(MessageBubble.unwrapMarkdownFence(text),
            "Must return nil when the fence doesn't wrap the entire message")
    }
}
