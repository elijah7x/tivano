/// Retained for decoding stored threads from earlier versions.
struct ClaudeAccountIdentity: Codable, Equatable, Hashable, Sendable {
    var accountID: String
    var organizationID: String
    var email: String
}
