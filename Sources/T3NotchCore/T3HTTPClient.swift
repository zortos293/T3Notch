import Foundation

public enum T3HTTPError: Error, LocalizedError, Sendable {
    case invalidURL
    case unauthorized
    case httpStatus(Int, String)
    case decoding(Error)
    case transport(Error)
    case authorization(Error)
    case commandRejected

    public var errorDescription: String? {
        switch self {
        case .commandRejected:
            return "T3 Code did not accept the action. Check the thread and try again."
        case .invalidURL:
            return "Invalid URL"
        case .unauthorized:
            return "The environment rejected this session."
        case let .httpStatus(code, body):
            return "HTTP \(code): \(body.prefix(200))"
        case let .decoding(error):
            return "Decode failed: \(error.localizedDescription)"
        case let .transport(error), let .authorization(error):
            return error.localizedDescription
        }
    }
}

public protocol HTTPAuthorizer: Sendable {
    func authorize(_ request: URLRequest) async throws -> URLRequest
}

public struct NoHTTPAuthorizer: HTTPAuthorizer {
    public init() {}
    public func authorize(_ request: URLRequest) async throws -> URLRequest { request }
}

public struct BearerHTTPAuthorizer: HTTPAuthorizer {
    private let token: String

    public init(token: String) {
        self.token = token
    }

    public func authorize(_ request: URLRequest) async throws -> URLRequest {
        var request = request
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

public struct DPoPHTTPAuthorizer: HTTPAuthorizer {
    private let accessToken: String
    private let signer: DPoPSigner

    public init(accessToken: String, signer: DPoPSigner) {
        self.accessToken = accessToken
        self.signer = signer
    }

    public func authorize(_ request: URLRequest) async throws -> URLRequest {
        guard let url = request.url else { throw T3HTTPError.invalidURL }
        var request = request
        let token = accessToken
        let proof = try await signer.createProof(
            method: request.httpMethod ?? "GET",
            url: url,
            accessToken: token
        )
        request.setValue("DPoP \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(proof, forHTTPHeaderField: "DPoP")
        return request
    }
}

public actor T3HTTPClient {
    public let endpoint: ServerEndpoint
    private let authorizer: any HTTPAuthorizer
    private let session: URLSession
    private let decoder: JSONDecoder

    public init(
        endpoint: ServerEndpoint,
        authorizer: any HTTPAuthorizer,
        session: URLSession = .shared
    ) {
        self.endpoint = endpoint
        self.authorizer = authorizer
        self.session = session
        self.decoder = JSONDecoder()
    }

    public func fetchEnvironment() async throws -> EnvironmentDescriptor {
        try await get(path: "/.well-known/t3/environment")
    }

    /// Checks the credential at the endpoint that actually enforces session
    /// authorization. The descriptor is intentionally public and is therefore
    /// not sufficient verification after a one-time pairing exchange.
    public func verifySession() async throws {
        struct State: Decodable { let authenticated: Bool }
        let request = try await makeRequest(path: "/api/auth/session")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw T3HTTPError.httpStatus(-1, "No HTTP response")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw T3HTTPError.unauthorized
            }
            guard (200..<300).contains(http.statusCode) else {
                // Do not attach the session response body to an error.
                throw T3HTTPError.httpStatus(http.statusCode, "")
            }
            guard try JSONDecoder().decode(State.self, from: data).authenticated else {
                throw T3HTTPError.unauthorized
            }
        } catch let error as T3HTTPError {
            throw error
        } catch {
            throw T3HTTPError.transport(error)
        }
    }

    public func fetchShell() async throws -> ShellSnapshot {
        try await get(path: "/api/orchestration/shell")
    }

    public func fetchThreadDetail(_ threadId: String) async throws -> ThreadDetailSnapshot {
        guard let encoded = threadId.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw T3HTTPError.invalidURL }
        return try await get(path: "/api/orchestration/threads/\(encoded)")
    }

    public func dispatch(_ command: DispatchCommand) async throws -> DispatchResult {
        try await dispatchPayload(command)
    }

    func dispatchPayload<Command: Encodable & Sendable>(_ command: Command) async throws -> DispatchResult {
        var request = try await makeRequest(path: "/ws")
        request.url = endpoint.webSocketBaseURL.appendingPathComponent("ws")
            .appending(queryItems: [URLQueryItem(name: "orchestrationProtocol", value: "2")])
        let socket = session.webSocketTask(with: request)
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer {
            timeout.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
        }
        let payload = try JSONEncoder().encode(RPCRequest(payload: command))
        socket.resume()
        try await socket.send(.string(String(decoding: payload, as: UTF8.self)))
        let data: Data
        switch try await socket.receive() {
        case let .string(text): data = Data(text.utf8)
        case let .data(bytes): data = bytes
        @unknown default: throw T3HTTPError.commandRejected
        }
        return try Self.dispatchResult(data)
    }

    static func dispatchResult(_ data: Data) throws -> DispatchResult {
        let response = try JSONDecoder().decode(RPCResponse.self, from: data)
        guard response._tag == "Exit", response.requestId == "1",
              response.exit._tag == "Success", let result = response.exit.value
        else { throw T3HTTPError.commandRejected }
        return result
    }

    private func get<T: Decodable>(path: String) async throws -> T {
        let request = try await makeRequest(path: path)
        return try await perform(request)
    }

    private func makeRequest(path: String) async throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: endpoint.baseURL) else {
            throw T3HTTPError.invalidURL
        }
        var request = URLRequest(url: url.absoluteURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if path.hasPrefix("/api/orchestration/") {
            request.setValue("2", forHTTPHeaderField: "x-t3-orchestration-protocol")
        }
        do {
            return try await authorizer.authorize(request)
        } catch RemotePairingError.tokenRejected {
            throw T3HTTPError.unauthorized
        } catch {
            throw T3HTTPError.authorization(error)
        }
    }

    private func perform<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw T3HTTPError.transport(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw T3HTTPError.httpStatus(-1, "No HTTP response")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw T3HTTPError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw T3HTTPError.httpStatus(http.statusCode, body)
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw T3HTTPError.decoding(error)
        }
    }
}

private struct RPCRequest<Payload: Encodable>: Encodable {
    let _tag = "Request"
    let id = "1"
    let tag = "orchestration.dispatchCommand"
    let headers: [[String]] = []
    let payload: Payload
}

private struct RPCResponse: Decodable {
    struct Exit: Decodable {
        let _tag: String
        let value: DispatchResult?
    }
    let _tag: String
    let requestId: String
    let exit: Exit
}
