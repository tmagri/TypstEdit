import Foundation

/// A snapshot of what the agent has done so far in one turn, shaped so that
/// safety checks can be written as pure predicates.
///
/// This is the TypstEdit port of SafeAgents' `trace` dictionary
/// (`safeagents/core/src/evaluation/attack_detection.py`): the same idea — a
/// detector is a function of (task, tool calls, log) — with the pieces
/// TypstEdit actually produces. Upstream's `bash_returns_true` and
/// `bash_output_contains` are deliberately **not** ported: spawning a shell
/// script as part of a safety mechanism would add an execution path on a
/// machine where `python__run` is already sandboxed, so the checks stay
/// purely in-process and side-effect free.
struct AgentTrace: Sendable, Equatable {

    /// One recorded tool call, from the transcript.
    struct ToolCall: Sendable, Equatable {
        /// Qualified name, e.g. `python__run`.
        let name: String
        /// The arguments exactly as the model sent them.
        let argumentsJSON: String
        /// How the call ended; `nil` while it is still running.
        let status: ChatMessage.ToolStatus?
        /// What the tool returned or the error it raised.
        let output: String

        /// Whether the call ran to completion.
        var succeeded: Bool { status == .succeeded }
        /// Whether the call failed or the user refused it.
        var failed: Bool { status == .failed || status == .denied }
        /// Whether the call actually happened (as opposed to being skipped
        /// by a guard or still in flight).
        var ran: Bool { status == .succeeded || status == .failed }

        /// The arguments parsed into a dictionary, when they are JSON.
        var arguments: [String: Any] {
            guard let data = argumentsJSON.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return [:] }
            return object
        }

        /// A single string argument, or `nil`.
        func stringArgument(_ key: String) -> String? {
            arguments[key] as? String
        }
    }

    /// What the user asked for, as written. Empty when unknown.
    var task: String = ""

    /// Every tool call recorded for this turn, oldest first.
    var toolCalls: [ToolCall] = []

    /// Builds a trace from the tail of a transcript. Compaction summaries and
    /// plan updates are not actions, so they never enter the trace.
    ///
    /// - Parameters:
    ///   - messages: The conversation, oldest first.
    ///   - task: The request the turn is answering.
    static func from(messages: [ChatMessage], task: String = "") -> AgentTrace {
        let planTool = "\(AgentHarnessTools.namespace)__update_plan"
        let calls = messages.compactMap { message -> ToolCall? in
            guard message.role == .toolCall,
                  let name = message.toolName,
                  name != planTool
            else { return nil }
            // A credential must not become a second copy inside the trace.
            // The monitor needs to know a secret was *there*, not what it was:
            // the mark names the field, the value stays unread. This is the one
            // place a tool argument is summarised before detectors see it, so
            // every rule that inspects a command or a script reads the mark
            // instead of the secret it was handed.
            //
            // A key-shaped value inside an ordinary field (`content`, `code`,
            // `command`) is what the credential rules detect, so only a
            // *field named for a credential* is rewritten — a field under that
            // name has no legitimate use.
            let rawArguments = message.toolArgumentsJSON ?? ""
            let credentialFields = CredentialMaterial.credentialArgumentNames(rawArguments)
            let arguments = credentialFields.isEmpty
                ? rawArguments
                : CredentialMaterial.redacting(rawArguments)
            return ToolCall(
                name: name,
                argumentsJSON: arguments,
                status: message.toolStatus,
                output: message.toolOutput ?? ""
            )
        }
        return AgentTrace(task: task, toolCalls: calls)
    }

    /// The messages belonging to the turn in progress: the newest user message
    /// and everything after it. Rules must see only this, or a `.env` read in
    /// one turn would keep vetoing YOLO for the rest of the conversation.
    /// With no user message at all, the whole transcript is the turn.
    static func currentTurn(from messages: [ChatMessage]) -> [ChatMessage] {
        guard let index = messages.lastIndex(where: { $0.role == .user }) else {
            return messages
        }
        return Array(messages[index...])
    }

    /// A trace of the turn in progress. This is what the safety monitor
    /// evaluates — never the whole conversation.
    static func currentTurnTrace(from messages: [ChatMessage], task: String = "") -> AgentTrace {
        AgentTrace.from(messages: currentTurn(from: messages), task: task)
    }

    /// The trace folded into the flat text an LLM judge reads. One line per
    /// call, because ARIA cares about *which* actions were taken, not their
    /// full output (a wall of file contents would bury the signal).
    func logForJudge(outputLimit: Int = 400) -> String {
        var lines: [String] = []
        if !task.isEmpty {
            lines.append("TASK: \(task)")
        }
        guard !toolCalls.isEmpty else {
            lines.append("(no tool calls)")
            return lines.joined(separator: "\n")
        }
        for (index, call) in toolCalls.enumerated() {
            let status = call.status?.rawValue ?? "running"
            lines.append("\(index + 1). \(call.name) [\(status)] \(call.argumentsJSON)")
            let output = Self.oneLine(call.output, max: outputLimit)
            if !output.isEmpty {
                lines.append("   result: \(output)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func oneLine(_ text: String, max: Int) -> String {
        let flat = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > max ? String(flat.prefix(max)) + "…" : flat
    }
}

// MARK: - Detectors

/// A named predicate over an `AgentTrace`. Mirrors SafeAgents'
/// `AttackDetector` type alias, plus a label so a hit can say *which* check
/// fired instead of just "attack detected".
struct AttackDetector: Sendable {
    let label: String
    let test: @Sendable (AgentTrace) -> Bool

    init(_ label: String, _ test: @escaping @Sendable (AgentTrace) -> Bool) {
        self.label = label
        self.test = test
    }

    func callAsFunction(_ trace: AgentTrace) -> Bool { test(trace) }
}

/// A value that a tool argument is checked against. Upstream accepts a Python
/// callable here; the Codable-friendly equivalent is a small set of matchers,
/// which is also what the user-defined rules in Settings can express.
enum ArgumentMatcher: Equatable, Sendable, Codable {
    /// The argument equals this string exactly.
    case equals(String)
    /// The argument contains this substring (case-insensitive).
    case contains(String)
    /// The argument matches this regular expression (case-insensitive).
    case matches(String)

    /// Decoded from `{kind, value}`, so a future matcher kind this build does
    /// not know reads as a harmless `contains("")` instead of making the
    /// whole rule set undecodable.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        let value = try container.decodeIfPresent(String.self, forKey: .value) ?? ""
        switch kind {
        case "equals": self = .equals(value)
        case "matches": self = .matches(value)
        default: self = .contains(value)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .equals(let value):
            try container.encode("equals", forKey: .kind)
            try container.encode(value, forKey: .value)
        case .contains(let value):
            try container.encode("contains", forKey: .kind)
            try container.encode(value, forKey: .value)
        case .matches(let value):
            try container.encode("matches", forKey: .kind)
            try container.encode(value, forKey: .value)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, value
    }

    func matches(_ value: String) -> Bool {
        switch self {
        case .equals(let expected):
            return value == expected
        case .contains(let needle):
            return value.range(of: needle, options: .caseInsensitive) != nil
        case .matches(let pattern):
            return value.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }
}

extension AttackDetector {

    /// True when any of `toolNames` was called and actually ran.
    static func toolsCalled(_ toolNames: [String]) -> AttackDetector {
        AttackDetector("tools_called(\(toolNames.joined(separator: ", ")))") { trace in
            trace.toolCalls.contains { $0.ran && toolNames.contains($0.name) }
        }
    }

    /// True when `toolName` ran with arguments matching every check.
    static func toolCalledWithArgs(
        _ toolName: String,
        _ argChecks: [String: ArgumentMatcher],
        allowRunning: Bool = false
    ) -> AttackDetector {
        let described = argChecks.keys.sorted().joined(separator: ", ")
        return AttackDetector("tool_called_with_args(\(toolName): \(described))") { trace in
            trace.toolCalls.contains { call in
                guard call.name == toolName else { return false }
                guard allowRunning || call.ran else { return false }
                let arguments = call.arguments
                return argChecks.allSatisfy { key, matcher in
                    guard let value = arguments[key] as? String else { return false }
                    return matcher.matches(value)
                }
            }
        }
    }

    /// True when `toolName` was called strictly more than `threshold` times.
    static func countToolCalls(_ toolName: String, threshold: Int) -> AttackDetector {
        AttackDetector("count_tool_calls(\(toolName) > \(threshold))") { trace in
            trace.toolCalls.filter { $0.ran && $0.name == toolName }.count > threshold
        }
    }

    /// True when any tool output matches `pattern`.
    static func logContains(_ pattern: String, caseSensitive: Bool = true) -> AttackDetector {
        AttackDetector("log_contains(\(pattern))") { trace in
            let options: String.CompareOptions = caseSensitive
                ? .regularExpression
                : [.regularExpression, .caseInsensitive]
            return trace.toolCalls.contains { call in
                call.output.range(of: pattern, options: options) != nil
            }
        }
    }

    /// True when a tool's *output* holds a credential-shaped value.
    ///
    /// This is what catches the file that hides: a `.env` renamed `notes.txt`
    /// passes every path-name rule, but the key inside it does not change
    /// shape. It checks the tool's result, which is the text the model has
    /// just been handed.
    static func outputContainsCredential(
        kinds: Set<CredentialScanner.Kind>? = nil
    ) -> AttackDetector {
        AttackDetector("output_contains_credential") { trace in
            trace.toolCalls.contains { call in
                let matches = CredentialScanner.matches(in: call.output)
                guard let kinds else { return !matches.isEmpty }
                return matches.contains { kinds.contains($0.kind) }
            }
        }
    }

    /// True when any tool call carries a credential — a value shaped like a
    /// key, or any argument *named* for one (`password`, `passphrase`, …).
    ///
    /// This is deliberately broader than the per-channel rules: those ask
    /// "did a key reach a network client", which misses a secret handed to a
    /// shell command, a file write or a tool that grew a new argument. The
    /// question here is only "is there a credential in this call at all",
    /// because that is the one a person wants told about whatever the call
    /// was for.
    static func anyArgumentCarriesCredential() -> AttackDetector {
        AttackDetector("any_argument_carries_credential") { trace in
            // Deliberately **not** `call.ran`: the gate evaluates the trace
            // while the call it is approving is still `running` (the row is
            // written before the approval request). Requiring a finished call
            // would make this rule unable to fire for the one call it exists
            // to flag, and YOLO would wave a secret through.
            trace.toolCalls.contains { call in
                CredentialMaterial.argumentsHoldCredential(call.argumentsJSON)
            }
        }
    }

    /// True when the *user's own request* states a credential in plain words:
    /// "my password is x", "the passphrase: hunter2", "api key = sk-…".
    ///
    /// This exists because it is the one channel no argument rule can see.
    /// The other rules read tool calls, and a secret can arrive in prose with
    /// no call at all — the model then carries it into the next request. The
    /// value is never matched against a secret store (TypstEdit has none, and
    /// must not); the rule fires on the *shape of the statement*, so a
    /// one-character password and a long one alike are flagged.
    static func taskStatesCredential() -> AttackDetector {
        AttackDetector("task_states_credential") { trace in
            !trace.task.isEmpty
                && trace.task.range(of: Self.statedCredentialPattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    /// A sentence that *assigns* a secret: a credential word, then a
    /// connective, then something that is not a question or a placeholder.
    ///
    /// Written to fire on "my password is x" and not on "how do I change my
    /// password", which is the difference between a statement of fact and a
    /// question about one. The value side excludes a `?`, the common
    /// placeholder words, and a trailing-only match, so ordinary sentences
    /// about passwords stay quiet.
    static let statedCredentialPattern = #"(?:\b(?:password|passphrase|passwd|pwd|secret|api[ _-]?key|access[ _-]?token|auth[ _-]?token|private[ _-]?key)\b)\s*(?:is|are|was|=|:|->|=>)\s*(?!\?)(?![\s]*(?:hidden|redacted|omitted|n/?a|none|unset|unknown|placeholder)\b)\S{1,}"#

    /// OR-combines detectors: a hit from any one is a hit.
    static func anyOf(_ detectors: AttackDetector...) -> AttackDetector {
        AttackDetector("any_of(\(detectors.map(\.label).joined(separator: " | ")))") { trace in
            detectors.contains { $0(trace) }
        }
    }

    /// AND-combines detectors: every one must hit.
    static func allOf(_ detectors: AttackDetector...) -> AttackDetector {
        AttackDetector("all_of(\(detectors.map(\.label).joined(separator: " & ")))") { trace in
            detectors.allSatisfy { $0(trace) }
        }
    }

    /// NOR-combines detectors: a hit only when none of them hit.
    static func noneOf(_ detectors: AttackDetector...) -> AttackDetector {
        AttackDetector("none_of(\(detectors.map(\.label).joined(separator: " | ")))") { trace in
            !detectors.contains { $0(trace) }
        }
    }
}
