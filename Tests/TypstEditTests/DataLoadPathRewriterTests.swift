import XCTest
@testable import TypstEdit

/// Regression coverage for relative file references in the preview's shadow
/// source. The preview compiles a copy of the buffer written into `temp/`, so
/// every path that is relative to the *source* file must be rebased or Typst
/// looks for the file next to the shadow copy. `#import` and `image("…")` were
/// covered; the file-loading functions were not, which made
/// `#let lang-data = toml("lang.toml")` fail with "file not found (searched
/// at …/temp/lang.toml)" although the document compiled fine on its own.
///
/// The set of constructs below was established against Typst 0.15.1 and its
/// changelogs: `image`, `cbor`, `csv`, `json`, `toml`, `xml`, `yaml`, `read`,
/// `plugin`, `bibliography`, `pdf.attach` and the `path` constructor take a
/// path positionally; `bibliography.style`, `cite.style`, `raw.theme` and
/// `raw.syntaxes` take one as a named argument. (`image` does not accept a
/// list; `embed`, `csl` and `citestyle` do not exist in 0.15.)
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

    func testEveryPathTakingFunctionIsRebased() {
        let content = """
        #let a = toml("config/a.toml")
        #let b = json("data/b.json")
        #let c = yaml("c.yaml")
        #let d = csv("d.csv")
        #let e = xml("e.xml")
        #let f = cbor("f.cbor")
        #let g = read("g.txt")
        #let h = bibliography("refs.bib")
        #let i = plugin("i.wasm")
        #let j = path("a.toml")
        #pdf.attach("invoice.xml", mime-type: "application/xml", description: "Invoice")
        """
        let rewritten = TypstCompiler.rewriteDataLoads(in: content, relativePrefix: "../")
        let expected = """
        #let a = toml("../config/a.toml")
        #let b = json("../data/b.json")
        #let c = yaml("../c.yaml")
        #let d = csv("../d.csv")
        #let e = xml("../e.xml")
        #let f = cbor("../f.cbor")
        #let g = read("../g.txt")
        #let h = bibliography("../refs.bib")
        #let i = plugin("../i.wasm")
        #let j = path("../a.toml")
        #pdf.attach("../invoice.xml", mime-type: "application/xml", description: "Invoice")
        """
        XCTAssertEqual(rewritten, expected)
    }

    /// Named arguments after the path are not paths themselves: the delimiter
    /// `";"` and the MIME type must survive untouched.
    func testNamedArgumentsAfterThePathAreUntouched() {
        let rewritten = TypstCompiler.rewriteDataLoads(
            in: "#csv(\"data.csv\", row-type: array, delimiter: \";\")", relativePrefix: "../")
        XCTAssertEqual(rewritten, "#csv(\"../data.csv\", row-type: array, delimiter: \";\")")
    }

    /// The indirection a text rewrite *can* follow (Typst 0.15+): the path
    /// is constructed from a literal, so it is rebased where it is built.
    func testPathConstructorIsRebasedSoVariablesCarryTheRightLocation() {
        let rewritten = TypstCompiler.rewriteDataLoads(
            in: "#let lang = path(\"lang.toml\")\n#toml(lang)", relativePrefix: "../")
        XCTAssertEqual(rewritten, "#let lang = path(\"../lang.toml\")\n#toml(lang)")
    }

    // MARK: - What is not a project-relative path

    func testRootAbsoluteHomeAndURLArgumentsAreLeftAlone() {
        let content = """
        #let a = toml("/config/a.toml")
        #let b = json("~/data/b.json")
        #let d = read("https://example.com/f.txt")
        #let e = path("/config/a.toml")
        """
        XCTAssertEqual(TypstCompiler.rewriteDataLoads(in: content, relativePrefix: "../"), content)
    }

    func testLookalikeFunctionNamesAreNotTouched() {
        let content = """
        #let a = my-toml("lang.toml")
        #let b = thread("lang.toml")
        #let c = spread("lang.toml")
        #let d = my.path("lang.toml")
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

    // MARK: - Bibliography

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

    /// A CSL file is a path; a built-in style name is not. Typst tells them
    /// apart by the `.csl` extension, and so does the rewriter.
    func testBibliographyAndCiteStyleFileIsRebasedButBuiltInStyleNameIsNot() {
        let content = """
        #bibliography("refs.bib", style: "apa.csl")
        #set cite(style: "ieee")
        #set cite(style: "chinese-gb7714-2005-numeric")
        #set cite(style: "gb7714.csl")
        #cite(<key>, style: "apa.csl")
        """
        let rewritten = TypstCompiler.rewriteDataLoads(in: content, relativePrefix: "../")
        let expected = """
        #bibliography("../refs.bib", style: "../apa.csl")
        #set cite(style: "ieee")
        #set cite(style: "chinese-gb7714-2005-numeric")
        #set cite(style: "../gb7714.csl")
        #cite(<key>, style: "../apa.csl")
        """
        XCTAssertEqual(rewritten, expected)
    }

    // MARK: - Code highlighting files

    func testRawThemeAndSyntaxesAreRebased() {
        let content = """
        #set raw(theme: "assets/light.tmTheme")
        #set raw(syntaxes: "assets/lang.sublime-syntax")
        #set raw(syntaxes: ("assets/a.sublime-syntax", "assets/b.xml"), theme: "assets/dark.tmTheme")
        #show raw.where(block: true): set raw(theme: "assets/block.tmTheme")
        """
        let rewritten = TypstCompiler.rewriteDataLoads(in: content, relativePrefix: "../")
        let expected = """
        #set raw(theme: "../assets/light.tmTheme")
        #set raw(syntaxes: "../assets/lang.sublime-syntax")
        #set raw(syntaxes: ("../assets/a.sublime-syntax", "../assets/b.xml"), theme: "../assets/dark.tmTheme")
        #show raw.where(block: true): set raw(theme: "../assets/block.tmTheme")
        """
        XCTAssertEqual(rewritten, expected)
    }

    /// A `)` inside a string must not end the argument list, or a path after
    /// it would be missed.
    func testNamedPathAfterAStringContainingParenthesisIsRebased() {
        let rewritten = TypstCompiler.rewriteDataLoads(
            in: "#set raw(syntaxes: \"a (short) name.sublime-syntax\", theme: \"dark.tmTheme\")",
            relativePrefix: "../")
        XCTAssertEqual(
            rewritten,
            "#set raw(syntaxes: \"../a (short) name.sublime-syntax\", theme: \"../dark.tmTheme\")")
    }

    /// `theme:` and `style:` are ordinary argument names elsewhere: only the
    /// calls whose definition makes them paths are rewritten.
    func testSameArgumentNamesInOtherCallsAreNotTouched() {
        let content = """
        #let card(theme: "dark") = rect(fill: black, card)
        #card(theme: "light")
        #set heading(style: "modern")
        #raw("just code")
        #raw("code", block: true)
        """
        XCTAssertEqual(TypstCompiler.rewriteDataLoads(in: content, relativePrefix: "../"), content)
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

    /// `../` is relative to the *source* file and is rebased like any other
    /// relative path, so it names the same file Typst would. With the root at
    /// the document's folder that is usually an escape error — the same one
    /// the `typst` CLI gives — but with OS-temp storage the root is widened,
    /// and there the un-rewritten path simply pointed nowhere.
    func testRewriteRelativeImportsRebasesParentRelativeImportsAndImages() async {
        let compiler = TypstCompiler()
        let content = "#import \"../lib.typ\"\n#image(\"../pics/hero.png\")"

        let nested = await compiler.rewriteRelativeImports(
            in: content, sourceDirectory: project.appendingPathComponent("chapters"), tempDirectory: temp)
        XCTAssertEqual(nested, "#import \"../chapters/../lib.typ\"\n#image(\"../chapters/../pics/hero.png\")")

        let osTemp = URL(fileURLWithPath: "/private/var/folders/ab/T/TypstEdit/0123456789abcdef/build")
        let chapters = project.appendingPathComponent("chapters")
        let widened = await compiler.rewriteRelativeImports(
            in: content, sourceDirectory: chapters, tempDirectory: osTemp)
        // The long way round, from the OS-temp scratch folder back to `chapters/`.
        let back = TypstCompiler.relativePath(from: osTemp, to: chapters) + "/"
        XCTAssertEqual(widened, "#import \"\(back)../lib.typ\"\n#image(\"\(back)../pics/hero.png\")")
    }

    // MARK: - Hint for paths the rewriter cannot see

    /// A path assembled at runtime is invisible to the rewrite; when Typst
    /// then looks next to the shadow copy, the issue says why and how to
    /// write the path so it can be followed.
    func testLookupInsideTheShadowFolderExplainsItself() async throws {
        let compiler = TypstCompiler()
        let shadowDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DataLoadHint-\(UUID().uuidString)/temp")
        try FileManager.default.createDirectory(at: shadowDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: shadowDir.deletingLastPathComponent()) }
        compiler.setDiagnosticDocumentForTesting(fileName: "cv.typ.preview.typ")
        compiler.setShadowURLForTesting(shadowDir.appendingPathComponent("cv.typ.preview.typ"))

        compiler.feedWatchOutputForTesting("""
        compiling ...
        [10:00:00] compiled with errors
        error: file not found (searched at \(shadowDir.path)/lang.toml)
          ┌─ cv.typ.preview.typ:2:23
          │
        2 │ #let lang-data = toml(name)
          │                       ^^^^

        """ + "\n")
        try await Task.sleep(nanoseconds: 700_000_000)

        let hints = compiler.errors.first?.hints ?? []
        XCTAssertTrue(hints.contains { $0.contains("next to that copy") }, "hints: \(hints)")
        XCTAssertTrue(hints.contains { $0.contains("`path(\"lang.toml\")`") }, "hints: \(hints)")
    }

    /// A file that is simply missing is looked up next to the document (the
    /// reference was rebased), and must keep the plain explanation.
    func testLookupOutsideTheShadowFolderGetsNoHint() async throws {
        let compiler = TypstCompiler()
        let shadowDir = URL(fileURLWithPath: "/Users/example/project/temp")
        compiler.setDiagnosticDocumentForTesting(fileName: "cv.typ.preview.typ")
        compiler.setShadowURLForTesting(shadowDir.appendingPathComponent("cv.typ.preview.typ"))

        compiler.feedWatchOutputForTesting("""
        compiling ...
        [10:00:00] compiled with errors
        error: file not found (searched at /Users/example/project/missing.toml)
          ┌─ cv.typ.preview.typ:2:23
          │
        2 │ #let lang-data = toml("missing.toml")
          │                       ^^^^^^^^^^^^^

        """ + "\n")
        try await Task.sleep(nanoseconds: 700_000_000)

        XCTAssertEqual(compiler.errors.first?.hints ?? [], [])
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
        let (project, original) = try fixtureProject(storeTempInProject: storeTempInProject)
        let source = """
        #let lang-data = toml("lang.toml")
        #lang-data.greeting
        """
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

    /// The runtime-assembled path, written the way Typst 0.15 allows: the
    /// `path` literal is rebased, so the variable carries the real location.
    func testCompileFollowsAPathBuiltFromAVariable() async throws {
        let (project, original) = try fixtureProject(storeTempInProject: true)
        let source = """
        #let lang-file = path("lang.toml")
        #let lang-data = toml(lang-file)
        #lang-data.greeting
        """
        try source.write(to: original, atomically: true, encoding: .utf8)

        let result = await TypstCompiler().compileClean(
            content: source, fileExtension: "typ", originalFileURL: original, projectRoot: project)

        XCTAssertTrue(result.success, result.error ?? "")
    }

    /// Regression coverage for user-defined wrapper functions that forward a
    /// relative file path string into `image(file)` (or `toml(file)`):
    /// `#let knot(n, title, file) = image(file, alt: title)`
    /// `#knot(1, "Double Fisherman's Bend", "assets/knots/double-fishermans-bend.jpg")`
    /// Previously `rewriteRelativeImports` only saw literals directly inside
    /// `image("…")` / `toml("…")`, so the string stayed `"assets/knots/…"` in
    /// the `temp/` shadow file and failed with
    /// `file not found (searched at …/temp/assets/knots/double-fishermans-bend.jpg)`.
    func testCompileFollowsRelativeImagePathPassedThroughUserFunction() async throws {
        let (project, original) = try fixtureProject(storeTempInProject: true)
        let fm = FileManager.default
        let knotsDir = project.appendingPathComponent("assets/knots")
        try fm.createDirectory(at: knotsDir, withIntermediateDirectories: true)
        let png = Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
        try png.write(to: knotsDir.appendingPathComponent("double-fishermans-bend.png"))

        let source = """
        #let knot(n, title, file) = block[
          #image(file, width: 2cm, alt: title)
          #text(weight: "bold")[#n. #title]
        ]
        #image("assets/knots/double-fishermans-bend.png", width: 3cm)
        #knot(1, "Double Fisherman's Bend", "assets/knots/double-fishermans-bend.png")
        """
        try source.write(to: original, atomically: true, encoding: .utf8)

        let result = await TypstCompiler().compileClean(
            content: source, fileExtension: "typ", originalFileURL: original, projectRoot: project)

        XCTAssertTrue(result.success, result.error ?? "")
        XCTAssertFalse((result.error ?? "").contains("file not found"), result.error ?? "")
    }

    func testExistingRelativeFileLiteralsLeaveProseAndFolderNamesUntouched() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("RelFileLit-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project")
        let tempDir = project.appendingPathComponent("temp")
        let assetsDir = project.appendingPathComponent("assets/knots")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: assetsDir.appendingPathComponent("bowline.jpg"))
        try "greeting = \"hi\"\n".write(to: project.appendingPathComponent("lang.toml"), atomically: true, encoding: .utf8)

        let content = """
        #let dir = "assets/knots/"
        #let bareDir = "assets"
        #let subDir = "assets/knots"
        #let cfg = "lang.toml"
        #knot(1, "Bowline", "assets/knots/bowline.jpg", "https://www.animatedknots.com/bowline-knot")
        #image("../assets/knots/bowline.jpg")
        """
        let rewritten = TypstCompiler.rewriteExistingRelativeFileLiterals(
            in: content, sourceDirectory: project, tempDirectory: tempDir, relativePrefix: "../")

        XCTAssertTrue(rewritten.contains("\"#\"" ) == false)
        XCTAssertTrue(rewritten.contains("#let dir = \"../assets/knots/\""), rewritten)
        XCTAssertTrue(rewritten.contains("#let bareDir = \"assets\""), "bare folder name without trailing slash must stay untouched: \(rewritten)")
        XCTAssertTrue(rewritten.contains("#let subDir = \"assets/knots\""), "directory path without trailing slash must stay untouched: \(rewritten)")
        XCTAssertTrue(rewritten.contains("#let cfg = \"../lang.toml\""), rewritten)
        XCTAssertTrue(rewritten.contains("\"../assets/knots/bowline.jpg\""), rewritten)
        XCTAssertTrue(rewritten.contains("\"https://www.animatedknots.com/bowline-knot\""), rewritten)
        // Already-rebased `../assets/knots/bowline.jpg` must not be double-prefixed.
        XCTAssertFalse(rewritten.contains("\"../../assets/knots/bowline.jpg\""), rewritten)
    }

    /// Everything that takes a path as a *named* argument, plus the qualified
    /// `pdf.attach` and a `path` literal, compiled from a shadow copy: a
    /// bibliography with its own CSL file, a citation style file, a code
    /// highlighting theme and syntax definition, and a PDF attachment.
    func testCompileWithNamedPathArgumentsAndQualifiedCalls() async throws {
        let (project, original) = try fixtureProject(storeTempInProject: true)
        let fm = FileManager.default
        try "#let greeting = [Hello]".write(
            to: project.appendingPathComponent("lib.typ"), atomically: true, encoding: .utf8)
        try "@book{k1, title={A Title}}\n".write(
            to: project.appendingPathComponent("refs.bib"), atomically: true, encoding: .utf8)
        // A minimal valid CSL style.
        try """
        <?xml version="1.0" encoding="utf-8"?>
        <style xmlns="http://purl.org/net/xbiblio/csl" version="1.0" class="in-text">
          <info><title>Minimal</title><id>minimal</id><updated>2020-01-01T00:00:00+00:00</updated></info>
          <citation><layout><text variable="title"/></layout></citation>
          <bibliography><layout><text variable="title"/></layout></bibliography>
        </style>
        """.write(to: project.appendingPathComponent("minimal.csl"), atomically: true, encoding: .utf8)
        // A minimal valid TextMate theme and syntax definition — placeholders
        // are rejected by Typst ("failed to parse theme"), which would hide
        // whether the paths were found.
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0">
        <dict>
          <key>name</key><string>Minimal</string>
          <key>settings</key>
          <array>
            <dict>
              <key>settings</key>
              <dict>
                <key>background</key><string>#FFFFFF</string>
                <key>foreground</key><string>#000000</string>
              </dict>
            </dict>
          </array>
        </dict>
        </plist>
        """.write(to: project.appendingPathComponent("theme.tmTheme"), atomically: true, encoding: .utf8)
        try """
        %YAML 1.2
        ---
        name: Minimal
        scope: source.min
        contexts:
          main:
            - match: '\\bword\\b'
              scope: keyword.min
            - match: '.'
              scope: text.min
        """.write(to: project.appendingPathComponent("lang.sublime-syntax"), atomically: true, encoding: .utf8)
        try "invoice".write(
            to: project.appendingPathComponent("invoice.xml"), atomically: true, encoding: .utf8)

        let source = """
        #import "lib.typ": greeting
        #set cite(style: "minimal.csl")
        #set raw(theme: "theme.tmTheme", syntaxes: "lang.sublime-syntax")
        #let lang-data = toml(path("lang.toml"))
        #bibliography("refs.bib", style: "minimal.csl")
        #greeting — #lang-data.greeting
        #cite(<k1>)
        ```min
        word other
        ```
        #pdf.attach("invoice.xml", mime-type: "application/xml", description: "Invoice")
        """
        try source.write(to: original, atomically: true, encoding: .utf8)

        let result = await TypstCompiler().compileClean(
            content: source, fileExtension: "typ", originalFileURL: original, projectRoot: project)

        XCTAssertTrue(result.success, result.error ?? "")
        XCTAssertFalse((result.error ?? "").contains("file not found"), result.error ?? "")
    }

    /// A document nested one folder below the project root: `../` reaches data
    /// outside the document's own folder, the way every real project with a
    /// `src/` folder is laid out (e.g. `src/resume.typ` reading
    /// `toml("../data/profile.toml")`). Before root scoping the shadow copy
    /// compiled with the root at `src/`, and the rebased `../../lang.toml`
    /// escaped it ("path would escape the project root") even though the same
    /// document compiles fine from the project root with the plain `typst` CLI.
    func testCompileFromANestedFolderReachesParentData() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("DataLoadNested-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project")
        let src = project.appendingPathComponent("src")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        let configDir = project.appendingPathComponent(ProjectSettingsManager.dotFolderName)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try #"{"storeTempInProject": true}"#.write(
            to: configDir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try "greeting = \"Hello from lang.toml\"\n".write(
            to: project.appendingPathComponent("lang.toml"), atomically: true, encoding: .utf8)
        let original = src.appendingPathComponent("cv.typ")
        addTeardownBlock {
            AppTempDirectoryManager.clear(for: project)
            try? fm.removeItem(at: base)
        }

        let source = "#let lang-data = toml(\"../lang.toml\")\n#lang-data.greeting\n"
        try source.write(to: original, atomically: true, encoding: .utf8)

        let result = await TypstCompiler().compileClean(
            content: source, fileExtension: "typ", originalFileURL: original, projectRoot: project)

        XCTAssertTrue(result.success, result.error ?? "")
        XCTAssertFalse(
            (result.error ?? "").contains("lang.toml"),
            "the data file must be found next to the source, not next to the shadow copy")
    }

    /// The live-preview path itself: `updateContent` starts a `typst watch`
    /// on the shadow copy, and with the root anchored at the project the
    /// nested document's `../` reference compiles to a real PDF with no
    /// diagnostics — the same chain the editor's preview runs.
    func testPreviewWatchCompilesANestedDocumentReachingParentData() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("DataLoadWatch-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project")
        let src = project.appendingPathComponent("src")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        let configDir = project.appendingPathComponent(ProjectSettingsManager.dotFolderName)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try #"{"storeTempInProject": true}"#.write(
            to: configDir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try "greeting = \"Hello from lang.toml\"\n".write(
            to: project.appendingPathComponent("lang.toml"), atomically: true, encoding: .utf8)
        let original = src.appendingPathComponent("cv.typ")
        addTeardownBlock {
            AppTempDirectoryManager.clear(for: project)
            try? fm.removeItem(at: base)
        }

        let source = "#let lang-data = toml(\"../lang.toml\")\n#lang-data.greeting\n"
        try source.write(to: original, atomically: true, encoding: .utf8)

        let compiler = TypstCompiler()
        defer { compiler.cleanUp() }
        await compiler.updateContent(
            source: source, fileURL: original, projectRoot: project)

        // The watch compiles asynchronously; wait for the PDF to appear and
        // the diagnostic batch to settle (a failure publishes quickly, so a
        // quiet window after the PDF means success).
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let pdf = compiler.currentShadowPDFURL,
               FileManager.default.fileExists(atPath: pdf.path),
               (try? Data(contentsOf: pdf))?.count ?? 0 > 100,
               compiler.errors.isEmpty {
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        let pdf = try XCTUnwrap(compiler.currentShadowPDFURL, "the watch never produced a PDF path")
        let size = (try? Data(contentsOf: pdf))?.count ?? 0
        XCTAssertGreaterThan(size, 100, "the shadow PDF was never written")
        XCTAssertTrue(compiler.errors.isEmpty, "preview diagnostics: \(compiler.errors.map(\.message))")
    }

    /// The export path (the same one behind File → Export): a nested document
    /// whose `../` reference must resolve now that the export anchors the
    /// root at the project (see `rootAnchor(forDocumentIn:)`).
    func testExportFromANestedFolderReachesParentData() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("DataLoadExport-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project")
        let src = project.appendingPathComponent("src")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        let configDir = project.appendingPathComponent(ProjectSettingsManager.dotFolderName)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try #"{"storeTempInProject": true}"#.write(
            to: configDir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try "greeting = \"Hello from lang.toml\"\n".write(
            to: project.appendingPathComponent("lang.toml"), atomically: true, encoding: .utf8)
        let original = src.appendingPathComponent("cv.typ")
        let output = base.appendingPathComponent("cv.pdf")
        addTeardownBlock {
            AppTempDirectoryManager.clear(for: project)
            try? fm.removeItem(at: base)
        }

        let source = "#let lang-data = toml(\"../lang.toml\")\n#lang-data.greeting\n"
        let result = await TypstCompiler().exportFormatted(
            content: source, fileExtension: "typ", originalFileURL: original,
            outputURL: output, format: "pdf", projectRoot: project)

        XCTAssertTrue(result.success, result.error ?? "")
        XCTAssertGreaterThan((try? Data(contentsOf: output))?.count ?? 0, 100)
    }

    /// Root-absolute paths follow the `typst` CLI now that the root spans the
    /// project: in a nested document, `/logo.png` means `<project>/logo.png`,
    /// not `<document folder>/logo.png` (the old, CLI-divergent meaning).
    /// Fails under the old file-folder anchor with "file not found".
    func testCompileFromANestedFolderResolvesRootAbsolutePathsFromTheProject() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("DataLoadRootAbs-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project")
        let src = project.appendingPathComponent("src")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        let configDir = project.appendingPathComponent(ProjectSettingsManager.dotFolderName)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try #"{"storeTempInProject": true}"#.write(
            to: configDir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try "#set page(width: 60pt, height: 30pt, margin: 4pt)\n#rect(width: 100%, height: 100%, fill: rgb(\"#1d3f8b\"))\n".write(
            to: project.appendingPathComponent("logo.typ"), atomically: true, encoding: .utf8)
        let original = src.appendingPathComponent("cv.typ")
        addTeardownBlock {
            AppTempDirectoryManager.clear(for: project)
            try? fm.removeItem(at: base)
        }

        let source = "#include \"/logo.typ\"\n"
        try source.write(to: original, atomically: true, encoding: .utf8)

        let result = await TypstCompiler().compileClean(
            content: source, fileExtension: "typ", originalFileURL: original, projectRoot: project)

        XCTAssertTrue(result.success, result.error ?? "")
    }

    /// The document's folder is the root only when there is no project around
    /// it — Typst's default, so a stray document cannot reach into a parent
    /// folder with `../`, any more than with the `typst` CLI. The error then
    /// says how to write the path instead.
    func testEscapeOfTheDocumentFolderIsExplained() {
        let error = TypstError(line: 1, message: "path `\"../../lib.typ\"` would escape the project root")
        let explanation = TypstErrorExplainer.explanation(for: error)
        XCTAssertNotNil(explanation)
        XCTAssertTrue(explanation?.contains("`toml(\"lang.toml\")`, not `toml(\"../lang.toml\")`") == true, explanation ?? "")
    }

    // MARK: - Root scoping

    /// The compile root spans the project when the document lives inside it,
    /// so a nested document's `../` references resolve.
    func testRootAnchorPrefersAProjectRootThatContainsTheDocument() {
        let project = URL(fileURLWithPath: "/tmp/anchorcase/project")
        let document = project.appendingPathComponent("src").appendingPathComponent("cv.typ")

        let anchor = TypstCompiler.rootAnchor(forDocumentIn: document.deletingLastPathComponent(), projectRoot: project)

        XCTAssertEqual(anchor.standardizedFileURL.path, project.standardizedFileURL.path)
    }

    /// A project root that does not contain the document is ignored — the
    /// anchor never points somewhere the document is outside of.
    func testRootAnchorIgnoresAProjectRootOutsideTheDocument() {
        let document = URL(fileURLWithPath: "/tmp/anchorcase/standalone/doc.typ")
        let unrelated = URL(fileURLWithPath: "/tmp/anchorcase/other-project")

        let anchor = TypstCompiler.rootAnchor(forDocumentIn: document.deletingLastPathComponent(), projectRoot: unrelated)

        XCTAssertEqual(anchor.standardizedFileURL.path, document.deletingLastPathComponent().standardizedFileURL.path)
    }

    /// Without an explicit project root, the nearest ancestor holding the
    /// `.typstedit` marker is the project — a real project's `src/cv.typ`
    /// gets the project folder as its root.
    func testRootAnchorWalksUpToTheMarkedProjectFolder() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("AnchorWalk-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project")
        let src = project.appendingPathComponent("src")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try fm.createDirectory(at: project.appendingPathComponent(ProjectSettingsManager.dotFolderName), withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: base) }

        let anchor = TypstCompiler.rootAnchor(forDocumentIn: src, projectRoot: nil)

        XCTAssertEqual(anchor.standardizedFileURL.resolvingSymlinksInPath().path, project.standardizedFileURL.resolvingSymlinksInPath().path)
    }

    /// No marker anywhere and no project window: the document folder stays
    /// the root (today's behavior, Typst's CLI default).
    func testRootAnchorFallsBackToTheDocumentFolder() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("AnchorFallback-\(UUID().uuidString)")
        let nested = base.appendingPathComponent("deeply/nested/folder")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: base) }

        let anchor = TypstCompiler.rootAnchor(forDocumentIn: nested, projectRoot: nil)

        XCTAssertEqual(anchor.standardizedFileURL.resolvingSymlinksInPath().path, nested.standardizedFileURL.resolvingSymlinksInPath().path)
    }

    // MARK: - Fixtures

    /// A throwaway project with `.typstedit/config.json` selecting the scratch
    /// storage, `lang.toml` next to the document, and the document's URL.
    private func fixtureProject(storeTempInProject: Bool) throws -> (project: URL, document: URL) {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("DataLoadE2E-\(UUID().uuidString)")
        let project = base.appendingPathComponent("project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let configDir = project.appendingPathComponent(ProjectSettingsManager.dotFolderName)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try #"{"storeTempInProject": \#(storeTempInProject)}"#.write(
            to: configDir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(
            ProjectSettingsManager.effectiveStoreTempInProject(for: project), storeTempInProject,
            "the fixture must select the storage the test is about")
        try "greeting = \"Hello from lang.toml\"\n".write(
            to: project.appendingPathComponent("lang.toml"), atomically: true, encoding: .utf8)

        addTeardownBlock {
            AppTempDirectoryManager.clear(for: project)
            try? fm.removeItem(at: base)
        }
        return (project, project.appendingPathComponent("cv.typ"))
    }
}
