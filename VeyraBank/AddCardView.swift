// Add a token: choose your bank, check account eligibility, digitise —
// reached from the wallet
// screen's `+`. Prefill comes from SampleData and the signed-in customer — never hardcode demo
// values in a view. Customer id, account name, BVN and email are editable, and what is
// entered is what is sent.
import SwiftUI
import VeyraSDK
import VeyraWallet

struct AddCardView: View {
    enum BanksState {
        case loading
        case loaded([Bank])
        case failed(String)
    }

    private let user = SampleData.personal

    @Environment(\.presentationMode) private var presentationMode

    @State private var banksState: BanksState = .loading
    @State private var accountNumber: String
    @State private var selectedInstitutionCode: String
    // Who is adding the token, as entered on this form (pre-filled, editable). The customer id is
    // signed in to the SDKs and sent as the consumer id.
    @State private var customerID: String
    @State private var accountName: String
    @State private var bvn: String
    // Also the wallet account id: the SDK hashes it and the issuer compares that hash with the
    // email/phone registered on the account.
    @State private var email: String
    @State private var eligibility: String?
    @State private var eligibilityError: String?
    @State private var checking = false
    @State private var digitising = false
    @State private var digitiseResult: String?
    @State private var digitiseSucceeded = false
    @State private var digitiseError: String?
    @State private var formError: String?
    // Your reference for this add-token attempt. Passing one is what makes the digitise
    // cancellable: Cancel names it with `cancelDigitise(clientRequestID:)`. A fresh one per
    // attempt; a cancelled attempt sent nothing, so its retry may reuse it — this sample just
    // takes a fresh one.
    @State private var clientRequestID: String?
    @State private var cancelNote: String?

    init() {
        _accountNumber = State(initialValue: SampleData.personal.accountNumber)
        _selectedInstitutionCode = State(initialValue: SampleData.personal.institutionCode)
        _customerID = State(initialValue: DemoSession.customerID)
        _accountName = State(initialValue: SampleData.personal.accountName)
        _bvn = State(initialValue: SampleData.personal.bvn)
        _email = State(initialValue: SampleData.personal.emailAddress)
    }

    var body: some View {
        List {
            Section("Account") {
                TextField("Account number", text: $accountNumber)
                    .keyboardType(.numberPad)
                TextField("Customer ID", text: $customerID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Account name", text: $accountName)
                    .textInputAutocapitalization(.words)
                TextField("BVN (optional)", text: $bvn)
                    .keyboardType(.numberPad)
                TextField("Email", text: $email)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let formError {
                    Text(formError).font(.footnote).foregroundStyle(Brand.crimson)
                }
                // Bank is a picker loaded from the SDK's banks lookup — not a static code.
                switch banksState {
                case .loading:
                    HStack {
                        ProgressView()
                        Text("Loading banks…").foregroundStyle(.gray)
                    }
                case .loaded(let banks) where !banks.isEmpty:
                    Picker("Bank (institution)", selection: $selectedInstitutionCode) {
                        ForEach(banks) { bank in
                            Text(bank.name).tag(bank.institutionCode)
                        }
                    }
                case .loaded:
                    LabeledRow("Bank (institution)", value: selectedInstitutionCode)
                    Text("No banks returned").font(.footnote).foregroundStyle(.gray)
                case .failed(let message):
                    LabeledRow("Bank (institution)", value: selectedInstitutionCode)
                    Text("Couldn't load banks — \(message)")
                        .font(.footnote).foregroundStyle(Brand.crimson)
                }
                Button("Check eligibility") { Task { await checkEligibility() } }
                    .disabled(accountNumber.trimmingCharacters(in: .whitespaces).isEmpty || checking)
                if checking {
                    HStack {
                        ProgressView()
                        Text("Checking eligibility…").foregroundStyle(.gray)
                    }
                }
                if let eligibility {
                    Text(eligibility)
                        .foregroundStyle(eligibility.contains("APPROVED") ? .green : Brand.crimson)
                }
                if let eligibilityError {
                    Text(eligibilityError).font(.footnote).foregroundStyle(Brand.crimson)
                }
            }
            Section("Add token (digitise)") {
                Button("Digitise this account") { Task { await digitise() } }
                    .disabled(accountNumber.trimmingCharacters(in: .whitespaces).isEmpty || digitising)
                if digitising {
                    HStack {
                        ProgressView()
                        Text("Digitising…").foregroundStyle(.gray)
                    }
                }
                // Not digitising: Cancel just closes. Digitising: cancellable only while the
                // request is still on the device (attestation, key setup); once it has been sent
                // the SDK refuses and the digitise finishes.
                if !digitiseSucceeded {
                    Button("Cancel", role: .destructive) { cancelDigitise() }
                }
                if let cancelNote, digitising {
                    Text(cancelNote).font(.footnote).foregroundStyle(.orange)
                }
                if let digitiseResult {
                    Text(digitiseResult).foregroundStyle(digitiseSucceeded ? .green : .white)
                }
                if digitiseSucceeded {
                    Button("Done — view wallet") { presentationMode.wrappedValue.dismiss() }
                        .foregroundStyle(Brand.crimson)
                }
                if let digitiseError {
                    Text(digitiseError).font(.footnote).foregroundStyle(Brand.crimson)
                }
            }
        }
        .navigationTitle("Add a token")
        .task { await loadBanks() }
    }

    private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespaces) }

    /// Checks the identity fields and signs in the customer they name. The token belongs to that
    /// customer, so if someone else is signed in the SDKs switch first. False (with a message on
    /// the form) when a field is blank; nothing is sent then.
    private func signInEnteredCustomer() -> Bool {
        formError = nil
        if trimmed(customerID).isEmpty { formError = "Enter the customer ID"; return false }
        if trimmed(accountName).isEmpty { formError = "Enter the account name"; return false }
        if !isPlausibleEmail(trimmed(email)) { formError = "Enter a valid email"; return false }
        if !DemoSession.isSignedIn || DemoSession.customerID != trimmed(customerID) {
            DemoSession.signIn(trimmed(customerID))
        }
        return true
    }

    /// Something@something.tld — enough to catch a slip; the issuer is the real check.
    private func isPlausibleEmail(_ value: String) -> Bool {
        value.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) != nil
    }

    /// The display name of the currently selected bank (for the stored token record).
    private var selectedBankName: String? {
        if case .loaded(let banks) = banksState {
            return banks.first(where: { $0.institutionCode == selectedInstitutionCode })?.name
        }
        return nil
    }

    private func loadBanks() async {
        banksState = .loading
        do {
            let trimmed = accountNumber.trimmingCharacters(in: .whitespaces)
            let list = try await VeyraWallet.shared.banks(
                accountNumber: trimmed.isEmpty ? nil : trimmed
            )
            // A read answers an outcome: no banks comes with the reason (offline above all).
            guard list.responseStatus == ResponseStatus.approved else {
                banksState = .failed(list.responseStatusReason == "NO_NETWORK_CONNECTION"
                    ? "No internet connection — connect and try again."
                    : "Could not load banks (\(list.responseStatusReason ?? list.responseStatus)).")
                return
            }
            let banks = list.banks
            // Keep the prefilled institution when it's in the list; otherwise select the first.
            if !banks.contains(where: { $0.institutionCode == selectedInstitutionCode }),
               let first = banks.first {
                selectedInstitutionCode = first.institutionCode
            }
            banksState = .loaded(banks)
        } catch {
            banksState = .failed(String(describing: error))
        }
    }

    private func checkEligibility() async {
        guard signInEnteredCustomer() else { return }
        checking = true
        defer { checking = false }
        eligibility = nil
        eligibilityError = nil
        do {
            let response = try await VeyraWallet.shared.verifyAccount(VerifyAccountParams(
                accountNumber: accountNumber.trimmingCharacters(in: .whitespaces),
                institutionCode: selectedInstitutionCode,
                walletAccountID: trimmed(email),
                accountHolderName: trimmed(accountName),
                accountNumberSource: .manual // the account number was keyed in by the user
            ))
            // Branch on the status; show the reason (the issuer's, or why it never reached Veyra).
            let reason = response.responseStatusReason.map { " (\($0))" } ?? ""
            eligibility = "\(response.responseStatus ?? "unknown")\(reason)\(response.message.map { " — \($0)" } ?? "")"
        } catch {
            eligibilityError = String(describing: error)
        }
    }

    private func digitise() async {
        guard signInEnteredCustomer() else { return }
        digitising = true
        defer { digitising = false }
        digitiseResult = nil
        digitiseSucceeded = false
        digitiseError = nil
        cancelNote = nil
        let requestID = UUID().uuidString
        clientRequestID = requestID
        defer { clientRequestID = nil }
        do {
            // Business inputs the wallet provider supplies:
            // APPROVE + TRUSTED/HIGHLY_TRUSTED + GOOD_ACTIVITY_HISTORY, MANUAL entry, and the
            // entered customer id as the consumer identifier. These are the app's calls to make —
            // the SDK never assumes them.
            let r = try await VeyraWallet.shared.digitise(DigitiseParams(
                accountNumber: accountNumber.trimmingCharacters(in: .whitespaces),
                institutionCode: selectedInstitutionCode,
                accountHolderName: trimmed(accountName),
                walletAccountID: trimmed(email),
                emailAddress: trimmed(email),
                recommendation: .approve,
                consumerIdentifier: trimmed(customerID),
                // Optional: an issuer's own app may leave it out (the backend refuses a non-issuer
                // app with BVN_REQUIRED). An empty field is sent as no BVN at all, never as "".
                bvn: trimmed(bvn).isEmpty ? nil : trimmed(bvn),
                accountHolderAddress: user.fullAddress,
                mobileNumber: user.mobileNumber,
                clientRequestID: requestID,
                accountNumberSource: .manual,
                deviceScore: .trusted,
                accountScore: .highlyTrusted,
                recommendationReasons: [.goodActivityHistory],
                bankName: selectedBankName
            ))
            // Cancelled before anything was sent: NOT_SENT / CANCELLED — close the screen.
            if r.responseStatus == ResponseStatus.notSent && r.responseStatusReason == "CANCELLED" {
                presentationMode.wrappedValue.dismiss()
                return
            }
            // Every digitise ends with an outcome. FAILED / DECLINED / NOT_SENT carry the reason;
            // digitise is never PENDING — an answer that never arrived is FAILED: add the token again.
            let stored = r.tokenStored ? " · token stored" : ""
            let tur = r.tokenUniqueReference.map { " · \($0)" } ?? ""
            let reason = r.responseStatusReason.map { " (\($0))" } ?? ""
            digitiseResult = "\(r.responseStatus ?? "unknown")\(reason) · \(r.responseCode ?? "-")\(tur)\(stored)"
            digitiseSucceeded = r.tokenStored
            // "Remove token" later names this add-token attempt by its ID.
            CardRequestIDs.record(r)
            // Sent, but no usable answer: the server may have created a token this phone never
            // received. Switch it off by this attempt's ID; the next "Add" is a new attempt.
            if Self.shouldDeactivateLostDigitise(r), let lostID = r.clientRequestID {
                let cleanup = try await VeyraWallet.shared.deactivateDigitise(clientRequestID: lostID)
                let answer = [cleanup.responseStatus, cleanup.responseStatusReason].compactMap { $0 }.joined(separator: " / ")
                digitiseResult = (digitiseResult ?? "") + "\nAny token this attempt created was switched off: \(answer)"
            }
        } catch {
            digitiseError = String(describing: error)
        }
    }

    /// Only a digitise that was sent and got no usable answer (`FAILED` with `NO_RESPONSE_RECEIVED` or
    /// `UPSTREAM_ERROR`) may have left a token on the server that this phone never received. Anything
    /// else created nothing or delivered its token, so there is nothing to switch off.
    static func shouldDeactivateLostDigitise(_ r: DigitiseResult) -> Bool {
        r.responseStatus == ResponseStatus.failed &&
            ["NO_RESPONSE_RECEIVED", "UPSTREAM_ERROR"].contains(r.responseStatusReason ?? "") &&
            !(r.clientRequestID ?? "").isEmpty
    }

    /// Cancel names this attempt's clientRequestID. The cancel answers at once; the digitise
    /// itself still delivers its own outcome to the `await` above.
    private func cancelDigitise() {
        guard digitising, let clientRequestID else {
            presentationMode.wrappedValue.dismiss()   // nothing running: just close
            return
        }
        switch VeyraWallet.shared.cancelDigitise(clientRequestID: clientRequestID) {
        case .cancelled:
            // The digitise ends NOT_SENT / CANCELLED; the await above closes the screen.
            break
        case .tooLateToCancelRequestAlreadySent:
            // Already with the issuer — keep waiting for its result.
            cancelNote = "This can no longer be cancelled"
        case .tooLateToCancelTaskAlreadyProcessed:
            // Already finished: keep waiting for the result it delivered.
            break
        case .noDigitisationInProgressForClientRequestID, .noPaymentInProgressForOrderID:
            // Nothing running under this ID: close.
            presentationMode.wrappedValue.dismiss()
        }
    }
}
