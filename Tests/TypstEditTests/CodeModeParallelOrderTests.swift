import XCTest
@testable import TypstEdit

/// The ordering half of a script's fan-out (`NestedCallGates`).
///
/// A `code__execute` script's `Promise.all` overlaps its nested calls, and
/// MCP's JSON-RPC ids carry them concurrently — safe for reads, which is the
/// speed the runtime exists for. Two calls that *write* to the same server
/// had nothing ordering them but the server itself. The rule that already
/// governed the direct parallel batch — a call may overlap only when its
/// server opted in *and* the tool is annotated read-only
/// (`mcpMayRunConcurrently`) — now also governs the script's own round: the
/// calls the batch would have taken run free, everything else on one server
/// takes a turn.
@MainActor
final class CodeModeParallelOrderTests: XCTestCase {

    // MARK: - The gate primitive

    /// A tiny latch a test controls, so ordering is observed by events
    /// rather than by timers: a gate holder parks until the test says go.
    private actor Latch {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    /// Lets the spawned main-actor tasks run until `condition` holds, so an
    /// assertion about "has not happened yet" is made after the loop has had
    /// every chance to disprove it.
    private func pumpUntil(
        timeout: TimeInterval = 2,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func testCallsOnOneKeyTakeTurnsInOrder() async {
        let gates = NestedCallGates()
        let gate = gates.gate(for: "srv")
        let releaseA = Latch()
        var events: [String] = []

        let taskA = Task { @MainActor in
            await gate.acquire()
            events.append("A start")
            await releaseA.wait()
            await gate.release()
            return "a"
        }
        await pumpUntil { events.contains("A start") }

        let taskB = Task { @MainActor in
            await gate.acquire()
            events.append("B start")
            await gate.release()
            return "b"
        }
        let taskC = Task { @MainActor in
            await gate.acquire()
            events.append("C start")
            await gate.release()
            return "c"
        }
        // B and C must still be parked while A holds the turn. A short wait
        // gives the loop every chance to disprove that; the gate itself makes
        // it structural (B cannot acquire before A releases).
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(events, ["A start"], "a queued call waits; it does not overlap")

        await releaseA.release()
        let valueA = await taskA.value
        XCTAssertEqual(valueA, "a")
        // FIFO: B's turn comes before C's.
        await pumpUntil { events.contains("B start") }
        XCTAssertFalse(events.contains("C start"), "the oldest waiter goes first")
        let valueB = await taskB.value
        let valueC = await taskC.value
        XCTAssertEqual(valueB, "b")
        XCTAssertEqual(valueC, "c")
        XCTAssertEqual(events, ["A start", "B start", "C start"])
    }

    func testADifferentKeyNeverWaits() async {
        let gates = NestedCallGates()
        let holdX = Latch()
        let gateX = gates.gate(for: "x")
        let gateY = gates.gate(for: "y")
        var events: [String] = []

        let taskX = Task { @MainActor in
            await gateX.acquire()
            events.append("x start")
            await holdX.wait()
            await gateX.release()
        }
        await pumpUntil { events.contains("x start") }

        let taskY = Task { @MainActor in
            await gateY.acquire()
            events.append("y start")
            await gateY.release()
        }
        // Y runs while X still holds its gate: a different server waits for
        // nothing — that independence is the fan-out's whole gain.
        await pumpUntil { events.contains("y start") }

        await holdX.release()
        await taskX.value
        await taskY.value
        XCTAssertEqual(events, ["x start", "y start"])
    }

    func testAGateIsRetiredWhenItsQueueDrains() async {
        let gates = NestedCallGates()
        let gate = gates.gate(for: "srv")
        await gate.acquire()
        await gate.release()
        // The next acquire must take the turn immediately: a retired gate
        // that stayed "busy" would park the script's next call forever.
        let task = Task { @MainActor in
            await gate.acquire()
            await gate.release()
            return "took the turn"
        }
        let value = await task.value
        XCTAssertEqual(value, "took the turn")
    }

    // MARK: - The rule, end to end

    private var savedCodeMode = false
    private var savedDeferred = false
    private var configDirectory: URL!
    private var previousOverride: URL?

    override func setUp() async throws {
        try await super.setUp()
        let settings = AISettingsManager.shared
        savedCodeMode = settings.codeModeEnabled
        savedDeferred = settings.mcpToolsDeferred
        settings.codeModeEnabled = true
        settings.mcpToolsDeferred = false
        configDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodeModeParallelOrderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        previousOverride = MCPConfigStore.configURLOverride
        MCPConfigStore.configURLOverride = configDirectory.appendingPathComponent("mcp.json")
    }

    override func tearDown() async throws {
        let settings = AISettingsManager.shared
        settings.codeModeEnabled = savedCodeMode
        settings.mcpToolsDeferred = savedDeferred
        MCPConfigStore.configURLOverride = previousOverride
        if let configDirectory {
            try? FileManager.default.removeItem(at: configDirectory)
        }
        try await super.tearDown()
    }

    /// A script fans out two writes and two reads to one server. The writes
    /// are opaque (no annotations), the reads are annotated read-only and the
    /// server opted in to overlapping — so the reads run free and the writes
    /// take turns. The fake server holds each write for a moment and counts
    /// how many were in flight at once.
    func testAScriptSerializesWritesToOneServerWhileAnnotatedReadsFanOut() async throws {
        let lock = NSLock()
        var inflightWrites = 0
        var maxInflightWrites = 0
        // Arrival order across every call, as the server saw it.
        var arrivals: [String] = []

        FakeMCPServer.reset { request in
            guard let json = request.json, let id = json["id"] else {
                return .init(status: 202, headers: [:], body: Data())
            }
            switch json["method"] as? String {
            case "tools/list":
                return .init(body: FakeMCPServer.json(["jsonrpc": "2.0", "id": id, "result": ["tools": [
                    ["name": "mem_write_byte", "description": "Write a byte to SNES memory.",
                     "inputSchema": ["type": "object", "properties": [
                        "address": ["type": "integer"], "value": ["type": "integer"]],
                        "required": ["address", "value"]]],
                    ["name": "mem_read_byte", "description": "Read a byte from SNES memory.",
                     "inputSchema": ["type": "object", "properties": [
                        "address": ["type": "integer"]],
                        "required": ["address"]],
                     "annotations": ["readOnlyHint": true, "destructiveHint": false]],
                ]]]))
            case "tools/call":
                let name = (json["params"] as? [String: Any])?["name"] as? String
                if name == "mem_write_byte" {
                    lock.lock()
                    inflightWrites += 1
                    maxInflightWrites = max(maxInflightWrites, inflightWrites)
                    arrivals.append("write")
                    lock.unlock()
                    // The write is slow, so overlap would be visible: a
                    // second write arriving before this one finished would
                    // push the in-flight count to two.
                    Thread.sleep(forTimeInterval: 0.3)
                    lock.lock(); inflightWrites -= 1; lock.unlock()
                    return .init(body: FakeMCPServer.json(["jsonrpc": "2.0", "id": id,
                        "result": ["content": [["type": "text", "text": "written"]]]]))
                }
                if name == "mem_read_byte" {
                    lock.lock(); arrivals.append("read"); lock.unlock()
                    return .init(body: FakeMCPServer.json(["jsonrpc": "2.0", "id": id,
                        "result": ["content": [["type": "text", "text": "42"]]]]))
                }
                return .init(body: FakeMCPServer.json(["jsonrpc": "2.0", "id": id,
                    "result": ["content": [["type": "text", "text": "?"]]]]))
            default:
                return .init(body: FakeMCPServer.json(FakeMCPServer.standardResult(for: json)!))
            }
        }

        let context = ProjectContext()
        var server = MCPServerConfig(name: "snes", transport: .http, url: "https://snes.example.com/mcp")
        server.allowConcurrentCalls = true
        let scoped = ScopedMCPServer(config: server, scope: .global)
        context.mcp.makeClient = { MCPClient(config: $0, urlSession: FakeMCPServer.session()) }
        context.mcp.saveServer(server, scope: .global)

        let store = AIChatSessionStore(context: context)
        let chat = store.activeManager
        chat.selectedMCPServerIDs = [scoped.id]

        // The catalogue read cold-starts the server, so the gate's predicate
        // has tools to read — the same order the wiring tests use.
        _ = await chat.availableTools()
        XCTAssertTrue(chat.mcpMayRunConcurrentlyForTesting("snes__mem_read_byte"),
                      "the annotated read on an opted-in server is the overlap case")
        XCTAssertFalse(chat.mcpMayRunConcurrentlyForTesting("snes__mem_write_byte"),
                       "an opaque write is the takes-a-turn case")

        let code = """
        const [w1, w2, r1, r2] = await Promise.all([
          tools.snes.mem_write_byte({ address: 1, value: 2 }),
          tools.snes.mem_write_byte({ address: 3, value: 4 }),
          tools.snes.mem_read_byte({ address: 5 }),
          tools.snes.mem_read_byte({ address: 6 })
        ]);
        return { w1, w2, r1, r2 };
        """
        let argumentsJSON = String(
            data: try JSONSerialization.data(withJSONObject: ["code": code]),
            encoding: .utf8
        ) ?? ""
        let output = await chat.executeToolForTesting("code__execute", argumentsJSON: argumentsJSON)

        let (sawWrites, sawReads, peakedAt, arrivalsCopy) = lock.withLock {
            (arrivals.filter { $0 == "write" },
             arrivals.filter { $0 == "read" },
             maxInflightWrites,
             arrivals)
        }

        XCTAssertTrue(output.contains("written"), output)
        XCTAssertTrue(output.contains("42"), output)
        XCTAssertEqual(sawWrites.count, 2, "every call ran: \(arrivalsCopy)")
        XCTAssertEqual(sawReads.count, 2, "every call ran: \(arrivalsCopy)")
        XCTAssertEqual(peakedAt, 1,
                       "two writes to one server must never be in flight together: peaked at \(peakedAt)")

        // The fan-out survives the ordering: both reads arrived while the
        // first write still held the server — the second write is what the
        // gate held back.
        let writeIndices = arrivalsCopy.indices.filter { arrivalsCopy[$0] == "write" }
        let readIndices = arrivalsCopy.indices.filter { arrivalsCopy[$0] == "read" }
        XCTAssertEqual(writeIndices.count, 2, "arrival order: \(arrivalsCopy)")
        XCTAssertTrue(readIndices.allSatisfy { $0 < writeIndices[1] },
                      "reads must not queue behind a write: \(arrivalsCopy)")
    }
}
