import Foundation

public enum RemotePairingError: Error, LocalizedError, Sendable {
    case invalidPairingURL
    case missingBackend
    case missingCredential
    case insecureHTTPNeedsConfirmation
    case environmentUnavailable
    case environmentIdentityMissing
    case incompatibleProtocol
    case environmentMismatch
    case tokenRejected
    case unexpectedTokenType
    case unexpectedScopes
    case malformedResponse

    public var errorDescription: String? {
        switch self {
        case .invalidPairingURL: "The pairing URL is invalid."
        case .missingBackend: "Enter a backend URL."
        case .missingCredential: "Enter a pairing code."
        case .insecureHTTPNeedsConfirmation:
            "This machine uses unencrypted HTTP. Confirm the insecure connection to continue."
        case .environmentUnavailable: "The remote T3 Code environment could not be reached."
        case .environmentIdentityMissing: "The remote environment did not report a stable identity."
        case .incompatibleProtocol: "This machine must run T3 Code with orchestration protocol 2."
        case .environmentMismatch: "The remote endpoint changed to a different environment."
        case .tokenRejected: "The pairing credential was rejected or expired."
        case .unexpectedTokenType: "The environment did not issue a DPoP-bound session."
        case .unexpectedScopes: "The environment granted different permissions than requested."
        case .malformedResponse: "The remote environment returned an invalid response."
        }
    }
}

public struct RemotePairingTarget: Sendable, Equatable {
    public let endpoint: ServerEndpoint
    public let credential: String

    public init(pairingURL raw: String) throws {
        guard var url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw RemotePairingError.invalidPairingURL
        }
        if let scheme = url.scheme, scheme.range(of: #"^t3code(-[a-z]+)?$"#, options: .regularExpression) != nil {
            guard url.host == "pair",
                  let inner = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first(where: { $0.name == "pairingUrl" })?.value,
                  let pairing = URL(string: inner) else { throw RemotePairingError.invalidPairingURL }
            url = pairing
        }
        guard
              ["http", "https", "ws", "wss"].contains(url.scheme?.lowercased() ?? "")
        else {
            throw RemotePairingError.invalidPairingURL
        }
        let hash = URLComponents(string: "?\(url.fragment ?? "")")?.queryItems ?? []
        let token = hash.first(where: { $0.name == "token" })?.value
            ?? URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "token" })?.value
        guard let credential = token?.trimmingCharacters(in: .whitespacesAndNewlines),
              !credential.isEmpty
        else {
            throw RemotePairingError.missingCredential
        }

        let backend: URL
        if url.host?.lowercased() == "app.t3.codes",
           let hostValue = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "host" })?.value
        {
            backend = try Self.normalizedURL(hostValue)
        } else {
            backend = try Self.normalizedURL(url.absoluteString)
        }
        self.endpoint = try ServerEndpoint(httpBaseURL: backend)
        self.credential = credential
    }

    public init(host rawHost: String, pairingCode: String) throws {
        let code = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { throw RemotePairingError.missingCredential }
        self.endpoint = try ServerEndpoint(httpBaseURL: Self.normalizedURL(rawHost))
        self.credential = code
    }

    private static func normalizedURL(_ raw: String) throws -> URL {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw RemotePairingError.missingBackend }
        value = value.replacingOccurrences(of: #"^/+"#, with: "", options: .regularExpression)
        if !value.contains("://") {
            value = "https://\(value)"
        }
        guard var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              ["http", "https", "ws", "wss"].contains(scheme),
              components.host != nil
        else {
            throw RemotePairingError.invalidPairingURL
        }
        components.scheme = switch scheme {
        case "ws": "http"
        case "wss": "https"
        default: scheme
        }
        components.path = "/"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { throw RemotePairingError.invalidPairingURL }
        return url
    }
}

public struct RemotePairingResult: Sendable {
    public let profile: EnvironmentProfile
    public let descriptor: EnvironmentDescriptor
    public let credential: RemoteAccessCredential

    public init(
        profile: EnvironmentProfile,
        descriptor: EnvironmentDescriptor,
        credential: RemoteAccessCredential
    ) {
        self.profile = profile
        self.descriptor = descriptor
        self.credential = credential
    }
}

public actor RemotePairingClient {
    public static let scopes = ["orchestration:read", "orchestration:operate"]

    private let session: URLSession
    private let signer: DPoPSigner
    private let requestObserver: (@Sendable (URLRequest) -> Void)?

    public init(session: URLSession = .shared, signer: DPoPSigner) {
        self.session = session
        self.signer = signer
        self.requestObserver = nil
    }

    init(
        session: URLSession,
        signer: DPoPSigner,
        requestObserver: @escaping @Sendable (URLRequest) -> Void
    ) {
        self.session = session
        self.signer = signer
        self.requestObserver = requestObserver
    }

    public func pair(
        target: RemotePairingTarget,
        allowsInsecureHTTP: Bool = false,
        expectedEnvironmentID: EnvironmentID? = nil
    ) async throws -> RemotePairingResult {
        if target.endpoint.httpBaseURL.scheme == "http",
           !target.endpoint.isLoopback,
           !allowsInsecureHTTP
        {
            throw RemotePairingError.insecureHTTPNeedsConfirmation
        }

        let descriptor = try await ServerDiscovery.descriptor(at: target.endpoint, session: session)
        let rawEnvironmentID = descriptor.environmentId
        let environmentID = EnvironmentID(rawEnvironmentID)
        if let expectedEnvironmentID, expectedEnvironmentID != environmentID {
            throw RemotePairingError.environmentMismatch
        }

        let token = try await exchange(endpoint: target.endpoint, credential: target.credential, renewing: false)
        let authorizer = DPoPHTTPAuthorizer(accessToken: token.accessToken, signer: signer)
        let client = T3HTTPClient(
            endpoint: target.endpoint,
            authorizer: authorizer,
            session: session
        )
        try await client.verifySession()
        let verifiedDescriptor = try await client.fetchEnvironment()
        guard verifiedDescriptor.environmentId == rawEnvironmentID else {
            throw RemotePairingError.environmentMismatch
        }
        let profile = EnvironmentProfile(
            environmentID: environmentID,
            label: descriptor.label?.trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty ?? rawEnvironmentID,
            directEndpoint: target.endpoint,
            source: .direct,
            enabled: true,
            allowsInsecureHTTP: allowsInsecureHTTP
        )
        return RemotePairingResult(
            profile: profile,
            descriptor: descriptor,
            credential: token
        )
    }

    func exchange(endpoint: ServerEndpoint, credential: String, renewing: Bool) async throws -> RemoteAccessCredential {
        let tokenURL = endpoint.baseURL.appendingPathComponent("oauth/token")
        let proof = try await signer.createProof(method: "POST", url: tokenURL)
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(proof, forHTTPHeaderField: "DPoP")
        var fields = [
            ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
            ("subject_token", credential),
            (
                "subject_token_type",
                renewing ? "urn:ietf:params:oauth:token-type:access_token" : "urn:t3:params:oauth:token-type:environment-bootstrap"
            ),
            (
                "requested_token_type",
                "urn:ietf:params:oauth:token-type:access_token"
            ),
        ]
        if !renewing {
            fields += [
                ("scope", Self.scopes.joined(separator: " ")),
                ("client_label", "T3Notch"),
                ("client_device_type", "desktop"),
                ("client_os", "macOS"),
            ]
        }
        request.httpBody = FormURLEncoding.data(fields)

        requestObserver?(request)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RemotePairingError.malformedResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 429 || http.statusCode >= 500 {
                throw RemotePairingError.environmentUnavailable
            }
            throw RemotePairingError.tokenRejected
        }
        let token: TokenResponse
        do {
            token = try JSONDecoder().decode(TokenResponse.self, from: data)
        } catch {
            throw RemotePairingError.malformedResponse
        }
        guard token.tokenType == "DPoP" else {
            throw RemotePairingError.unexpectedTokenType
        }
        guard Set(token.scope.split(separator: " ").map(String.init)) == Set(Self.scopes) else {
            throw RemotePairingError.unexpectedScopes
        }

        return RemoteAccessCredential(
            accessToken: token.accessToken,
            expiresAt: Date().addingTimeInterval(token.expiresIn),
            source: .direct
        )
    }

}

public actor PairedHTTPAuthorizer: HTTPAuthorizer {
    private let profile: EnvironmentProfile
    private let signer: DPoPSigner
    private let vault: any RemoteCredentialStoring
    private let pairing: RemotePairingClient
    private var credential: RemoteAccessCredential
    private var renewal: Task<RemoteAccessCredential, Error>?

    public init(
        profile: EnvironmentProfile,
        credential: RemoteAccessCredential,
        signer: DPoPSigner,
        vault: any RemoteCredentialStoring,
        session: URLSession = .shared
    ) {
        self.profile = profile
        self.credential = credential
        self.signer = signer
        self.vault = vault
        self.pairing = RemotePairingClient(session: session, signer: signer)
    }

    public func authorize(_ request: URLRequest) async throws -> URLRequest {
        guard let endpoint = profile.directEndpoint, let url = request.url,
              try ServerEndpoint(httpBaseURL: url) == endpoint else { throw T3HTTPError.invalidURL }
        if credential.needsRefresh {
            if let renewal {
                credential = try await renewal.value
            } else {
                let task = Task { [credential, vault, profile, pairing] in
                    let next = try await pairing.exchange(
                        endpoint: endpoint, credential: credential.accessToken, renewing: true
                    )
                    try vault.update { document in
                        let id = profile.environmentID.rawValue
                        guard document.environmentCredentials[id] == credential else {
                            throw RemotePairingError.tokenRejected
                        }
                        document.environmentCredentials[id] = next
                    }
                    return next
                }
                renewal = task
                defer { renewal = nil }
                credential = try await task.value
            }
        }
        return try await DPoPHTTPAuthorizer(accessToken: credential.accessToken, signer: signer)
            .authorize(request)
    }
}

private struct TokenResponse: Decodable {
    let accessToken: String
    let tokenType: String
    let expiresIn: TimeInterval
    let scope: String

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case scope
    }
}
