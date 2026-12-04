import XCTest
@testable import TypstEdit

/// The read-only subagent's loop-breaking guard, and the per-run scratch file
/// it forces a circling run to write to.
///
/// These are pure/unit tests: no provider is called. The guard is exercised
/// directly, and the scratch file through `Scratchpad`'s own API with a
/// directory override so no test touches the user's real scratch folder.
@MainActor
final class SubagentProgressGuardTests: XCTestCase {

    // MARK: - The guard

    private func guardState(
        soft: Int = 2, hard: Int = 3
    ) -> SubagentProgressGuard {
        SubagentProgressGuard(softLimit: soft, hardLimit: hard)
    }

    func testAGuardIsSilentUntilTheSoftLimit() {
        let guardState = guardState(soft: 2, hard: 4)
        XCTAssertNil(guardState.recordRound(["project__read_file"]))
        // Reaching the soft limit asks for a note, once.
        let note = guardState.recordRound(["project__grep_project"])
        XCTAssertNotNil(note)
        XCTAssertTrue(note!.contains("agent__think"), note!)
        XCTAssertFalse(guardState.readsWithdrawn)
        // The next reading round does not re-ask — the note already said it.
        XCTAssertNil(guardState.recordRound(["project__read_file"]))
        XCTAssertFalse(guardState.readsWithdrawn)
    }

    func testReachingTheHardLimitWithdrawsReading() {
        let guardState = guardState()
        _ = guardState.recordRound(["project__read_file"])   // 1
        _ = guardState.recordRound(["project__grep_project"]) // 2 (soft)
        let withdrawal = guardState.recordRound(["file__read"]) // 3 (hard)
        XCTAssertNotNil(withdrawal)
        XCTAssertTrue(guardState.readsWithdrawn)
        XCTAssertTrue(withdrawal!.contains("refused"), withdrawal!)

        // From now on every read is refused, with the same instruction.
        let refusal = guardState.refusalNote(for: "project__read_file")
        XCTAssertNotNil(refusal)
        XCTAssertTrue(refusal!.hasPrefix("Not run"), refusal!)
        XCTAssertEqual(guardState.readRoundsWithoutNote, 3)
    }

    func testThinkIsAlwaysAllowedEvenAfterWithdrawal() {
        let guardState = guardState(soft: 1, hard: 1)
        _ = guardState.recordRound(["project__read_file"]) // withdraw now
        XCTAssertTrue(guardState.readsWithdrawn)
        // A read is refused...
        XCTAssertNotNil(guardState.refusalNote(for: "project__grep_project"))
        // ...but the note tool is never refused.
        XCTAssertNil(guardState.refusalNote(for: AgentHarnessTools.thinkQualifiedName))
    }

    func testWritingANoteResetsTheCountAndLiftsTheWithdrawal() {
        let guardState = guardState(soft: 1, hard: 2)
        _ = guardState.recordRound(["project__read_file"])          // 1 (soft)
        _ = guardState.recordRound(["project__grep_project"])       // 2 (hard -> withdrawn)
        XCTAssertTrue(guardState.readsWithdrawn)

        // The model complies: a round that calls agent__think is progress.
        let afterThinking = guardState.recordRound([AgentHarnessTools.thinkQualifiedName])
        XCTAssertNil(afterThinking, "a note is progress, not a nudge")
        XCTAssertEqual(guardState.readRoundsWithoutNote, 0)
        XCTAssertFalse(guardState.readsWithdrawn)
        // Reading is allowed again.
        XCTAssertNil(guardState.refusalNote(for: "project__read_file"))
    }

    func testAMixedRoundCountsAsReadingWhenNoNoteWasWritten() {
        // A read plus a non-note harness call is still a reading round: the
        // thing that resets the count is agent__think, not merely "not a read".
        let guardState = guardState(soft: 1, hard: 5)
        let note = guardState.recordRound(["project__read_file", "calculator__evaluate_math"])
        XCTAssertNotNil(note)
        XCTAssertEqual(guardState.readRoundsWithoutNote, 1)
    }

    func testAnEmptyRoundIsNotCounted() {
        let guardState = guardState(soft: 1, hard: 2)
        XCTAssertNil(guardState.recordRound([]))
        XCTAssertEqual(guardState.readRoundsWithoutNote, 0)
    }

    func testAnInvertedLimitPairIsClamped() {
        // hard below soft would never warn-then-withdraw properly; the guard
        // clamps hard up to soft.
        let guardState = guardState(soft: 4, hard: 1)
        XCTAssertEqual(guardState.softLimit, 4)
        XCTAssertEqual(guardState.hardLimit, 4)
    }

    // MARK: - Per-run scratch file

    private var scratchRoot: URL!

    override func setUp() async throws {
        scratchRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("SubagentNotes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        Scratchpad.directoryOverride = scratchRoot
    }

    override func tearDown() async throws {
        Scratchpad.directoryOverride = nil
        try? FileManager.default.removeItem(at: scratchRoot)
    }

    func testNotesAreWrittenToTheFileItIsGiven() throws {
        let session = UUID()
        let name = Scratchpad.newSubagentNotesName()
        XCTAssertTrue(name.hasPrefix(Scratchpad.subagentNotesPrefix))
        try Scratchpad.appendNote("Mugs.typ:12 defines transform.", topic: "fact", to: session, file: name)

        let text = try XCTUnwrap(Scratchpad.notesText(name, for: session))
        XCTAssertTrue(text.contains("Mugs.typ:12"), text)
        // The parent's notes.md is untouched: a subagent's notes are its own.
        XCTAssertNil(Scratchpad.notesText(Scratchpad.notesFileName, for: session))
    }

    func testTwoRunsGetDifferentFiles() {
        XCTAssertNotEqual(Scratchpad.newSubagentNotesName(), Scratchpad.newSubagentNotesName())
    }

    func testSubagentNotesAreHiddenFromTheParentManifest() throws {
        let session = UUID()
        let name = Scratchpad.newSubagentNotesName()
        try Scratchpad.appendNote("a run's private working note", topic: nil, to: session, file: name)
        // The chat's own note is visible; the run's is not.
        try Scratchpad.appendNote("a chat note", topic: nil, to: session)

        let listed = Scratchpad.listFiles(for: session).map(\.name)
        XCTAssertTrue(listed.contains(Scratchpad.notesFileName))
        XCTAssertFalse(listed.contains(name), "a run's own notes must not appear in the parent's manifest")
    }

    func testRemovingARunsNotesLeavesTheChatsNotes() throws {
        let session = UUID()
        let name = Scratchpad.newSubagentNotesName()
        try Scratchpad.appendNote("run note", topic: nil, to: session, file: name)
        try Scratchpad.appendNote("chat note", topic: nil, to: session)

        Scratchpad.remove(name, for: session)
        XCTAssertNil(Scratchpad.notesText(name, for: session))
        XCTAssertNotNil(Scratchpad.notesText(Scratchpad.notesFileName, for: session))
    }

    // MARK: - The tool is offered to a subagent

    func testThinkIsInTheSubagentAllowlist() {
        // The guard is only useful if the run can actually call the tool it is
        // told to call; the allowlist and the prompt must agree.
        XCTAssertTrue(AIChatManager.subagentReadOnlyAgentToolNames.contains("think"))
        XCTAssertNoThrow(try AIChatManager.validateToolAccess(
            qualifiedName: AgentHarnessTools.thinkQualifiedName, isSubagent: true
        ))
    }
}
