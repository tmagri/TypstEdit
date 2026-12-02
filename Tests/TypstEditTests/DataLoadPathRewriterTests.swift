import XCTest
@testable import TypstEdit

/// Regression coverage for relative file references in the preview's shadow
/// source. The preview compiles a copy of the buffer written into `temp/`, so
/// every path that is relative to the *source* file must be rebased or Typst
/// looks for the file next to the shadow copy. `#import` and `image("…")` were
/// covered; the data-loading functions were not, which made
/// `#let lang-data = toml("lang.toml")` fail with "file not found (searched
/// at …/temp/lang.toml)" although the document compiled fine on its own.
@MainActor
final class DataLoadPathRewriterTests: XCTestCase {

    private let project = URL(fileURLWithPath: "/Users/example/project")
    private var temp: URL { project.appendingPathComponent("temp") }

    // MARK: - Single path argument

    func testTomlPathIsRebasedToTheSourceFolder() {
        let rewritten = TypstCompiler.rewriteDataLoads(
            in: "#let lang-data = toml(\"lang.toml\")", relativePrefix: "../")
        XCTAssertEqual(rewritten, "#let lang-data = toml(\"../lang.toml\")")
    }

    func testEveryDataLoadingFunctionIsRebased() {
        let content = """
        #let a = toml("config/a.toml")
        #let b = json("data/b.json")
        #let c = yaml("c.yaml")
        #let d = csv("d.csv")
        #let e = xml("e.xml")
        #let f = read("f.txt")
        #let g = bibliography("g.bib")
        #let h = embed("assets/")
        #let i = csl("i.csl")
        """
        let rewritten = TypstCompiler.rewriteDataLoads(in: content, relativePrefix: "../")
        let expected = """
        #let a = toml("../config/a.toml")
        #let b = json("../data/b.json")
        #let c = yaml("../c.yaml")
        #let d = csv("../d.csv")
        #let e = xml("../e.xml")
        #let f = read("../f.txt")
        #let g = bibliography("../g.bib")
        #let h = embed("../assets/")
        #let i = csl("../i.csl")
        """
        XCTAssertEqual(rewritten, expected)
    }

    /// Named arguments after the path are not paths themselves: the delimiter
    /// `";"` must survive untouched.
    func testNamedArgumentsAfterThePathAreUntouched() {
        let rewritten = TypstCompiler.rewriteDataLoads(
            in: "#csv(\"data.csv\", row-type: array, delimiter: \";\")", relativePrefix: "../")
        XCTAssertEqual(rewritten, "#csv(\"../data.csv\", row-type: array, delimiter: \";\")")
    }

    // MARK: - What is not a project-relative path

    func testRootAbsoluteHomePackageAndURLArgumentsAreLeftAlone() {
        let content = """
        #let a = toml("/config/a.toml")
        #let b = json("~/data/b.json")
        #let c = csl("@preview/citeproc:0.1.0")
        #let d = read("https://example.com/f.txt")
        """
        XCTAssertEqual(TypstCompiler.rewriteDataLoads(in: content, relativePrefix: "../"), content)
    }

    func testLookalikeFunctionNamesAreNotTouched() {
        let content = """
        #let a = my-toml("lang.toml")
        #let b = thread("lang.toml")
        #let c = spread("lang.toml")
        """
        XCTAssertEqual(TypstCompiler.rewriteDataLoads(in: content, relativePrefix: "../"), content)
    }

    func testPlainTextMentioningAFileIsNotTouched() {
        let content = "See lang.toml and the json( field for details."
        XCTAssertEqual(TypstCompiler.rewriteDataLoads(in: content, relativePrefix: "../"), content)
    }

    /// When the project root is itself a `temp/` folder the shadow lives next
    /// to the source and nothing needs rebasing.
    func testEmptyPrefixLeavesPathsAlone() {
        let content = "#let lang-data = toml(\"lang.toml\")"
        XCTAssertEqual(TypstCompiler.rewriteDataLoads(in: content, relativePrefix: ""), content)
    }

    // MARK: - Other relative forms

    func testExplicitCurrentDirectoryIsRebasedLikeABareName() {
        let rewritten = TypstCompiler.rewriteDataLoads(
            in: "#let lang-data = toml(\"./lang.toml\")", relativePrefix: "../")
        XCTAssertEqual(rewritten, "#let lang-data = toml(\"../lang.toml\")")
    }

    /// `../shared/lang.toml` is relative to the source file, so for a source
    /// in `sub/` it becomes `../sub/../shared/lang.toml`, which Typst
    /// normalizes to the same file the user meant.
    func testParentRelativePathIsRebasedAgainstTheSourceFolder() {
        let rewritten = TypstCompiler.rewriteDataLoads(
            in: "#let lang-data = toml(\"../shared/lang.toml\")", relativePrefix: "../sub/")
        XCTAssertEqual(rewritten, "#let lang-data = toml(\"../sub/../shared/lang.toml\")")
    }

    // MARK: - Bibliography list

    /// Entry by entry: each path is judged on its own, so a root-absolute,
    /// home or URL entry in the same list stays as written.
    func testBibliographyListIsRebasedEntryByEntry() {
        let rewritten = TypstCompiler.rewriteDataLoads(
            in: "#bibliography((\"refs.bib\", \"../more.bib\", \"/root.bib\", \"~/home.bib\", \"https://example.com/y.bib\"), title: [References])",
            relativePrefix: "../")
        XCTAssertEqual(
            rewritten,
            "#bibliography((\"../refs.bib\", \"../../more.bib\", \"/root.bib\", \"~/home.bib\", \"https://example.com/y.bib\"), title: [References])")
    }

    // MARK: - Through the shared rewriter

    func testRewriteRelativeImportsRebasesDataLoadsFromTheSourceDirectory() async {
        let compiler = TypstCompiler()
        let content = "#import \"lib.typ\"\n#let lang-data = toml(\"lang.toml\")\n#image(\"hero.png\")"

        let rewritten = await compiler.rewriteRelativeImports(
            in: content, sourceDirectory: project, tempDirectory: temp)

        XCTAssertTrue(rewritten.contains("#import \"../lib.typ\""), rewritten)
        XCTAssertTrue(rewritten.contains("toml(\"../lang.toml\")"), rewritten)
        XCTAssertTrue(rewritten.contains("#image(\"../hero.png\")"), rewritten)
    }

    /// `./lib.typ` names the same file as `lib.typ`, so it must be rebased
    /// the same way. Previously the `.` was enough to skip it, and the import
    /// then resolved to `temp/lib.typ`.
    func testRewriteRelativeImportsRebasesExplicitCurrentDirectoryImports() async {
        let compiler = TypstCompiler()
        let content = "#import \"./lib.typ\"\n#include \"./part.typ\"\n#image(\"./hero.png\")"

        let rewritten = await compiler.rewriteRelativeImports(
            in: content, sourceDirectory: project, tempDirectory: temp)

        XCTAssertEqual(rewritten, "#import \"../lib.typ\"\n#include \"../part.typ\"\n#image(\"../hero.png\")")
    }

    // MARK: - End-to-end

    /// The user's document: a `.typ` file that reads a sibling `lang.toml`.
    /// Before the fix the preview failed with "file not found (searched at
    /// …/temp/lang.toml)".
    func testCompileReadsSiblingTomlWithInProjectStorage() async throws {
        try await assertSiblingTomlCompiles(storeTempInProject: true)
    }

    /// Same document with "Store Temp Files Inside Project" off: the shadow
    /// then lives in the OS temp directory, so the rebased path is a long
    /// relative one and the root is widened.
    func testCompileReadsSiblingTomlWithOSStorage() async throws {
        try await assertSiblingTomlCompiles(storeTempInProject: false)
    }

    private func assertSiblingTomlCompiles(storeTempInProject: Bool) async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("DataLoadE2E-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        defer {
            AppTempDirectoryManager.clear(for: project)
            try? fm.removeItem(at: base)
        }

        let configDir = project.appendingPathComponent(ProjectSettingsManager.dotFolderName)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try #"{"storeTempInProject": \#(storeTempInProject)}"#.write(
            to: configDir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(
            ProjectSettingsManager.effectiveStoreTempInProject(for: project), storeTempInProject,
            "the fixture must select the storage the test is about")

        try "greeting = \"Hello from lang.toml\"\n".write(
            to: project.appendingPathComponent("lang.toml"), atomically: true, encoding: .utf8)
        let source = """
        #let lang-data = toml("lang.toml")
        #lang-data.greeting
        """
        let original = project.appendingPathComponent("cv.typ")
        try source.write(to: original, atomically: true, encoding: .utf8)

        let result = await TypstCompiler().compileClean(
            content: source, fileExtension: "typ", originalFileURL: original, projectRoot: project)

        XCTAssertTrue(result.success, result.error ?? "")
        XCTAssertFalse(
            (result.error ?? "").contains("lang.toml"),
            "the data file must be found next to the source, not next to the shadow copy")
        let pdf = try XCTUnwrap(result.pdfURL)
        XCTAssertGreaterThan((try? Data(contentsOf: pdf))?.count ?? 0, 100)
    }
}
