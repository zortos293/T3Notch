import Foundation

public enum ServerEndpointError: Error, LocalizedError, Sendable {
    case unsupportedScheme
    case missingHost
    case credentialsNotAllowed

    public var errorDescription: String? {
        switch self {
        case .unsupportedScheme: "Only HTTP and HTTPS endpoints are supported."
        case .missingHost: "The endpoint is missing a host."
        case .credentialsNotAllowed: "Endpoint URLs cannot contain credentials."
        }
    }
}

public struct ServerEndpoint: Codable, Sendable, Equatable, Hashable {
    public let httpBaseURL: URL

    private enum CodingKeys: String, CodingKey {
        case httpBaseURL
    }

    public init(httpBaseURL: URL) throws {
        guard let scheme = httpBaseURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            throw ServerEndpointError.unsupportedScheme
        }
        guard httpBaseURL.host != nil else {
            throw ServerEndpointError.missingHost
        }
        var components = URLComponents(url: httpBaseURL, resolvingAgainstBaseURL: false)
        guard components?.user == nil, components?.password == nil else {
            throw ServerEndpointError.credentialsNotAllowed
        }
        components?.scheme = scheme
        components?.path = "/"
        components?.query = nil
        components?.fragment = nil
        guard let canonical = components?.url else {
            throw ServerEndpointError.missingHost
        }
        self.httpBaseURL = canonical
    }

    public init(host: String = "127.0.0.1", port: Int = 3773) {
        if host.contains(":") {
            let literal = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            self.httpBaseURL = URL(string: "http://[\(literal)]:\(port)/")!
            return
        }
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        components.path = "/"
        self.httpBaseURL = components.url!
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(httpBaseURL: container.decode(URL.self, forKey: .httpBaseURL))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(httpBaseURL, forKey: .httpBaseURL)
    }

    public var host: String { httpBaseURL.host ?? "" }
    public var port: Int {
        httpBaseURL.port ?? (httpBaseURL.scheme == "https" ? 443 : 80)
    }

    public var baseURL: URL {
        httpBaseURL
    }

    public var webSocketBaseURL: URL {
        var components = URLComponents(url: httpBaseURL, resolvingAgainstBaseURL: false)!
        components.scheme = httpBaseURL.scheme == "https" ? "wss" : "ws"
        return components.url!
    }

    public var isLoopback: Bool {
        host == "127.0.0.1" || host == "::1" || host.lowercased() == "localhost"
    }
}

public enum ServerDiscovery {
    public static let defaultPort = 3773

    static func baseDirectory(home: URL) -> URL {
        if let path = ProcessInfo.processInfo.environment["T3CODE_HOME"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        return home.appending(path: ".t3")
    }

    public static func resolveEndpoint(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ServerEndpoint {
        ServerEndpoint(port: readRuntimePort(base: baseDirectory(home: home)) ?? defaultPort)
    }

    public static func descriptor(at endpoint: ServerEndpoint, session: URLSession = .shared) async throws -> EnvironmentDescriptor {
        let descriptor = try await T3HTTPClient(endpoint: endpoint, authorizer: NoHTTPAuthorizer(), session: session)
            .fetchEnvironment()
        guard !descriptor.environmentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RemotePairingError.environmentIdentityMissing
        }
        guard descriptor.orchestrationProtocolVersion == 2 else {
            throw RemotePairingError.incompatibleProtocol
        }
        return descriptor
    }

    static func readRuntimePort(base: URL) -> Int? {
        struct Runtime: Decodable {
            let pid: Int32
            let port: Int
        }
        let path = base.appending(path: "userdata/server-runtime.json")
        guard let data = try? Data(contentsOf: path),
              let runtime = try? JSONDecoder().decode(Runtime.self, from: data),
              runtime.pid > 0, kill(runtime.pid, 0) == 0,
              (1...65535).contains(runtime.port)
        else {
            return nil
        }
        return runtime.port
    }
}
