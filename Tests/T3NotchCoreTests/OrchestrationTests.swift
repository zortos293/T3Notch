import Foundation
import Testing
@testable import T3NotchCore

@Suite("Orchestration protocol 2")
struct OrchestrationTests {
    @Test func commandsUseRuntimeRequestsAndActiveRunIDs() throws {
        let commands: [DispatchCommand] = [
            .approvalRespond(commandId: "a", threadId: "t", requestId: "q", decision: .acceptForSession),
            .userInputRespond(commandId: "b", threadId: "t", requestId: "q", answers: ["one": .string("x")]),
            .interrupt(commandId: "c", threadId: "t", runId: "active"),
        ]
        let payloads = try commands.map {
            try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode($0))
        }
        #expect(payloads.map { $0["type"]?.stringValue } == [
            "runtime-request.respond", "runtime-request.respond", "run.interrupt",
        ])
        #expect(payloads.allSatisfy { $0["threadId"] == .string("t") && $0["createdAt"] == nil })
        #expect(payloads[0]["decision"] == .string("acceptForSession"))
        #expect(payloads[1]["answers"] == .object(["one": .string("x")]))
        #expect(payloads[2]["runId"] == .string("active"))
    }

    @Test func rpcRequiresMatchingSuccessWithSequence() throws {
        let success = #"{"_tag":"Exit","requestId":"1","exit":{"_tag":"Success","value":{"sequence":42}}}"#
        #expect(try T3HTTPClient.dispatchResult(Data(success.utf8)).sequence == 42)
        for invalid in [
            success.replacingOccurrences(of: "\"1\"", with: "\"2\""),
            success.replacingOccurrences(of: "Success", with: "Failure"),
            success.replacingOccurrences(of: "sequence", with: "other"),
            "{}",
        ] {
            #expect(throws: (any Error).self) { try T3HTTPClient.dispatchResult(Data(invalid.utf8)) }
        }
    }

    @Test func linksKeepBothIDsInTheirOwnPathComponents() throws {
        let thread = ScopedThreadID(environmentID: EnvironmentID("mini"), threadID: "a/b?#")
        for base in ["t3code://threads/", "https://mini.example/"] {
            let url = thread.link(baseURL: try #require(URL(string: base)))
            #expect(url.absoluteString == base + "mini/a%2Fb%3F%23")
        }
    }

    @Test func backgroundWorkAndLastVisitComeFromShell() throws {
        var thread = ThreadShell(id: "t", projectId: "p", title: "Task", modelSelection: .init(model: "test"),
                                 status: "completed", latestRunCompletedAt: "2026-12-20T11:00:00.000Z",
                                 updatedAt: "2026-12-20T11:00:00.000Z")
        #expect(!thread.visitedAfterCompletion)
        thread.lastVisitedAt = "2026-12-20T11:01:00.000Z"
        #expect(thread.visitedAfterCompletion)
        thread.pendingBackgroundTasks = [.init(taskId: "child", kind: "subagent", awaited: nil, needsUserAction: nil)]
        #expect(resolveThreadAwarenessPhase(thread) == .running)
        thread.pendingBackgroundTasks = [.init(taskId: "login", kind: "command", awaited: true, needsUserAction: true)]
        #expect(resolveThreadAwarenessPhase(thread) == .waitingForInput)
        thread.pendingBackgroundTasks = []
        thread.status = "failed"
        #expect(resolveThreadAwarenessPhase(thread) == .failed)
    }

    @Test func linkedMergeUsesT3WithoutGitOrForge() async {
        let watcher = MergeWatcher(forge: .disabled, startedAt: .distantPast)
        let target = MergeWatcher.Target(
            threadId: "thread", branch: "feature", repositoryRoot: "/nonexistent",
            merge: .init(baseBranch: "main", mergedAt: .now)
        )
        #expect(await watcher.newlyMerged(among: [target]).first?.baseBranch == "main")
        #expect(await watcher.newlyMerged(among: [target]).isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["T3NOTCH_SMOKE_CLI"] != nil))
    func isolatedT3Server() async throws {
        let cliPath = try #require(ProcessInfo.processInfo.environment["T3NOTCH_SMOKE_CLI"])
        let cli = URL(filePath: cliPath)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let base = root.appending(path: ".t3")
        let project = root.appending(path: "example")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = [
            "HOME": root.path, "T3CODE_HOME": base.path, "TMPDIR": root.path,
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "DO_NOT_TRACK": "1",
        ]
        func process(_ arguments: [String]) -> Process {
            let process = Process()
            process.executableURL = cli
            process.arguments = arguments
            process.currentDirectoryURL = project
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
        let port = Int.random(in: 49152...65535)
        let server = process(["serve", "--host", "127.0.0.1", "--port", String(port)])
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        for _ in 0..<150 where server.isRunning {
            if ServerDiscovery.readRuntimePort(base: base) != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(server.isRunning && ServerDiscovery.readRuntimePort(base: base) == port)
        let add = process(["project", "add", project.path])
        try add.run()
        add.waitUntilExit()
        try #require(add.terminationStatus == 0)
        let token = try await TokenMinting.mintToken(cli: cli, base: base, environment: environment)
        let endpoint = ServerEndpoint(port: port)
        let client = T3HTTPClient(endpoint: endpoint, authorizer: BearerHTTPAuthorizer(token: token))
        let descriptor = try await client.fetchEnvironment()
        #expect(descriptor.orchestrationProtocolVersion == 2)
        let initial = try await client.fetchShell()
        let projectID = try #require(initial.projects.first?.id)
        let thread = "smoke:" + UUID().uuidString
        let payload: [String: JSONValue] = [
            "type": .string("thread.create"), "commandId": .string(UUID().uuidString),
            "createdBy": .string("user"), "creationSource": .string("web"),
            "threadId": .string(thread), "projectId": .string(projectID), "title": .string("Smoke"),
            "modelSelection": .object(["instanceId": .string("codex"), "model": .string("gpt-5")]),
            "runtimeMode": .string("full-access"), "interactionMode": .string("default"),
            "branch": .null, "worktreePath": .null,
        ]
        let created = try await client.dispatchPayload(payload)
        #expect(created.sequence > initial.snapshotSequence)
        let detail = try await client.fetchThreadDetail(thread)
        #expect(detail.projection.thread.id == thread)
        let issue = process(["auth", "pairing", "create", "--json"])
        let pipe = Pipe()
        issue.standardOutput = pipe
        try issue.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        issue.waitUntilExit()
        try #require(issue.terminationStatus == 0)
        struct Pairing: Decodable { let credential: String }
        let code = try JSONDecoder().decode(Pairing.self, from: data).credential
        let signer = try DPoPSigner()
        let pairing = RemotePairingClient(signer: signer)
        let paired = try await pairing.pair(
            target: RemotePairingTarget(host: endpoint.baseURL.absoluteString, pairingCode: code)
        )
        let renewed = try await pairing.exchange(
            endpoint: endpoint, credential: paired.credential.accessToken, renewing: true
        )
        let remote = T3HTTPClient(
            endpoint: endpoint, authorizer: DPoPHTTPAuthorizer(accessToken: renewed.accessToken, signer: signer)
        )
        let renamed = try await remote.dispatchPayload([
            "type": "thread.metadata.update", "commandId": UUID().uuidString,
            "threadId": thread, "title": "Renamed",
        ])
        #expect(renamed.sequence > created.sequence)
        let shell = try await remote.fetchShell()
        #expect(shell.threads.first?.title == "Renamed")
        do {
            _ = try await remote.dispatch(.interrupt(commandId: UUID().uuidString, threadId: thread, runId: "missing"))
            Issue.record("A nonexistent run must not be interruptible")
        } catch T3HTTPError.commandRejected {}
    }
}
