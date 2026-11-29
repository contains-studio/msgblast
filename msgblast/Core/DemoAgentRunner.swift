import Foundation

/// Plays a scripted turn for Demo. It starts no CLI and uses no account.
public final class DemoAgentRunner: MsgblastAgentRunner {
    public struct Agent: Sendable {
        public let id: String, name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }
    private let agents: [Agent]
    private let comparisonID: UUID
    private let pause: Duration
    /// Called when the scripted blast is sent (false) and just before the answer completes (true), so the app can
    /// add its notes as it does for a real turn.
    private let note: @Sendable (_ answered: Bool) -> Void
    private var playing: Task<Void, Never>?

    public init(agents: [Agent], comparisonID: UUID, pause: Duration = .milliseconds(900), note: @escaping @Sendable (_ answered: Bool) -> Void = { _ in }) {
        self.agents = agents; self.comparisonID = comparisonID; self.pause = pause; self.note = note
    }

    public var script: [MsgblastAgentEvent] {
        let link = "msgblast://comparison/\(comparisonID.uuidString)"
        return [
            .tool(name: "msgblast_agents_list", finished: false, failed: false),
            .tool(name: "msgblast_agents_list", finished: true, failed: false),
            .tool(name: "msgblast_blast_start", finished: false, failed: false),
            .tool(name: "msgblast_blast_start", finished: true, failed: false),
            .tool(name: "msgblast_blast_wait", finished: false, failed: false),
            .tool(name: "msgblast_blast_wait", finished: true, failed: false),
            .tool(name: "msgblast_comparison_read", finished: false, failed: false),
            .tool(name: "msgblast_comparison_read", finished: true, failed: false),
            .text("They agree: compare the approaches on clarity, cost and reversibility, and start with a small trial.\n\n\(link)"),
            .completed(sessionID: "demo-session"),
        ]
    }

    public func send(_ text: String) -> AsyncStream<MsgblastAgentEvent> {
        let (stream, continuation) = AsyncStream<MsgblastAgentEvent>.makeStream()
        playing = Task { [script, pause, note] in
            for event in script {
                do { try await Task.sleep(for: pause) } catch { continuation.yield(.failed("Stopped.")); break }
                if case .completed = event {
                    note(true)
                    try? await Task.sleep(for: .milliseconds(50))
                }
                continuation.yield(event)
                if event == .tool(name: "msgblast_blast_start", finished: true, failed: false) { note(false) }
            }
            continuation.finish()
        }
        return stream
    }

    public func interrupt() async {
        playing?.cancel()
        await playing?.value
    }

    public func close() async { await interrupt() }
}
