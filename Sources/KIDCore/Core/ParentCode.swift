import Foundation

/// What a grownup who is with the player needs to open the challenge on their own phone.
public struct ParentCode: Equatable, Sendable {
    /// The code the grownup types at `website`.
    public var code: String
    /// The link to show as a QR code, exactly as received.
    public var url: String
    /// The host of `url`, where the grownup types the code.
    public var website: String
    /// When the code stops working; call `refreshParentCode()` once it has passed.
    public var expiresAt: Date?

    package init?(_ challenge: Challenge) {
        guard let code = challenge.oneTimePassword, !code.isEmpty, let url = challenge.url,
            let website = URLComponents(string: url)?.host, !website.isEmpty
        else { return nil }
        let port = URLComponents(string: url)?.port.map { ":\($0)" } ?? ""
        self.code = code
        self.url = url
        self.website = website + port
        self.expiresAt = challenge.otpExpiresAt.flatMap(parseISODate)
    }
}

/// One parent-code request per challenge: a second caller for the same challenge while one runs waits for it and gets
/// its result, so an older response can never replace a newer code. Callers for different challenges never wait on
/// each other.
@MainActor
package final class ParentCodeRefreshes {
    private var waiting: [String: [CheckedContinuation<KIDResult, Never>]] = [:]

    package init() {}

    package func run(_ challengeId: String, _ request: () async -> KIDResult) async -> KIDResult {
        if waiting[challengeId] != nil {
            return await withCheckedContinuation { waiting[challengeId, default: []].append($0) }
        }
        waiting[challengeId] = []
        let result = await request()
        for waiter in waiting.removeValue(forKey: challengeId) ?? [] { waiter.resume(returning: result) }
        return result
    }
}
