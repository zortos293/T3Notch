import Foundation

// MARK: - Shell snapshot

public struct ShellSnapshot: Codable, Sendable, Equatable {
    public var snapshotSequence: Int
    public var projects: [ProjectShell]
    public var threads: [ThreadShell]
}

public struct ProjectShell: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var workspaceRoot: String?
    public var createdAt: String?
    public var updatedAt: String?

    public init(
        id: String,
        title: String,
        workspaceRoot: String? = nil,
        createdAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.id = id
        self.title = title
        self.workspaceRoot = workspaceRoot
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct ModelSelection: Codable, Sendable, Equatable {
    public var instanceId: String?
    public var provider: String?
    public var model: String

    public init(instanceId: String? = nil, provider: String? = nil, model: String) {
        self.instanceId = instanceId
        self.provider = provider
        self.model = model
    }

    public var displayName: String { model }
}

public struct PendingRuntimeRequest: Codable, Sendable, Equatable {
    public let id: String
    public let kind: String

    public init(id: String, kind: String) {
        self.id = id
        self.kind = kind
    }

    var isApproval: Bool {
        ["command", "file-read", "file-change", "mcp-elicitation", "permission"].contains(kind)
    }
}

public struct ThreadShell: Codable, Sendable, Equatable, Identifiable {
    public struct BackgroundTask: Codable, Sendable, Equatable {
        let taskId: String
        let kind: String
        let awaited: Bool?
        let needsUserAction: Bool?
    }

    public struct PullRequest: Codable, Sendable, Equatable {
        public struct Snapshot: Codable, Sendable, Equatable {
            public let headBranch: String
            public let baseBranch: String
            public let state: String
            public let mergedAt: String?
        }
        public let snapshot: Snapshot?
    }

    public var id: String
    public var projectId: String
    public var title: String
    public var modelSelection: ModelSelection
    public var runtimeMode: String?
    public var interactionMode: String?
    public var branch: String?
    public var worktreePath: String?
    public var status: String
    public var latestRunId: String?
    public var activeRunId: String?
    public var latestRunStartedAt: String?
    public var latestRunRequestedAt: String?
    public var latestRunCompletedAt: String?
    public var activityRunStatus: String?
    public var activityRunStartedAt: String?
    public var pendingRuntimeRequest: PendingRuntimeRequest?
    public var pendingBackgroundTasks: [BackgroundTask]?
    public var latestRunBackgroundWake: Bool?
    public var lastVisitedAt: String?
    public var pullRequests: [PullRequest]?
    public var deletedAt: String?
    public var createdAt: String?
    public var updatedAt: String
    public var archivedAt: String?
    public var settledAt: String?

    public var hasPendingApprovals: Bool { pendingRuntimeRequest?.isApproval == true }
    public var hasPendingUserInput: Bool {
        pendingRuntimeRequest?.kind == "user_input"
            || pendingBackgroundTasks?.contains { $0.needsUserAction == true } == true
    }

    public var visitedAfterCompletion: Bool {
        guard let lastVisitedAt, let latestRunCompletedAt else { return false }
        return lastVisitedAt >= latestRunCompletedAt
    }

    public init(
        id: String,
        projectId: String,
        title: String,
        modelSelection: ModelSelection,
        branch: String? = nil,
        worktreePath: String? = nil,
        status: String,
        latestRunId: String? = nil,
        latestRunStartedAt: String? = nil,
        latestRunCompletedAt: String? = nil,
        updatedAt: String,
        settledAt: String? = nil,
        pendingRuntimeRequest: PendingRuntimeRequest? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.title = title
        self.modelSelection = modelSelection
        self.branch = branch
        self.worktreePath = worktreePath
        self.status = status
        self.latestRunId = latestRunId
        self.latestRunStartedAt = latestRunStartedAt
        self.latestRunCompletedAt = latestRunCompletedAt
        self.updatedAt = updatedAt
        self.settledAt = settledAt
        self.pendingRuntimeRequest = pendingRuntimeRequest
    }
}

public struct ThreadDetailSnapshot: Decodable, Sendable, Equatable {
    public let snapshotSequence: Int
    public let projection: ThreadProjection
}

public struct ThreadProjection: Decodable, Sendable, Equatable {
    public struct Thread: Decodable, Sendable, Equatable {
        public let id: String
        public let projectId: String
        public let worktreePath: String?
    }

    struct Request: Decodable, Sendable, Equatable {
        struct Capability: Decodable, Sendable, Equatable {
            let type: String
        }
        let id: String
        let status: String
        let createdAt: String
        let responseCapability: Capability
    }

    struct ProviderTurn: Decodable, Sendable, Equatable {
        struct Usage: Decodable, Sendable, Equatable {
            let usedTokens: Double
            let maxTokens: Double?
            let updatedAt: String
        }
        let tokenUsage: Usage?
    }

    public let thread: Thread
    let runtimeRequests: [Request]
    let turnItems: [TurnItem]
    let providerTurns: [ProviderTurn]
}

struct TurnItem: Decodable, Sendable, Equatable {
    struct Change: Decodable, Sendable, Equatable {
        let path: String
    }
    struct Step: Decodable, Sendable, Equatable {
        let text: String
        let status: String
    }
    let id: String
    let type: String
    let status: String
    let ordinal: Int
    let title: String?
    let startedAt: String?
    let updatedAt: String
    let requestId: String?
    let requestKind: String?
    let prompt: String?
    let reason: String?
    let questions: [UserInputQuestion]?
    let options: [ApprovalOption]?
    let steps: [Step]?
    let explanation: String?
    let input: JSONValue?
    let fileName: String?
    let changes: [Change]?
    let pattern: String?
    let patterns: [String]?
    let toolName: String?
}

// MARK: - Environment descriptor

public struct EnvironmentDescriptor: Codable, Sendable, Equatable {
    public var environmentId: String
    public var label: String?
    public var platform: EnvironmentPlatform?
    public var serverVersion: String?
    public var orchestrationProtocolVersion: Int?
}

public struct EnvironmentPlatform: Codable, Sendable, Equatable {
    public var os: String?
    public var arch: String?

    public init(os: String? = nil, arch: String? = nil) {
        self.os = os
        self.arch = arch
    }

    /// "macOS · arm64" style label for the notch header.
    public var displayName: String? {
        let osLabel: String? = switch os {
        case "darwin": "macOS"
        case "win32": "Windows"
        case "linux": "Linux"
        case let other: other
        }
        return [osLabel, arch].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
            .nilIfEmpty
    }
}

extension String {
    public var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Dispatch

public enum ApprovalDecision: String, Codable, Sendable {
    case accept
    case acceptForSession
    case acceptAlways
    case decline
    case cancel
}

public enum DispatchCommand: Encodable, Sendable {
    case approvalRespond(commandId: String, threadId: String, requestId: String, decision: ApprovalDecision)
    case userInputRespond(commandId: String, threadId: String, requestId: String, answers: [String: JSONValue])
    case interrupt(commandId: String, threadId: String, runId: String)

    private enum CodingKeys: String, CodingKey {
        case type, commandId, threadId, requestId, decision, answers, runId
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let commandId: String
        let threadId: String
        switch self {
        case let .approvalRespond(id, thread, request, decision):
            (commandId, threadId) = (id, thread)
            try container.encode("runtime-request.respond", forKey: .type)
            try container.encode(request, forKey: .requestId)
            try container.encode(decision, forKey: .decision)
        case let .userInputRespond(id, thread, request, answers):
            (commandId, threadId) = (id, thread)
            try container.encode("runtime-request.respond", forKey: .type)
            try container.encode(request, forKey: .requestId)
            try container.encode(answers, forKey: .answers)
        case let .interrupt(id, thread, run):
            (commandId, threadId) = (id, thread)
            try container.encode("run.interrupt", forKey: .type)
            try container.encode(run, forKey: .runId)
        }
        try container.encode(commandId, forKey: .commandId)
        try container.encode(threadId, forKey: .threadId)
    }
}

public struct DispatchResult: Decodable, Sendable, Equatable {
    public let sequence: Int
}
