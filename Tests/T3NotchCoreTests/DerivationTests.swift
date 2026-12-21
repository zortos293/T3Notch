import Foundation
import Testing
@testable import T3NotchCore

@Suite("Derivations")
struct DerivationTests {
    @Test func decodesShellSnapshotAndPhases() throws {
        let snapshot: ShellSnapshot = try loadFixture("shell_snapshot")
        #expect(snapshot.threads.count == 2)

        let running = snapshot.threads.first { $0.id == "thr_running" }!
        #expect(resolveThreadAwarenessPhase(running) == .running)

        let approval = snapshot.threads.first { $0.id == "thr_approval" }!
        #expect(resolveThreadAwarenessPhase(approval) == .waitingForApproval)
    }

    @Test func derivesApprovalsQuestionsPlanAndContext() throws {
        let detail: ThreadDetailSnapshot = try loadFixture("thread_detail")
        let projection = detail.projection

        let approvals = projection.approvals
        #expect(approvals.count == 1)
        #expect(approvals[0].requestId == "req_1")
        #expect(approvals[0].requestKind == "command")
        #expect(approvals[0].detail == "ls -la /tmp")

        let inputs = projection.userInputs
        #expect(inputs.count == 1)
        #expect(inputs[0].questions.count == 1)
        #expect(inputs[0].questions[0].options.count == 2)

        let plan = projection.plan
        #expect(plan?.steps.count == 3)
        #expect(plan?.steps[1].status == .inProgress)

        let context = projection.contextWindow
        #expect(context?.usedTokens == 42000)
        #expect(context?.maxTokens == 200000)
        #expect(context?.usedPercentage == 21)

        let recent = projection.recentActivity()
        #expect(recent.count == 1)
        #expect(recent[0].label == "Running shell: ls")
        #expect(recent[0].isRunning)
    }

    @Test func recentActivityFoldsStartedAndCompletedIntoOneRow() throws {
        let projection = try toolProjection([
            toolActivity(id: "1", ordinal: 1, status: "completed"),
            toolActivity(id: "2", ordinal: 2, status: "running", command: "npm test"),
        ])
        let events = projection.recentActivity()
        #expect(events.count == 2)
        #expect(events[0].label == "Ran command")
        #expect(events[0].detail == "git status --short")
        #expect(events[0].isRunning == false)
        #expect(events[0].kind == .command)
        #expect(events[1].detail == "npm test")
        #expect(events[1].isRunning)
    }

    @Test func recentActivityKeepsNewestAndNamesChangedFiles() throws {
        var items = (0..<7).map { index in
            toolActivity(id: "c\(index)", ordinal: index, status: "completed", command: "step \(index)")
        }
        items.append([
            "id": "f1", "ordinal": 8, "type": "file_change", "status": "completed",
            "updatedAt": timestamp(8), "fileName": "Main.swift",
            "changes": [["path": "/work/tree/app/src/Main.swift"], ["path": "/work/tree/app/src/Other.swift"]],
        ])
        let events = try toolProjection(items).recentActivity(relativeTo: "/work/tree")
        #expect(events.count == 5)
        #expect(events.first?.detail == "step 3")
        #expect(events.last?.kind == .fileChange)
        #expect(events.last?.detail == "app/src/Main.swift +1")
    }

    @Test func recentActivityFoldsPairsLoggedInTheSameMillisecond() throws {
        let completed = toolActivity(id: "zzz", ordinal: 1, status: "completed")
        let started = toolActivity(id: "aaa", ordinal: 2, status: "running")
        let events = try toolProjection([started, completed]).recentActivity()
        #expect(events.count == 2)
        #expect(events[0].isRunning == false)
        #expect(events[1].isRunning)
    }

    @Test func recentActivitySkipsToolUpdatedNoise() throws {
        let projection = try toolProjection([
            toolActivity(id: "1", ordinal: 1, status: "running"),
            ["id": "2", "type": "unknown", "status": "running", "ordinal": 2, "updatedAt": timestamp(1)],
        ])
        let events = projection.recentActivity()
        #expect(events.count == 1)
        #expect(events[0].label == "Ran command")
    }

    @Test func unwrapsOnlyRealShellInvocations() {
        #expect(unwrappedShellCommand(#"/bin/zsh -lc "git log --oneline""#) == "git log --oneline")
        #expect(unwrappedShellCommand("bash -c 'ls -la'") == "ls -la")
        #expect(unwrappedShellCommand(#"/bin/zsh -lc "echo \"hi\"""#) == #"echo "hi""#)
        // Long details arrive truncated, so the closing quote never shows up.
        #expect(unwrappedShellCommand(#"/bin/zsh -lc "git log --oneline && du -a"#) == "git log --oneline && du -a")
        // Not a shell wrapper: leave it exactly as it came.
        #expect(unwrappedShellCommand("git commit -m wip") == "git commit -m wip")
        #expect(unwrappedShellCommand("zsh script.sh arg") == "zsh script.sh arg")
    }

    @Test func completedInterruptedWithCompletedAtIsDone() {
        let thread = ThreadShell(
            id: "t",
            projectId: "p",
            title: "x",
            modelSelection: ModelSelection(model: "m"),
            status: "interrupted",
            latestRunId: "turn",
            latestRunCompletedAt: "2026-07-26T15:00:00.000Z",
            updatedAt: "2026-07-26T15:00:00.000Z"
        )
        #expect(resolveThreadAwarenessPhase(thread) == .completed)
    }

    @Test func stoppedSessionWithoutLatestTurnIsDone() {
        let thread = ThreadShell(
            id: "stopped",
            projectId: "p",
            title: "Finished work",
            modelSelection: ModelSelection(model: "m"),
            status: "idle",
            updatedAt: "2026-07-27T15:33:31.475Z",
            settledAt: "2026-07-27T15:33:31.475Z"
        )

        #expect(resolveThreadAwarenessPhase(thread) == .completed)
    }

    @Test func focusLeavesHistoricalThreadForRunningWork() {
        #expect(
            preferredFocusedThreadId(
                current: "historical-stopped-thread",
                activeThreadIds: ["currently-running-thread", "waiting-thread"]
            ) == "currently-running-thread"
        )
        #expect(
            preferredFocusedThreadId(
                current: "waiting-thread",
                activeThreadIds: ["currently-running-thread", "waiting-thread"]
            ) == "waiting-thread"
        )
        #expect(
            preferredFocusedThreadId(
                current: "historical-stopped-thread",
                activeThreadIds: []
            ) == nil
        )
    }

    @Test func resolvesApprovalWhenActivityResolved() throws {
        let detail: ThreadDetailSnapshot = try loadFixture("thread_detail")
        let request = try #require(detail.projection.runtimeRequests.first)
        for status in ["resolved", "expired", "cancelled"] {
            let updated = ThreadProjection(
                thread: detail.projection.thread,
                runtimeRequests: [.init(id: request.id, status: status, createdAt: request.createdAt,
                                        responseCapability: request.responseCapability)],
                turnItems: detail.projection.turnItems,
                providerTurns: []
            )
            #expect(updated.approvals.isEmpty)
        }
    }
}

private func toolProjection(_ items: [[String: Any]]) throws -> ThreadProjection {
    let data = try JSONSerialization.data(withJSONObject: [
        "thread": ["id": "thread", "projectId": "project"],
        "runtimeRequests": [], "turnItems": items, "providerTurns": [],
    ])
    return try JSONDecoder().decode(ThreadProjection.self, from: data)
}

private func toolActivity(
    id: String, ordinal: Int, status: String, command: String = "git status --short"
) -> [String: Any] {
    [
        "id": id, "type": "command_execution", "status": status, "ordinal": ordinal,
        "title": "Ran command", "input": "/bin/zsh -lc \"\(command)\"", "updatedAt": timestamp(5),
    ]
}

private func timestamp(_ second: Int) -> String {
    String(format: "2026-07-26T15:00:%02d.000Z", second)
}

private func loadFixture<T: Decodable>(_ name: String) throws -> T {
    let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")
        ?? Bundle.module.url(forResource: name, withExtension: "json")
    guard let url else {
        throw NSError(domain: "tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing \(name).json"])
    }
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(T.self, from: data)
}
