// Sample / demo prefill data — the SINGLE SOURCE for every default value the sample app
// pre-fills into a form (nothing sample-related is hardcoded in a view).
//
// The demo user is ONE account holder that can both receive (SoftPOS) and pay (Wallet). They
// are EITHER a Personal merchant OR a Business merchant — never both — so there is a single
// identity below. The ONLY thing specific to a business is the CAC number (an individual does
// not have one). Replace the placeholder identity with the test account details from your
// Veyra onboarding pack — digitise/eligibility is checked against the issuer's test records,
// so an unknown account number is declined.
import Foundation
import VeyraSDK

/// A demo account holder (Personal or Business). `merchantName == accountName` for both
/// (a business's name replaces the individual's name).
struct SampleMerchant {
    enum Kind {
        case personal
        case business
    }

    let kind: Kind

    // Common identity — used whether the user registers as Personal or Business, and for both
    // receiving (SoftPOS merchant) and paying (Wallet tokenisation). Canonical = the
    // wallet-proven tuple (tokenisation returns Approved).
    let accountNumber = "1234567890" // your test account (NUBAN) from Veyra onboarding
    let institutionCode = "000000" // your test institution code
    let accountName = "Test User" // first + last name = merchant name
    let bvn = "1234567890"
    // Also sent as the wallet account id: the SDK hashes it and the issuer compares that hash
    // against the email/phone registered on the account, so use the registered email.
    let emailAddress = "test-user@iventure.tech"
    let mobileNumber = "2348000000000"
    let addressLine1 = "12 Marina Street"
    let addressLine2 = "Lagos Island"
    let city = "Lagos"
    let state = "Lagos"
    let country = "Nigeria"
    let countryCode = "0566" // ISO 4217 numeric, Nigeria
    let currencyCode = "566" // ISO 4217 numeric, NGN — the demo sale currency (gateway-required on createContext)

    /// The merchant name is the account holder name (business name for a business).
    var merchantName: String { accountName }

    /// Business registration number — only a business has one.
    var cacNumber: String? { kind == .business ? "RC-0000000" : nil }

    /// Single-line address **built** from the structured parts (derive, don't duplicate),
    /// dropping blanks and collapsing consecutive duplicates (city/state both "Lagos" render once).
    var fullAddress: String {
        [addressLine1, addressLine2, city, state, country]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .reduce(into: [String]()) { acc, part in
                if acc.last?.caseInsensitiveCompare(part) != .orderedSame { acc.append(part) }
            }
            .joined(separator: ", ")
    }
}

/// The app's own login session. Who is logged in is the banking app's to remember, never the
/// SDK's: the SDKs are told on every launch (configure) and forget on signOut.
enum DemoSession {
    private static let customerKey = "veyraBank.demoCustomer"
    private static let signedInKey = "veyraBank.signedIn"

    /// The customer the app has logged in (the last one, while signed out).
    static var customerID: String {
        UserDefaults.standard.string(forKey: customerKey) ?? SampleData.customerIDs[0]
    }

    static var isSignedIn: Bool {
        UserDefaults.standard.object(forKey: signedInKey) as? Bool ?? true
    }

    /// Log `customerID` in and tell the SDKs: they open that customer's tokens and merchant.
    static func signIn(_ customerID: String = DemoSession.customerID) {
        UserDefaults.standard.set(customerID, forKey: customerKey)
        UserDefaults.standard.set(true, forKey: signedInKey)
        SampleConfig.configureSdks()
    }

    /// Log in the other demo customer: the SDKs stop the first customer's work and switch.
    static func switchCustomer() {
        let ids = SampleData.customerIDs
        let next = ids[((ids.firstIndex(of: customerID) ?? 0) + 1) % ids.count]
        signIn(next)
    }

    /// Log out: the SDKs stop everything for this customer; their data stays on the device.
    static func signOut() {
        VeyraSDK.signOut()
        UserDefaults.standard.set(false, forKey: signedInKey)
    }
}

/// Typed access point for the demo identities.
enum SampleData {
    /// The demo customers this app can sign in to the SDKs — two, so Home can show a switch.
    static let customerIDs = ["test-user@iventure.tech", "demo-customer-2"]
    static let personal = SampleMerchant(kind: .personal)
    static let business = SampleMerchant(kind: .business)

    /// A stand-in for the till's own order/basket/invoice id, which a real integration would take
    /// from its POS rather than generate here.
    ///
    /// Required. An order can have several attempts: after `NOT_SENT`, `RETRY`, `DECLINED` or
    /// `FAILED` no money moved and the retry reuses the same order id; after `APPROVED` or `PENDING`
    /// the gateway refuses another payment for it (`DUPLICATE_MERCHANT_ORDER_ID`), so a new sale needs
    /// a new one. The **reference** itself is the SDK's to mint and arrives on the
    /// response; an app that invents one is keying its receipts off a value no gateway has seen.
    static func nextOrderID() -> String {
        "ORDER-\(Int(Date().timeIntervalSince1970 * 1000))"
    }
}
