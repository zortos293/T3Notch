import Foundation

// MARK: - Awareness phase

public enum AgentAwarenessPhase: String, Sendable, Equatable, CaseIterable {
    case starting
    case running
    case waitingForApproval = "waiting_for_approval"
    case waitingForInput = "waiting_for_input"
    case completed
    case failed
    case stale
}

public func resolveThreadAwarenessPhase(_ thread: ThreadShell) -> AgentAwarenessPhase? {
    if thread.hasPendingApprovals {
        return .waitingForApproval
    }
    if thread.hasPendingUserInput {
        return .waitingForInput
    }
    switch thread.activityRunStatus ?? thread.status {
    case "preparing", "starting": return .starting
    case "running", "waiting": return .running
    case "failed": return .failed
    case "completed":
        let working = thread.pendingBackgroundTasks?.contains {
            $0.awaited == true || $0.kind == "subagent" || $0.kind == "background_task"
                || (thread.latestRunBackgroundWake == true && $0.kind == "monitor"
                    && !$0.taskId.hasPrefix("pull-request-watch:"))
        }
        return working == true ? .running : .completed
    case "interrupted" where thread.latestRunCompletedAt != nil: return .completed
    case "idle" where thread.settledAt != nil: return .completed
    default: return nil
    }
}

/// Keep the current card only while it remains active. Otherwise move to the
/// highest-priority active card, or clear focus when no work remains.
public func preferredFocusedThreadId(
    current: String?,
    activeThreadIds: [String]
) -> String? {
    if let current, activeThreadIds.contains(current) {
        return current
    }
    return activeThreadIds.first
}

public func headline(for phase: AgentAwarenessPhase) -> String {
    switch phase {
    case .starting: return "Starting"
    case .running: return "Working"
    case .waitingForApproval: return "Needs approval"
    case .waitingForInput: return "Needs input"
    case .completed: return "Done"
    case .failed: return "Failed"
    case .stale: return "Stale"
    }
}

// MARK: - Pending approvals / user input

public struct ApprovalOption: Decodable, Sendable, Equatable {
    public let label: String
    public let decision: ApprovalDecision
    public let warning: String?
}

public struct PendingApproval: Sendable, Equatable, Identifiable {
    public var id: String { requestId }
    public var requestId: String
    public var requestKind: String
    public var createdAt: String
    public var detail: String?
    public var options: [ApprovalOption]?

    public init(requestId: String, requestKind: String, createdAt: String, detail: String? = nil) {
        self.requestId = requestId
        self.requestKind = requestKind
        self.createdAt = createdAt
        self.detail = detail
    }
}

public struct UserInputOption: Decodable, Sendable, Equatable, Identifiable {
    public var id: String { label }
    public var label: String
    public var description: String
    public var value: String?

    public init(label: String, description: String) {
        self.label = label
        self.description = description
    }
}

public struct UserInputQuestion: Decodable, Sendable, Equatable, Identifiable {
    public var id: String
    public var header: String
    public var question: String
    public var options: [UserInputOption]
    public var multiSelect: Bool?

    public init(
        id: String,
        header: String,
        question: String,
        options: [UserInputOption],
        multiSelect: Bool = false
    ) {
        self.id = id
        self.header = header
        self.question = question
        self.options = options
        self.multiSelect = multiSelect
    }
}

public struct PendingUserInput: Sendable, Equatable, Identifiable {
    public var id: String { requestId }
    public var requestId: String
    public var createdAt: String
    public var questions: [UserInputQuestion]

    public init(requestId: String, createdAt: String, questions: [UserInputQuestion]) {
        self.requestId = requestId
        self.createdAt = createdAt
        self.questions = questions
    }
}

public enum PlanStepStatus: String, Sendable, Equatable {
    case pending
    case inProgress
    case completed
}

public struct PlanStep: Sendable, Equatable, Identifiable {
    public var id: String { step }
    public var step: String
    public var status: PlanStepStatus

    public init(step: String, status: PlanStepStatus) {
        self.step = step
        self.status = status
    }
}

public struct ActivePlanState: Sendable, Equatable {
    public var explanation: String?
    public var steps: [PlanStep]
    public var updatedAt: String

    public init(explanation: String? = nil, steps: [PlanStep], updatedAt: String) {
        self.explanation = explanation
        self.steps = steps
        self.updatedAt = updatedAt
    }
}

public struct ContextWindowSnapshot: Sendable, Equatable {
    public var usedTokens: Double
    public var maxTokens: Double?
    public var usedPercentage: Double?
    public var toolUses: Double?
    public var durationMs: Double?
    public var updatedAt: String

    public init(
        usedTokens: Double,
        maxTokens: Double? = nil,
        usedPercentage: Double? = nil,
        toolUses: Double? = nil,
        durationMs: Double? = nil,
        updatedAt: String
    ) {
        self.usedTokens = usedTokens
        self.maxTokens = maxTokens
        self.usedPercentage = usedPercentage
        self.toolUses = toolUses
        self.durationMs = durationMs
        self.updatedAt = updatedAt
    }
}

public enum ActivityEventKind: Sendable, Equatable {
    case command
    case fileChange
    case search
    case tool
    case image
    case other
}

/// One thing the agent did: a command it ran, a file it changed, a search it made.
public struct ActivityEvent: Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: ActivityEventKind
    public var label: String
    /// What it acted on: the command line, or the path(s) touched.
    public var detail: String?
    public var isRunning: Bool
    public var createdAt: String

    public init(
        id: String,
        kind: ActivityEventKind,
        label: String,
        detail: String? = nil,
        isRunning: Bool,
        createdAt: String
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.detail = detail
        self.isRunning = isRunning
        self.createdAt = createdAt
    }
}

extension ThreadProjection {
    private func pending(_ type: String) -> [(Request, TurnItem)] {
        runtimeRequests.compactMap { request in
            guard request.status == "pending", request.responseCapability.type != "not_resumable",
                  let item = turnItems.last(where: { $0.type == type && $0.requestId == request.id })
            else { return nil }
            return (request, item)
        }
    }

    public var approvals: [PendingApproval] {
        pending("approval_request").compactMap { request, item in
            guard let kind = item.requestKind else { return nil }
            var approval = PendingApproval(
                requestId: request.id, requestKind: kind, createdAt: request.createdAt,
                detail: item.prompt ?? item.reason ?? item.title
            )
            approval.options = item.options
            return approval
        }
    }

    public var userInputs: [PendingUserInput] {
        pending("user_input_request").compactMap { request, item in
            guard let questions = item.questions, !questions.isEmpty,
                  questions.allSatisfy({ !$0.options.isEmpty }) else { return nil }
            return PendingUserInput(requestId: request.id, createdAt: request.createdAt, questions: questions)
        }
    }

    public var plan: ActivePlanState? {
        guard let item = turnItems.filter({ $0.type == "todo_list" }).max(by: { $0.ordinal < $1.ordinal }),
              let steps = item.steps, !steps.isEmpty else { return nil }
        return ActivePlanState(
            explanation: item.explanation,
            steps: steps.map {
                PlanStep(step: $0.text, status: $0.status == "running" ? .inProgress :
                    PlanStepStatus(rawValue: $0.status) ?? .pending)
            },
            updatedAt: item.updatedAt
        )
    }

    public var contextWindow: ContextWindowSnapshot? {
        guard let usage = providerTurns.compactMap(\.tokenUsage).max(by: { $0.updatedAt < $1.updatedAt })
        else { return nil }
        return ContextWindowSnapshot(
            usedTokens: usage.usedTokens, maxTokens: usage.maxTokens,
            usedPercentage: usage.maxTokens.flatMap { $0 > 0 ? usage.usedTokens * 100 / $0 : nil },
            updatedAt: usage.updatedAt
        )
    }

    public func recentActivity(limit: Int = 5, relativeTo root: String? = nil) -> [ActivityEvent] {
        turnItems.sorted { $0.ordinal > $1.ordinal }
            .lazy.compactMap { $0.event(relativeTo: root) }.prefix(limit).reversed()
    }
}

extension TurnItem {
    func event(relativeTo root: String?) -> ActivityEvent? {
        let kind: ActivityEventKind
        let detail: String?
        let label: String
        switch type {
        case "command_execution":
            kind = .command
            detail = input?.stringValue.flatMap(readableCommandDetail)
            label = "Ran command"
        case "file_change":
            kind = .fileChange
            let paths = changes?.map(\.path) ?? []
            detail = (paths.first ?? fileName).map {
                shortenedPath($0, relativeTo: root) + (paths.count > 1 ? " +\(paths.count - 1)" : "")
            }
            label = "File change"
        case "file_search", "web_search":
            kind = .search
            detail = pattern ?? patterns?.first
            label = "Search"
        case "dynamic_tool":
            kind = .tool
            detail = toolName
            label = "Tool"
        default: return nil
        }
        return ActivityEvent(
            id: id, kind: kind, label: title ?? label, detail: detail,
            isRunning: ["pending", "running", "waiting"].contains(status),
            createdAt: startedAt ?? updatedAt
        )
    }
}

/// Strips the shell wrapper agents run everything through, so a row reads
/// `git status --short` instead of `/bin/zsh -lc "git status --short"`.
func readableCommandDetail(_ raw: String) -> String? {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    // Scripts and heredocs arrive with newlines; a row is one line.
    return unwrappedShellCommand(value)
        .split(whereSeparator: \.isWhitespace)
        .joined(separator: " ")
        .nilIfEmpty
}

func unwrappedShellCommand(_ value: String) -> String {
    let parts = value.split(separator: " ", maxSplits: 2).map(String.init)
    guard parts.count == 3 else { return value }
    let shell = parts[0].split(separator: "/").last.map(String.init) ?? parts[0]
    guard ["sh", "bash", "zsh", "dash", "fish", "ksh"].contains(shell) else { return value }
    // -c, -lc, -lic, ...
    let flags = parts[1].dropFirst()
    guard parts[1].hasPrefix("-"), flags.contains("c"), flags.allSatisfy({ "clie".contains($0) })
    else { return value }

    var body = parts[2].trimmingCharacters(in: .whitespaces)
    // The closing quote is often missing: the server truncates long details, so
    // the opening quote is dropped on its own rather than left dangling.
    for quote in ["\"", "'"] where body.hasPrefix(quote) {
        body = String(body.dropFirst())
        if body.hasSuffix(quote) {
            body = String(body.dropLast())
        }
        if quote == "\"" {
            body = body.replacingOccurrences(of: "\\\"", with: "\"")
        }
        break
    }
    return body
}

/// Trims a path to something that fits a notch row: relative to the worktree
/// when it lives there, otherwise its last few components.
func shortenedPath(_ path: String, relativeTo root: String?) -> String {
    if let root, !root.isEmpty {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        if path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count))
        }
    }
    let components = path.split(separator: "/")
    guard components.count > 3 else { return path }
    return components.suffix(3).joined(separator: "/")
}
