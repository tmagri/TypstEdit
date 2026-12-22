import XCTest
@testable import TypstEdit

final class TypstLinterTests: XCTestCase {
    func testDeprecatedAPIsAreFlagged() {
        let source = """
        #locate(loc => [#loc.page()])
        #style(styles => [hi])
        #pdf.embed("data.txt")
        """
        let diagnostics = TypstLinter.lint(source)
        XCTAssertEqual(diagnostics.map(\.rule), [.deprecatedLocate, .deprecatedStyle, .deprecatedPDFEmbed])
        XCTAssertEqual(diagnostics.map(\.line), [1, 2, 3])
    }

    func testNamedStyleArgAndMethodCallsAreNotFlagged() {
        let source = """
        #bibliography("refs.bib", style: "ieee")
        #let x = my.locate(1)
        #let y = custom_style(2)
        """
        let diagnostics = TypstLinter.lint(source)
        XCTAssertTrue(diagnostics.isEmpty, "Unexpected diagnostics: \(diagnostics)")
    }

    func testTypeComparedToStringIsFlagged() {
        let source = """
        #if type(x) == "string" [ok]
        #if type(x) != "integer" [ok]
        #if type(x) == str [ok]
        """
        let diagnostics = TypstLinter.lint(source)
        XCTAssertEqual(diagnostics.map(\.rule), [.typeComparedToString, .typeComparedToString])
        XCTAssertEqual(diagnostics.map(\.line), [1, 2])
    }

    func testDuplicateTopLevelLetAndImport() {
        let source = """
        #import "lib.typ": foo
        #import "lib.typ": bar
        #let title = "A"
        #let title = "B"
        """
        let diagnostics = TypstLinter.lint(source)
        XCTAssertEqual(diagnostics.map(\.rule), [.duplicateImport, .duplicateLet])
        XCTAssertEqual(diagnostics.map(\.line), [2, 4])
    }

    func testUnreachableCodeInCodeBlock() {
        let source = """
        #let f(x) = {
          return x + 1
          let dead = 2
        }
        """
        let diagnostics = TypstLinter.lint(source)
        XCTAssertEqual(diagnostics.map(\.rule), [.unreachableCode])
        XCTAssertEqual(diagnostics.first?.line, 1)
    }

    func testDuplicateAndUnusedLabels() {
        let standalone = """
        = Intro <intro>
        = Intro Again <intro>
        = Unused <unused>
        """
        let diagnostics = TypstLinter.lint(standalone)
        XCTAssertEqual(diagnostics.map(\.rule), [.duplicateLabel, .unusedLabel])
        XCTAssertEqual(diagnostics.map(\.line), [2, 3])
    }

    func testUnusedLabelSkippedWhenFileHasImportOrInclude() {
        let chapter = """
        #import "theme.typ": *
        = Chapter One <ch1>
        """
        let diagnostics = TypstLinter.lint(chapter)
        XCTAssertTrue(diagnostics.isEmpty, "Unexpected diagnostics: \(diagnostics)")
    }

    func testCommentsRawAndStringsAreIgnored() {
        let source = """
        // #locate(loc => [])
        /* #style(s => []) */
        `#pdf.embed("a")`
        "type(x) == \\"string\\""
        ```typ
        #locate(loc => [])
        #pdf.embed("a")
        ```
        """
        let diagnostics = TypstLinter.lint(source)
        XCTAssertTrue(diagnostics.isEmpty, "Unexpected diagnostics: \(diagnostics)")
    }

    func testToTypstErrorPreservesMetadata() {
        let source = "#pdf.embed(\"a.txt\")"
        let errors = TypstLinter.lintWarnings(source)
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(errors[0].severity, .warning)
        XCTAssertEqual(errors[0].line, 1)
        XCTAssertEqual(errors[0].column, 1)
        XCTAssertFalse(errors[0].hints.isEmpty)
    }
}
