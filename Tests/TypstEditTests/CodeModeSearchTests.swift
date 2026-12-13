import XCTest
@testable import TypstEdit

/// `search("plain words")` inside a `code__execute` script — the search half
/// of "search and execute", ported from Clippy's code mode.
///
/// The search is pure: it ranks the catalog the script was handed, so it
/// touches no server, raises no card and reads no disk. It is the way through
/// when the catalog degrades to namespace summaries (the normal case once
/// MCP server tools join it) and when a tool sits in the deferred lazy-MCP
/// pool, which is never declared at all. Each hit carries the callable path,
/// the signature and the first line of the description, so a result can be
/// called and judged without `agent__tool_search` first.
///
/// The execute half needs no port beyond what TypstEdit already had: its MCP
/// calls never stop on an approval card (enabling a server is the standing
/// grant), so a server tool — declared or deferred — was already callable
/// from a script. What was missing is the way to *find* one when the catalog
/// is only a summary line per namespace.
@MainActor
final class CodeModeSearchTests: XCTestCase {

    // MARK: - Ranking

    /// A name match is worth three of a description match, so a tool named
    /// for the thing outranks one that merely mentions it — the same weights
    /// `agent__tool_search` uses, so the two agree about what a query means.
    func testSearchRanksANameMatchAboveADescriptionMatch() {
        let tools = [
            CodeModeRunner.ExposedTool(
                namespace: "file", name: "hex", qualifiedName: "file__hex",
                signature: "hex(pattern)", description: "Search for byte patterns."
            ),
            CodeModeRunner.ExposedTool(
                namespace: "misc", name: "convert", qualifiedName: "misc__convert",
                signature: "convert(value)", description: "Converts a hex pattern into decimal."
            ),
        ]
        let hits = CodeModeRunner.searchTools("hex pattern", in: tools)
        XCTAssertEqual(hits.first?.path, "file.hex",
                       "the tool named for the query is the first answer")
        XCTAssertEqual(hits.count, 2, "the description match is still listed")
    }

    // MARK: - What a hit carries

    /// A hit carries the callable path, the signature and the description the
    /// catalog builder hands it (the first sentence —
    /// `AgentHarnessTools.shortDescription`, pinned below), so a result can
    /// be called and judged without another lookup.
    func testSearchCarriesTheCallablePathAndSignature() {
        let tools = [
            CodeModeRunner.ExposedTool(
                namespace: "snes", name: "mem_read_byte", qualifiedName: "snes__mem_read_byte",
                signature: "mem_read_byte(address)",
                description: AgentHarnessTools.shortDescription(
                    "Read a byte from SNES memory. Also checks the bus."
                )
            ),
        ]
        let hits = CodeModeRunner.searchTools("read snes", in: tools)
        XCTAssertEqual(hits, [
            .init(
                path: "snes.mem_read_byte",
                signature: "mem_read_byte(address)",
                description: "Read a byte from SNES memory."
            )
        ])
        // And what the catalog builder shortens a description to is the
        // first sentence, so a hit never carries a whole paragraph.
        XCTAssertEqual(
            AgentHarnessTools.shortDescription("Read a byte from SNES memory. Also checks the bus."),
            "Read a byte from SNES memory."
        )
    }

    /// No terms means no answer, and the limit is honoured — a search is a
    /// pointer to a handful of tools, never a re-listing of the catalog.
    func testSearchWithoutTermsFindsNothingAndTheLimitHolds() {
        let tools = (1...5).map {
            CodeModeRunner.ExposedTool(
                namespace: "file", name: "tool\($0)", qualifiedName: "file__tool\($0)",
                signature: "tool\($0)()", description: "does hex work"
            )
        }
        XCTAssertEqual(CodeModeRunner.searchTools("", in: tools), [])
        XCTAssertEqual(CodeModeRunner.searchTools("??? ,", in: tools), [])
        XCTAssertEqual(CodeModeRunner.searchTools("hex", in: tools, limit: 2).count, 2)
    }

    // MARK: - Inside a real script

    /// `search` is a real global inside the runtime, and it touches no tool:
    /// a search that had to call something could raise a card, which is the
    /// one thing the search half must never do.
    func testSearchIsCallableInsideAScript() async {
        let outcome = await CodeModeRunner().run(
            code: "const hits = search('hex dump'); return hits.map(h => h.path);",
            tools: [
                CodeModeRunner.ExposedTool(
                    namespace: "file", name: "hex", qualifiedName: "file__hex",
                    signature: "hex(pattern)", description: "Search for a hex dump of bytes."
                ),
                CodeModeRunner.ExposedTool(
                    namespace: "file", name: "read", qualifiedName: "file__read",
                    signature: "read(path)", description: "Read a file's text."
                ),
            ]
        ) { _, _ in
            "Error: search must not call tools"
        }
        XCTAssertTrue(outcome.output.contains("file.hex"), outcome.output)
        XCTAssertFalse(outcome.output.contains("file.read"), outcome.output)
        XCTAssertTrue(outcome.calls.isEmpty, "a search is a ranking of the catalog, not a call")
    }

    /// A hit's `signature` is the exact shape the script writes at the call
    /// site, so the path from "found it" to "called it" is one line.
    func testAScriptCanCallWhatASearchFound() async {
        var seen: [String] = []
        let outcome = await CodeModeRunner().run(
            code: """
            const hit = search('mem read')[0];
            return await tools.snes[hit.path.split('.')[1]]({ address: 12582912 });
            """,
            tools: [
                CodeModeRunner.ExposedTool(
                    namespace: "snes", name: "mem_read_byte", qualifiedName: "snes__mem_read_byte",
                    signature: "mem_read_byte(address)", description: "Read a byte from SNES memory."
                ),
            ]
        ) { name, _ in
            seen.append(name)
            return "answered"
        }
        XCTAssertEqual(seen, ["snes__mem_read_byte"], "the search hit reached the real tool")
        XCTAssertTrue(outcome.output.contains("answered"), outcome.output)
    }

    // MARK: - What the model is told

    /// The `execute` description names `search(...)` as the way through a
    /// capped catalog, and the MCP rule says server tools are callable by
    /// name — including deferred ones never declared.
    func testTheExecuteDescriptionTeachesSearchAndTheMCPRule() {
        let catalog = [
            MCPTool(
                serverName: "snes", name: "mem_read_byte",
                description: "Read a byte from SNES memory.",
                inputSchema: ["type": "object", "properties": ["address": ["type": "integer"]], "required": ["address"]]
            ),
        ]
        let description = AgentHarnessTools.executeTool(catalog: catalog, computeSeconds: 20).description
        XCTAssertTrue(description.contains("search(\"plain words\")"), description)
        XCTAssertTrue(description.contains("tools.<server>.<name>"), description)
        XCTAssertTrue(description.contains("agent__tool_search"), description)
        // And the catalog itself lists the server tool under its own
        // namespace, as the rule promises.
        XCTAssertTrue(description.contains("tools.snes: mem_read_byte(address)"), description)
    }
}
