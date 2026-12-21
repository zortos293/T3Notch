import Foundation

public enum TokenMinting {
    static let arguments = ["auth", "session", "issue", "--label", "T3Notch", "--token-only"]
        + RemotePairingClient.scopes.flatMap { ["--scope", $0] }
    public static let command = (["t3"] + arguments).joined(separator: " ")

    public enum Error: Swift.Error, LocalizedError {
        case unavailable
        case commandFailed

        public var errorDescription: String? {
            switch self {
            case .unavailable: "Open T3 Code or install its t3 CLI."
            case .commandFailed: "The t3 CLI could not issue a session."
            }
        }
    }

    static func executable(
        home: URL, base: URL, path: String,
        isExecutable: (String) -> Bool = FileManager.default.isExecutableFile
    ) -> URL? {
        let directories = [base.appending(path: "bin").path, home.appending(path: ".local/bin").path]
            + path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        return directories.lazy.filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: $0).appending(path: "t3") }
            .first { isExecutable($0.path) }
    }

    public static func mintToken() async throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let base = ServerDiscovery.baseDirectory(home: home)
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        guard let cli = executable(home: home, base: base, path: path) else {
            throw Error.unavailable
        }
        return try await mintToken(cli: cli, base: base, environment: ProcessInfo.processInfo.environment)
    }

    static func mintToken(cli: URL, base: URL, environment: [String: String]) async throws -> String {
        try await Task.detached {
            let process = Process()
            process.executableURL = cli
            process.environment = environment
            process.arguments = arguments + ["--base-dir", base.path]
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty, !token.contains(where: \.isWhitespace)
            else { throw Error.commandFailed }
            return token
        }.value
    }

    public static func verifyToken(token: String, endpoint: ServerEndpoint) async throws -> ShellSnapshot {
        try await T3HTTPClient(endpoint: endpoint, authorizer: BearerHTTPAuthorizer(token: token)).fetchShell()
    }
}
