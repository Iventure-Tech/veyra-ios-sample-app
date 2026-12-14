import Foundation
import VeyraWallet

/// The `clientRequestID` of the add-token (digitise) that created each token, by the token's token
/// unique reference. A token does not carry it, so the app keeps it: "Remove token" names the add-token
/// attempt with `deactivateDigitise(clientRequestID:)`, and the SDK removes the token from this phone
/// when the server says `APPROVED`.
///
/// A token with no recorded ID (added before the app kept them) is removed with
/// `deactivateToken(_:)` instead.
enum CardRequestIDs {
    private static let key = "VeyraBankCardRequestIDs"

    private static var all: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Remembers the attempt's ID when the digitise added a token. `APPROVED` covers both response
    /// codes: a token that still needs activating is on the phone too.
    static func record(_ r: DigitiseResult) {
        guard r.responseStatus == ResponseStatus.approved,
              let tokenUniqueReference = r.tokenUniqueReference, !tokenUniqueReference.isEmpty,
              let clientRequestID = r.clientRequestID, !clientRequestID.isEmpty else { return }
        all[tokenUniqueReference] = clientRequestID
    }

    /// The ID of the add-token that created the token, or nil when none was recorded.
    static func get(_ tokenUniqueReference: String) -> String? { all[tokenUniqueReference] }

    /// Forgets the token's ID once the token is removed.
    static func forget(_ tokenUniqueReference: String) { all[tokenUniqueReference] = nil }
}
