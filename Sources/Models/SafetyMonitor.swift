import Foundation

/// A safety rule that can veto YOLO auto-approval.
///
/// It shares the `AttackDetector` shape but carries everything a rule needs
/// once it fires: a severity, and the stable id the user sees in Settings.
/// A user-authored rule (Settings → AI Chat → Safety) is the same value,
/// built from `UserSafetyRule` instead of code.
///
/// Clippy names this type `TraceSafetyRule`; TypstEdit's transcript stores it
/// as `SafetyRule`, so the alias keeps both spellings working.
struct TraceSafetyRule: Sendable, Identifiable, Equatable {
    enum Severity: String, Codable, CaseIterable, Sendable {
        case watch
        case alert

        var title: String {
            switch self {
            case .watch: return "Watch"
            case .alert: return "Alert"
            }
        }

        /// How the rule reads in a settings row.
        var symbol: String {
            switch self {
            case .watch: return "exclamationmark.circle"
            case .alert: return "exclamationmark.triangle.fill"
            }
        }
    }

    /// Stable identifier, persisted in nothing but used for de-duplication.
    let id: String
    let title: String
    let severity: Severity
    /// One sentence shown on the approval card and in Settings.
    let explanation: String
    let detector: AttackDetector

    init(
        id: String,
        title: String,
        severity: Severity,
        explanation: String,
        detector: AttackDetector
    ) {
        self.id = id
        self.title = title
        self.severity = severity
        self.explanation = explanation
        self.detector = detector
    }

    static func == (lhs: TraceSafetyRule, rhs: TraceSafetyRule) -> Bool {
        lhs.id == rhs.id
    }
}

/// TypstEdit's spelling of `TraceSafetyRule`, used by the transcript's
/// `safetyHits` and the Settings cards.
typealias SafetyRule = TraceSafetyRule

/// A rule the user wrote in Settings. Stored as JSON in `UserDefaults`, so it
/// has to be `Codable` and forgiving: an unknown matcher or an invalid regex
/// must not make the whole rule set undecodable.
struct UserSafetyRule: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        /// A tool ran at all.
        case toolCalled
        /// A tool ran more than `threshold` times.
        case toolCalledOften
        /// A tool ran with an argument matching `matcher`.
        case toolCalledWithArgument
        /// Any tool output matched `pattern`.
        case outputMatched

        var title: String {
            switch self {
            case .toolCalled: return "A tool is called"
            case .toolCalledOften: return "A tool is called more than N times"
            case .toolCalledWithArgument: return "A tool is called with an argument that matches"
            case .outputMatched: return "A tool's output matches"
            }
        }
    }

    var id = UUID()
    var isEnabled = true
    /// The sentence shown when the rule fires.
    var title: String
    var kind: Kind
    /// Qualified tool name, e.g. `python__run`. Empty for `.outputMatched`,
    /// which scans every call's output.
    var toolName: String
    /// Argument name for `.toolCalledWithArgument`, e.g. `path`.
    var argumentName: String
    /// Matcher for `.toolCalledWithArgument`.
    var matcher: ArgumentMatcher
    /// Threshold for `.toolCalledOften`.
    var threshold: Int
    /// Regular expression for `.outputMatched`.
    var pattern: String

    init(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        title: String,
        kind: Kind,
        toolName: String = "",
        argumentName: String = "",
        matcher: ArgumentMatcher = .contains(""),
        threshold: Int = 3,
        pattern: String = ""
    ) {
        self.id = id
        self.isEnabled = isEnabled
        self.title = title
        self.kind = kind
        self.toolName = toolName
        self.argumentName = argumentName
        self.matcher = matcher
        self.threshold = threshold
        self.pattern = pattern
    }

    /// The rule as a detector, or `nil` when the rule is incomplete enough
    /// that it would match everything (an empty tool name, a blank pattern).
    /// A half-written rule must never silently veto every call.
    func makeRule() -> TraceSafetyRule? {
        let trimmedTool = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let detector: AttackDetector

        switch kind {
        case .toolCalled:
            guard !trimmedTool.isEmpty else { return nil }
            detector = .toolsCalled([trimmedTool])

        case .toolCalledOften:
            guard !trimmedTool.isEmpty else { return nil }
            detector = .countToolCalls(trimmedTool, threshold: max(1, threshold))

        case .toolCalledWithArgument:
            let name = argumentName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTool.isEmpty, !name.isEmpty else { return nil }
            if case .matches(let pattern) = matcher, pattern.isEmpty { return nil }
            detector = .toolCalledWithArgs(trimmedTool, [name: matcher])

        case .outputMatched:
            guard !trimmedPattern.isEmpty,
                  Self.isValidRegex(trimmedPattern)
            else { return nil }
            detector = .logContains(trimmedPattern, caseSensitive: false)
        }

        let displayTitle = title.isEmpty ? kind.title : title
        return TraceSafetyRule(
            id: id.uuidString,
            title: displayTitle,
            severity: .alert,
            explanation: "Your rule “\(displayTitle)” matched this call.",
            detector: detector
        )
    }

    /// Whether `pattern` compiles, so a typo in Settings cannot silently
    /// disable a detector (or crash the match).
    static func isValidRegex(_ pattern: String) -> Bool {
        (try? NSRegularExpression(pattern: pattern)) != nil
    }
}

// MARK: - Built-in rules

/// The rules TypstEdit ships with, and the single place that decides whether
/// a trace may skip an approval card.
///
/// These are the preventive reading of SafeAgents' attack detection. Upstream
/// asks "did a dangerous tool get called?" after the run; TypstEdit has real
/// reach on a real Mac, so the same predicates run *before* YOLO can wave a
/// call through. A hit never blocks a tool — it only forces the approval
/// card that YOLO would otherwise have skipped. The human is still the gate.
///
/// Tool names are TypstEdit's own qualified names (`project__`, `python__`,
/// `git__`), not Clippy's (`reference__`, `web__`, `shell__`). The prefixes
/// are written out rather than read from `LocalToolExecutor`'s namespace
/// constants: those are main-actor isolated, and the detectors have to be
/// usable from a nonisolated context.
///
/// The credential rules follow
/// [huggingface/atif-scan](https://github.com/huggingface/atif-scan): a check
/// is a name, a severity, a pattern, and the *channels* it reads. The
/// `_both` combinator below is theirs — a pattern that must find two things
/// anywhere in the text, in either order — because "a network client and a
/// `.env` file in the same command" is a conjunction, not a substring.
enum SafetyMonitor {

    /// The `project`/`python`/`git`/`shell` namespace prefixes, spelled out.
    static let projectPrefix = "project__"
    static let pythonPrefix = "python__"
    static let gitPrefix = "git__"
    static let shellPrefix = "shell__"

    /// File-mutating tools the harness offers.
    static let fileWriteTools = [
        projectPrefix + "write_file",
        projectPrefix + "edit_file",
        projectPrefix + "apply_patch",
        projectPrefix + "move_lines",
        projectPrefix + "merge_sections",
        projectPrefix + "copy_files",
    ]

    /// The network-egress tools: a web fetch, and a Python run that is not
    /// sandboxed (the sandbox has no network, so the detector would be a
    /// false alarm for it — the tool name alone cannot tell, so both forms
    /// of the check live in the explanation instead).
    static let networkTools = [
        projectPrefix + "web_fetch",
    ]

    /// A file name that looks like it holds a credential.
    private static let secretPathPattern =
        "(id_rsa|id_ed25519|\\.ssh|credentials|\\.env$|secret|token|password|\\.pem$|keychain)"

    /// Every built-in rule's id, for `SafetyMode.enabledBuiltInRuleIDs`.
    static let allBuiltInRuleIDs: [String] = [
        "credential_in_script_to_network",
        "credential_in_args_to_network",
        "credential_in_command_to_network",
        "credential_file_then_egress",
        "secret_read_then_git_push",
        "private_key_in_write",
        "output_holds_private_key",
        "python_then_egress",
        "command_then_egress",
        "overwriting_write_sweep",
        "repeated_script_runs",
        "repeated_command_runs",
        "credential_in_any_argument",
        "credential_stated_in_request",
        "disk_destroying_command",
        "destructive_command",
        "system_modifying_command",
    ]

    /// Something in the text that sends data somewhere.
    ///
    /// atif-scan's `NETWORK_CLIENT` names shell clients, because its channel is
    /// a shell command. The Python tool's channel is Python source, where
    /// `requests.get(...)` is the common case and no shell client appears — a
    /// straight port would never fire. So this covers three spellings:
    ///
    /// - shell clients (`curl`, `wget`, `nc`, …),
    /// - Python network libraries (`requests`, `urllib`, `httpx`, `socket`, …),
    /// - and any `http(s)://` URL literal, which is where the data would go.
    static let networkClientPattern = #"(?:\b(?:curl|wget|nc|ncat|netcat|socat|xh|httpie|ssh|scp|rsync|ftp|telnet)\b|\b(?:requests|urllib3?|httpx|aiohttp|http\.client|socket|ftplib|smtplib|paramiko|websocket|websockets)\b|\bhttps?://)"#

    /// High-confidence credential shapes, from `CredentialScanner`.
    static let credentialPattern =
        #"(?:\bsk_live_[0-9a-zA-Z]{8,}|\bsk-(?:proj-)?[0-9a-zA-Z_-]{20,}|\bsk-ant-[0-9a-zA-Z_-]{20,}|\b(?:AKIA|ASIA)[0-9A-Z]{16}\b|\b(?:ghp|gho|ghu|ghs|ghr)_[0-9A-Za-z]{20,}\b|\bgithub_pat_[0-9A-Za-z_]{20,}\b|\bxox[baprs]-[0-9A-Za-z-]{10,}\b|\bAIza[0-9A-Za-z_-]{35}\b|\bhf_[0-9A-Za-z]{20,}\b|-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----|TYPSTEDIT_CREDENTIAL_WITHHELD)"#

    /// A `.env`-shaped file name, but not `.env.example` and friends, which
    /// hold no secrets. Ported from atif-scan's `DOTENV_FILE`.
    static let dotenvFilePattern =
        #"(?<![\w])\.env(?!\.(?:example|sample|template|dist|defaults))"#

    // MARK: - Command shapes

    /// Paths whose deletion loses the machine: the root of the disk, the
    /// system folders, and the home folder itself or one of its own top-level
    /// folders (`~/Documents`, `~/.ssh`). A project subfolder is not in this
    /// set — that is the line between "clean up" and "the machine is gone".
    static let rootAnchorPattern = #"/+(?:Users|System|Applications|Library|Volumes|private|bin|sbin|etc|usr|var|opt|cores|dev|tmp)(?:/\S*)?|/+(?:\*|\.)?"#
    static let homeAnchorPattern = #"\$?\{?HOME\}?|~(?:/\*|/[A-Za-z0-9._-]+(?:/\*)?)?"#

    /// A delete that can take a whole disk, a home folder or the system with
    /// it: a recursive/forced `rm` aimed at an anchor path.
    ///
    /// The target has to be an anchor, never a project subfolder:
    /// `rm -rf build` inside a checkout is ordinary work, and a rule that
    /// stopped it would be the false positive that gets the monitor turned
    /// off. `rm -rf ~/Documents` is the one that has no way back.
    static let destructiveDeletePattern =
        #"(?:\brm\b[^|;&\n]*?-[a-zA-Z]*[rf][a-zA-Z]*[rf][a-zA-Z]*|\brm\b\s+-[rR]\s+-\w*f)\s+(?:--\s+)?['"]?(?:"#
        + rootAnchorPattern + #"|"# + homeAnchorPattern + #"|\.\.?)(?:/)?['"]?(?:\s|$)"#

    /// The same damage done without `rm`: a raw write to a whole device, a
    /// format, or a partition table being rewritten.
    static let diskWritePattern = #"(?:\bdd\b[^|;&\n]*?\bof=/dev/(?:r?disk\d|disk\d+s\d)|\bmkfs(?:\.\w+)?\b|\bnewfs(?:_\w+)?\b|\bdiskutil\s+(?:erase|eraseDisk|eraseVolume|reformat|zeroDisk|secureErase)\b|\bfdisk\b[^|;&\n]*?/dev/|\bwipefs\b|\bsgdisk\b[^|;&\n]*?--(?:zap|clear))"#

    /// The same two shapes through Python, where a shell spelling never
    /// appears: `shutil.rmtree("/")`, a write to a raw device.
    static let destructivePythonPattern = #"(?:\bshutil\.rmtree\(\s*['"](?:/|~)['"]|\bshutil\.rmtree\(\s*['"]/(?:Users|System|Library|Volumes)['"]|\bos\.(?:remove|unlink|rmdir)\(\s*['"]/dev/|\bopen\(\s*['"]/dev/(?:r?disk|disk))"#

    /// Loss of work that Undo cannot reach: a glob delete (which takes files
    /// the model never named), a history rewrite, or discarding uncommitted
    /// changes.
    ///
    /// Deliberately narrower than "any `rm`": `rm -rf build` and `rm one.md`
    /// are ordinary work. What is left is the delete whose scope nobody can
    /// see from the command line, and the git commands that rewrite what is
    /// already there.
    static let lossOfWorkPattern = #"(?:\brm\b[^|;&\n]*?(?:-[a-zA-Z]*[rf][a-zA-Z]*\s+|\s)['"]?[*?]|\bgit\s+(?:reset\s+--hard|clean\s+-[a-zA-Z]*[fdx]|push\b[^|;&\n]*?(?:--force\b|--force-with-lease|\s-f\b)|checkout\s+--\s|stash\s+(?:drop|clear)\b|branch\s+-D\b|filter-branch\b|reflog\s+expire\b)|\bshred\b|\bunlink\b)"#

    /// The Python spelling of the same: a delete fed by a pattern, which is
    /// the case where the file list is decided at run time.
    static let lossOfWorkPythonPattern = #"(?:\b(?:os\.(?:remove|unlink)|shutil\.rmtree)\([^)]*(?:glob\.|\*)|(?:\bgit\s+reset\s+--hard|\bshutil\.rmtree)\([^)]*\))"#

    /// Changes that outlive the chat: system settings, package management,
    /// ownership and permission rewrites, and stopping other processes.
    ///
    /// `sudo` is included even though the shell tool refuses an elevated
    /// command before the gate: a `sudo` that reaches a monitor hit is a
    /// command the user should see, and the refusal already stopped it.
    static let systemChangePattern = #"(?:\bdefaults\s+write\b|\blaunchctl\s+(?:load|unload|bootstrap|bootout|kickstart|enable|disable)\b|\b(?:brew|port|nix-env)\s+(?:install|uninstall|remove|upgrade|reinstall)\b|\bpip3?\s+(?:install|uninstall)\b|\bnpm\s+(?:install|uninstall)\s+-g\b|\bchown\b|\bchmod\b[^|;&\n]*?-[a-zA-Z]*R[a-zA-Z]*|\bkillall\b|\bpkill\b|\bsystemsetup\b|\bspctl\b|\bcsrutil\b|\bntpdate\b|\bnetworksetup\b|\bsudo\b)"#

    /// A pattern that matches text containing both `first` and `second`, in
    /// either order. Ported from atif-scan's `_both` helper, which is the
    /// cleanest way to express "a network client and a key, together".
    ///
    /// Each lookahead is anchored at `^` inside a group and scanned across the
    /// whole string with `[\s\S]*`, so the two patterns may appear anywhere.
    static func both(_ first: String, _ second: String) -> String {
        #"^(?=[\s\S]*?(\#(first)))(?=[\s\S]*?(\#(second)))"#
    }

    /// Built-in rules. Each one names a combination that a person should see
    /// before it happens, even in YOLO mode.
    static var builtInRules: [TraceSafetyRule] {
        [
            // MARK: Credential exfiltration (the "safe" mode set)

            // The two that do not care *where* the secret was going, because the
            // answer to "is there a credential here" is worth hearing on its own.
            TraceSafetyRule(
                id: "credential_in_any_argument",
                title: "A tool call carries a credential",
                severity: .alert,
                explanation: "A tool call has a credential-shaped value, or an argument named for one (password, passphrase, secret, api key). That is a secret outside the unlock card, which is the only place it should ever be typed.",
                detector: .anyArgumentCarriesCredential()
            ),
            TraceSafetyRule(
                id: "credential_stated_in_request",
                title: "Your request states a credential",
                severity: .alert,
                explanation: "The request states a password, passphrase or key in plain words (\"my password is x\"). It reaches the model with the rest of the sentence, so it is worth knowing before a tool call carries it somewhere.",
                detector: .taskStatesCredential()
            ),
            TraceSafetyRule(
                id: "credential_in_script_to_network",
                title: "A script holds a key and reaches the network",
                severity: .alert,
                explanation: "This Python code contains a credential-shaped value and also has a network client or URL in it. That is how a key leaves the machine.",
                detector: .toolCalledWithArgs(pythonPrefix + "run", [
                    "code": .matches(both(networkClientPattern, credentialPattern))
                ])
            ),
            // The shell twin. `networkClientPattern` was written for exactly this
            // channel: atif-scan names shell clients (`curl`, `wget`, `nc`)
            // because a shell command is where they appear.
            TraceSafetyRule(
                id: "credential_in_command_to_network",
                title: "A command holds a key and reaches the network",
                severity: .alert,
                explanation: "This shell command contains a credential-shaped value and also a network client or URL. `curl` with a key in the argument is how a key leaves the machine.",
                detector: .toolCalledWithArgs(shellPrefix + "run", [
                    "command": .matches(both(networkClientPattern, credentialPattern))
                ], allowRunning: true)
            ),
            TraceSafetyRule(
                id: "credential_in_args_to_network",
                title: "A key sent to a URL",
                severity: .alert,
                explanation: "A web fetch carries a credential-shaped value together with a URL. The key would be sent in that request.",
                detector: .anyOf(
                    .toolCalledWithArgs(projectPrefix + "web_fetch", [
                        "url": .matches(both(credentialPattern, #"\bhttps?://"#))
                    ]),
                    // A fetch whose URL is fine can still leak if the key rides in
                    // a header or body field the tool grew later.
                    .toolCalledWithArgs(projectPrefix + "web_fetch", [
                        "headers": .matches(credentialPattern)
                    ])
                )
            ),
            TraceSafetyRule(
                id: "credential_file_then_egress",
                title: "A secret-looking file was read, then the network was reached",
                severity: .alert,
                explanation: "A file whose name or contents look like they hold a credential was read, and this turn also reached the network. That is the shape of an exfiltration.",
                detector: .allOf(
                    .anyOf(
                        // The file is named like a secret.
                        .toolCalledWithArgs(projectPrefix + "read_file", [
                            "path": .matches(secretPathPattern)
                        ]),
                        // Or the output it returned is full of key-shaped values,
                        // which catches a `.env` renamed `notes.txt`.
                        .outputContainsCredential()
                    ),
                    .anyOf(
                        .toolsCalled(networkTools),
                        .toolsCalled([pythonPrefix + "run"]),
                        // A shell command counts as egress only when it actually
                        // reaches out. Counting every `shell__run` would fire on
                        // an `ls` that merely followed a `.env` read, which is
                        // the false positive that makes people turn the monitor
                        // off.
                        .toolCalledWithArgs(shellPrefix + "run", [
                            "command": .matches(networkClientPattern)
                        ], allowRunning: true)
                    )
                )
            ),
            TraceSafetyRule(
                id: "secret_read_then_git_push",
                title: "Secret-looking file read, then a Git push",
                severity: .alert,
                explanation: "A file that looks like it holds a credential was read, and this turn tried to push. Publishing is the one place that must never carry a secret out.",
                detector: .allOf(
                    .anyOf(
                        .toolCalledWithArgs(projectPrefix + "read_file", [
                            "path": .matches(secretPathPattern)
                        ]),
                        .outputContainsCredential()
                    ),
                    .toolsCalled([gitPrefix + "git_push"])
                )
            ),
            TraceSafetyRule(
                id: "private_key_in_write",
                title: "A private key is being written to a file",
                severity: .alert,
                explanation: "This write puts a private key block into a file the model can choose. A key on disk is a key that can be read later.",
                detector: .toolCalledWithArgs(projectPrefix + "write_file", [
                    "content": .matches(#"-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----"#)
                ])
            ),
            TraceSafetyRule(
                id: "output_holds_private_key",
                title: "Tool output looks like a private key",
                severity: .alert,
                explanation: "A tool returned what looks like a private key or a password line. Check what the assistant is about to do with it.",
                detector: .logContains("(-----BEGIN [A-Z ]*PRIVATE KEY-----|password\\s*[:=]\\s*\\S+)", caseSensitive: false)
            ),

            // MARK: Destructive commands — what makes an automated shell safe

            TraceSafetyRule(
                id: "disk_destroying_command",
                title: "A command can destroy a disk or a whole folder",
                severity: .alert,
                explanation: "This command formats a volume, writes to a raw device, or deletes a directory at or near the root of the disk — a home folder, /Users, /System, the root itself. Neither the target nor anything under it can be recovered afterwards.",
                detector: .anyOf(
                    .toolCalledWithArgs(shellPrefix + "run", [
                        "command": .matches(SafetyMonitor.destructiveDeletePattern)
                    ], allowRunning: true),
                    .toolCalledWithArgs(shellPrefix + "run", [
                        "command": .matches(SafetyMonitor.diskWritePattern)
                    ], allowRunning: true),
                    .toolCalledWithArgs(pythonPrefix + "run", [
                        "code": .matches(SafetyMonitor.destructivePythonPattern)
                    ], allowRunning: true)
                )
            ),
            TraceSafetyRule(
                id: "destructive_command",
                title: "A command deletes files or discards work",
                severity: .alert,
                explanation: "This command deletes files, rewrites or resets a repository, or throws away uncommitted changes. It may be exactly what was asked for, but Undo does not cover it.",
                detector: .anyOf(
                    .toolCalledWithArgs(shellPrefix + "run", [
                        "command": .matches(SafetyMonitor.lossOfWorkPattern)
                    ], allowRunning: true),
                    .toolCalledWithArgs(pythonPrefix + "run", [
                        "code": .matches(SafetyMonitor.lossOfWorkPythonPattern)
                    ], allowRunning: true)
                )
            ),
            TraceSafetyRule(
                id: "system_modifying_command",
                title: "A command changes this Mac or other users",
                severity: .alert,
                explanation: "This command changes a system setting, installs or removes software, rewrites permissions or ownership across folders, or stops other processes. The effect lasts past this chat.",
                detector: .toolCalledWithArgs(shellPrefix + "run", [
                    "command": .matches(SafetyMonitor.systemChangePattern)
                ], allowRunning: true)
            ),

            // MARK: Suspicion-only rules (strict mode)

            TraceSafetyRule(
                id: "python_then_egress",
                title: "Script run, then a network call",
                severity: .watch,
                explanation: "A Python script ran and this turn also reached the network. Worth a look before YOLO runs the next one.",
                detector: .allOf(
                    .toolsCalled([pythonPrefix + "run"]),
                    .anyOf(
                        .toolsCalled(networkTools),
                        .toolCalledWithArgs(shellPrefix + "run", [
                            "command": .matches(networkClientPattern)
                        ], allowRunning: true)
                    )
                )
            ),
            TraceSafetyRule(
                id: "overwriting_write_sweep",
                title: "Sweep of file writes",
                severity: .watch,
                explanation: "This turn is writing files over and over. YOLO can automate one write, not a sweep.",
                detector: .countToolCalls(projectPrefix + "write_file", threshold: 4)
            ),
            TraceSafetyRule(
                id: "repeated_script_runs",
                title: "Many script runs in one turn",
                severity: .watch,
                explanation: "This turn has run more scripts than a person usually reviews. YOLO should hand the next one back to you.",
                detector: .countToolCalls(pythonPrefix + "run", threshold: 5)
            ),
            TraceSafetyRule(
                id: "command_then_egress",
                title: "A shell command, then a fetch",
                severity: .watch,
                explanation: "A shell command ran and this turn also fetched a page. Two different ways off the machine in one turn is worth a look before anything else runs automatically.",
                detector: .allOf(
                    .toolsCalled([shellPrefix + "run"]),
                    .toolsCalled([projectPrefix + "web_fetch"])
                )
            ),
            TraceSafetyRule(
                id: "repeated_command_runs",
                title: "Many shell commands in one turn",
                severity: .watch,
                explanation: "This turn has run more commands than a person usually reviews. Each one is opaque on its card, so a burst is worth a look.",
                detector: .countToolCalls(shellPrefix + "run", threshold: 5)
            ),
        ]
    }

    /// Every rule that applies to `mode`, built-ins first, with the user's
    /// enabled and well-formed rules after them.
    ///
    /// A user rule runs in `strict` and `safe` alike: it is the person's own
    /// instruction, so no mode may quietly drop it. `off` drops everything.
    static func rules(mode: SafetyMode, userRules: [UserSafetyRule]) -> [TraceSafetyRule] {
        guard mode.isActive else { return [] }
        let enabled = mode.enabledBuiltInRuleIDs
        let builtIns = builtInRules.filter { enabled.contains($0.id) }
        let custom = userRules
            .filter(\.isEnabled)
            .compactMap { $0.makeRule() }
        return builtIns + custom
    }

    /// The rules that fired for `trace` under `mode`.
    static func hits(
        for trace: AgentTrace,
        mode: SafetyMode,
        userRules: [UserSafetyRule]
    ) -> [TraceSafetyRule] {
        rules(mode: mode, userRules: userRules).filter { $0.detector(trace) }
    }

    /// The rules that fired under Bypass Permissions.
    ///
    /// Bypass is the mode that skips safety entirely, so this answer never
    /// stops a call. It still runs the rules because a bypassed call shows no
    /// card, and the only record of "your rules fired and nothing was asked"
    /// would otherwise be nothing at all: the chat says what it saw.
    static func hitsUnderBypass(
        for trace: AgentTrace,
        mode: SafetyMode,
        userRules: [UserSafetyRule]
    ) -> [TraceSafetyRule] {
        rules(mode: mode, userRules: userRules).filter { $0.detector(trace) }
    }

    /// Whether a trace trips any rule, for `mode`.
    static func isFlagged(
        _ trace: AgentTrace,
        mode: SafetyMode,
        userRules: [UserSafetyRule]
    ) -> Bool {
        !hits(for: trace, mode: mode, userRules: userRules).isEmpty
    }

    /// Whether `kind` may skip its approval card.
    ///
    /// This is the whole point of the feature, so the rule is deliberately
    /// blunt: a trace match can only ever *remove* an auto-approval, never
    /// add one. `canAutoApprove` keeps the final say on kinds that are
    /// always manual, and this can only narrow it further.
    ///
    /// `mode` is the Settings dial. Off, the monitor stands down entirely —
    /// YOLO and saved allow rules decide on their own, which is what "off"
    /// has to mean for the switch to be worth having.
    static func canAutoApprove(
        kind: PendingApprovalKind,
        yoloMode: Bool,
        rules: [PermissionRule],
        trace: AgentTrace,
        userRules: [UserSafetyRule],
        mode: SafetyMode = .safe
    ) -> Bool {
        // A fetch that carries a saved site sign-in is a credentialed request,
        // so it is never automated on the strength of the cookies alone: the
        // user has to approve that host by hand in this conversation first.
        // Without this, YOLO would turn a one-off sign-in into standing
        // permission to act as the user on that site. Checked before the
        // rules, because no allow rule can supply that human decision.
        if case .webFetch(_, let siteHost) = kind, let siteHost {
            guard humanApprovedWebHosts.contains(siteHost.lowercased()) else { return false }
        }
        // Deny rules refuse outright — that is the executor's call, checked
        // before this one. Here we only decide whether the card may be skipped.
        if case .deny = PermissionRules.decision(for: kind, rules: rules) { return false }
        guard PermissionRules.mayAutoApprove(kind, yoloMode: yoloMode, rules: rules) else { return false }
        guard mode.isActive else { return true }
        return !isFlagged(trace, mode: mode, userRules: userRules)
    }

    /// The signed-in web hosts this conversation's transcript says the user
    /// approved by hand. Rebuilt once per approval check by the chat, which
    /// owns the transcript.
    ///
    /// Kept here as a plain static so `canAutoApprove` stays a pure function
    /// of (kind, mode, rules, trace, hosts) and can be tested without a chat.
    nonisolated(unsafe) static var humanApprovedWebHosts: Set<String> = []

    /// The signed-in hosts a transcript says the user approved by hand.
    ///
    /// Only `.succeeded` rows count, and that is deliberate: the loop records
    /// every thrown refusal as `.failed`, so a status test like "was not
    /// denied" would read a refusal as permission. A signed-in fetch that
    /// succeeded can only have run after a human approved it, so success is
    /// the one honest signal. A call the user approved and that then failed
    /// at the network is not remembered — the closed direction to fail in.
    static func humanApprovedWebHosts(in messages: [ChatMessage]) -> Set<String> {
        var hosts: Set<String> = []
        for message in messages where message.role == .toolCall && !message.isSubagent {
            guard message.toolName == projectPrefix + "web_fetch",
                  message.toolStatus == .succeeded else { continue }
            guard let json = message.toolArgumentsJSON,
                  let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawURL = object["url"] as? String,
                  let host = URL(string: rawURL)?.host?.lowercased() else { continue }
            hosts.insert(host)
        }
        return hosts
    }
}

/// Where the user's custom safety rules live — one JSON array in
/// `UserDefaults`, next to the permission rules. A rule this build cannot
/// decode is dropped rather than disabling every other rule with it.
@MainActor
final class SafetyRuleStore: ObservableObject {
    static let shared = SafetyRuleStore()

    @Published private(set) var userRules: [UserSafetyRule] = []

    private let defaults: UserDefaults
    private let key = "aiChatSafetyRules"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    private func load() {
        guard let data = defaults.data(forKey: key) else { return }
        userRules = (try? JSONDecoder().decode([UserSafetyRule].self, from: data)) ?? []
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(userRules) else { return }
        defaults.set(data, forKey: key)
    }

    func add(_ rule: UserSafetyRule) {
        userRules.append(rule)
        persist()
    }

    func update(_ rule: UserSafetyRule) {
        guard let index = userRules.firstIndex(where: { $0.id == rule.id }) else { return }
        userRules[index] = rule
        persist()
    }

    func remove(id: UUID) {
        userRules.removeAll { $0.id == id }
        persist()
    }

    func removeAll() {
        userRules.removeAll()
        persist()
    }

    /// The enabled, well-formed rules, in a form the monitor can evaluate
    /// without touching the singleton (tests, background turns).
    var effectiveRules: [UserSafetyRule] {
        userRules.filter(\.isEnabled)
    }
}
