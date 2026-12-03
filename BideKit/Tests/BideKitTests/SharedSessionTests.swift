import XCTest
@testable import BideKit

/// The app and the Messages extension share one identity through the token
/// store; these cover the rules that keep them from refreshing against each other.
final class SharedSessionTests: XCTestCase {

    private let userID = UUID(uuidString: "77777777-7777-7777-7777-777777777777")!

    private var configuration: SupabaseConfiguration {
        SupabaseConfiguration(projectURL: URL(string: "https://bide-api.trybide.app")!, anonKey: "key")
    }

    private func stored(access: String, refresh: String, expiresIn: TimeInterval) -> StoredSession {
        StoredSession(
            userID: userID,
            accessToken: access,
            refreshToken: refresh,
            expiresAt: Date().addingTimeInterval(expiresIn),
            isAnonymous: false,
            displayName: "Sam"
        )
    }

    func testAdoptsASessionAnotherProcessStored() async throws {
        let transport = CountingTransport(json: nil)
        let store = InMemoryTokenStore(
            refreshToken: "rt-shared",
            session: stored(access: "at-shared", refresh: "rt-shared", expiresIn: 3600)
        )
        let provider = BideAuthProvider(configuration: configuration, transport: transport, store: store)

        let session = try await provider.currentSession()

        XCTAssertEqual(session.accessToken, "at-shared")
        XCTAssertEqual(session.displayName, "Sam")
        let count = await transport.count
        XCTAssertEqual(count, 0, "a valid shared session needs no request")
    }

    func testRefreshesWithTheStoredTokenRatherThanAStaleCachedOne() async throws {
        let transport = CountingTransport(json: """
            {"access_token":"at-3","token_type":"bearer","expires_in":3600,
             "refresh_token":"rt-3","user":{"id":"\(userID.uuidString)"}}
            """)
        let store = InMemoryTokenStore(refreshToken: "rt-rotated-by-extension")
        let provider = BideAuthProvider(configuration: configuration, transport: transport, store: store)

        _ = try await provider.currentSession()

        let lastBody = await transport.lastBody
        let body = try XCTUnwrap(lastBody)
        let decoded = try JSONDecoder().decode([String: String].self, from: body)
        XCTAssertEqual(decoded["refresh_token"], "rt-rotated-by-extension")
        XCTAssertEqual(store.loadSession()?.accessToken, "at-3", "what one process obtains, the others can use")
    }

    func testAProviderWithoutNewIdentitiesNeverSignsUp() async {
        let transport = CountingTransport(json: nil)
        let provider = BideAuthProvider(
            configuration: configuration,
            transport: transport,
            store: InMemoryTokenStore(),
            allowsNewIdentity: false
        )

        do {
            _ = try await provider.currentSession()
            XCTFail("expected notAuthenticated")
        } catch {
            XCTAssertEqual(error as? APIError, .notAuthenticated)
        }
        let count = await transport.count
        XCTAssertEqual(count, 0)
    }
}

private actor CountingTransport: HTTPTransport {
    let json: String?
    private(set) var count = 0
    private(set) var lastBody: Data?

    init(json: String?) {
        self.json = json
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        count += 1
        lastBody = request.httpBody
        guard let json, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { throw URLError(.notConnectedToInternet) }
        return (Data(json.utf8), response)
    }
}
