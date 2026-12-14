// Veyra Bank — iOS sample app for the Veyra SDK.
// Demonstrates both roles of a combined integration: Home / Get paid (SoftPOS merchant:
// tap acceptance, get-paid QR, charge a customer QR) / Pay (wallet: add token, scan-to-pay,
// show-QR-to-pay, history & receipts). Black + crimson (#C1272D).
// Identifiers and the connection to Veyra (mode + credentials or your bank backend) come from
// Config/Veyra.xcconfig — see AppProvider and the README for setup.
import SwiftUI
import VeyraSDK
import VeyraSoftPOS
import VeyraWallet

enum SampleConfig {
    // Values are supplied via Config/Veyra.xcconfig (copy Config/Veyra.xcconfig.example and
    // fill in the credentials from your Veyra onboarding); the build injects them into
    // Info.plist, and they are read back here at launch.
    private static func configValue(_ key: String) -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty, !value.hasPrefix("your-") else {
            fatalError("""
                Missing \(key): copy Config/Veyra.xcconfig.example to Config/Veyra.xcconfig, \
                fill in the values from your Veyra onboarding, then re-run xcodegen.
                """)
        }
        return value
    }

    static let paymentAppProviderID = configValue("VeyraPaymentAppProviderID")
    static let tokenRequestorID = configValue("VeyraTokenRequestorID")
    // payment_application_instance_id is SDK-generated per install — no longer configured here.
    // App Attest binds to teamID.bundleID, so the Apple Team ID is the signing team.
    static let appleTeamID = configValue("VeyraAppleTeamID")
    // Digitise provision_context allow-lists — the token product restricts provisioning to
    // these; a digitise outside the allowed country code is DECLINED. Country codes are
    // ISO 3166-1 numeric: 0566 = Nigeria.
    static let allowedAcquirerIDs = ["ACQ001"]
    static let allowedMerchantIDs = ["MERCHANT01"]

    static func configureSdks() {
        // Combined app: configure through the umbrella — installs the exclusive-mode arbiter
        // and starts inert (.none).
        do {
            try configureCombined()
        } catch {
            // Invalid connection config is a setup error: fail loudly, naming the field.
            fatalError("Veyra SDK configuration failed: \(error.localizedDescription)")
        }
        // App-scope payment events, re-registered on every sign-in (the SDKs drop them on
        // sign-out and on a customer switch).
        PaymentEventLog.register()
        // Clearing the SoftPOS merchant on uninstall is the SDK's job (the merchant profile
        // lives in a sandboxed protected file the OS removes with the app), so no
        // first-launch wipe is needed here.
    }

    private static func configureCombined() throws {
        try VeyraSDK.configure(
            customerID: DemoSession.customerID,
            config: VeyraSDKConfiguration(
                softpos: .init(
                    environment: .test,
                    // The provider credential the gateway resolves the acquirer id and MCC from —
                    // the same identifier the wallet configuration carries.
                    paymentAppProviderID: paymentAppProviderID
                    // Optional, last argument: `requestTimeoutSeconds: 30` — the longest the SDK
                    // waits for one backend call, 5–60 s. Unset means 60 s; a payment that runs
                    // out of time ends pending, not failed.
                ),
                wallet: .init(
                    environment: .test,
                    paymentAppProviderID: paymentAppProviderID,
                    tokenRequestorID: tokenRequestorID,
                    appleTeamID: appleTeamID, // App Attest app id = teamID.bundleID
                    allowedAcquirerIDs: allowedAcquirerIDs,
                    allowedMerchantIDs: allowedMerchantIDs
                    // Optional: `requestTimeoutSeconds: 30` (5–60 s), as above.
                    // Optional, last argument (after `requestTimeoutSeconds`): `requireAdditionalQrAuthenticationPrompt: false`
                    // — skip the authentication sheet before a QR payment while the phone is unlocked
                    // (the Secure Enclave checks). Default true: always ask.
                )
            ),
            provider: AppProvider.provider()
        )
    }
}

enum Brand {
    static let crimson = Color(red: 0xC1 / 255, green: 0x27 / 255, blue: 0x2D / 255)
}

@main
struct VeyraBankApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Every launch tells the SDKs who is logged in; a signed-out app tells them nothing.
        if DemoSession.isSignedIn { SampleConfig.configureSdks() }
    }

    var body: some Scene {
        WindowGroup {
            // NavigationView, not NavigationStack: the SDK floor is iOS 15 (iPhone 7 / 15.8.x
            // device-matrix floor) and NavigationStack is 16-only. .stack keeps iPad behaviour
            // identical to the stack navigation the sample was written for.
            NavigationView {
                HomeView()
            }
            .navigationViewStyle(.stack)
            .preferredColorScheme(.dark)
            .tint(Brand.crimson)
        }
        .onChange(of: scenePhase) { phase in
            guard phase == .active else { return }
            Task {
                // Payment keys need no call: the SDK tops them up itself whenever the app
                // becomes active.
                // Scene-active history reconcile: settle any PENDING rows — chiefly
                // show-to-pay QRs, which are offline and only learn their outcome this way.
                try? await VeyraWallet.shared.reconcilePendingTransactions()
            }
        }
    }
}

struct HomeView: View {
    // Home is the inert screen: mode is NONE here (the SDK claims a mode only while a
    // payment is actually in flight, and drops back to inert by itself).
    @State private var mode: VeyraMode = ((try? VeyraSDK.shared.currentMode()) ?? .none)
    // Get paid is locked until a merchant is registered;
    // registration/edit/activate/deactivate live behind the settings gear.
    @State private var registered = false
    @State private var showMerchantSettings = false
    @State private var merchantActionMessage: String?
    @State private var signedIn = DemoSession.isSignedIn
    @State private var customerID = DemoSession.customerID
    // Location, asked once before the first payment or token added (see LocationAsk). Both sides start
    // payments, and Pay adds tokens, so the ask runs before either screen opens.
    @ObservedObject private var locationAsk = LocationAsk.shared
    @State private var showGetPaid = false
    @State private var showPay = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 24) {
                Spacer()
                Text("V")
                    .font(.system(size: 72, weight: .black))
                    .foregroundStyle(Brand.crimson)
                Text("Veyra Bank")
                    .font(.title2).bold()
                    .foregroundStyle(.white)
                Text("Mode: \(mode.rawValue)")
                    .font(.footnote).foregroundStyle(.gray)
                if let merchantActionMessage {
                    Text(merchantActionMessage)
                        .font(.footnote).foregroundStyle(.gray)
                }
                Spacer()
                Button {
                    locationAsk.beforePayment { showGetPaid = true }
                } label: {
                    HomeTile(
                        title: "Get paid",
                        subtitle: !signedIn
                            ? "Sign in to use the wallet and get paid"
                            : registered
                                ? "SoftPOS — enter an amount to get paid"
                                : "Register as a merchant in Settings to accept payments"
                    )
                }
                .disabled(!registered)
                .opacity(registered ? 1 : 0.45)
                Button {
                    locationAsk.beforePayment { showPay = true }
                } label: {
                    HomeTile(title: "Pay", subtitle: "Wallet — add a token: choose your bank")
                }
                .disabled(!signedIn)
                .opacity(signedIn ? 1 : 0.45)
                Spacer()
            }
            .padding()
        }
        .toolbar {
            // Who the app has signed in to the SDKs, with Switch / Sign out (or Sign in). In the
            // navigation bar, not the stacked content, so it never pushes the tiles off a
            // shorter screen.
            ToolbarItem(placement: .navigationBarLeading) {
                Menu {
                    if signedIn {
                        Button("Switch customer") { DemoSession.switchCustomer(); refresh() }
                        Button("Sign out", role: .destructive) { DemoSession.signOut(); refresh() }
                    } else {
                        Button("Sign in") { DemoSession.signIn(); refresh() }
                    }
                } label: {
                    // An HStack, not a Label: a toolbar Label shows only its icon, and the name
                    // is the point.
                    HStack(spacing: 4) {
                        Image(systemName: "person.crop.circle")
                        Text(signedIn ? customerID : "Signed out").lineLimit(1)
                    }
                    .font(.footnote)
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                // Not registered: the gear jumps straight to registration; registered:
                // Edit profile / Activate / Deactivate.
                if !signedIn {
                    EmptyView() // merchant settings are a signed-in customer's
                } else if registered {
                    Menu {
                        Button("Edit profile") { showMerchantSettings = true }
                        Button("Activate") { Task { await merchantAction(activate: true) } }
                        Button("Deactivate") { Task { await merchantAction(activate: false) } }
                    } label: {
                        Image(systemName: "gearshape")
                    }
                } else {
                    Button {
                        showMerchantSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
        }
        // iOS 15 floor: navigationDestination(isPresented:) is 16-only, so drive the push with
        // the pre-16 NavigationLink(isActive:) pattern (hidden link, same $showMerchantSettings).
        .background(
            ZStack {
                NavigationLink(isActive: $showMerchantSettings) {
                    MerchantSettingsView()
                } label: {
                    EmptyView()
                }
                NavigationLink(isActive: $showGetPaid) {
                    GetPaidView()
                } label: {
                    EmptyView()
                }
                NavigationLink(isActive: $showPay) {
                    PayView()
                } label: {
                    EmptyView()
                }
            }
            .hidden()
        )
        .alert(LocationAsk.title, isPresented: $locationAsk.explaining) {
            Button("Not now", role: .cancel) { locationAsk.notNow() }
            Button("Continue") { locationAsk.continueTapped() }
        } message: {
            Text(LocationAsk.message)
        }
        .onAppear { refresh() }
    }

    private func refresh() {
        mode = ((try? VeyraSDK.shared.currentMode()) ?? .none)
        signedIn = DemoSession.isSignedIn
        customerID = DemoSession.customerID
        // The SDK's init-free read for the signed-in customer: Home gates "Get paid" without
        // configuring the SoftPOS SDK (only the payment screens do that).
        registered = signedIn && VeyraSoftPOS.isMerchantRegistered(customerID: customerID)
    }

    private func merchantAction(activate: Bool) async {
        guard VeyraSoftPOS.shared.hasStoredMerchant() else { return }
        do {
            let status = activate
                ? try await VeyraSoftPOS.shared.activate()
                : try await VeyraSoftPOS.shared.deactivate()
            merchantActionMessage = status.responseStatus == ResponseStatus.approved
                ? "Merchant \(activate ? "activated" : "deactivated") (\(status.merchantStatus ?? "?"))"
                : "Could not \(activate ? "activate" : "deactivate") (\(status.responseStatus) · \(status.responseStatusReason ?? "?"))"
        } catch {
            merchantActionMessage = "Failed to \(activate ? "activate" : "deactivate") merchant"
        }
    }
}

/// iOS-15 stand-in for `LabeledContent` (16-only): label left, secondary value right —
/// the same rendering LabeledContent gives inside a Form.
struct LabeledRow: View {
    let label: String
    let value: String

    init(_ label: String, value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

struct HomeTile: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline).foregroundStyle(.white)
            Text(subtitle).font(.footnote).foregroundStyle(.gray)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Brand.crimson.opacity(0.6)))
    }
}
