import XCTest
@testable import TypstEdit

final class DocumentFormatterTests: XCTestCase {

    private func nonWhitespace(_ s: String) -> String {
        String(s.filter { !$0.isWhitespace })
    }

    // MARK: - Style routing

    func testStyleSelection() {
        XCTAssertEqual(DocumentFormatter.style(for: nil), .typst)
        XCTAssertEqual(DocumentFormatter.style(for: URL(fileURLWithPath: "/a/doc.typ")), .typst)
        XCTAssertEqual(DocumentFormatter.style(for: URL(fileURLWithPath: "/a/doc.note")), .typst)
        XCTAssertEqual(DocumentFormatter.style(for: URL(fileURLWithPath: "/a/main.swift")), .braceCode)
        XCTAssertEqual(DocumentFormatter.style(for: URL(fileURLWithPath: "/a/data.json")), .braceCode)
        XCTAssertEqual(DocumentFormatter.style(for: URL(fileURLWithPath: "/a/script.py")), .whitespaceOnly)
        XCTAssertEqual(DocumentFormatter.style(for: URL(fileURLWithPath: "/a/config.yaml")), .whitespaceOnly)
        XCTAssertEqual(DocumentFormatter.style(for: URL(fileURLWithPath: "/a/notes.md")), .whitespaceOnly)
    }

    // MARK: - Typst formatting

    func testTypstNestedCallsAndContentBlocks() {
        let input = """
        #figure(
        table(
        columns: 2,
        [A], [B],
        [1], [2],
        ),
        caption: [Example],
        )
        """
        let expected = """
        #figure(
          table(
            columns: 2,
            [A], [B],
            [1], [2],
          ),
          caption: [Example],
        )
        """ + "\n"

        let result = DocumentFormatter.format(input, style: .typst, options: .init(indentWidth: 2))
        XCTAssertEqual(result, expected)
        XCTAssertEqual(DocumentFormatter.format(result, style: .typst, options: .init(indentWidth: 2)), result)
        XCTAssertEqual(nonWhitespace(input), nonWhitespace(result))
    }

    func testTypstIfElseBraces() {
        let input = """
        #if x > 0 {
        [Positive]
        } else {
        [Non-positive]
        }
        """
        let expected = """
        #if x > 0 {
          [Positive]
        } else {
          [Non-positive]
        }
        """ + "\n"

        let result = DocumentFormatter.format(input, style: .typst, options: .init(indentWidth: 2))
        XCTAssertEqual(result, expected)
        XCTAssertEqual(nonWhitespace(input), nonWhitespace(result))
    }

    func testTypstCloseThenOpenTransition() {
        let input = """
        #figure(
        image("a.png")
        )[
        Caption text
        ]
        """
        let expected = """
        #figure(
          image("a.png")
        )[
          Caption text
        ]
        """ + "\n"

        let result = DocumentFormatter.format(input, style: .typst, options: .init(indentWidth: 2))
        XCTAssertEqual(result, expected)
    }

    func testTypstPreservesTopLevelNestedLists() {
        let input = """
        - First
          - Nested A
            - Deep
        - Second
          continuation line
        """
        let expected = input + "\n"

        let result = DocumentFormatter.format(input, style: .typst, options: .init(indentWidth: 2))
        XCTAssertEqual(result, expected)
    }

    func testTypstPreservesRawBlockInteriorVerbatim() {
        let input = """
        #block(
        ```python
        def foo():
            return 42   
        ```
        )
        """
        let expected = """
        #block(
          ```python
        def foo():
            return 42   
          ```
        )
        """ + "\n"

        let result = DocumentFormatter.format(input, style: .typst, options: .init(indentWidth: 2))
        XCTAssertEqual(result, expected)
        XCTAssertTrue(result.contains("    return 42   \n"))
    }

    func testTypstPreservesMultilineStringInterior() {
        let input = """
        #let s = "line 1   
          line 2"
        #let after = (
        1,
        )
        """
        let result = DocumentFormatter.format(input, style: .typst, options: .init(indentWidth: 2))
        XCTAssertTrue(result.contains("\"line 1   \n  line 2\""))
        XCTAssertTrue(result.contains("#let after = (\n  1,\n)\n"))
        XCTAssertEqual(nonWhitespace(input), nonWhitespace(result))
    }

    func testTypstPreservesDisplayMathRelativeAlignment() {
        let input = """
        $
        a &= b + c
          &= d
        $
        """
        let expected = """
        $
          a &= b + c
            &= d
        $
        """ + "\n"

        let result = DocumentFormatter.format(input, style: .typst, options: .init(indentWidth: 2))
        XCTAssertEqual(result, expected)
    }

    func testTypstNestedBlockCommentsAndDocStars() {
        let input = """
        #let f() = {
        /* outer
         * /* nested */
         */
        1
        }
        """
        let expected = """
        #let f() = {
          /* outer
           * /* nested */
           */
          1
        }
        """ + "\n"

        let result = DocumentFormatter.format(input, style: .typst, options: .init(indentWidth: 2))
        XCTAssertEqual(result, expected)
    }

    func testTypstUnmatchedCloserDoesNotUnderflow() {
        let input = "}\n#let a = (\n1,\n)\n"
        let result = DocumentFormatter.format(input, style: .typst, options: .init(indentWidth: 2))
        XCTAssertEqual(result, "}\n#let a = (\n  1,\n)\n")
    }

    func testTypstNormalizesWhitespaceAndBlankLines() {
        let input = "\n\n= Title   \r\n\r\n\r\n\r\nParagraph\t \r\n"
        let expected = "= Title\n\n\nParagraph\n"
        let result = DocumentFormatter.format(input, style: .typst, options: .init(indentWidth: 2))
        XCTAssertEqual(result, expected)
    }

    func testEmptyOrWhitespaceOnlyReturnsEmpty() {
        XCTAssertEqual(DocumentFormatter.format("", style: .typst, options: .init()), "")
        XCTAssertEqual(DocumentFormatter.format("   \n\t\n  ", style: .typst, options: .init()), "")
    }

    // MARK: - Brace code formatting

    func testBraceCodeIndentation() {
        let input = """
        func greet(name: String) {
        if !name.isEmpty {
        print("hi {not a brace}")
        }
        }
        """
        let expected = """
        func greet(name: String) {
            if !name.isEmpty {
                print("hi {not a brace}")
            }
        }
        """ + "\n"

        let result = DocumentFormatter.format(input, url: URL(fileURLWithPath: "/a/test.swift"))
        XCTAssertEqual(result, expected)
        XCTAssertEqual(nonWhitespace(input), nonWhitespace(result))
    }

    func testJSONIndentation() {
        let input = "{\n\"a\": 1,\n\"b\": [\n1,\n2\n]\n}\n"
        let expected = "{\n    \"a\": 1,\n    \"b\": [\n        1,\n        2\n    ]\n}\n"
        let result = DocumentFormatter.format(input, url: URL(fileURLWithPath: "/a/config.json"))
        XCTAssertEqual(result, expected)
    }

    // MARK: - Whitespace-only formatting (Python/YAML/Markdown)

    func testPythonPreservesSemanticIndentation() {
        let input = "def foo():   \n    if True:\n        return 1  \n\n\n\n    return 2\n"
        let expected = "def foo():\n    if True:\n        return 1\n\n\n    return 2\n"
        let result = DocumentFormatter.format(input, url: URL(fileURLWithPath: "/a/script.py"))
        XCTAssertEqual(result, expected)
    }

    // MARK: - Cursor remapping

    func testRemappedCursorOffsetStaysOnSameLineAndClamps() {
        let original = "a   \n    b\nc"
        let formatted = "a\nb\nc\n"

        // Cursor at end of trailing spaces on line 0 clamps to end of line 0 ("a").
        XCTAssertEqual(DocumentFormatter.remappedCursorOffset(in: original, formatted: formatted, cursorUTF16: 4), 1)
        // Cursor at start of line 2 ("c") stays on line 2.
        let line2Start = (original as NSString).range(of: "c").location
        let expectedLine2Start = (formatted as NSString).range(of: "c").location
        XCTAssertEqual(
            DocumentFormatter.remappedCursorOffset(in: original, formatted: formatted, cursorUTF16: line2Start),
            expectedLine2Start
        )
    }
}
