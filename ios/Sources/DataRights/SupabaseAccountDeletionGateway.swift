import Foundation
import Supabase

private nonisolated struct AccountDeletionFunctionRequest: Encodable {
    let requestID: UUID
    let retryToken: String?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case retryToken = "retry_token"
    }
}

private nonisolated struct AccountDeletionFunctionResponse: Decodable {
    let status: String?
    let requestID: UUID?
    let retryToken: String?

    enum CodingKeys: String, CodingKey {
        case status
        case requestID = "request_id"
        case retryToken = "retry_token"
    }
}

actor SupabaseAccountDeletionGateway: AccountDeletionGateway {
    private let client: SupabaseClient

    init(client: SupabaseClient) {
        self.client = client
    }

    func deleteAccount(
        requestID: UUID,
        accessToken: String,
        retryToken: String?
    ) async throws -> String? {
        do {
            let response: AccountDeletionFunctionResponse = try await client.functions.invoke(
                "delete-account",
                options: FunctionInvokeOptions(
                    headers: ["Authorization": "Bearer \(accessToken)"],
                    body: AccountDeletionFunctionRequest(
                        requestID: requestID,
                        retryToken: retryToken
                    )
                )
            )
            guard response.status == "completed",
                  response.requestID == requestID
            else {
                throw AccountDeletionGatewayError.rejected
            }
            return response.retryToken
        } catch let FunctionsError.httpError(code, data) {
            let payload = try? JSONDecoder().decode(
                AccountDeletionFunctionResponse.self,
                from: data
            )
            if [408, 429, 500, 502, 503, 504].contains(code) {
                // Ambiguous replies may preserve only the original operation's authority.
                let issued = payload?.requestID == requestID ? payload?.retryToken : nil
                throw AccountDeletionGatewayError.recoverable(
                    retryToken: issued ?? retryToken
                )
            }
            throw AccountDeletionGatewayError.rejected
        } catch let error as AccountDeletionGatewayError {
            throw error
        } catch {
            throw AccountDeletionGatewayError.recoverable(retryToken: retryToken)
        }
    }
}
