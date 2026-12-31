import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

private final class Auth41FunctionScript: URLProtocol {
    static let operation = UUID()
    static let issued = UUID().uuidString

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, url.path.hasSuffix("/delete-account"),
              let host = url.host, host != "transport.invalid"
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let completed = host.hasPrefix("completed")
        var body = ["retry_token": Self.issued]
        if host != "missing.invalid" {
            body["request_id"] = host.hasPrefix("foreign") ? UUID().uuidString : Self.operation.uuidString
        }
        if completed {
            body["status"] = "completed"
        } else {
            body["error"] = "retry_later"
        }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: completed ? 200 : 503,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        ), let data = try? JSONEncoder().encode(body) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class Auth41GatewayTests: XCTestCase {
    func testCompleted() async throws {
        let result = try await invoke("completed")
        XCTAssertTrue(result == Auth41FunctionScript.issued)
    }

    func testMatchingRecoverable() async {
        await check("matching", original: nil, expected: Auth41FunctionScript.issued)
    }

    func testForeignRecoverable() async {
        let original = UUID().uuidString
        await check("foreign", original: original, expected: original)
        await check("foreign", original: nil, expected: nil)
    }

    func testMissingRecoverable() async {
        let original = UUID().uuidString
        await check("missing", original: original, expected: original)
        await check("missing", original: nil, expected: nil)
    }

    func testTransportError() async {
        let original = UUID().uuidString
        await check("transport", original: original, expected: original)
        await check("transport", original: nil, expected: nil)
    }

    private func check(_ script: String, original: String?, expected: String?) async {
        do {
            _ = try await invoke(script, original: original)
            XCTFail("No completion receipt")
        } catch let error as AccountDeletionGatewayError {
            XCTAssertTrue(error == .recoverable(retryToken: expected))
        } catch {
            XCTFail("Unexpected failure classification")
        }
    }

    private func invoke(_ script: String, original: String? = nil) async throws -> String? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Auth41FunctionScript.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = try SupabaseClient(
            supabaseURL: XCTUnwrap(URL(string: "https://\(script).invalid")),
            supabaseKey: UUID().uuidString,
            options: SupabaseClientOptions(
                auth: .init(
                    storage: Auth01InMemoryAuthStorage(),
                    storageKey: UUID().uuidString,
                    autoRefreshToken: false,
                    emitLocalSessionAsInitialSession: true
                ),
                global: .init(session: session)
            )
        )
        return try await SupabaseAccountDeletionGateway(client: client).deleteAccount(
            requestID: Auth41FunctionScript.operation,
            accessToken: UUID().uuidString,
            retryToken: original
        )
    }
}
