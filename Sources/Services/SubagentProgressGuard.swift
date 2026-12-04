import Foundation

/// Keeps a read-only subagent from circling: after a run of tool rounds that
/// only read, it is told — and then made — to write down what it has.
///
/// ## Why a subagent needs this more than the chat does
///
/// The main chat can write, edit, run a command or update its plan, so a
/// "read-only round" is one signal among several and the harness has plenty to
/// say. A read-only subagent has exactly one way to make progress: `agent__think`.
/// Every other tool it can call returns the same files and lines it already
/// saw. A model that keeps re-reading in slightly different shapes (grep A,
/// grep B, read A again) never trips the identical-call guard, never writes
/// anything down, and burns its whole turn budget achieving nothing. Then the
/// parent gets a timeout instead of the one fact the job existed to find.
///
/// The guard counts rounds where every call was a read. When a round contains
/// `agent__think`, the run wrote something down and the count resets: that is
/// progress, and a subagent that is genuinely narrowing a question earns as
/// many reading rounds as its turn budget allows.
///
/// ## Two stages, because a warning alone is not enforcement
///
/// The first stage only *asks*: a harness note on the round's newest tool
/// result tells the model to record what it has before reading further. Most
/// runs comply, and a run that was nearly done anyway can simply answer.
///
/// The second stage *stops the reading*: once the hard limit is reached, the
/// agent refuses every call except `agent__think` for the rest of the run, with
/// a note that says why and what to do instead. That is the "force write what
/// was done" half — a model that would otherwise loop until the turn budget
/// runs out is made to turn its partial findings into an answer the parent can
/// use.
///
/// A reference type on purpose: one instance is made per `performSubagent`
/// run, handed to the tool-execution closures and to the loop's round-end
/// hook, so four parallel workers each count their own rounds.
@MainActor
final class SubagentProgressGuard {

    /// Reading rounds without a note before the model is asked to write one.
    /// Five is enough for a real investigation to get somewhere before the
    /// nudge, and small enough that a loop is caught before the default
    /// twelve-turn budget is half spent.
    let softLimit: Int
    /// Reading rounds without a note before further reading is refused. Set
    /// below the default subagent turn budget so the run still has turns left
    /// to write an answer.
    let hardLimit: Int

    /// Consecutive tool rounds in which nothing was written down.
    private(set) var readRoundsWithoutNote = 0
    /// True once reading has been stopped for this run. Only `agent__think`
    /// may run from then on.
    private(set) var readsWithdrawn = false

    init(
        softLimit: Int = SubagentProgressGuard.defaultSoftLimit,
        hardLimit: Int = SubagentProgressGuard.defaultHardLimit
    ) {
        // A caller (or a test) that gets these backwards must not produce a
        // guard that never warns or never withdraws: clamp the hard limit to
        // the soft one.
        self.softLimit = max(1, softLimit)
        self.hardLimit = max(self.softLimit, hardLimit)
    }

    /// Default first stage: five reading rounds.
    nonisolated static let defaultSoftLimit = 5
    /// Default hard stage: nine reading rounds. Below the default twelve-turn
    /// subagent budget, so a run cut off here can still write its answer.
    nonisolated static let defaultHardLimit = 9

    /// Whether a call counts as progress. `agent__think` is the only tool a
    /// read-only subagent has that adds anything; everything else reads.
    nonisolated static func isProgressCall(_ qualifiedName: String) -> Bool {
        qualifiedName == AgentHarnessTools.thinkQualifiedName
    }

    /// Records the qualified names one tool round called and returns the
    /// harness note to attach to that round, when one is due.
    ///
    /// A round that wrote a note resets everything — including a withdrawal,
    /// so a model that complies is allowed to read again.
    func recordRound(_ qualifiedNames: [String]) -> String? {
        guard !qualifiedNames.isEmpty else { return nil }

        if qualifiedNames.contains(where: Self.isProgressCall) {
            readRoundsWithoutNote = 0
            readsWithdrawn = false
            return nil
        }

        readRoundsWithoutNote += 1

        if readRoundsWithoutNote >= hardLimit {
            // Only say the withdrawal is new once; later rounds get the same
            // instruction through `refusalNote` instead of a second banner.
            let firstTime = !readsWithdrawn
            readsWithdrawn = true
            return firstTime ? Self.withdrawnNote(rounds: readRoundsWithoutNote) : nil
        }
        if readRoundsWithoutNote == softLimit {
            return Self.softNote(rounds: readRoundsWithoutNote)
        }
        return nil
    }

    /// The note returned instead of running a read call after withdrawal, or
    /// `nil` when the call may run. `agent__think` is always allowed.
    func refusalNote(for qualifiedName: String) -> String? {
        guard readsWithdrawn, !Self.isProgressCall(qualifiedName) else { return nil }
        return Self.refusal(rounds: readRoundsWithoutNote)
    }

    // MARK: - Wording

    private nonisolated static let prefix = "[Harness note]"

    nonisolated static func softNote(rounds: Int) -> String {
        "\(prefix) You have spent \(rounds) rounds in a row reading without writing anything down. Before any more reading: call agent__think now with what you have already verified — the facts, the exact quotes, the file paths — and then either answer the brief or name the one fact that is still missing. Reading more of what you have already seen will not help."
    }

    nonisolated static func withdrawnNote(rounds: Int) -> String {
        "\(prefix) \(rounds) reading rounds with nothing written down. Further reading is now refused for this run so the job can finish. Call agent__think once with what you have established (facts, quotes, paths) and with what you could not establish, then write your findings for the brief. Say plainly what is missing instead of reading again."
    }

    nonisolated static func refusal(rounds: Int) -> String {
        "Not run: this subagent has read for \(rounds) rounds without writing anything down, and further reading was stopped so the job can finish. Call agent__think with what you have found, then write your findings for the brief. State plainly what you could not establish."
    }
}
