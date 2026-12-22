import CryptoKit
import Foundation
import Testing
@testable import T3NotchCore

private final class MockRemoteURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler:
        (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let handler = Self.handler else {
                throw URLError(.badServerResponse)
            }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []

    func append(_ request: URLRequest) {
        var captured = request
        if captured.httpBody == nil, let stream = captured.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            captured.httpBody = data
            captured.httpBodyStream = nil
        }
        lock.withLock { storage.append(captured) }
    }

    var requests: [URLRequest] {
        lock.withLock { storage }
    }
}

private final class UIntLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64] = []

    func append(_ value: UInt64) {
        lock.withLock { values.append(value) }
    }

    var snapshot: [UInt64] { lock.withLock { values } }
}

private final class MemoryCredentialStore: RemoteCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: RemoteCredentialDocument

    init(_ value: RemoteCredentialDocument = RemoteCredentialDocument()) {
        self.value = value
    }

    func document() throws -> RemoteCredentialDocument {
        lock.withLock { value }
    }

    func update(
        _ transform: (inout RemoteCredentialDocument) throws -> Void
    ) throws {
        try lock.withLock {
            try transform(&value)
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }

    var count: Int { lock.withLock { value } }
}

@Suite("Remote support", .serialized)
struct RemoteSupportTests {
    @Test func formURLEncodingUsesHTMLFormRules() {
        let body = FormURLEncoding.data([
            ("space", "a b"),
            ("asterisk", "*"),
            ("tilde", "~"),
        ])

        #expect(
            String(decoding: body, as: UTF8.self)
                == "space=a+b&asterisk=*&tilde=%7E"
        )
    }

    @Test func canonicalizesHTTPAndDerivesWebSocketEndpoint() throws {
        let endpoint = try ServerEndpoint(
            httpBaseURL: #require(URL(string: "HTTPS://mini.example.com:8443/pair?q=secret#token"))
        )
        #expect(endpoint.httpBaseURL.absoluteString == "https://mini.example.com:8443/")
        #expect(endpoint.webSocketBaseURL.absoluteString == "wss://mini.example.com:8443/")
        #expect(endpoint.port == 8443)
        #expect(!endpoint.isLoopback)
        #expect(ServerEndpoint(host: "::1", port: 3773).isLoopback)
        #expect(throws: ServerEndpointError.self) {
            try ServerEndpoint(
                httpBaseURL: #require(URL(string: "https://user:secret@mini.example"))
            )
        }
    }

    @Test func unwrapsOfficialPairingAppLinksAndRejectsOtherRoutes() throws {
        let wrapped = "t3code://pair?pairingUrl=https%3A%2F%2Fmini.example%2Fpair%23token%3Dabc"
        let target = try RemotePairingTarget(pairingURL: wrapped)
        #expect(target.endpoint.baseURL.absoluteString == "https://mini.example/")
        #expect(target.credential == "abc")
        #expect(throws: RemotePairingError.self) {
            try RemotePairingTarget(pairingURL: wrapped.replacingOccurrences(of: "//pair?", with: "//threads?"))
        }
    }

    @Test func parsesAndSanitizesDirectAndHostedPairingLinks() throws {
        let direct = try RemotePairingTarget(
            pairingURL: "http://192.168.1.8:3773/pair?token=query-secret"
        )
        #expect(direct.credential == "query-secret")
        #expect(direct.endpoint.httpBaseURL.absoluteString == "http://192.168.1.8:3773/")
        #expect(!direct.endpoint.httpBaseURL.absoluteString.contains("secret"))

        let hosted = try RemotePairingTarget(
            pairingURL:
                "https://app.t3.codes/pair?host=https%3A%2F%2Fmini.tailnet.ts.net"
                + "#token=fragment-secret"
        )
        #expect(hosted.credential == "fragment-secret")
        #expect(hosted.endpoint.httpBaseURL.absoluteString == "https://mini.tailnet.ts.net/")
        #expect(!hosted.endpoint.httpBaseURL.absoluteString.contains("token"))
        #expect(!hosted.endpoint.httpBaseURL.absoluteString.contains("secret"))
    }

    @Test func parsesAdvancedIPv4IPv6AndDNSHosts() throws {
        let ipv4 = try RemotePairingTarget(host: "10.0.0.4:3773", pairingCode: "one")
        let ipv6 = try RemotePairingTarget(host: "http://[2001:db8::1]:3773", pairingCode: "two")
        let dns = try RemotePairingTarget(
            host: "mini.example.test",
            pairingCode: "three"
        )
        #expect(ipv4.endpoint.httpBaseURL.absoluteString == "https://10.0.0.4:3773/")
        #expect(ipv6.endpoint.host == "2001:db8::1")
        #expect(dns.endpoint.httpBaseURL.absoluteString == "https://mini.example.test/")
    }

    @Test func rejectsNonLoopbackHTTPWithoutExplicitAcknowledgement() async throws {
        let signer = try DPoPSigner()
        let target = try RemotePairingTarget(
            host: "http://192.168.1.9:3773",
            pairingCode: "do-not-retain"
        )
        do {
            _ = try await RemotePairingClient(signer: signer).pair(target: target)
            Issue.record("Expected insecure HTTP to be rejected")
        } catch {
            guard case RemotePairingError.insecureHTTPNeedsConfirmation = error else {
                Issue.record("Expected the explicit insecure HTTP error")
                return
            }
            #expect(!error.localizedDescription.contains("do-not-retain"))
        }
    }

    @Test func dpopProofNormalizesHTUAndUsesRawES256Signature() async throws {
        let signer = try DPoPSigner()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let token = "access-token"
        let proof = try await signer.createProof(
            method: "post",
            url: #require(URL(string: "https://MINI.example:443/oauth/token?q=secret#fragment")),
            accessToken: token,
            now: now,
            jti: #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        )
        let parts = proof.split(separator: ".")
        #expect(parts.count == 3)
        let header = try jsonObject(String(parts[0]))
        let payload = try jsonObject(String(parts[1]))
        #expect(header["typ"] as? String == "dpop+jwt")
        #expect(header["alg"] as? String == "ES256")
        #expect((header["jwk"] as? [String: Any])?["crv"] as? String == "P-256")
        #expect(payload["htm"] as? String == "POST")
        #expect(payload["htu"] as? String == "https://mini.example/oauth/token")
        #expect(payload["iat"] as? Int == 1_800_000_000)
        #expect(payload["jti"] as? String == "11111111-2222-3333-4444-555555555555")
        let ath = Data(SHA256.hash(data: Data(token.utf8))).base64URLEncodedString()
        #expect(payload["ath"] as? String == ath)
        #expect(try decodeBase64URL(String(parts[2])).count == 64)
    }

    @Test func dpopUsesRFC7638ThumbprintsAndFreshJTIValues() async throws {
        let signer = try DPoPSigner()
        let jwk = try await signer.publicJWK()
        let canonical = #"{"crv":"P-256","kty":"EC","x":"\#(jwk.x)","y":"\#(jwk.y)"}"#
        let expected = Data(SHA256.hash(data: Data(canonical.utf8)))
            .base64URLEncodedString()
        #expect(try await signer.thumbprint() == expected)

        let url = try #require(URL(string: "https://mini.example/api/orchestration/shell"))
        let first = try await signer.createProof(method: "GET", url: url)
        let second = try await signer.createProof(method: "GET", url: url)
        let firstPayload = try jsonObject(String(first.split(separator: ".")[1]))
        let secondPayload = try jsonObject(String(second.split(separator: ".")[1]))
        #expect(firstPayload["jti"] as? String != secondPayload["jti"] as? String)
    }

    @Test func authorizerAddsFreshDPoPAndNeverChangesTheURL() async throws {
        let signer = try DPoPSigner()
        let authorizer = DPoPHTTPAuthorizer(accessToken: "bound-token", signer: signer)
        let url = try #require(URL(string: "https://mini.example/api"))
        var original = URLRequest(url: url)
        original.httpMethod = "get"
        let first = try await authorizer.authorize(original)
        let second = try await authorizer.authorize(original)
        #expect(first.url == url)
        #expect(first.value(forHTTPHeaderField: "Authorization") == "DPoP bound-token")
        #expect(first.value(forHTTPHeaderField: "DPoP") != second.value(forHTTPHeaderField: "DPoP"))
    }

    @Test func scopedIdentitiesPreventCrossMachineCollisions() {
        let first = ScopedThreadID(
            environmentID: EnvironmentID("mini-a"),
            threadID: "thread-1"
        )
        let second = ScopedThreadID(
            environmentID: EnvironmentID("mini-b"),
            threadID: "thread-1"
        )
        #expect(first != second)
        #expect(first.storageKey != second.storageKey)
        #expect(Set([first, second]).count == 2)
        #expect(
            ScopedRequestID(thread: first, requestID: "request")
                != ScopedRequestID(thread: second, requestID: "request")
        )
    }

    @Test func profileStorePersistsOnlyNonSecretConfiguration() throws {
        let suite = "RemoteSupportTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = EnvironmentProfileStore(defaults: defaults, key: "profiles")
        let profile = EnvironmentProfile(
            environmentID: EnvironmentID("mini"),
            label: "Build mini",
            directEndpoint: try ServerEndpoint(
                httpBaseURL: #require(URL(string: "https://mini.example"))
            ),
            source: .direct,
            enabled: false,
            allowsInsecureHTTP: true
        )
        try store.upsert(profile)
        #expect(store.load() == [profile])
        let bytes = try #require(defaults.data(forKey: "profiles"))
        let serialized = try #require(String(data: bytes, encoding: .utf8))
        #expect(!serialized.localizedCaseInsensitiveContains("token"))
        #expect(!serialized.localizedCaseInsensitiveContains("credential"))
        try store.remove(profile.environmentID)
        #expect(store.load().isEmpty)
    }

    @Test func credentialDocumentMigratesAndSeparatesDirectFromConnectTokens() throws {
        let legacy = Data(
            """
            {
              "version": 1,
              "environmentCredentials": {
                "mini": {
                  "accessToken": "direct",
                  "expiresAt": 800000000,
                  "source": "direct"
                }
              },
              "connectEnvironmentCredentials": {"mini": {"accessToken": "obsolete"}},
              "relayAccessTokens": {}
            }
            """.utf8
        )
        let document = try JSONDecoder().decode(RemoteCredentialDocument.self, from: legacy)
        #expect(document.environmentCredentials["mini"]?.accessToken == "direct")
        let encoded = try JSONEncoder().encode(document)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("obsolete"))
        let roundTrip = try JSONDecoder().decode(
            RemoteCredentialDocument.self,
            from: JSONEncoder().encode(document)
        )
        #expect(roundTrip.version == RemoteCredentialDocument().version)
        #expect(roundTrip.environmentCredentials["mini"]?.accessToken == "direct")
    }

    @Test func legacyProfilesRetainTheMachineForDirectPairing() throws {
        let profile = EnvironmentProfile(
            environmentID: EnvironmentID("mini"), label: "Mini",
            directEndpoint: try ServerEndpoint(httpBaseURL: #require(URL(string: "https://relay.example"))),
            source: .direct, enabled: false
        )
        let encoded = try JSONEncoder().encode(profile)
        let legacy = String(decoding: encoded, as: UTF8.self)
            .replacingOccurrences(of: #""direct""#, with: #""t3Connect""#)
        let restored = try JSONDecoder().decode(EnvironmentProfile.self, from: Data(legacy.utf8))
        #expect(restored == EnvironmentProfile(
            environmentID: profile.environmentID, label: "Mini", source: .direct, enabled: false
        ))
        #expect(try JSONDecoder().decode(EnvironmentProfile.self, from: encoded) == profile)
    }

    @Test func verifiesAuthenticatedFlagEvenOnHTTP200() async throws {
        let session = mockSession { request in
            (HTTPURLResponse(url: try #require(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!,
             Data(#"{"authenticated":false}"#.utf8))
        }
        defer { MockRemoteURLProtocol.handler = nil }
        let client = T3HTTPClient(endpoint: ServerEndpoint(), authorizer: NoHTTPAuthorizer(), session: session)
        do {
            try await client.verifySession()
            Issue.record("Anonymous session accepted")
        } catch T3HTTPError.unauthorized {}
    }

    @Test func pairingExchangeUsesExactOAuthFieldsAndVerifiesSession() async throws {
        let log = RequestLog()
        let oauthLog = RequestLog()
        let session = mockSession { request in
            log.append(request)
            let path = request.url?.path ?? ""
            let data: Data
            if path == "/oauth/token" {
                data = Data(
                    """
                    {
                      "access_token": "issued-access-token",
                      "token_type": "DPoP",
                      "expires_in": 3600,
                      "scope": "orchestration:read orchestration:operate"
                    }
                    """.utf8
                )
            } else if path == "/api/auth/session" {
                data = Data(#"{"authenticated":true}"#.utf8)
            } else {
                data = Data(
                    """
                    {
                      "environmentId": "stable-mini",
                      "orchestrationProtocolVersion": 2,
                      "label": "Mac mini",
                      "platform": {"os": "darwin", "arch": "arm64"},
                      "serverVersion": "1.2.3"
                    }
                    """.utf8
                )
            }
            return (
                HTTPURLResponse(
                    url: try #require(request.url),
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!,
                data
            )
        }
        defer { MockRemoteURLProtocol.handler = nil }
        let signer = try DPoPSigner()
        let result = try await RemotePairingClient(
            session: session,
            signer: signer,
            requestObserver: { oauthLog.append($0) }
        ).pair(
            target: try RemotePairingTarget(
                host: "https://mini.example",
                pairingCode: "single+use&secret"
            )
        )
        #expect(result.profile.environmentID == EnvironmentID("stable-mini"))
        #expect(result.credential.source == .direct)

        let requests = log.requests
        #expect(requests.map(\.url?.path) == [
            "/.well-known/t3/environment",
            "/oauth/token",
            "/api/auth/session",
            "/.well-known/t3/environment",
        ])
        let tokenRequest = try #require(oauthLog.requests.first)
        let fields = formFields(try #require(tokenRequest.httpBody))
        #expect(fields["grant_type"] == "urn:ietf:params:oauth:grant-type:token-exchange")
        #expect(
            fields["subject_token_type"]
                == "urn:t3:params:oauth:token-type:environment-bootstrap"
        )
        #expect(fields["subject_token"] == "single+use&secret")
        #expect(fields["scope"] == "orchestration:read orchestration:operate")
        #expect(fields["client_label"] == "T3Notch")
        #expect(fields["client_device_type"] == "desktop")
        #expect(fields["client_os"] == "macOS")
        #expect(tokenRequest.value(forHTTPHeaderField: "DPoP") != nil)
        let verification = try #require(
            requests.first { $0.url?.path == "/api/auth/session" }
        )
        #expect(verification.value(forHTTPHeaderField: "Authorization") == "DPoP issued-access-token")
        #expect(verification.value(forHTTPHeaderField: "DPoP") != nil)
        for request in requests where request.url?.path != "/oauth/token" {
            #expect(!request.url!.absoluteString.contains("single-use-secret"))
        }
    }

    @Test func forcedShellPollDoesNotSkipAnUnfocusedDetailWait() async throws {
        let pendingShell = UIntLog()
        let releaseShell = DispatchSemaphore(value: 0)
        let session = mockSession { _ in
            pendingShell.append(1)
            _ = releaseShell.wait(timeout: .now() + .seconds(2))
            throw URLError(.cancelled)
        }
        defer { MockRemoteURLProtocol.handler = nil }
        let sleeps = UIntLog()
        let detailInterval: UInt64 = 25_000_000
        let configuration = PollingConfiguration(
            idleDetailNanoseconds: detailInterval,
            sleep: { interval in
                sleeps.append(interval)
                try? await Task.sleep(nanoseconds: interval)
            }
        )
        let transport = PollingTransport(
            client: T3HTTPClient(
                endpoint: ServerEndpoint(),
                authorizer: BearerHTTPAuthorizer(token: "test"),
                session: session
            ),
            configuration: configuration
        )
        defer {
            releaseShell.signal()
            transport.stop()
        }
        for _ in 0..<100 where pendingShell.snapshot.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!pendingShell.snapshot.isEmpty)
        transport.requestImmediatePoll()
        _ = transport.threadDetail("unfocused-thread")

        for _ in 0..<50 where sleeps.snapshot.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sleeps.snapshot.first == detailInterval)
    }

    @Test func pollingBackoffUsesInjectedSleeperAndCapsFromHalfASecond() async throws {
        let session = mockSession { request in
            (
                HTTPURLResponse(
                    url: try #require(request.url),
                    statusCode: 503,
                    httpVersion: nil,
                    headerFields: nil
                )!,
                Data()
            )
        }
        defer { MockRemoteURLProtocol.handler = nil }
        let backoffs = UIntLog()
        let configuration = PollingConfiguration(
            activeShellNanoseconds: 1,
            idleShellNanoseconds: 1,
            focusedDetailNanoseconds: 1,
            idleDetailNanoseconds: 1,
            maximumBackoffNanoseconds: 2_000_000_000,
            sleep: { _ in
                if backoffs.snapshot.count >= 3 {
                    try? await Task.sleep(for: .seconds(1))
                }
            },
            jitter: { $0 },
            onBackoff: { backoffs.append($0) }
        )
        let transport = PollingTransport(
            client: T3HTTPClient(
                endpoint: try ServerEndpoint(
                    httpBaseURL: #require(URL(string: "https://offline.example"))
                ),
                authorizer: BearerHTTPAuthorizer(token: "token"),
                session: session
            ),
            configuration: configuration
        )
        defer { transport.stop() }
        for _ in 0..<250 {
            if backoffs.snapshot.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(
            backoffs.snapshot.count >= 3,
            "Timed out waiting for three backoff samples"
        )
        #expect(Array(backoffs.snapshot.prefix(3)) == [
            500_000_000,
            1_000_000_000,
            2_000_000_000,
        ])
    }

    @Test func concurrentRequestsShareDirectRenewalAndPersistRotatedToken() async throws {
        let count = Counter()
        let session = mockSession { request in
            #expect(request.url?.path == "/oauth/token")
            _ = count.increment()
            let body = #"{"access_token":"renewed","expires_in":3600,"token_type":"DPoP","scope":"orchestration:read orchestration:operate"}"#
            return (HTTPURLResponse(url: try #require(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(body.utf8))
        }
        defer { MockRemoteURLProtocol.handler = nil }
        let endpoint = ServerEndpoint()
        let profile = EnvironmentProfile(environmentID: EnvironmentID("mini"), label: "Mini",
                                         directEndpoint: endpoint, source: .direct)
        let credential = RemoteAccessCredential(accessToken: "old", expiresAt: .now, source: .direct)
        let vault = MemoryCredentialStore()
        try vault.update { $0.environmentCredentials["mini"] = credential }
        let auth = PairedHTTPAuthorizer(profile: profile, credential: credential, signer: try DPoPSigner(),
                                        vault: vault, session: session)
        let request = URLRequest(url: endpoint.baseURL)
        async let first = auth.authorize(request)
        async let second = auth.authorize(request)
        let signed = try await [first, second]
        #expect(count.count == 1)
        #expect(try vault.document().environmentCredentials["mini"]?.accessToken == "renewed")
        #expect(signed.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "DPoP renewed" })
        #expect(signed[0].value(forHTTPHeaderField: "DPoP") != signed[1].value(forHTTPHeaderField: "DPoP"))
    }
}

private func mockSession(
    handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
) -> URLSession {
    MockRemoteURLProtocol.handler = handler
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MockRemoteURLProtocol.self]
    return URLSession(configuration: configuration)
}

private func decodeBase64URL(_ value: String) throws -> Data {
    var encoded = value
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
    return try #require(Data(base64Encoded: encoded))
}

private func jsonObject(_ encoded: String) throws -> [String: Any] {
    let data = try decodeBase64URL(encoded)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func formFields(_ data: Data) -> [String: String] {
    guard let body = String(data: data, encoding: .utf8) else { return [:] }
    return Dictionary(
        body.split(separator: "&").compactMap { field -> (String, String)? in
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            func decode(_ value: Substring) -> String? {
                String(value)
                    .replacingOccurrences(of: "+", with: " ")
                    .removingPercentEncoding
            }
            guard let name = decode(pair[0]), let value = decode(pair[1]) else {
                return nil
            }
            return (name, value)
        },
        uniquingKeysWith: { _, latest in latest }
    )
}
