import XCTest
@testable import TypstEdit

/// Plan mode, steering, and the goal loop (all modeled on opencode): Plan
/// mode withholds every mutating tool and rejects them at dispatch; steering
/// routes messages sent mid-turn into the running turn; the goal loop keeps
/// working an armed objective with reviewer-judged continuations. Covers the
/// pure rules — descriptor filtering, the dispatch guard, reminder text,
/// persistence, the steering drain points, and the goal verdict parsing and
/// stall rule. The full turn loop itself is network-bound and covered by the
/// E2E tests.
@MainActor
final class AIChatModeTests: XCTestCase {

    // MARK: - Descriptor Filtering

    /// The full built-in tool list a project-scoped chat gets, with every
    /// optional tool turned on.
    private func fullToolList() -> [MCPTool] {
        let localTools = LocalToolExecutor()
        localTools.scope = .project(root: URL(fileURLWithPath: "/tmp/plan-mode-test"))
        localTools.pythonToolEnabled = true
        localTools.webFetchToolEnabled = true
        localTools.screenToolEnabled = true
        localTools.activeSkillAttachments = [
            LocalToolExecutor.SkillAttachmentInfo(
                skillID: "typst-reference",
                folder: URL(fileURLWithPath: "/tmp/plan-mode-test/.typstedit/skills/typst-reference"),
                files: ["reference.md"]
            )
        ]
        return localTools.toolDescriptors()
            + GitTools.descriptors(permissions: GitToolPermissions(enabled: true, fetchEnabled: true, pullEnabled: true, pushEnabled: true))
            + [AgentHarnessTools.updatePlanTool, AgentHarnessTools.delegateTaskTool]
    }

    func testPlanModeFilterRemovesEveryWriter() {
        let filtered = AIChatManager.descriptorsForPlanMode(fullToolList())
        let names = Set(filtered.map(\.qualifiedName))
        for writer in ["project__edit_file", "project__move_lines", "project__write_file",
                       "project__export_document", "project__export_markdown",
                       "project__copy_files", "project__create_folder", "project__import_pdf", "python__run"] {
            XCTAssertFalse(names.contains(writer), "\(writer) must not be offered in Plan mode")
        }
        for mutator in ["git__git_stage", "git__git_commit", "git__git_fetch", "git__git_pull", "git__git_push"] {
            XCTAssertFalse(names.contains(mutator), "\(mutator) must not be offered in Plan mode")
        }
    }

    func testPlanModeFilterKeepsReadersAndPlanningTools() {
        let filtered = AIChatManager.descriptorsForPlanMode(fullToolList())
        let names = Set(filtered.map(\.qualifiedName))
        for reader in ["project__list_files", "project__read_file", "project__grep_project",
                       "project__search_project", "project__read_skill_file",
                       "project__run_typst_check", "project__convert_markdown_to_typst",
                       "project__web_fetch", "screen__look",
                       "git__git_status", "git__git_diff", "git__git_log",
                       "agent__update_plan", "agent__delegate_task"] {
            XCTAssertTrue(names.contains(reader), "\(reader) must stay available in Plan mode")
        }
    }

    func testPlanModeFilterLeavesUserConfiguredMCPToolsAlone() {
        // MCP servers are opt-in per session; the restriction (like
        // opencode's) only covers the built-in edit tools, so an MCP tool —
        // even a hypothetical writer — passes through untouched.
        let mcpTool = MCPTool(serverName: "myserver", name: "anything", description: "", inputSchema: [:])
        XCTAssertEqual(AIChatManager.descriptorsForPlanMode([mcpTool]).count, 1)
    }

    // MARK: - Dispatch Guard

    func testValidateToolAccessRejectsWritersInPlanMode() {
        for writer in ["project__edit_file", "project__write_file", "python__run",
                       "git__git_commit", "git__git_push", "git__git_stage"] {
            XCTAssertThrowsError(
                try AIChatManager.validateToolAccess(qualifiedName: writer, isSubagent: false, planMode: true),
                "\(writer) must be rejected in Plan mode"
            ) { error in
                let message = error.localizedDescription
                XCTAssertTrue(message.contains("Plan mode"), "message should name the mode: \(message)")
            }
        }
    }

    func testValidateToolAccessAllowsReadersInPlanMode() {
        for reader in ["project__read_file", "project__grep_project", "project__run_typst_check",
                       "git__git_status", "agent__update_plan", "agent__delegate_task",
                       "screen__look", "myserver__anything"] {
            XCTAssertNoThrow(
                try AIChatManager.validateToolAccess(qualifiedName: reader, isSubagent: false, planMode: true),
                "\(reader) must stay allowed in Plan mode"
            )
        }
    }

    /// The screen tool reads the desktop and changes nothing, so Plan mode
    /// keeps it — but it cannot ride along to a read-only subagent, which must
    /// never see the user's screen.
    func testScreenToolIsNeverOfferedToAReadOnlySubagent() {
        XCTAssertThrowsError(
            try AIChatManager.validateToolAccess(qualifiedName: "screen__look", isSubagent: true, planMode: false)
        )
        XCTAssertThrowsError(
            try AIChatManager.validateToolAccess(qualifiedName: "screen__look", isSubagent: true, planMode: true)
        )
    }

    func testValidateToolAccessWithoutPlanModeKeepsAllowingWriters() {
        // The guard must be inert while Plan mode is off — normal chats
        // still edit files.
        XCTAssertNoThrow(try AIChatManager.validateToolAccess(qualifiedName: "project__edit_file", isSubagent: false, planMode: false))
    }

    // MARK: - Reminder Block

    func testReminderBlockTellsTheModelToStopAndHandBackControl() {
        let block = AIChatManager.planModeReminderBlock
        XCTAssertTrue(block.contains("Plan mode"))
        XCTAssertTrue(block.contains("Do not modify any files"))
        // The hand-off rule is the whole point: the model must not start
        // implementing just because the user asks mid-plan.
        XCTAssertTrue(block.contains("turn Plan mode off"))
    }

    // MARK: - Opt-in freshness (Settings toggled while the chat panel is open)

    /// The bug: "Allow the Web Fetch Tool" was ticked in Settings while the
    /// chat panel was already on screen. `refreshToolSettings` only ran on
    /// the panel's `onAppear` and on project/file changes, so the executor
    /// kept `false` — the prompt then said "Web fetch is turned off" about a
    /// tool the user had just enabled, and the model repeated that to them.
    func testWebFetchOptInAppliesToTheNextRequestWithoutReappearing() async {
        let settings = AISettingsManager.shared
        let previous = settings.chatWebFetchEnabled
        defer { settings.chatWebFetchEnabled = previous }

        let chat = AIChatManager()
        settings.chatWebFetchEnabled = false
        chat.refreshToolSettings()
        XCTAssertFalse(chat.localTools.webFetchToolEnabled)

        // Ticked in the separate Settings window; nothing else happens to
        // the chat. The next request must see it.
        settings.chatWebFetchEnabled = true
        let offered = await chat.availableTools()
        XCTAssertTrue(
            offered.contains { $0.qualifiedName == "project__web_fetch" },
            "the tool must be offered on the next request after the opt-in is ticked"
        )
        XCTAssertTrue(chat.localTools.webFetchToolEnabled)

        // …and the prompt must describe the same reality as the tool list.
        let prompt = chat.buildSystemPromptHalves().joined
        XCTAssertFalse(prompt.contains("Web fetch is turned off"), "prompt must not claim the tool is off")
        XCTAssertTrue(prompt.contains("project__web_fetch fetches one public web page"))

        // Unticked again: the next request withdraws it, prompt included.
        settings.chatWebFetchEnabled = false
        let withdrawn = await chat.availableTools()
        XCTAssertFalse(withdrawn.contains { $0.qualifiedName == "project__web_fetch" })
        XCTAssertTrue(chat.buildSystemPromptHalves().joined.contains("Web fetch is turned off"))
    }

    /// A tool the user switched on by name is never pruned by the usage
    /// ledger. Otherwise the prompt (which describes every opt-in in prose
    /// whenever its flag is set) announced a tool the list no longer carried.
    func testOptedInToolsAreExemptFromPruning() {
        let localTools = LocalToolExecutor()
        localTools.scope = .project(root: URL(fileURLWithPath: "/tmp/pruning-test"))
        localTools.pythonToolEnabled = true
        localTools.webFetchToolEnabled = true
        localTools.screenToolEnabled = true
        let exempt = AIChatManager.pruningExemptQualifiedNames(
            localTools: localTools, settings: AISettingsManager.shared
        )
        for name in ["project__web_fetch", "python__run", "screen__look", "file__read", "file__search"] {
            XCTAssertTrue(exempt.contains(name), "\(name) is an opt-in and must never be pruned")
        }
        // A project tool with no opt-in behind it stays eligible — the
        // ledger still does its job for the long tail of built-ins.
        XCTAssertFalse(exempt.contains("project__export_markdown"))

        // Web fetch is listed even when it is off: the exempt set is a
        // name list, and a name that is not offered cannot be pruned anyway.
        localTools.webFetchToolEnabled = false
        XCTAssertTrue(AIChatManager.pruningExemptQualifiedNames(
            localTools: localTools, settings: AISettingsManager.shared
        ).contains("project__web_fetch"))
    }

    // MARK: - Persistence

    func testSessionRecordRoundTripsPlanMode() {
        let manager = AIChatManager(
            messages: [ChatMessage(role: .user, text: "Plan something")]
        )
        manager.planMode = true
        XCTAssertTrue(manager.sessionRecord.planMode == true)

        let data = try! AIChatSessionStore.encodeRecord(manager.sessionRecord)
        guard let decoded = AIChatSessionStore.decodeRecord(from: data) else {
            return XCTFail("encoded record did not decode")
        }
        let reloaded = AIChatManager(record: decoded, scope: .none)
        XCTAssertTrue(reloaded.planMode, "Plan mode must survive a save/reload cycle")
    }

    func testOldRecordWithoutPlanModeLoadsAsOff() throws {
        // Older session files predate the key entirely; decoding must not
        // fail, and the mode must come back off.
        let record = ChatSessionRecord(
            id: UUID(),
            title: "Old chat",
            createdAt: Date(),
            updatedAt: Date(),
            messages: [],
            plan: nil
        )
        let data = try AIChatSessionStore.encodeRecord(record)
        let json = String(data: data, encoding: .utf8) ?? ""
        XCTAssertFalse(json.contains("planMode"), "this fixture must predate the key")
        guard let decoded = AIChatSessionStore.decodeRecord(from: data) else {
            return XCTFail("record without planMode did not decode")
        }
        XCTAssertNil(decoded.planMode)
        let reloaded = AIChatManager(record: decoded, scope: .none)
        XCTAssertFalse(reloaded.planMode)
    }

    // MARK: - Steering

    func testSteerNoteWrapsTheUserTextAndStatesTheRule() {
        let note = AICompletionService.steerNote("Keep the old title")
        XCTAssertTrue(note.contains("STEERING"))
        XCTAssertTrue(note.contains("Keep the old title"))
        // The note rides on a tool result, so it must name what happened —
        // a bare instruction with no context would read like the harness's.
        XCTAssertTrue(note.contains("while you were working"))
    }

    func testSteerNoteLandsOnTheNewestToolResult() {
        // The injection path: harness notes and steering both append to the
        // newest tool result, so a steer sent during a long round is the
        // freshest thing the model reads before its next request.
        var messages: [AIChatMessage] = [
            .system("sys"),
            .user("original task"),
            .assistantToolCalls([AIToolCallRequest(id: "a", name: "project__read_file", argumentsJSON: "{}")]),
            .toolResult(AIToolResult(callID: "a", name: "project__read_file", output: "chapter text")),
            .assistantToolCalls([AIToolCallRequest(id: "b", name: "project__grep_project", argumentsJSON: "{}")]),
            .toolResult(AIToolResult(callID: "b", name: "project__grep_project", output: "2 matches")),
        ]
        AICompletionService.appendHarnessNote(AICompletionService.steerNote("Stop at section two"), to: &messages)
        guard case .toolResult(let result) = messages.last else {
            return XCTFail("last message should still be the tool result")
        }
        XCTAssertTrue(result.callID == "b")
        XCTAssertTrue(result.output.contains("2 matches"), "the tool output must be preserved")
        XCTAssertTrue(result.output.contains("Stop at section two"))
    }

    func testSendWhileGeneratingRoutesToSteering() async {
        let chat = AIChatManager()
        chat.isGenerating = true // a turn is "already running"
        chat.send("steer toward the appendix")
        // The message lands in the transcript immediately…
        XCTAssertEqual(chat.messages.last?.role, .user)
        XCTAssertEqual(chat.messages.last?.text, "steer toward the appendix")
        // …and no new turn started: no answer, no error, still "generating".
        XCTAssertNil(chat.messages.last(where: { $0.role == .assistant }))
        XCTAssertNil(chat.errorMessage)
        XCTAssertTrue(chat.isGenerating)
        // And it is persisted with the conversation.
        XCTAssertTrue(chat.sessionRecord.messages.contains(where: { $0.text == "steer toward the appendix" }))
    }

    func testStopAfterSteeringKeepsTranscript() async {
        let chat = AIChatManager()
        chat.isGenerating = true
        chat.send("half-sent steer") // routed to the queue, no turn started
        chat.stop()
        // The transcript keeps the message (it was sent and persisted);
        // the queued delivery is dropped with the cancelled turn, so it
        // can't fire a surprise follow-up request later. (`isGenerating`
        // itself is faked here — a real turn clears it in `sendMessage`'s
        // defer when the cancelled task unwinds.)
        XCTAssertEqual(chat.messages.last?.text, "half-sent steer")
        XCTAssertNil(chat.errorMessage)
    }

    // MARK: - Queue delivery

    func testQueuedMessageWaitsOutsideTheTranscript() async {
        let chat = AIChatManager()
        chat.isGenerating = true
        let before = chat.messages.count
        chat.send("run the tests after this", as: .queue)
        // A queued message is not an exchange the model has received, so it
        // must not appear in the transcript while the current turn runs.
        XCTAssertEqual(chat.messages.count, before)
        XCTAssertEqual(chat.pendingQueued.map(\.text), ["run the tests after this"])
        XCTAssertTrue(chat.isGenerating)
        // A steer, by contrast, is visible immediately.
        chat.send("also fix the header", as: .steer)
        XCTAssertEqual(chat.messages.last?.text, "also fix the header")
    }

    func testQueuedMessageSurvivesStopButSteerDoesNot() async {
        let chat = AIChatManager()
        chat.isGenerating = true
        chat.send("steer me", as: .steer)
        chat.send("queue me", as: .queue)
        chat.stop()
        // The steer belonged to the cancelled execution: dropped. The queued
        // message never did, so it survives — but the drain is disarmed so it
        // cannot fire a surprise turn.
        XCTAssertEqual(chat.pendingQueued.map(\.text), ["queue me"])
        // The steer is the last transcript entry — it was appended when sent.
        // The queued message stays out of it, so Stop cannot leave an
        // exchange the model never saw sitting in the history.
        XCTAssertEqual(chat.messages.last?.text, "steer me")
    }

    func testDropQueuedReturnsTextToTheComposer() {
        let chat = AIChatManager()
        chat.queueMessage("appendix pass")
        chat.draft = "existing draft"
        chat.dropQueued(chat.pendingQueued[0].id)
        XCTAssertTrue(chat.pendingQueued.isEmpty)
        XCTAssertEqual(chat.draft, "appendix pass\n\nexisting draft")
    }

    func testDropQueuedReplacesAnEmptyDraft() {
        let chat = AIChatManager()
        chat.queueMessage("appendix pass")
        chat.draft = "   "
        chat.dropQueued(chat.pendingQueued[0].id)
        XCTAssertEqual(chat.draft, "appendix pass")
    }

    func testPromoteQueuedOpensItsOwnTurnInTheTranscript() {
        let chat = AIChatManager()
        chat.queueMessage("first")
        chat.queueMessage("second")
        guard let promoted = chat.promoteQueuedMessage() else {
            return XCTFail("a waiting message should be promoted")
        }
        XCTAssertEqual(promoted.text, "first")
        XCTAssertEqual(chat.messages.last?.role, .user)
        XCTAssertEqual(chat.messages.last?.text, "first")
        // Oldest first, and only one per turn.
        XCTAssertEqual(chat.pendingQueued.map(\.text), ["second"])
    }

    func testSteerQueuedMovesTheMessageIntoTheRunningTurn() async {
        let chat = AIChatManager()
        chat.isGenerating = true
        chat.send("wait your turn", as: .queue)
        let id = chat.pendingQueued[0].id
        chat.steerQueued(id)
        XCTAssertTrue(chat.pendingQueued.isEmpty)
        XCTAssertEqual(chat.messages.last?.text, "wait your turn")
        XCTAssertTrue(chat.isGenerating, "no new turn starts — this joins the running one")
    }

    // MARK: - Tool Input Repair

    /// A schema shaped like the built-in `read_file` descriptor.
    private var readFileSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "path": ["type": "string"],
                "offset": ["type": "integer"],
                "limit": ["type": "integer"],
                "literal": ["type": "boolean"],
                "outline": ["type": "boolean"],
            ],
            "required": ["path"]
        ]
    }

    func testRepairCoercesStringNumbersAndBooleans() {
        let repaired = AICompletionService.repairToolInput(
            ["path": "ch/main.typ", "offset": "5", "limit": "20", "outline": "true"],
            schema: readFileSchema
        )
        XCTAssertEqual(repaired["offset"] as? Double, 5)
        XCTAssertEqual(repaired["limit"] as? Double, 20)
        XCTAssertEqual(repaired["outline"] as? Bool, true)
        XCTAssertEqual(repaired["path"] as? String, "ch/main.typ", "declared strings stay untouched")
    }

    func testRepairLeavesNonIntegralStringsForIntegerFields() {
        let repaired = AICompletionService.repairToolInput(
            ["path": "a.typ", "offset": "2.5"],
            schema: readFileSchema
        )
        XCTAssertEqual(repaired["offset"] as? String, "2.5", "an integer field can't take 2.5 — leave it for the call to refuse")
    }

    func testRepairDropsNullPlaceholderFromOptionalField() {
        let repaired = AICompletionService.repairToolInput(
            ["path": "a.typ", "offset": NSNull()],
            schema: readFileSchema
        )
        XCTAssertNil(repaired["offset"])
        XCTAssertEqual(repaired["path"] as? String, "a.typ")
    }

    func testRepairParsesStringifiedObjectProperty() {
        // Like update_plan: items is an array of {content, status} objects.
        let planSchema: [String: Any] = [
            "type": "object",
            "properties": [
                "items": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": [
                            "content": ["type": "string"],
                            "status": ["type": "string"]
                        ],
                        "required": ["content", "status"]
                    ]
                ]
            ],
            "required": ["items"]
        ]
        let repaired = AICompletionService.repairToolInput(
            ["items": "[{\"content\":\"Draft\",\"status\":\"pending\"}]"],
            schema: planSchema
        )
        let items = repaired["items"] as? [[String: Any]]
        XCTAssertEqual(items?.first?["status"] as? String, "pending")
    }

    func testRepairKeepsUndeclaredKeysUnlessTheSchemaClosesTheObject() {
        let open = AICompletionService.repairToolInput(
            ["path": "a.typ", "extra": "kept"],
            schema: readFileSchema
        )
        XCTAssertEqual(open["extra"] as? String, "kept")

        var closedSchema = readFileSchema
        closedSchema["additionalProperties"] = false
        let closed = AICompletionService.repairToolInput(
            ["path": "a.typ", "extra": "dropped"],
            schema: closedSchema
        )
        XCTAssertNil(closed["extra"])
    }

    func testRepairWithoutSchemaOrWithCompositionsIsUntouched() {
        let noSchema = AICompletionService.repairToolInput(["limit": "20"], schema: nil)
        XCTAssertEqual(noSchema["limit"] as? String, "20")

        // anyOf-typed fields may genuinely accept a string — leave them.
        let composed: [String: Any] = [
            "type": "object",
            "properties": ["value": ["anyOf": [["type": "string"], ["type": "number"]]]]
        ]
        let untouched = AICompletionService.repairToolInput(["value": "20"], schema: composed)
        XCTAssertEqual(untouched["value"] as? String, "20")
    }

    // The old goal loop (ChatGoal banner, verdict parsing, stall detection)
    // was superseded by the case file + auto-proceed continuation; its tests
    // were removed with the feature.

}
