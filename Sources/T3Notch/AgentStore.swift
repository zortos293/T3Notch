import AppKit
import Foundation
import Observation
import T3NotchCore

@MainActor
@Observable
final class AgentStore {
    enum NotchPresentation: Equatable {
        case hidden
        case pill
        case expanded
        case attention
    }

    private struct RemoteRestoreResult: Sendable {
        let profile: EnvironmentProfile
        let endpoint: ServerEndpoint
        let authorizer: PairedHTTPAuthorizer
        let descriptor: EnvironmentDescriptor?
    }

    var connectionState: ConnectionState = .connecting
    var projects: [ProjectShell] = []
    var threads: [ThreadShell] = []
    var focusedThreadId: String?
    var actionError: String?
    var pendingApprovals: [PendingApproval] = []
    var pendingUserInputs: [PendingUserInput] = []
    var plan: ActivePlanState?
    var contextWindow: ContextWindowSnapshot?
    var recentActivity: [ActivityEvent] = []
    var presentation: NotchPresentation = .hidden
    var notchMetrics: NotchMetrics = .fallback
    /// Size of the panel actually drawn inside the oversized transparent window.
    var panelSize: CGSize = CGSize(
        width: NotchGeometry.virtualNotchWidth,
        height: NotchGeometry.virtualNotchHeight
    )
    /// Drives the elapsed clocks. SwiftUI re-renders on observable changes, not
    /// on wall-clock time, so reading `Date()` in a label froze it until
    /// something else happened to change — which, when not hovering, was nothing.
    var clock = Date()
    var isHovering = false
    /// Counts completions per step. Only ever increases, so the task list can
    /// use it as an animation trigger without a flag to clear afterwards.
    var taskCompletionTicks: [String: Int] = [:]
    var celebration: Celebration?
    /// Set while the quick start window is open, so the notch has something to
    /// show even with no agents running.
    private(set) var walkthrough: Walkthrough?
    private var isWalkthroughOpen = false
    var onboardingMessage: String?
    var needsOnboarding: Bool {
        onboardingMessage != nil && activeThreads.isEmpty
    }
    var environment: EnvironmentDescriptor?
    var machines: [EnvironmentSnapshot] = []
    var remoteOperationMessage: String?
    var isRemoteOperationRunning = false
    var remoteVaultLocked = false

    private(set) var endpoint = ServerEndpoint()
    private let coordinator = MultiEnvironmentCoordinator()
    private let profileStore = EnvironmentProfileStore()
    private let remoteVault = RemoteCredentialVault()
    private var coordinatorTask: Task<Void, Never>?
    private var snapshotsByEnvironment: [EnvironmentID: EnvironmentSnapshot] = [:]
    private var scopedThreads: [String: ScopedThreadID] = [:]
    private var scopedProjects: [String: ScopedProjectID] = [:]
    private var localEnvironmentID: EnvironmentID?
    private var dpopSigner: DPoPSigner?
    private var remoteAuthorizers: [EnvironmentID: PairedHTTPAuthorizer] = [:]
    private var remoteRestoreInFlight = false
    private var clockTimer: Timer?
    private var celebrationTask: Task<Void, Never>?
    private var celebrationToken = 0
    private var milestoneQueue: [Milestone] = []
    private var isCheckingMerges = false
    private var previousAttentionKeys: Set<String> = []
    private var attentionSound: NSSound?
    private let reviewStore: ReviewedCompletionStore
    private let settings: SettingsStore
    private var mergeWatcher: MergeWatcher
    private var mergeTimer: Timer?
    /// Which forge setting `mergeWatcher` was built for, so it is only rebuilt
    /// when that actually changes — rebuilding resets what it has seen.
    private var watcherUsesForge: Bool
    private var reviewBaselines: Set<EnvironmentID> = []
    private var reviewRevision = 0

    init(settings: SettingsStore, reviewStore: ReviewedCompletionStore = ReviewedCompletionStore()) {
        let usesForge = settings.values.askForgeForMerges
        self.settings = settings
        self.reviewStore = reviewStore
        watcherUsesForge = usesForge
        mergeWatcher = MergeWatcher(forge: usesForge ? .gh : .disabled)
        observeCoordinator()
    }

    var focusedThread: ThreadShell? {
        guard let focusedThreadId else { return activeThreads.first }
        return threads.first(where: { $0.id == focusedThreadId }) ?? activeThreads.first
    }

    var focusedScopedThread: ScopedThreadID? {
        focusedThreadId.flatMap { scopedThreads[$0] }
    }

    func environmentID(for thread: ThreadShell) -> EnvironmentID? {
        scopedThreads[thread.id]?.environmentID
    }

    func machineLabel(for thread: ThreadShell) -> String {
        guard let id = environmentID(for: thread) else { return "This Mac" }
        return snapshotsByEnvironment[id]?.descriptor?.label
            ?? snapshotsByEnvironment[id]?.profile.label
            ?? id.rawValue
    }

    var activeThreads: [ThreadShell] {
        _ = reviewRevision
        return threads.compactMap { thread -> (ThreadShell, AgentAwarenessPhase)? in
            guard let phase = resolveThreadAwarenessPhase(thread) else { return nil }
            switch phase {
            case .running, .starting, .waitingForApproval, .waitingForInput:
                return (thread, phase)
            case .completed, .failed:
                // A finished or failed agent stays pinned until it has been reviewed
                // in T3 Code, so a result can't slip past while you look away.
                return awaitsReview(thread) ? (thread, phase) : nil
            case .stale:
                return nil
            }
        }
        .sorted { lhs, rhs in
            priority(lhs.1) > priority(rhs.1)
        }
        .map(\.0)
    }

    /// Completed or failed threads the user has not dealt with yet. `settledAt` is
    /// T3 Code's own "handled" marker, so settling there clears the notch too.
    /// Failures stay regardless of `keepFinishedUntilReviewed`.
    func awaitsReview(_ thread: ThreadShell) -> Bool {
        _ = reviewRevision
        switch resolveThreadAwarenessPhase(thread) {
        case .failed: break
        case .completed:
            guard settings.values.keepFinishedUntilReviewed, !thread.visitedAfterCompletion else { return false }
        default: return false
        }
        guard thread.settledAt == nil else { return false }
        return !reviewStore.contains(thread)
    }

    var threadsAwaitingReview: [ThreadShell] {
        threads.filter { awaitsReview($0) }
    }

    /// Marks a finished agent as seen and drops it from the notch.
    func markReviewed(_ thread: ThreadShell) {
        // Acting on the thread means the banner has served its purpose.
        dismissCelebration()
        reviewStore.insert(thread)
        reviewRevision &+= 1
        if focusedThreadId == thread.id {
            replaceFocusedThread(
                with: activeThreads.first { $0.id != thread.id }?.id
            )
        }
        recomputePresentation(userInitiated: true)
    }

    /// Starts mirroring the quick start window in the notch. The window owns this
    /// session, not the view inside it: a hosted view outlives a window that is
    /// closed rather than released, and a connection test finishing afterwards
    /// would otherwise switch the notch back on with no window to explain it.
    func beginWalkthrough() {
        isWalkthroughOpen = true
        applyWalkthrough(Walkthrough())
    }

    /// Hands the panel back to whatever the agents are doing.
    func endWalkthrough() {
        isWalkthroughOpen = false
        applyWalkthrough(nil)
    }

    /// Ignored unless a window is currently open.
    func updateWalkthrough(_ walkthrough: Walkthrough) {
        guard isWalkthroughOpen else { return }
        applyWalkthrough(walkthrough)
    }

    func stage(_ stage: Walkthrough.Stage) {
        updateWalkthrough(Walkthrough(stage: stage))
    }

    // MARK: - Demo

    /// While a demo is running the poller's snapshots are dropped on the floor,
    /// so a real agent cannot walk into the middle of the welcome tour, and the
    /// panel keeps showing the pretend one until the window is done with it.
    private(set) var isDemoRunning = false
    private var demoAnswerHandler: (() -> Void)?
    private var demoFocusHandler: ((String) -> Void)?

    func beginDemo(onAnswer: @escaping () -> Void, onFocus: @escaping (String) -> Void) {
        guard !isDemoRunning else { return }
        isDemoRunning = true
        demoAnswerHandler = onAnswer
        demoFocusHandler = onFocus
        // Real agents step aside rather than share the panel with a fake one.
        threads = []
        projects = []
        pendingApprovals = []
        pendingUserInputs = []
        plan = nil
        recentActivity = []
        contextWindow = nil
        focusedThreadId = nil
    }

    /// Clears the pretend world. The next snapshot, at most a second away, puts
    /// the real one back.
    func endDemo() {
        guard isDemoRunning else { return }
        isDemoRunning = false
        demoAnswerHandler = nil
        demoFocusHandler = nil
        dismissCelebration()
        threads = []
        projects = []
        pendingApprovals = []
        pendingUserInputs = []
        plan = nil
        recentActivity = []
        contextWindow = nil
        taskCompletionTicks = [:]
        focusedThreadId = nil
        recomputePresentation(userInitiated: false)
    }

    func demoWorld(
        projects: [ProjectShell],
        threads: [ThreadShell],
        plan: ActivePlanState?,
        context: ContextWindowSnapshot?,
        focus: String? = nil
    ) {
        guard isDemoRunning else { return }
        self.projects = projects
        self.threads = threads
        self.plan = plan
        contextWindow = context
        focusedThreadId = focus ?? threads.first?.id
        recomputePresentation(userInitiated: false)
    }

    func demoActivity(_ events: [ActivityEvent]) {
        guard isDemoRunning else { return }
        recentActivity = events
    }

    /// Everything the panel shows below the cards, for whichever pretend agent the
    /// reader just pressed.
    func demoDetail(
        plan: ActivePlanState?,
        activity: [ActivityEvent],
        context: ContextWindowSnapshot?
    ) {
        guard isDemoRunning else { return }
        self.plan = plan
        recentActivity = activity
        contextWindow = context
        taskCompletionTicks = [:]
    }

    /// Bumping the tick is what makes the finished row animate, the same way a
    /// real plan update does through `noteFinishedTasks`.
    func demoPlan(_ plan: ActivePlanState, finishedStep: String?) {
        guard isDemoRunning else { return }
        self.plan = plan
        if let finishedStep {
            taskCompletionTicks[finishedStep, default: 0] += 1
        }
    }

    /// Puts the pretend thread back to work once its question is answered.
    private func finishDemoPrompt() {
        threads = threads.map { thread in
            var thread = thread
            thread.pendingRuntimeRequest = nil
            return thread
        }
        recomputePresentation(userInitiated: true)
        demoAnswerHandler?()
    }

    func demoPrompt(_ input: PendingUserInput?, on threadId: String) {
        guard isDemoRunning else { return }
        pendingUserInputs = input.map { [$0] } ?? []
        threads = threads.map { thread in
            guard thread.id == threadId else { return thread }
            var thread = thread
            thread.pendingRuntimeRequest = input.map { PendingRuntimeRequest(id: $0.requestId, kind: "user_input") }
            return thread
        }
        recomputePresentation(forceAttention: input != nil)
    }

    private func applyWalkthrough(_ walkthrough: Walkthrough?) {
        guard self.walkthrough != walkthrough else { return }
        self.walkthrough = walkthrough
        recomputePresentation(userInitiated: false)
    }

    /// Opens the thread in T3 Code's own UI, which is what "reviewed" means here.
    ///
    /// The desktop app is preferred when it is already running: T3 Code registers
    /// `t3code://` but only ever reveals its window on a second instance, so there
    /// is no deep link to a single thread. Bringing it forward beats opening a
    /// duplicate of the same thread in a browser tab.
    func openInT3Code(_ thread: ThreadShell, open: (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        guard let scoped = scopedThreads[thread.id],
              let snapshot = snapshotsByEnvironment[scoped.environmentID]
        else {
            if isDemoRunning { markReviewed(thread) }
            return
        }
        if settings.values.openInDesktopApp,
           let desktop = T3CodeApp.threadBaseURL,
           open(scoped.link(baseURL: desktop))
        {
            markReviewed(thread)
            return
        }
        guard let baseURL = snapshot.profile.directEndpoint?.baseURL,
              open(scoped.link(baseURL: baseURL)) else { return }
        markReviewed(thread)
    }

    var focusedPhase: AgentAwarenessPhase? {
        guard let thread = focusedThread else { return nil }
        return resolveThreadAwarenessPhase(thread)
    }

    var projectTitle: String {
        guard let thread = focusedThread else { return "T3" }
        return projectTitle(for: thread)
    }

    func projectTitle(for thread: ThreadShell) -> String {
        projects.first(where: { $0.id == thread.projectId })?.title ?? "Project"
    }

    /// Active threads grouped by project, so the switcher can show one card
    /// stack per project. Projects keep the priority order of their best thread.
    var activeThreadsByProject: [(project: ProjectShell, threads: [ThreadShell])] {
        var order: [String] = []
        var grouped: [String: [ThreadShell]] = [:]
        for thread in activeThreads {
            if grouped[thread.projectId] == nil { order.append(thread.projectId) }
            grouped[thread.projectId, default: []].append(thread)
        }
        return order.compactMap { projectId in
            guard let threads = grouped[projectId] else { return nil }
            let project = projects.first { $0.id == projectId }
                ?? ProjectShell(id: projectId, title: "Project")
            return (project, threads)
        }
    }

    struct MachineThreadGroup: Identifiable {
        let environmentID: EnvironmentID
        let label: String
        let source: EnvironmentSource
        let projects: [(project: ProjectShell, threads: [ThreadShell])]
        var id: EnvironmentID { environmentID }
    }

    var activeThreadsByMachine: [MachineThreadGroup] {
        var machineOrder: [EnvironmentID] = []
        var byMachine: [EnvironmentID: [ThreadShell]] = [:]
        for thread in activeThreads {
            guard let environmentID = environmentID(for: thread) else { continue }
            if byMachine[environmentID] == nil { machineOrder.append(environmentID) }
            byMachine[environmentID, default: []].append(thread)
        }
        return machineOrder.compactMap { environmentID in
            guard let machineThreads = byMachine[environmentID] else { return nil }
            var projectOrder: [String] = []
            var byProject: [String: [ThreadShell]] = [:]
            for thread in machineThreads {
                if byProject[thread.projectId] == nil { projectOrder.append(thread.projectId) }
                byProject[thread.projectId, default: []].append(thread)
            }
            let groups = projectOrder.compactMap { projectID
                -> (project: ProjectShell, threads: [ThreadShell])? in
                guard let threads = byProject[projectID] else { return nil }
                let project = projects.first { $0.id == projectID }
                    ?? ProjectShell(id: projectID, title: "Project")
                return (project, threads)
            }
            let label = snapshotsByEnvironment[environmentID]?.descriptor?.label
                ?? snapshotsByEnvironment[environmentID]?.profile.label
                ?? environmentID.rawValue
            return MachineThreadGroup(
                environmentID: environmentID,
                label: label,
                source: snapshotsByEnvironment[environmentID]?.profile.source ?? .local,
                projects: groups
            )
        }
    }

    var elapsedLabel: String? {
        focusedThread.flatMap { elapsedLabel(for: $0) }
    }

    func elapsedLabel(for thread: ThreadShell) -> String? {
        guard let start = turnStart(of: thread) else { return nil }
        // A finished turn's duration is fixed; only a live one counts up.
        let end = thread.latestRunCompletedAt.flatMap(ISO8601Parsing.date(from:)) ?? clock
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        let m = seconds / 60
        let s = seconds % 60
        if m >= 60 {
            return String(format: "%d:%02d:%02d", m / 60, m % 60, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - Machine + model + timing detail

    /// Which provider is driving the focused thread, for the brand logo.
    var providerBrand: ProviderBrand {
        guard let focusedThread else { return .unknown }
        return providerBrand(for: focusedThread)
    }

    func providerBrand(for thread: ThreadShell) -> ProviderBrand {
        ProviderBrand.resolve(
            instanceId: thread.modelSelection.instanceId,
            providerName: thread.modelSelection.provider
        )
    }

    var modelLabel: String? {
        focusedThread.flatMap { modelLabel(for: $0) }
    }

    func modelLabel(for thread: ThreadShell) -> String? {
        thread.modelSelection.model.nilIfBlank
    }

    /// Machine the work is happening on, as reported by the server environment.
    var machineLabel: String? {
        guard let id = focusedScopedThread?.environmentID else {
            return environment?.label?.nilIfBlank
        }
        return snapshotsByEnvironment[id]?.descriptor?.label?.nilIfBlank
            ?? snapshotsByEnvironment[id]?.profile.label.nilIfBlank
    }

    var platformLabel: String? {
        environment?.platform?.displayName
    }

    var serverVersionLabel: String? {
        environment?.serverVersion?.nilIfBlank
    }

    /// Branch or worktree the agent is editing.
    var workspaceLabel: String? {
        if let branch = focusedThread?.branch?.nilIfBlank { return branch }
        guard let path = focusedThread?.worktreePath?.nilIfBlank else { return nil }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func turnStart(of thread: ThreadShell) -> Date? {
        guard let raw = thread.activityRunStartedAt ?? thread.latestRunStartedAt ?? thread.latestRunRequestedAt
        else { return nil }
        return ISO8601Parsing.date(from: raw)
    }

    private var turnStart: Date? {
        focusedThread.flatMap { turnStart(of: $0) }
    }

    /// Wall-clock time the current turn began, e.g. "18:12".
    var startedAtLabel: String? {
        turnStart?.formatted(date: .omitted, time: .shortened)
    }

    /// One-line answer to "what is it doing and for how long".
    var workingSinceLabel: String? {
        guard let startedAtLabel else { return nil }
        guard let phase = focusedPhase else { return "Last active \(startedAtLabel)" }
        let duration = elapsedLabel.map { " · \($0)" } ?? ""
        switch phase {
        case .running, .starting:
            return "Working since \(startedAtLabel)\(duration)"
        case .waitingForApproval, .waitingForInput:
            return "Waiting since \(startedAtLabel)\(duration)"
        case .failed:
            return "Failed after \(elapsedLabel ?? "—")"
        case .completed:
            return "Finished at \(startedAtLabel)\(duration)"
        case .stale:
            return "Idle since \(startedAtLabel)"
        }
    }

    func bootstrap() {
        Task { await start() }
    }

    func start() async {
        await connectLocal()
        await restoreRemoteMachines()
    }

    private func connectLocal() async {
        let localEndpoint = ServerDiscovery.resolveEndpoint()
        self.endpoint = localEndpoint
        let localDescriptor: EnvironmentDescriptor
        do {
            localDescriptor = try await ServerDiscovery.descriptor(at: localEndpoint)
        } catch {
            onboardingMessage = "Start T3 Code and reconnect. \(error.localizedDescription)"
            connectionState = .disconnected
            return
        }
        let localID = EnvironmentID(localDescriptor.environmentId)
        environment = localDescriptor
        localEnvironmentID = localID
        var token = KeychainStore.loadToken()

        if token == nil {
            do {
                let minted = try await TokenMinting.mintToken()
                try KeychainStore.saveToken(minted)
                token = minted
            } catch {
                onboardingMessage =
                    "Could not mint a token automatically.\n\nRun:\n  \(TokenMinting.command)\n\nand paste it here.\n\n\(error.localizedDescription)"
                connectionState = .unauthorized
                return
            }
        }

        guard let token else { return }

        do {
            _ = try await TokenMinting.verifyToken(token: token, endpoint: localEndpoint)
        } catch {
            onboardingMessage =
                "Saved token was rejected. Paste a fresh token from:\n  \(TokenMinting.command)\n\n\(error.localizedDescription)"
            connectionState = .unauthorized
            return
        }

        onboardingMessage = nil
        coordinator.register(
            profile: EnvironmentProfile(
                environmentID: localID,
                label: localDescriptor.label?.nilIfBlank ?? "This Mac",
                directEndpoint: localEndpoint,
                source: .local
            ),
            descriptor: localDescriptor,
            endpoint: localEndpoint,
            authorizer: BearerHTTPAuthorizer(token: token)
        )
        connectionState = .connecting
        startMergeWatch()
    }

    private func restoreRemoteMachines() async {
        guard !remoteRestoreInFlight else { return }
        remoteRestoreInFlight = true
        defer { remoteRestoreInFlight = false }

        let profiles = profileStore.load().filter { $0.environmentID != localEnvironmentID }
        guard !profiles.isEmpty else { return }
        for profile in profiles where !profile.enabled {
            installPlaceholder(profile: profile, state: .offline("Disabled"))
        }
        let document: RemoteCredentialDocument
        do {
            document = try remoteVault.loadWithoutPrompt()
            remoteVaultLocked = false
        } catch RemoteCredentialVaultError.locked {
            remoteVaultLocked = true
            for profile in profiles where profile.enabled {
                installPlaceholder(profile: profile, state: .credentialLocked)
            }
            return
        } catch {
            remoteOperationMessage = error.localizedDescription
            return
        }
        do {
            let signer = try DPoPSigner(privateKeyRawRepresentation: document.dpopPrivateKey)
            dpopSigner = signer
            if document.dpopPrivateKey == nil {
                let raw = await signer.privateKeyRawRepresentation
                try remoteVault.update { $0.dpopPrivateKey = raw }
            }
        } catch {
            remoteOperationMessage = error.localizedDescription
            return
        }
        guard let signer = dpopSigner else { return }
        let results = await withTaskGroup(
            of: RemoteRestoreResult.self,
            returning: [RemoteRestoreResult].self
        ) { group in
            for profile in profiles where profile.enabled && profile.source == .direct {
                let id = profile.environmentID
                guard let endpoint = profile.directEndpoint,
                      let credential = document.environmentCredentials[id.rawValue]
                else {
                    installPlaceholder(profile: profile, state: .needsPairing)
                    continue
                }
                let authorizer = remoteAuthorizers[id] ?? PairedHTTPAuthorizer(
                    profile: profile, credential: credential, signer: signer, vault: remoteVault
                )
                remoteAuthorizers[id] = authorizer
                group.addTask {
                    let descriptor = try? await T3HTTPClient(
                        endpoint: endpoint,
                        authorizer: NoHTTPAuthorizer()
                    ).fetchEnvironment()
                    return RemoteRestoreResult(
                        profile: profile, endpoint: endpoint, authorizer: authorizer, descriptor: descriptor
                    )
                }
            }

            var resolved: [RemoteRestoreResult] = []
            for await result in group {
                resolved.append(result)
            }
            return resolved
        }

        let currentProfiles = profileStore.load()
        for result in results {
            let profile = result.profile
            guard currentProfiles.contains(profile),
                  remoteAuthorizers[profile.environmentID] === result.authorizer else { continue }
            guard let descriptor = result.descriptor else {
                installPlaceholder(profile: profile, state: .offline(nil))
                continue
            }
            guard descriptor.orchestrationProtocolVersion == 2 else {
                installPlaceholder(
                    profile: profile,
                    state: .incompatible(RemotePairingError.incompatibleProtocol.localizedDescription)
                )
                continue
            }
            guard descriptor.environmentId == profile.environmentID.rawValue else {
                installPlaceholder(profile: profile, state: .incompatible("The endpoint reports a different environment."))
                continue
            }
            coordinator.register(
                profile: profile, descriptor: descriptor, endpoint: result.endpoint, authorizer: result.authorizer
            )
        }
    }

    private func installPlaceholder(
        profile: EnvironmentProfile,
        state: EnvironmentConnectionState
    ) {
        coordinator.suspend(profile.environmentID)
        let snapshot = EnvironmentSnapshot(
            profile: profile,
            descriptor: nil,
            connectionState: state,
            shell: nil
        )
        snapshotsByEnvironment[profile.environmentID] = snapshot
        rebuildFlattenedWorld()
    }

    /// Settings the views need. Reading them through the store keeps the panel's
    /// SwiftUI tree from having to be handed a second observable object.
    var settingsValues: SettingsStore.Values { settings.values }

    /// Re-reads settings after the control panel changes one.
    func applySettings() {
        // Rebuilding the watcher forgets which branches were outstanding, so it
        // only happens when the forge setting genuinely flipped.
        if watcherUsesForge != settings.values.askForgeForMerges {
            watcherUsesForge = settings.values.askForgeForMerges
            mergeWatcher = MergeWatcher(forge: watcherUsesForge ? .gh : .disabled)
        }
        startMergeWatch()

        if !settings.values.celebrateMilestones {
            dismissCelebration()
        }
        recomputePresentation(userInitiated: true)
    }

    /// Merges are a human action minutes or hours after a turn ends, so this
    /// polls slowly and independently of the agent's own activity.
    private func startMergeWatch() {
        mergeTimer?.invalidate()
        mergeTimer = nil
        guard settings.values.watchMerges else { return }
        mergeTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.checkForMerges()
            }
        }
        Task { await checkForMerges() }
    }

    func submitManualToken(_ raw: String) {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        Task {
            let endpoint = ServerDiscovery.resolveEndpoint()
            do {
                _ = try await ServerDiscovery.descriptor(at: endpoint)
                _ = try await TokenMinting.verifyToken(token: token, endpoint: endpoint)
                try KeychainStore.saveToken(token)
                onboardingMessage = nil
                await start()
            } catch {
                onboardingMessage = "Token rejected: \(error.localizedDescription)"
            }
        }
    }

    var remoteMachines: [EnvironmentSnapshot] {
        machines.filter { $0.profile.source != .local }
    }

    func pairRemoteMachine(
        pairingURL: String?,
        host: String?,
        code: String?,
        allowsInsecureHTTP: Bool
    ) async throws {
        isRemoteOperationRunning = true
        remoteOperationMessage = nil
        defer { isRemoteOperationRunning = false }
        let target: RemotePairingTarget
        if let pairingURL = pairingURL?.nilIfBlank {
            target = try RemotePairingTarget(pairingURL: pairingURL)
        } else {
            target = try RemotePairingTarget(
                host: host ?? "",
                pairingCode: code ?? ""
            )
        }
        let signer = try await ensureDPoPSigner()
        let result = try await RemotePairingClient(signer: signer).pair(
            target: target,
            allowsInsecureHTTP: allowsInsecureHTTP
        )
        try profileStore.upsert(result.profile)
        try remoteVault.update {
            $0.environmentCredentials[result.profile.environmentID.rawValue] = result.credential
        }
        snapshotsByEnvironment.removeValue(forKey: result.profile.environmentID)
        let authorizer = PairedHTTPAuthorizer(
            profile: result.profile, credential: result.credential, signer: signer, vault: remoteVault
        )
        remoteAuthorizers[result.profile.environmentID] = authorizer
        coordinator.register(
            profile: result.profile,
            descriptor: result.descriptor,
            endpoint: target.endpoint,
            authorizer: authorizer
        )
    }

    func setMachineEnabled(_ environmentID: EnvironmentID, enabled: Bool) {
        guard var profile = profileStore.load()
            .first(where: { $0.environmentID == environmentID })
        else {
            return
        }
        profile.enabled = enabled
        do {
            try profileStore.upsert(profile)
            if enabled {
                Task { await restoreRemoteMachines() }
            } else {
                installPlaceholder(profile: profile, state: .offline("Disabled"))
            }
        } catch {
            remoteOperationMessage = error.localizedDescription
        }
    }

    func reconnectMachine(_ environmentID: EnvironmentID) {
        if snapshotsByEnvironment[environmentID]?.descriptor == nil {
            Task { await restoreRemoteMachines() }
        } else {
            coordinator.reconnect(environmentID)
        }
    }

    func removeMachine(_ environmentID: EnvironmentID) {
        do {
            try profileStore.remove(environmentID)
            try remoteVault.removeEnvironment(environmentID)
            remoteAuthorizers.removeValue(forKey: environmentID)
            coordinator.remove(environmentID)
            snapshotsByEnvironment.removeValue(forKey: environmentID)
            rebuildFlattenedWorld()
        } catch {
            remoteOperationMessage = error.localizedDescription
        }
    }

    func unlockRemoteCredentials() async {
        guard !isRemoteOperationRunning else { return }
        isRemoteOperationRunning = true
        defer { isRemoteOperationRunning = false }
        do {
            _ = try remoteVault.unlock()
            remoteVaultLocked = false
            await restoreRemoteMachines()
        } catch {
            remoteOperationMessage = error.localizedDescription
        }
    }

    func handleConnectivityAvailable() {
        if connectionState == .unauthorized || connectionState == .disconnected || needsOnboarding {
            bootstrap()
        } else {
            handleConnectivityRestored()
        }
    }

    func handleConnectivityRestored() {
        coordinator.reconnect()
    }

    private func ensureDPoPSigner() async throws -> DPoPSigner {
        if let dpopSigner { return dpopSigner }
        let document = try remoteVault.loadWithoutPrompt()
        let signer = try DPoPSigner(privateKeyRawRepresentation: document.dpopPrivateKey)
        dpopSigner = signer
        if document.dpopPrivateKey == nil {
            let raw = await signer.privateKeyRawRepresentation
            try remoteVault.update { $0.dpopPrivateKey = raw }
        }
        return signer
    }

    func setHovering(_ hovering: Bool) {
        isHovering = hovering
        recomputePresentation(userInitiated: true)
    }

    func selectThread(_ id: String) {
        guard id != focusedThreadId else { return }
        // A pretend agent has no detail stream to swap to, so the demo hands over
        // the card's plan and activity itself.
        if isDemoRunning {
            focusedThreadId = id
            demoFocusHandler?(id)
            recomputePresentation(userInitiated: true)
            return
        }
        replaceFocusedThread(with: id)
        recomputePresentation(userInitiated: true)
    }

    func expand() {
        presentation = .expanded
        coordinator.setExpanded(true)
        syncClock()
    }

    func collapseIfIdle() {
        if presentation == .attention { return }
        if isHovering { return }
        recomputePresentation(userInitiated: false)
    }

    func respondToApproval(_ approval: PendingApproval, decision: ApprovalDecision) {
        if isDemoRunning {
            pendingApprovals.removeAll { $0.requestId == approval.requestId }
            finishDemoPrompt()
            return
        }
        guard let scoped = focusedScopedThread else { return }
        let command = DispatchCommand.approvalRespond(
            commandId: UUID().uuidString,
            threadId: scoped.threadID,
            requestId: approval.requestId,
            decision: decision
        )
        dispatch(command, to: scoped)
    }

    func respondToUserInput(_ input: PendingUserInput, answers: [String: JSONValue]) {
        if isDemoRunning {
            pendingUserInputs.removeAll { $0.requestId == input.requestId }
            finishDemoPrompt()
            return
        }
        guard let scoped = focusedScopedThread else { return }
        let command = DispatchCommand.userInputRespond(
            commandId: UUID().uuidString,
            threadId: scoped.threadID,
            requestId: input.requestId,
            answers: answers
        )
        dispatch(command, to: scoped)
    }

    func interruptTurn() {
        guard !isDemoRunning, let runId = focusedThread?.activeRunId,
              let scoped = focusedScopedThread else { return }
        dispatch(.interrupt(commandId: UUID().uuidString, threadId: scoped.threadID, runId: runId), to: scoped)
    }

    private func dispatch(_ command: DispatchCommand, to scoped: ScopedThreadID) {
        actionError = nil
        Task {
            do {
                try await coordinator.dispatch(command, to: scoped.environmentID)
            } catch {
                guard focusedScopedThread == scoped else { return }
                actionError = "Action failed. Check the thread or try again."
            }
        }
    }

    // MARK: - Private

    private func observeCoordinator() {
        coordinatorTask?.cancel()
        coordinatorTask = Task { [weak self] in
            guard let self else { return }
            for await event in coordinator.events {
                await self.applyEnvironmentEvent(event)
            }
        }
    }

    func applyEnvironmentEvent(_ event: EnvironmentEvent) async {
        switch event {
        case let .snapshot(snapshot):
            snapshotsByEnvironment[snapshot.profile.environmentID] = snapshot
            if snapshot.profile.source == .local {
                connectionState = legacyConnectionState(snapshot.connectionState)
                if snapshot.connectionState == .unauthorized {
                    onboardingMessage = "Session expired. Paste a new bearer token."
                } else if snapshot.connectionState == .connected {
                    onboardingMessage = nil
                }
            }
            rebuildFlattenedWorld()
            await applyCombinedShell(changedEnvironment: snapshot.profile.environmentID)
        case let .detail(scoped, detail):
            applyScopedDetail(detail, scoped: scoped)
        case let .removed(environmentID):
            snapshotsByEnvironment.removeValue(forKey: environmentID)
            rebuildFlattenedWorld()
            await applyCombinedShell(changedEnvironment: environmentID)
        }
    }

    private func applyCombinedShell(changedEnvironment: EnvironmentID) async {
        // The welcome tour owns the panel while it runs.
        guard !isDemoRunning else { return }

        // Everything already finished when the notch started counts as seen,
        // otherwise the first snapshot would pin every historical thread.
        // A connecting snapshot has no shell yet. Waiting for the first real
        // shell prevents a remote machine's historical completions from being
        // mistaken for brand-new Done notifications on the following event.
        if !reviewBaselines.contains(changedEnvironment),
           snapshotsByEnvironment[changedEnvironment]?.shell != nil
        {
            reviewBaselines.insert(changedEnvironment)
            for thread in threads
                where environmentID(for: thread) == changedEnvironment
                    && resolveThreadAwarenessPhase(thread) == .completed
            {
                reviewStore.insert(thread)
            }
        }

        let attentionThreads = threads.filter {
            $0.hasPendingApprovals || $0.hasPendingUserInput
        }
        let attentionKeys = Set(
            attentionThreads.map { thread in
                "\(thread.id):\(thread.pendingRuntimeRequest?.id ?? "background")"
            }
        )
        let newAttention = !attentionKeys.isSubset(of: previousAttentionKeys)
            && !attentionKeys.isEmpty
        previousAttentionKeys = attentionKeys

        let activeIds = activeThreads.map(\.id)
        let preferredFocus = preferredFocusedThreadId(
            current: focusedThreadId,
            activeThreadIds: activeIds
        )
        replaceFocusedThread(with: preferredFocus)

        recomputePresentation(forceAttention: newAttention)

        if newAttention {
            playAttentionSound()
            if let first = attentionThreads.first {
                replaceFocusedThread(with: first.id)
            }
        }
    }

    /// Switches the card and its detail stream as one operation. Shell snapshots
    /// can leave completed threads in history with no awareness phase; retaining
    /// one as the focused card made the notch say Idle while another agent ran.
    private func replaceFocusedThread(with threadId: String?) {
        guard let threadId else {
            focusedThreadId = nil
            coordinator.setFocusedThread(nil)
            clearFocusedDetail()
            syncFocusedEnvironment()
            return
        }

        guard threadId != focusedThreadId else {
            coordinator.setFocusedThread(scopedThreads[threadId])
            return
        }

        focusedThreadId = threadId
        // Detail arrives a poll later; drop the old thread's data so the card
        // never shows another agent's questions, plan, activity, or context.
        clearFocusedDetail()
        syncFocusedEnvironment()
        coordinator.setFocusedThread(scopedThreads[threadId])
    }

    private func clearFocusedDetail() {
        actionError = nil
        pendingApprovals = []
        pendingUserInputs = []
        plan = nil
        taskCompletionTicks = [:]
        contextWindow = nil
        recentActivity = []
    }

    private func rebuildFlattenedWorld() {
        var nextProjects: [ProjectShell] = []
        var nextThreads: [ThreadShell] = []
        var nextScopedThreads: [String: ScopedThreadID] = [:]
        var nextScopedProjects: [String: ScopedProjectID] = [:]

        let ordered = snapshotsByEnvironment.values.sorted {
            let left = sourcePriority($0.profile.source)
            let right = sourcePriority($1.profile.source)
            if left != right { return left < right }
            return $0.profile.label.localizedStandardCompare($1.profile.label) == .orderedAscending
        }
        for snapshot in ordered {
            guard snapshot.profile.enabled,
                  snapshot.connectionState == .connected,
                  let shell = snapshot.shell
            else {
                continue
            }
            let environmentID = snapshot.profile.environmentID
            for rawProject in shell.projects {
                let scoped = ScopedProjectID(
                    environmentID: environmentID,
                    projectID: rawProject.id
                )
                var project = rawProject
                project.id = scoped.storageKey
                nextScopedProjects[project.id] = scoped
                nextProjects.append(project)
            }
            for rawThread in shell.threads where rawThread.archivedAt == nil && rawThread.deletedAt == nil {
                let scoped = ScopedThreadID(
                    environmentID: environmentID,
                    threadID: rawThread.id
                )
                let project = ScopedProjectID(
                    environmentID: environmentID,
                    projectID: rawThread.projectId
                )
                var thread = rawThread
                thread.id = scoped.storageKey
                thread.projectId = project.storageKey
                nextScopedThreads[thread.id] = scoped
                nextThreads.append(thread)
            }
        }
        projects = nextProjects
        threads = nextThreads
        scopedThreads = nextScopedThreads
        scopedProjects = nextScopedProjects
        machines = ordered
        syncFocusedEnvironment()
    }

    private func syncFocusedEnvironment() {
        if let environmentID = focusedThreadId.flatMap({ scopedThreads[$0]?.environmentID }) {
            environment = snapshotsByEnvironment[environmentID]?.descriptor
        } else if let localEnvironmentID {
            environment = snapshotsByEnvironment[localEnvironmentID]?.descriptor
        }
    }

    private func legacyConnectionState(
        _ state: EnvironmentConnectionState
    ) -> ConnectionState {
        switch state {
        case .connecting: .connecting
        case .connected: .connected
        case .offline, .credentialLocked, .incompatible: .disconnected
        case .unauthorized, .needsPairing: .unauthorized
        }
    }

    private func sourcePriority(_ source: EnvironmentSource) -> Int {
        switch source {
        case .local: 0
        case .direct: 1
        }
    }

    private func applyScopedDetail(
        _ snapshot: ThreadDetailSnapshot,
        scoped: ScopedThreadID
    ) {
        guard !isDemoRunning, scoped == focusedScopedThread,
              snapshot.projection.thread.id == scoped.threadID else { return }
        let projection = snapshot.projection
        pendingApprovals = projection.approvals
        pendingUserInputs = projection.userInputs
        let previousPlan = plan
        plan = projection.plan
        noteFinishedTasks(from: previousPlan, to: plan)
        contextWindow = projection.contextWindow
        let root = projection.thread.worktreePath?.nilIfEmpty
            ?? projects.first { $0.id == focusedThread?.projectId }?.workspaceRoot
        recentActivity = projection.recentActivity(limit: settings.values.activityRows, relativeTo: root)
        recomputePresentation(userInitiated: false)
    }

    // MARK: - Milestones

    /// Bumps the tick for steps that just flipped to completed, so the task list
    /// animates a finish once instead of on every poll.
    private func noteFinishedTasks(from previous: ActivePlanState?, to current: ActivePlanState?) {
        guard let current else { return }
        // A plan arriving for the first time is not a burst of completions —
        // opening the panel on finished work should sit still.
        guard let previous else { return }

        let wasCompleted = Set(
            previous.steps.filter { $0.status == .completed }.map(\.step)
        )
        let finished = current.steps
            .filter { $0.status == .completed && !wasCompleted.contains($0.step) }
            .map(\.step)
        guard !finished.isEmpty else { return }

        for step in finished {
            taskCompletionTicks[step, default: 0] += 1
        }

        if current.steps.allSatisfy({ $0.status == .completed }) {
            celebrate(.tasksComplete(count: current.steps.count))
        }
    }

    /// Branches worth watching: anything with a branch and a repo to look in.
    /// Finished threads stay on the list because a merge usually happens after
    /// the agent has stopped.
    private func mergeTargets() -> [MergeWatcher.Target] {
        threads
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(12)
            .compactMap { thread in
                guard environmentID(for: thread) == localEnvironmentID else { return nil }
                guard let branch = thread.branch?.nilIfBlank else { return nil }
                // The project checkout is preferred over the worktree here: refs
                // are shared, so one root per project keeps the git calls down.
                let root = projects.first { $0.id == thread.projectId }?
                    .workspaceRoot?.nilIfBlank ?? thread.worktreePath?.nilIfBlank
                guard let root else { return nil }
                let merge = thread.pullRequests?.compactMap(\.snapshot).compactMap { snapshot -> MergeWatcher.MergedPullRequest? in
                    guard snapshot.headBranch == branch, snapshot.state == "merged",
                          let mergedAt = snapshot.mergedAt.flatMap(ISO8601Parsing.date(from:))
                    else { return nil }
                    return MergeWatcher.MergedPullRequest(baseBranch: snapshot.baseBranch, mergedAt: mergedAt)
                }.max { $0.mergedAt < $1.mergedAt }
                return MergeWatcher.Target(
                    threadId: thread.id,
                    branch: branch,
                    repositoryRoot: root,
                    merge: merge
                )
            }
    }

    private func checkForMerges() async {
        // A forge round-trip can outlast the poll interval; overlapping checks
        // would only queue up behind each other on the watcher.
        guard !isCheckingMerges else { return }
        isCheckingMerges = true
        defer { isCheckingMerges = false }

        // Branches stay watched inside MergeWatcher after their thread stops
        // being listed, so an empty target list is still worth a poll.
        for merged in await mergeWatcher.newlyMerged(among: mergeTargets()) {
            celebrate(.branchMerged(branch: merged.branch, into: merged.baseBranch))
        }
    }

    func dismissCelebration() {
        celebrationTask?.cancel()
        celebrationTask = nil
        milestoneQueue = []
        celebration = nil
    }

    /// Shows a milestone banner, queueing behind one already on screen so a batch
    /// of merges each get their moment instead of the last one winning.
    func celebrate(_ milestone: Milestone) {
        guard settings.values.celebrateMilestones else { return }
        guard celebration == nil else {
            guard milestoneQueue.count < 4 else { return }
            milestoneQueue.append(milestone)
            return
        }
        show(milestone)
    }

    /// The token makes repeats of the same milestone re-trigger the animation
    /// instead of being swallowed as "no change".
    private func show(_ milestone: Milestone) {
        celebrationToken += 1
        celebration = Celebration(id: celebrationToken, milestone: milestone)
        celebrationTask?.cancel()
        let token = celebrationToken
        // Milestones land when the panel is idle in the notch, so open it —
        // otherwise the one moment worth seeing happens off-screen.
        presentation = .expanded
        coordinator.setExpanded(true)
        syncClock()
        celebrationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(milestone.duration))
            guard let self, self.celebrationToken == token else { return }
            self.celebration = nil
            guard !self.milestoneQueue.isEmpty else {
                self.recomputePresentation(userInitiated: false)
                return
            }
            // A beat of empty panel, so the next banner reads as a new event.
            try? await Task.sleep(for: .milliseconds(280))
            guard self.celebrationToken == token else { return }
            self.show(self.milestoneQueue.removeFirst())
        }
    }

    private func recomputePresentation(forceAttention: Bool = false, userInitiated: Bool = false) {
        updatePresentation(forceAttention: forceAttention, userInitiated: userInitiated)
        syncClock()
    }

    /// Ticks the elapsed clocks while something visible is still running. A
    /// hidden panel or an all-finished deck has nothing to count.
    private func syncClock() {
        let needsClock = presentation != .hidden
            && activeThreads.contains { thread in
                // A thread that has never taken a turn has no clock to run.
                return thread.latestRunId != nil && thread.latestRunCompletedAt == nil
            }
        guard needsClock else {
            clockTimer?.invalidate()
            clockTimer = nil
            return
        }
        guard clockTimer == nil else { return }
        clockTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clock = Date()
            }
        }
    }

    private func updatePresentation(forceAttention: Bool, userInitiated: Bool) {
        // A celebration holds the panel open for its few seconds, even once every
        // thread has gone quiet. Hover is deliberately ignored here: the moment a
        // turn lands or a branch merges is exactly when nobody is hovering.
        if celebration != nil {
            presentation = .expanded
            coordinator.setExpanded(true)
            return
        }

        let active = activeThreads
        let needsAttention = active.contains {
            $0.hasPendingApprovals || $0.hasPendingUserInput
        }

        let mayExpandForAttention = settings.values.expandOnAttention
        if mayExpandForAttention,
            forceAttention || (needsAttention && presentation != .expanded && !userInitiated)
        {
            presentation = .attention
            coordinator.setExpanded(true)
            return
        }

        if isHovering {
            presentation = active.isEmpty && walkthrough == nil ? .pill : .expanded
            coordinator.setExpanded(presentation == .expanded)
            return
        }

        // The quick start outranks an idle notch but not a waiting agent: it opens
        // the panel while a step is being read, and otherwise keeps the pill on
        // screen so the walkthrough is pointing at something.
        if let walkthrough {
            presentation = walkthrough.wantsPanel ? .expanded : .pill
            coordinator.setExpanded(presentation == .expanded)
            return
        }

        if presentation == .attention, needsAttention {
            return
        }

        if active.isEmpty {
            presentation = .hidden
            coordinator.setExpanded(false)
            return
        }

        if presentation == .expanded, userInitiated {
            return
        }

        presentation = .pill
        coordinator.setExpanded(false)
    }

    func playAttentionSound() {
        guard settings.values.soundOnAttention else { return }
        if attentionSound == nil {
            attentionSound = NSSound(named: "Tink")
        }
        attentionSound?.stop()
        attentionSound?.play()
    }

    private func priority(_ phase: AgentAwarenessPhase) -> Int {
        switch phase {
        case .waitingForApproval: return 50
        case .waitingForInput: return 40
        case .failed: return 30
        case .running: return 20
        case .starting: return 10
        case .completed: return 5
        case .stale: return 0
        }
    }
}

/// Remembers which finished turns have been reviewed, so relaunching the notch
/// does not resurrect results the user already dealt with.
final class ReviewedCompletionStore {
    private let key = "reviewedCompletionKeys"
    private let limit = 400
    private let defaults: UserDefaults
    private var keys: [String]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        keys = defaults.stringArray(forKey: key) ?? []
    }

    /// Identifies one completion, so a fresh run after a review surfaces again
    /// while a mere `updatedAt` bump does not. Keyed on the turn id rather than
    /// `completedAt`, whose second granularity can collide across turns.
    private func completionKey(for thread: ThreadShell) -> String {
        let marker = thread.latestRunId ?? thread.latestRunCompletedAt ?? "idle"
        return "\(thread.id):\(marker)"
    }

    func contains(_ thread: ThreadShell) -> Bool {
        let completionKey = completionKey(for: thread)
        if resolveThreadAwarenessPhase(thread) == .failed {
            return defaults.string(forKey: "reviewedFailure.\(thread.id)") == completionKey
        }
        return keys.contains(completionKey)
    }

    func insert(_ thread: ThreadShell) {
        let completionKey = completionKey(for: thread)
        let failureKey = "reviewedFailure.\(thread.id)"
        switch resolveThreadAwarenessPhase(thread) {
        case .failed:
            defaults.set(completionKey, forKey: failureKey)
            return
        case .completed:
            if defaults.object(forKey: failureKey) != nil {
                defaults.removeObject(forKey: failureKey)
            }
        default: return
        }
        guard !keys.contains(completionKey) else { return }
        keys.append(completionKey)
        if keys.count > limit {
            keys.removeFirst(keys.count - limit)
        }
        defaults.set(keys, forKey: key)
    }
}

extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum ISO8601Parsing {
    static func date(from string: String) -> Date? {
        if let date = try? Date(string, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) {
            return date
        }
        return try? Date(string, strategy: .iso8601)
    }

    static func nowString() -> String {
        Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
    }
}
