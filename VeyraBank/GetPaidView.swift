// Get paid (softpos) — the merchant-side payment flow: amount entry (merchant-active gated,
// status auto-refreshed on entry) → payment-method choice → waiting screen. Both acceptance
// rails are wired: the QR (MPM) rail renders a scannable payment code, and the tap rail arms
// the CoreNFC reader through the shared EMV kernel — the dialogue runs to the ARQC; settlement
// follows with the shared payment client. The QR screen obtains a
// gateway-signed payment context (payments.createContext), renders it, and polls the
// context lifecycle until the customer's push settles. Registration/edit lives behind
// Home's settings gear (MerchantSettingsView), and Home gates this screen until a merchant
// is registered. Terminal outcomes (approved/declined/failed, both rails) show Done and hold
// for 60s before returning to Home on their own.
import CoreImage.CIFilterBuiltins
import SwiftUI
import VeyraSDK
import VeyraSoftPOS

struct GetPaidView: View {
    private enum Page {
        case amountEntry
        case method
        case qr
        case tap
        // CPM: scan the customer's payment QR → confirm its own amount → charge.
        case scanCustomerQr
        case confirmCustomerQr(ScannedCustomerQr)
        case chargingCustomerQr
        case customerQrResult(approved: Bool, detail: String?)
        // Merchant transaction history + receipts, nested inside the Get-paid flow.
        case transactions
    }

    /// Once a payment reaches a terminal outcome (approved/declined/failed), the screen HOLDS for
    /// this long and then returns to Home on its own — the merchant shouldn't have to touch
    /// anything between customers, but should have time to read the outcome to the customer.
    /// Done returns immediately, throughout the hold.
    private static let autoReturnDelayNanos: UInt64 = 60_000_000_000
    // How often the QR page re-reads the sale's stored row. A read of the phone's own store:
    // nothing is sent. How often the gateway is asked is the SDK's business, not this screen's.
    private static let qrRowWatchNanos: UInt64 = 1_000_000_000

    @Environment(\.presentationMode) private var presentationMode
    @State private var page: Page = .amountEntry
    // Where the transactions list returns to — it is reachable from both the amount-entry
    // page and the method page.
    @State private var transactionsReturn: Page = .amountEntry
    // The just-completed payment's merchant reference (set per rail at outcome)
    // drives the result screens' View receipt CTA — all rails, incl. CPM.
    @State private var lastPaymentReference: String?
    @State private var resultReceipt: MerchantReceipt?
    @State private var resultReceiptError = false
    // Whether the result screen offers View receipt at all. Checked against the SDK when the
    // result changes: `receipt(...)` returns nil while the payment is PENDING or ACCEPTED (no
    // receipt exists yet), and then there is no button rather than one that always fails.
    @State private var resultReceiptOffered = false
    @State private var autoReturnTask: Task<Void, Never>?
    // Beneficiary credit confirmation on the CPM and MPM results. Polling is
    // SDK-owned and app-scoped — never screen-scoped: the SDK's background sweep keeps asking
    // the merchant's bank (exponential backoff, up to 30 days) for as long as the app runs,
    // whatever screen is up, and persists each answer to its transaction store. This screen only
    // RENDERS that store: it re-reads the sale's row every few seconds while a result is
    // visible, shows "Confirming credit…" once the row says the bank supports confirmation, and
    // flips the line when the sweep stamps the answer. Leaving the screen stops the rendering
    // only — the SDK keeps polling, and history/transaction views show the updated state on
    // return. (iOS suspends timers with the app: the sweep runs while the app is alive and
    // resumes with it — no OS background execution, by design.) Every terminal result holds for
    // `autoReturnDelayNanos` and then returns Home; while a sale is WAITING (the row says the
    // bank supports confirmation) that hold is cancelled — the screen must not vanish mid-wait —
    // and a fresh hold starts once the answer is on screen. Done dismisses immediately at every
    // point. The watch drives the screen only: it never starts or stops the SDK's polling.
    private enum CreditConfirmState { case waiting, received, unable }
    @State private var creditConfirmState: CreditConfirmState?
    @State private var creditWatchTask: Task<Void, Never>?
    // A PENDING or ACCEPTED sale on the result page. Neither is final: PENDING means the outcome
    // isn't known yet (the customer may have been charged), ACCEPTED means the customer was
    // debited and the credit to the merchant's bank is queued. The page says so, offers no
    // receipt and no credit confirmation, and does not auto-return. The SDK keeps checking
    // whatever screen is up; this screen only re-reads the stored row and shows the status in
    // place as it moves (PENDING → ACCEPTED → final; see `watchOpenPayment`).
    private enum AcceptedState: Equatable {
        case waiting(status: String)
        case settled(status: String, reason: String?)

        var isWaiting: Bool { if case .waiting = self { return true } else { return false } }
    }
    @State private var acceptedState: AcceptedState?
    @State private var acceptedWatchTask: Task<Void, Never>?
    @State private var customerQrScanHint: String?
    @State private var merchant: StoredMerchant?
    @State private var amountText = ""
    // Live MPM rail: context create → QR render → stored-row watch.
    private enum QrState {
        case creating
        case live(UIImage)
        case failed(String)
        case settled(approved: Bool, responseCode: String?)
        /// The push was accepted (customer debited, credit queued): the QR is down, not final yet.
        case accepted
        /// Claimed-PENDING: a wallet has claimed the QR and its payment has no outcome yet. The QR
        /// is down; the page waits for the outcome.
        case claimedPending
    }
    @State private var qrState: QrState = .creating
    @State private var qrTask: Task<Void, Never>?
    // Tap rail: CoreNFC reader + shared kernel; events drive this screen state.
    private enum TapState {
        case waiting                       // armed — hold the phones together
        case dialogue                      // token connected, kernel dialogue running
        case result(TapResult)
        case failed(String)
    }
    @State private var tapState: TapState = .waiting
    @State private var tapHint: String?
    // The retry rule for your order ID: an order can have several attempts. After NOT_SENT, RETRY,
    // DECLINED or FAILED no money moved, so the retry reuses it; after APPROVED, ACCEPTED or PENDING (or a
    // status this build does not know) the order is paid or may be, so the next sale takes a fresh one.
    @State private var retryOrderID: String?
    @State private var currentOrderID = ""
    // "This can no longer be cancelled" — shown when Cancel arrives after the request has left the
    // phone; the payment carries on and its own result still arrives.
    @State private var cancelNote: String?
    @FocusState private var amountFocused: Bool

    /// A blank/absent status is treated as active
    /// (legacy stored merchants); only an explicit non-ACTIVE status locks the button.
    private var isActive: Bool {
        guard let status = merchant?.merchantStatus, !status.isEmpty else { return true }
        return status.uppercased() == "ACTIVE"
    }

    private var amountMinorUnits: Int64? {
        let trimmed = amountText.trimmingCharacters(in: .whitespaces)
        guard let value = Decimal(string: trimmed), value > 0 else { return nil }
        return NSDecimalNumber(decimal: value * 100).int64Value
    }

    private var formattedAmount: String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "NGN"
        let naira = Double(amountMinorUnits ?? 0) / 100
        return formatter.string(from: NSNumber(value: naira)) ?? "₦\(naira)"
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch page {
            case .amountEntry: amountEntry
            case .method: methodChoice
            case .tap: tapWaiting
            case .qr: qrWaiting
            case .scanCustomerQr: customerQrScanner
            case .confirmCustomerQr(let scanned): customerQrConfirm(scanned)
            case .chargingCustomerQr: chargingCustomerQr
            case .customerQrResult(let approved, let detail): customerQrResult(approved, detail)
            case .transactions: MerchantTransactionsView { page = transactionsReturn }
            }
        }
        .navigationTitle("Get paid")
        // Mode is SDK-managed: the tap session claims SOFTPOS when it starts and releases it
        // when it ends — no screen choreography needed here.
        .onAppear {
            merchant = VeyraSoftPOS.shared.storedMerchantData()
        }
        .onDisappear {
            autoReturnTask?.cancel()
            stopCreditConfirmationWatch()
        }
        // Entering the amount screen while not active kicks an immediate
        // backend status check so the screen unlocks as soon as the merchant goes active.
        .task { await refreshStatusIfInactive() }
        // Re-decide whether View receipt is offered whenever the result's payment or its
        // open/final state changes, e.g. when an open sale turns final in place.
        .task(id: resultReceiptKey) { await checkResultReceipt() }
        // The post-payment receipt sheet + failure alert, reachable from any
        // result surface (tap / MPM / CPM).
        .sheet(item: Binding(get: { resultReceipt.map { ReceiptBox(receipt: $0) } },
                             set: { if $0 == nil { resultReceipt = nil } })) { box in
            ReceiptView(receipt: box.receipt) { resultReceipt = nil }
        }
        .alert("Receipt unavailable", isPresented: $resultReceiptError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Couldn't build the receipt for this payment — find it under View transactions.")
        }
    }

    /// The result screens' View receipt CTA (all rails). Pauses the auto-return
    /// so the sheet isn't dismissed under the merchant; failures alert, never a dead tap.
    @ViewBuilder
    private var viewReceiptButton: some View {
        if let reference = lastPaymentReference, acceptedState?.isWaiting != true, resultReceiptOffered {
            Button("View receipt") {
                autoReturnTask?.cancel()
                Task { @MainActor in
                    if let receipt = try? await VeyraSoftPOS.shared.receipt(merchantTransactionReference: reference) {
                        resultReceipt = receipt
                    } else {
                        resultReceiptError = true
                    }
                }
            }
            .font(.footnote)
            .tint(.white)
        }
    }

    private var resultReceiptKey: String {
        "\(lastPaymentReference ?? "")|\(acceptedState?.isWaiting == true)"
    }

    /// Only an APPROVED, DECLINED or FAILED payment has a receipt: none while PENDING or ACCEPTED
    /// and none for RETRY. Offer the button only when the stored row has one of those statuses
    /// and the SDK has a receipt. The tap still fetches it fresh (the credit facts may have
    /// landed since). A failed check is not "no receipt": the button stays, and its tap alerts if
    /// it fails again.
    private func checkResultReceipt() async {
        guard let reference = lastPaymentReference, acceptedState?.isWaiting != true else {
            resultReceiptOffered = false
            return
        }
        resultReceiptOffered = false
        do {
            let row = try await VeyraSoftPOS.shared.transaction(merchantTransactionReference: reference)
            guard let status = row?.status,
                  [ResponseStatus.approved, ResponseStatus.declined, ResponseStatus.failed].contains(status)
            else { return }
            let receipt = try await VeyraSoftPOS.shared.receipt(merchantTransactionReference: reference)
            if !Task.isCancelled { resultReceiptOffered = receipt != nil }
        } catch {
            if !Task.isCancelled { resultReceiptOffered = true }
        }
    }

    private var amountEntry: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("Enter amount")
                .font(.title3).bold()
                .foregroundStyle(.white)
            TextField("0.00", text: $amountText)
                .keyboardType(.decimalPad)
                .focused($amountFocused)
                .multilineTextAlignment(.center)
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.white)
                .padding()
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.08)))
            if !isActive {
                Text("Your merchant account is not active. Please contact support to accept payments.")
                    .font(.footnote)
                    .foregroundStyle(Brand.crimson)
                    .multilineTextAlignment(.center)
            }
            Button {
                amountFocused = false
                page = .method
            } label: {
                Text("Process payment")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!isActive || amountMinorUnits == nil)
            // CPM: the customer's QR carries its own cryptogram-bound amount —
            // no amount entry on this side; the merchant confirms what the QR says.
            Button {
                amountFocused = false
                page = .scanCustomerQr
            } label: {
                Label("Scan customer QR", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .disabled(!isActive)
            // The transactions list is reachable straight from the
            // Get-paid landing page, and viewing history needs no
            // amount and no active merchant — so no `isActive` gate.
            Button {
                amountFocused = false
                transactionsReturn = .amountEntry
                page = .transactions
            } label: {
                Label("View transactions", systemImage: "list.bullet.rectangle")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.bordered)
            .tint(.white)
            Spacer()
            if let merchant {
                Text("\(merchant.merchantName) · \(merchant.merchantID) · \(merchant.merchantStatus ?? "ACTIVE")")
                    .font(.footnote).foregroundStyle(.gray)
            }
        }
        .padding()
        .onAppear { amountFocused = true }
    }

    /// The two acceptance options — customer scans a QR, or taps their phone.
    private var methodChoice: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("How will your customer pay?")
                .font(.title3).bold()
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            Text(formattedAmount)
                .font(.system(size: 40, weight: .bold))
                .foregroundStyle(.white)
                .padding(.bottom, 16)
            Button {
                page = .qr
                startQrPayment()
            } label: {
                Label("Scan QR code", systemImage: "qrcode")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            Button {
                page = .tap
                startTapPayment()
            } label: {
                Label("Tap to pay", systemImage: "wave.3.right")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.bordered)
            // Transactions live inside the Get-paid flow, not a top-level Home entry.
            Button {
                transactionsReturn = .method
                page = .transactions
            } label: {
                Label("View transactions", systemImage: "list.bullet.rectangle")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.bordered)
            .tint(.white)
            Spacer()
            Button("Back") { page = .amountEntry }
                .buttonStyle(.bordered)
        }
        .padding()
    }

    private var qrWaiting: some View {
        VStack(spacing: 24) {
            Spacer()
            Text("Scan to pay")
                .font(.title3).bold()
                .foregroundStyle(.white)
            Text(formattedAmount)
                .font(.system(size: 44, weight: .bold))
                .foregroundStyle(.white)
            // The QR is the gateway-signed PaymentContext
            // from createContext; the outcome arrives on the sale's stored row.
            switch qrState {
            case .creating:
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.white.opacity(0.08))
                    .frame(width: 220, height: 220)
                    .overlay(ProgressView().tint(.white))
                Text("Creating your payment code…")
                    .font(.footnote).foregroundStyle(.gray)
            case .live(let image):
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 200, height: 200)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 14).fill(.white))
                Text("Ask your customer to scan this code")
                    .font(.footnote).foregroundStyle(.gray)
            case .failed(let message):
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.white.opacity(0.08))
                    .frame(width: 220, height: 220)
                    .overlay(
                        Text(message)
                            .font(.footnote).foregroundStyle(.gray)
                            .multilineTextAlignment(.center)
                            .padding()
                    )
            case .settled(let approved, let responseCode):
                VStack(spacing: 8) {
                    Image(systemName: approved ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(approved ? .green : .red)
                    Text(approved ? "Payment successful" : "Payment declined")
                        .font(.title3).bold()
                        .foregroundStyle(.white)
                    Text("Customer paid by QR · \(responseCode ?? "-")")
                        .font(.footnote).foregroundStyle(.gray)
                    // Beneficiary credit confirmation — waits, then flips when the
                    // SDK's sweep learns the merchant's bank received the funds.
                    switch creditConfirmState {
                    case .waiting:
                        Text("Confirming credit with merchant bank…")
                            .font(.footnote).foregroundStyle(.orange)
                    case .received:
                        Text("Funds received by merchant bank")
                            .font(.footnote).foregroundStyle(.green)
                    case .unable:
                        Text("Bank credit could not be confirmed")
                            .font(.footnote).foregroundStyle(.red)
                    case nil:
                        EmptyView()
                    }
                    viewReceiptButton
                }
            case .claimedPending:
                VStack(spacing: 8) {
                    Image(systemName: "clock.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(.orange)
                    Text("Payment pending")
                        .font(.title3).bold()
                        .foregroundStyle(.white)
                    Text("A customer has scanned this code and the payment is being processed. Wait for approval before releasing goods. The app keeps checking and will show the result here.")
                        .font(.footnote).foregroundStyle(.gray)
                        .multilineTextAlignment(.center).padding(.horizontal)
                }
            case .accepted:
                if let outcome = acceptedOutcome {
                    VStack(spacing: 8) {
                        Image(systemName: outcome.icon)
                            .font(.system(size: 64))
                            .foregroundStyle(outcome.color)
                        Text(outcome.title)
                            .font(.title3).bold()
                            .foregroundStyle(.white)
                        Text(outcome.message)
                            .font(.footnote).foregroundStyle(.gray)
                            .multilineTextAlignment(.center).padding(.horizontal)
                        switch creditConfirmState {
                        case .waiting:
                            Text("Confirming credit with merchant bank…")
                                .font(.footnote).foregroundStyle(.orange)
                        case .received:
                            Text("Funds received by merchant bank")
                                .font(.footnote).foregroundStyle(.green)
                        case .unable:
                            Text("Bank credit could not be confirmed")
                                .font(.footnote).foregroundStyle(.red)
                        case nil:
                            EmptyView()
                        }
                        viewReceiptButton
                    }
                }
            }
            Spacer()
            if let cancelNote, case .creating = qrState {
                Text(cancelNote).font(.footnote).foregroundStyle(.orange)
            }
            Button(qrFinished ? "Done" : "Cancel", role: qrFinished ? ButtonRole?.none : .destructive) {
                if qrFinished {
                    qrTask?.cancel()
                    stopCreditConfirmationWatch()
                    returnToHome()
                } else if case .creating = qrState {
                    // While the QR is being created, cancel the create by its order ID.
                    cancelPayment {
                        qrTask?.cancel()
                        stopCreditConfirmationWatch()
                        page = .amountEntry
                    }
                } else {
                    // The QR is showing: nothing is in flight on the phone — just leave.
                    qrTask?.cancel()
                    stopCreditConfirmationWatch()
                    page = .amountEntry
                }
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .onDisappear {
            // Leaving the screen: stop a create still on the phone (by order ID).
            if case .creating = qrState { _ = VeyraSoftPOS.shared.cancelPayment(merchantOrderID: currentOrderID) }
            qrTask?.cancel()
            stopCreditConfirmationWatch()
            // Stop the SDK expiry watch so its callback can't fire into a dismissed view.
            VeyraSoftPOS.shared.cancelQrExpiry()
        }
    }

    /// Terminal QR outcomes (settled either way, expired, create failed) — Done + auto-return.
    private var qrFinished: Bool {
        switch qrState {
        case .settled, .failed, .accepted, .claimedPending: return true
        case .creating, .live: return false
        }
    }

    /// Create the gateway-signed context, render it, and watch the sale's stored row until the
    /// push is claimed, settles or the QR expires. The SDK does the asking.
    private func startQrPayment() {
        qrTask?.cancel()
        qrState = .creating
        cancelNote = nil
        lastPaymentReference = nil
        stopCreditConfirmationWatch()
        creditConfirmState = nil
        acceptedState = nil
        guard merchant != nil else {
            qrState = .failed("Register as a merchant first")
            scheduleAutoReturn()
            return
        }
        let amount = amountMinorUnits ?? 0
        qrTask = Task {
            do {
                let context = try await VeyraSoftPOS.shared.createPaymentContext(
                    amountMinorUnits: amount,
                    currency: SampleData.personal.currencyCode,
                    // Your own order id — required; a retry after an attempt that moved no money
                    // reuses it. The transaction reference is the SDK's to mint.
                    merchantOrderID: takeOrderID(),
                    onExpired: {
                        // The SDK owns the expiry timer; drop the live QR to the expired
                        // placeholder the moment it fires (an expired QR must not stay
                        // scannable), rather than waiting for the SDK's next check to drop the row.
                        qrState = .failed("This payment code has expired — please start a new payment")
                        scheduleAutoReturn()
                    }
                )
                settleOrderID(responseStatus: context.responseStatus)
                // Cancelled before it was sent: nothing was created — back to amount entry (the
                // order ID is kept for the retry).
                if context.responseStatus == ResponseStatus.notSent && context.responseStatusReason == "CANCELLED" {
                    page = .amountEntry
                    return
                }
                // Creating the QR ends with an outcome: render it only when it was made.
                guard context.responseStatus == ResponseStatus.approved,
                      let txRef = context.txRef, let payload = context.mpmPayload else {
                    switch context.responseStatusReason {
                    case "DUPLICATE_MERCHANT_ORDER_ID":
                        qrState = .failed(duplicateOrderMessage(originalStatus: context.originalPayment?.responseStatus))
                    case "NO_NETWORK_CONNECTION":
                        qrState = .failed("No internet connection — connect and try again")
                    default:
                        qrState = .failed("Could not create the payment code (\(context.responseStatusReason ?? context.responseStatus)) — please try again")
                    }
                    scheduleAutoReturn()
                    return
                }
                guard let image = Self.makeQR(payload: payload) else {
                    qrState = .failed("Could not render the payment code — please try again")
                    scheduleAutoReturn()
                    return
                }
                qrState = .live(image)
                // Watch the sale's stored row until the QR is used or gone. The SDK checks the QR
                // with the gateway by itself, as often as the gateway asks it to, and writes each
                // answer onto the row. This loop reads the phone's own store and sends nothing.
                watch: while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: Self.qrRowWatchNanos)
                    // Only a setup mistake throws; it says nothing about the row.
                    let row: MerchantTransaction?
                    do {
                        row = try await VeyraSoftPOS.shared.transaction(merchantTransactionReference: txRef)
                    } catch {
                        continue
                    }
                    switch QrRowStates.merchantQr(rowExists: row != nil, status: row?.status, isQrClaimed: row?.isQrClaimed) {
                    case .waiting:
                        continue
                    case .gone:
                        // The QR expired unpaid: the SDK drops the row, because no payment happened.
                        qrState = .failed("This payment code has expired — please start a new payment")
                        scheduleAutoReturn()
                        break watch
                    case .accepted:
                        // The customer's bank accepted the push (debited, credit queued). The QR
                        // comes down and the page waits for the final status.
                        lastPaymentReference = txRef
                        VeyraSoftPOS.shared.cancelQrExpiry()
                        qrState = .accepted
                        watchOpenPayment(reference: txRef, status: ResponseStatus.accepted)
                        break watch
                    case .final:
                        showQrSaleSettled(reference: txRef, row: row)
                        break watch
                    case .claimedPending:
                        // A wallet has claimed the QR and its payment has no outcome yet: nobody
                        // else can pay this code, so it comes down and the page waits.
                        VeyraSoftPOS.shared.cancelQrExpiry()
                        qrState = .claimedPending
                        watchClaimedPendingPayment(reference: txRef)
                        break watch
                    }
                }
            } catch is CancellationError {
                // Page left / new QR requested.
            } catch {
                // Only a setup mistake throws.
                qrState = .failed("Could not create the payment code: \(error.localizedDescription)")
                scheduleAutoReturn()
            }
        }
    }

    /// A merchant QR sale reached its final status: approved, or not (declined, failed).
    private func showQrSaleSettled(reference: String, row: MerchantTransaction?) {
        let approved = row?.status == ResponseStatus.approved
        // The QR's reference is the recorded transaction's reference.
        lastPaymentReference = reference
        // Settled: stop the expiry watch so it can't overwrite the outcome later.
        VeyraSoftPOS.shared.cancelQrExpiry()
        qrState = .settled(approved: approved, responseCode: row?.responseCode)
        // An approved sale waits on credit confirmation too. The row learns whether the bank
        // supports it moments after the approval and the SDK does the checking, so this screen
        // just watches the stored row. The normal 60s hold is armed either way; the watch cancels
        // it if the row turns out to say the bank supports confirmation.
        scheduleAutoReturn()
        if approved {
            watchCreditConfirmation(reference: reference, initialWaiting: row?.isCreditConfirmationSupported == true)
        }
    }

    /// Claimed-PENDING: a customer's wallet has claimed the QR and its payment has no outcome yet.
    /// The QR is down; hold the page (no auto-return) and re-read the sale's stored row until it
    /// says more. Render-only: the SDK owns the checking and keeps at it when this screen is gone.
    private func watchClaimedPendingPayment(reference: String) {
        acceptedWatchTask?.cancel()
        cancelAutoReturn()
        acceptedWatchTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.qrRowWatchNanos)
                guard !Task.isCancelled else { return }
                let row: MerchantTransaction?
                do {
                    row = try await VeyraSoftPOS.shared.transaction(merchantTransactionReference: reference)
                } catch {
                    continue
                }
                switch QrRowStates.merchantQr(rowExists: row != nil, status: row?.status, isQrClaimed: row?.isQrClaimed) {
                case .claimedPending:
                    continue
                case .accepted:
                    // Debited, credit queued: the accepted page takes over the wait.
                    acceptedWatchTask = nil
                    lastPaymentReference = reference
                    qrState = .accepted
                    watchOpenPayment(reference: reference, status: ResponseStatus.accepted)
                    return
                case .final:
                    acceptedWatchTask = nil
                    showQrSaleSettled(reference: reference, row: row)
                    return
                case .waiting, .gone:
                    // The wallet's payment was never sent to its bank, so the gateway released
                    // the QR (or it has since expired unpaid). Nothing was charged.
                    acceptedWatchTask = nil
                    qrState = .failed("The customer's payment was not sent to their bank and nothing was charged — please start a new payment")
                    scheduleAutoReturn()
                    return
                }
            }
        }
    }

    private var tapWaiting: some View {
        VStack(spacing: 24) {
            Spacer()
            Text("Tap to pay")
                .font(.title3).bold()
                .foregroundStyle(.white)
            Text(formattedAmount)
                .font(.system(size: 44, weight: .bold))
                .foregroundStyle(.white)
            switch tapState {
            case .waiting:
                Image(systemName: "wave.3.right.circle")
                    .font(.system(size: 64)).foregroundStyle(.blue)
                Text(tapHint ?? "Hold the customer's phone against yours")
                    .font(.footnote).foregroundStyle(.gray)
                    .multilineTextAlignment(.center)
            case .dialogue:
                ProgressView().tint(.white).scaleEffect(1.6)
                // The sub-phase events narrate this window — token read, request sent, response
                // received — so the merchant sees progress instead of one static line.
                Text(tapHint ?? "Reading — hold steady…")
                    .font(.footnote).foregroundStyle(.gray)
            case .result(let result):
                // Map the kernel outcome to a merchant-facing result — never surface
                // the raw server/kernel error string.
                let outcome = acceptedOutcome
                    ?? TapOutcome(status: result.responseStatus, reason: result.responseStatusReason,
                                  originalStatus: result.originalPayment?.responseStatus)
                Image(systemName: outcome.icon)
                    .font(.system(size: 64))
                    .foregroundStyle(outcome.color)
                Text(outcome.title)
                    .font(.title3).bold().foregroundStyle(.white)
                Text(outcome.message)
                    .font(.footnote).foregroundStyle(.gray)
                    .multilineTextAlignment(.center).padding(.horizontal)
                // The tap rail reaches the same beneficiary credit-confirmation wait the QR rails
                // show — an approved tap result carries the credit facts.
                switch creditConfirmState {
                case .waiting:
                    Text("Confirming credit with merchant bank…")
                        .font(.footnote).foregroundStyle(.orange)
                case .received:
                    Text("Funds received by merchant bank")
                        .font(.footnote).foregroundStyle(.green)
                case .unable:
                    Text("Bank credit could not be confirmed")
                        .font(.footnote).foregroundStyle(.red)
                case nil:
                    EmptyView()
                }
                viewReceiptButton
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 48)).foregroundStyle(.orange)
                Text(message)
                    .font(.footnote).foregroundStyle(.gray)
                    .multilineTextAlignment(.center).padding(.horizontal)
            }
            if let cancelNote, !tapFinished {
                Text(cancelNote).font(.footnote).foregroundStyle(.orange)
            }
            Spacer()
            Button(tapFinished ? "Done" : "Cancel", role: tapFinished ? ButtonRole?.none : .destructive) {
                if tapFinished {
                    returnToHome()
                } else {
                    // Cancel names the payment by its order ID. Before it is sent the reader stops
                    // and the tap's `.result` arrives NOT_SENT / CANCELLED (handled there).
                    cancelPayment {
                        page = .amountEntry
                    }
                }
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .onDisappear {
            // Leaving the screen: cancel a tap still on the phone by its order ID. One already
            // sent is not cancelled — it runs to its result, which the SDK records.
            if !tapFinished { _ = VeyraSoftPOS.shared.cancelPayment(merchantOrderID: currentOrderID) }
            // Render-only watch: stopping it stops the screen re-reading the store, never the
            // SDK's own credit polling, which is app-scoped.
            stopCreditConfirmationWatch()
        }
    }

    /// Terminal tap outcomes (result of any status, or reader failure) — Done + auto-return.
    private var tapFinished: Bool {
        switch tapState {
        case .result, .failed: return true
        case .waiting, .dialogue: return false
        }
    }

    /// The order ID for this attempt: the one kept from an attempt that moved no money, or a fresh one.
    private func takeOrderID() -> String {
        let id = retryOrderID ?? SampleData.nextOrderID()
        retryOrderID = nil
        currentOrderID = id
        return id
    }

    /// After an outcome: an order can have several attempts, so keep the order ID for the retry unless
    /// the order is paid or may be — after NOT_SENT, RETRY, DECLINED or FAILED no money moved.
    private func settleOrderID(responseStatus: String?) {
        let reusable = [ResponseStatus.notSent, ResponseStatus.retry,
                        ResponseStatus.declined, ResponseStatus.failed]
        retryOrderID = responseStatus.map(reusable.contains) == true ? currentOrderID : nil
    }

    /// Arm the CoreNFC reader for one tap; kernel dialogue events drive the screen —
    /// unsupported targets keep the reader armed with a hint, mirroring a physical terminal.
    private func startTapPayment() {
        tapState = .waiting
        tapHint = nil
        cancelNote = nil
        lastPaymentReference = nil
        stopCreditConfirmationWatch()
        creditConfirmState = nil
        acceptedState = nil
        let request = TapRequest(
            amountMinorUnits: amountMinorUnits ?? 0,
            // Your own order id — required; reused to retry an attempt that moved no money (NOT_SENT,
            // RETRY, DECLINED, FAILED). The transaction reference is the SDK's to mint.
            merchantOrderID: takeOrderID()
        )
        let onEvent: @Sendable (TapEvent) -> Void = { event in
            switch event {
            case .cardDetected:
                tapState = .dialogue
            case .unsupportedCard:
                tapState = .waiting
                tapHint = "Token not supported — ask for their Veyra wallet and try again"
            // The four tap sub-phases. The first is the customer's phone leaving the field
            // mid-read — a "hold steady" hint, not an outcome; the other three narrate the
            // online window.
            case .cardContactLost:
                tapHint = "Contact lost — hold the phones together"
            case .cardReadingComplete:
                tapState = .dialogue
                tapHint = "Token read — you can take the phone away"
            case .sendingRequestOnline:
                tapHint = "Contacting the bank…"
            case .receivingOnlineResponse:
                tapHint = "Bank responded — finishing up…"
            case .ended(let outcome):
                if outcome != .cancelled {
                    tapState = .failed("Reader ended (\(outcome.rawValue)) — please try again")
                    scheduleAutoReturn()
                }
            case .result(let result):
                settleOrderID(responseStatus: result.responseStatus)
                // Cancelled before it was sent (Cancel / leaving): nothing was charged — back to
                // amount entry; the order ID is kept for the retry.
                if result.responseStatus == ResponseStatus.notSent && result.responseStatusReason == "CANCELLED" {
                    page = .amountEntry
                    return
                }
                lastPaymentReference = result.merchantTransactionReference
                tapState = .result(result)
                tapHint = nil
                // An approved tap carries the credit facts, so it enters the same "confirming
                // credit" wait as the QR rails. The watch renders the stored row and owns only
                // this result's hold — the polling is the SDK's, app-scoped.
                // PENDING and ACCEPTED are not final: no hold, no receipt, no credit confirmation. Wait.
                if result.responseStatus == ResponseStatus.accepted || result.responseStatus == ResponseStatus.pending {
                    watchOpenPayment(reference: result.merchantTransactionReference, status: result.responseStatus)
                    return
                }
                scheduleAutoReturn()
                if result.responseStatus == "APPROVED", let reference = result.merchantTransactionReference {
                    watchCreditConfirmation(
                        reference: reference,
                        initialWaiting: result.isCreditConfirmationSupported == true
                    )
                }
            }
        }
        do {
            // Refusals (blank order ID, the wallet's payment in flight) arrive as a NOT_SENT
            // .result; only a setup mistake throws.
            try VeyraSoftPOS.shared.tap.start(request, onEvent: onEvent)
        } catch {
            tapState = .failed("Could not arm the reader: \(error.localizedDescription)")
            scheduleAutoReturn()
        }
    }

    // A terminal outcome holds for [autoReturnDelayNanos] and then returns to Home, so the
    // merchant lands back on the main menu even without touching the screen; pressing Done
    // (or leaving the screen) cancels the hold and returns immediately.

    // ── CPM: scan the customer's payment QR ──────────────────────────────────────────────────

    private var customerQrScanner: some View {
        ZStack {
            QrScannerView { payload in handleCustomerQrScan(payload) }
                .ignoresSafeArea()
            VStack {
                Spacer()
                if let customerQrScanHint {
                    Text(customerQrScanHint)
                        .font(.footnote)
                        .padding(10)
                        .background(.black.opacity(0.7), in: Capsule())
                        .foregroundStyle(.white)
                }
                Button("Cancel") { page = .amountEntry }
                    .tint(.white)
                    .padding(.bottom, 24)
            }
        }
    }

    private func handleCustomerQrScan(_ payload: String) {
        guard case .scanCustomerQr = page else { return } // one transition per scan session
        Task { @MainActor in
            // NOT_SENT / INVALID_REQUEST means "not a payment QR": transient hint, stay armed.
            if let inspection = try? await VeyraSoftPOS.shared.inspectCustomerQr(payload),
               let scanned = inspection.qr {
                page = .confirmCustomerQr(scanned)
            } else {
                customerQrScanHint = "Not a payment code — try again"
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                customerQrScanHint = nil
            }
        }
    }

    private func customerQrConfirm(_ scanned: ScannedCustomerQr) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Text("Charge customer?")
                .font(.title3).bold().foregroundStyle(.white)
            Text("₦\(Double(scanned.amountMinorUnits) / 100, specifier: "%.2f")")
                .font(.system(size: 40, weight: .semibold)).foregroundStyle(.white)
            // The QR carries the token's display name ("AFRIGO ****1234"); older QRs carry
            // none, so fall back to the last four.
            Text("\(scanned.cardholderName ?? "Card •••• \(scanned.maskedCard)") · amount read from the customer's QR")
                .font(.footnote).foregroundStyle(.gray)
            Button {
                chargeCustomerQr(scanned)
            } label: {
                Text("Charge").frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            Button("Cancel") { page = .amountEntry }
                .tint(.white)
            Spacer()
        }
        .padding()
    }

    /// The charge in flight: progress plus Cancel, which stops it while it is still on the phone.
    private var chargingCustomerQr: some View {
        VStack(spacing: 20) {
            ProgressView("Charging…").tint(.white).foregroundStyle(.white)
            if let cancelNote {
                Text(cancelNote).font(.footnote).foregroundStyle(.orange)
            }
            Button("Cancel", role: .destructive) {
                cancelPayment { page = .amountEntry }
            }
            .buttonStyle(.bordered)
        }
        .onDisappear {
            // Leaving the screen: cancel a charge still on the phone by its order ID. One already
            // sent is not cancelled — it runs to its result, which the SDK records.
            _ = VeyraSoftPOS.shared.cancelPayment(merchantOrderID: currentOrderID)
        }
    }

    /// Cancel the payment in flight by the order ID it was started with — the same call for the
    /// tap, the CPM charge and the MPM QR create. The cancel answers at once; the payment itself
    /// still delivers its own outcome (NOT_SENT / CANCELLED when the cancel won), which the rail's
    /// result handler turns into "back to amount entry". `goBack` runs when there is nothing in
    /// flight to wait for.
    private func cancelPayment(goBack: () -> Void) {
        switch VeyraSoftPOS.shared.cancelPayment(merchantOrderID: currentOrderID) {
        case .cancelled:
            // The rail's own result (NOT_SENT / CANCELLED) takes the screen back.
            break
        case .tooLateToCancelRequestAlreadySent:
            // Already with the bank: keep waiting for the result.
            cancelNote = "This can no longer be cancelled"
        case .tooLateToCancelTaskAlreadyProcessed:
            // Already finished: its result is the answer and is (about to be) on screen.
            break
        case .noPaymentInProgressForOrderID, .noDigitisationInProgressForClientRequestID:
            // Nothing in flight under this order ID: just go back.
            goBack()
        }
    }

    private func chargeCustomerQr(_ scanned: ScannedCustomerQr) {
        page = .chargingCustomerQr
        cancelNote = nil
        lastPaymentReference = nil
        stopCreditConfirmationWatch()
        creditConfirmState = nil
        acceptedState = nil
        Task { @MainActor in
            do {
                let outcome = try await VeyraSoftPOS.shared.chargeCustomerQr(
                    scanned,
                    // Yours, never a key — reused to retry an attempt that moved no money.
                    merchantOrderID: takeOrderID()
                )
                settleOrderID(responseStatus: outcome.responseStatus)
                // Cancelled before it was sent: nothing was charged — back to amount entry.
                if outcome.responseStatus == ResponseStatus.notSent && outcome.responseStatusReason == "CANCELLED" {
                    page = .amountEntry
                    return
                }
                // A delivered outcome (approved or declined) is recorded under the reference the
                // SDK minted and the gateway echoed — never one the app made up.
                lastPaymentReference = outcome.merchantTransactionReference
                let reason = outcome.responseStatusReason.map { " · \($0)" } ?? ""
                page = .customerQrResult(
                    approved: outcome.approved,
                    detail: outcome.responseStatusReason == "DUPLICATE_MERCHANT_ORDER_ID"
                        ? duplicateOrderMessage(originalStatus: outcome.originalPayment?.responseStatus)
                        : "Customer QR payment · \(outcome.responseStatus ?? "-")\(reason) · \(outcome.responseCode ?? "-")"
                )
                // The approval said the merchant's bank supports credit confirmation —
                // the SDK's app-scoped sweep is already polling; wait on the result page and
                // render the stored row until the answer lands. The 60s hold is armed for every
                // terminal outcome; watchCreditConfirmation cancels it while the sale is waiting
                // and starts a fresh one once the answer is displayed.
                // PENDING and ACCEPTED are not final: no hold, no receipt, no credit confirmation. Wait.
                // PENDING is not a decline: the customer may have been charged. Show it as pending
                // and update in place, like ACCEPTED.
                if outcome.responseStatus == ResponseStatus.accepted || outcome.responseStatus == ResponseStatus.pending {
                    watchOpenPayment(reference: outcome.merchantTransactionReference, status: outcome.responseStatus)
                    return
                }
                scheduleAutoReturn()
                if outcome.approved {
                    watchCreditConfirmation(
                        reference: outcome.merchantTransactionReference ?? "",
                        initialWaiting: outcome.isCreditConfirmationSupported == true
                    )
                }
            } catch {
                // Only a setup mistake throws.
                page = .customerQrResult(approved: false, detail: error.localizedDescription)
                scheduleAutoReturn()
            }
        }
    }

    /// Render-only credit-confirmation watch (see the state's comment — the SDK owns
    /// the polling, app-scoped). Re-reads the sale's stored row every few seconds while a result
    /// is on screen: shows the waiting line once the row says the merchant's bank supports
    /// confirmation (`initialWaiting` when the charge outcome already said so), and flips it to
    /// the terminal state the SDK's sweep stamped ("RECEIVED", or the final 30-day
    /// "UNABLE_TO_CONFIRM" — a mid-window miss is never stored, so the line never lies).
    ///
    /// It also owns this result's *hold*, and only the hold (the polling is the SDK's,
    /// app-scoped). The caller armed the normal 60s hold; entering the waiting state cancels it
    /// so the screen cannot disappear while the bank is still being asked, and the answer
    /// arriving starts a fresh 60s hold. A row that never says "supported" simply lets the
    /// caller's hold expire — there is no separate flag-unknown state.
    private func watchCreditConfirmation(reference: String, initialWaiting: Bool) {
        stopCreditConfirmationWatch()
        creditConfirmState = initialWaiting ? .waiting : nil
        if initialWaiting { cancelAutoReturn() }
        // The SDK *pushes* the answer, so take it the instant it lands rather than up to a poll
        // interval later. This is a notification, not the truth: the store re-read below stays,
        // and is what covers a screen opened after the fact. Registration is single-listener —
        // the next sale's watch replaces this one.
        try? VeyraSoftPOS.shared.observeCreditConfirmation { confirmation in
            guard confirmation.merchantTransactionReference == reference else { return }
            creditConfirmState = confirmation.status == "RECEIVED" ? .received : .unable
            scheduleAutoReturn()
        }
        creditWatchTask = Task { @MainActor in
            while !Task.isCancelled {
                let row = try? await VeyraSoftPOS.shared.transaction(merchantTransactionReference: reference)
                if let row {
                    if let status = row.creditConfirmationStatus {
                        creditConfirmState = status == "RECEIVED" ? .received : .unable
                        // The answer is on screen: start a FRESH hold from here.
                        scheduleAutoReturn()
                        return
                    }
                    if row.isCreditConfirmationSupported == true, creditConfirmState != .waiting {
                        // The flag turned true — hold indefinitely until the bank answers.
                        creditConfirmState = .waiting
                        cancelAutoReturn()
                    }
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    /// What an open (PENDING or ACCEPTED) sale shows: the wait, then its final status once the
    /// stored row has one.
    private var acceptedOutcome: TapOutcome? {
        switch acceptedState {
        case .waiting(let status): return TapOutcome(status: status)
        case .settled(let status, let reason): return TapOutcome(status: status, reason: reason)
        case nil: return nil
        }
    }

    /// PENDING or ACCEPTED, on every rail: hold the result (no auto-return) and re-read the sale's
    /// stored row every few seconds until it is final: `APPROVED` (the receipt and credit
    /// confirmation become available), `DECLINED`, or `FAILED` (for an accepted sale,
    /// `CREDIT_FAILED`: the credit failed and the debit was reversed). A PENDING sale that becomes
    /// ACCEPTED shows that in place and keeps waiting. Render-only: the SDK owns the checking and
    /// keeps at it when this screen is gone, and the transactions list shows the same row.
    private func watchOpenPayment(reference: String?, status: String) {
        acceptedWatchTask?.cancel()
        acceptedState = .waiting(status: status)
        cancelAutoReturn()
        guard let reference, !reference.isEmpty else { return }
        acceptedWatchTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                guard let row = try? await VeyraSoftPOS.shared.transaction(merchantTransactionReference: reference)
                else { continue }
                if row.status == ResponseStatus.accepted, acceptedState != .waiting(status: ResponseStatus.accepted) {
                    acceptedState = .waiting(status: ResponseStatus.accepted)
                    continue
                }
                guard [ResponseStatus.approved, ResponseStatus.declined, ResponseStatus.failed, ResponseStatus.retry]
                        .contains(row.status) else { continue }
                acceptedWatchTask = nil
                acceptedState = .settled(status: row.status, reason: row.responseStatusReason)
                // The final status is on screen: start the normal hold from here.
                scheduleAutoReturn()
                if row.status == ResponseStatus.approved {
                    watchCreditConfirmation(
                        reference: reference,
                        initialWaiting: row.isCreditConfirmationSupported == true
                    )
                }
                return
            }
        }
    }

    private func stopCreditConfirmationWatch() {
        // Leaving a result also ends its accepted-sale watch (rendering only, like the one below).
        acceptedWatchTask?.cancel()
        acceptedWatchTask = nil
        creditWatchTask?.cancel()
        creditWatchTask = nil
        // Only this screen's observer goes; the SDK's app-scoped polling is untouched.
        try? VeyraSoftPOS.shared.stopObservingCreditConfirmation()
    }

    private func customerQrResult(_ approved: Bool, _ detail: String?) -> some View {
        VStack(spacing: 8) {
            // An accepted sale shows its wait, then its final status, in place of the charge's answer.
            Image(systemName: acceptedOutcome?.icon ?? (approved ? "checkmark.circle.fill" : "xmark.circle.fill"))
                .font(.system(size: 64))
                .foregroundStyle(acceptedOutcome?.color ?? (approved ? Color.green : Color.red))
            Text(acceptedOutcome?.title ?? (approved ? "Payment successful" : "Payment declined"))
                .font(.title3).bold()
                .foregroundStyle(.white)
            if let detail = acceptedOutcome?.message ?? detail {
                Text(detail).font(.footnote).foregroundStyle(.gray)
                    .multilineTextAlignment(.center).padding(.horizontal)
            }
            // Beneficiary credit confirmation — waits, then flips when the SDK's
            // sweep learns the merchant's bank received the funds.
            switch creditConfirmState {
            case .waiting:
                Text("Confirming credit with merchant bank…")
                    .font(.footnote).foregroundStyle(.orange)
            case .received:
                Text("Funds received by merchant bank")
                    .font(.footnote).foregroundStyle(.green)
            case .unable:
                Text("Bank credit could not be confirmed")
                    .font(.footnote).foregroundStyle(.red)
            case nil:
                EmptyView()
            }
            Button("Done") {
                // Dismiss immediately — and drop the hold, or it would fire from the amount
                // page a minute later and close the whole Get-paid flow.
                cancelAutoReturn()
                stopCreditConfirmationWatch()
                page = .amountEntry
            }
            .tint(.white)
            .padding(.top, 12)
            // The CPM result gets the receipt CTA too (all rails).
            viewReceiptButton
            // Result-screen shortcut into the transactions list.
            Button("View transactions") {
                autoReturnTask?.cancel()
                stopCreditConfirmationWatch()
                page = .transactions
            }
            .font(.footnote)
            .tint(.white)
        }
    }

    /// Hold the result for [autoReturnDelayNanos], then return Home. Re-callable: a fresh call
    /// restarts the hold (used when a credit confirmation finally lands on screen).
    private func scheduleAutoReturn() {
        autoReturnTask?.cancel()
        autoReturnTask = Task {
            try? await Task.sleep(nanoseconds: Self.autoReturnDelayNanos)
            guard !Task.isCancelled else { return }
            returnToHome()
        }
    }

    /// Stop the hold without leaving the screen — the sale is waiting on its bank's credit
    /// confirmation and must stay visible until it answers (Done still dismisses).
    private func cancelAutoReturn() {
        autoReturnTask?.cancel()
        autoReturnTask = nil
    }

    private func returnToHome() {
        autoReturnTask?.cancel()
        autoReturnTask = nil
        presentationMode.wrappedValue.dismiss()
    }

    /// Encode [payload] verbatim (the EMVCo-MPM string the wallet decodes and verifies).
    private static func makeQR(payload: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private func refreshStatusIfInactive() async {
        guard !isActive, merchant != nil else { return }
        // The facade refreshes the stored merchant's status as part of the lookup.
        _ = try? await VeyraSoftPOS.shared.refreshStatus()
        merchant = VeyraSoftPOS.shared.storedMerchantData()
    }
}

/// What to tell the merchant when the order ID is already on another payment, from that payment's
/// status. Never "try again": the order is paid, or a payment for it is still being confirmed.
func duplicateOrderMessage(originalStatus: String?) -> String {
    switch originalStatus {
    case ResponseStatus.pending:
        return "A payment for this order is still being confirmed - do not take another payment"
    case ResponseStatus.accepted:
        // The customer was debited and the credit is queued: not paid yet, and never retried.
        return "A payment for this order is accepted and waiting for approval - do not take another payment"
    default:
        return "This order is already paid - do not take another payment"
    }
}

/// Merchant-facing mapping of a tap's `TransactionStatus` — icon, colour, and copy for
/// each outcome. Keeps the raw kernel/server error string out of the UI.
private struct TapOutcome {
    let icon: String
    let color: Color
    let title: String
    let message: String

    init(status: String, reason: String? = nil, originalStatus: String? = nil) {
        switch status.uppercased() {
        case "FAILED" where reason == "DUPLICATE_MERCHANT_ORDER_ID":
            // The order ID is already on another payment: never take a second payment for the order.
            icon = "exclamationmark.circle.fill"; color = .orange
            title = "Order already used"; message = duplicateOrderMessage(originalStatus: originalStatus)
        case "NOT_SENT", "RETRY":
            // NOT_SENT never reached Veyra; RETRY reached it but was not sent to the bank. Either
            // way nothing was charged; retry with the same order.
            icon = "arrow.clockwise.circle.fill"; color = .orange
            title = "Payment not sent"
            message = reason == "NO_NETWORK_CONNECTION"
                ? "No internet connection — connect and try again. Nothing was charged."
                : "Nothing was charged (\(reason ?? "not sent")). Try again."
        case "ACCEPTED":
            // The customer was debited and the credit to the merchant's bank is queued. Not final:
            // the SDK keeps checking, and the merchant waits for the approval.
            icon = "clock.fill"; color = .orange
            title = "Payment accepted"
            message = "Customer debited. Wait for approval before releasing goods. "
                + "Not final yet - the app keeps checking and will show the result here."
        case "FAILED" where reason == "CREDIT_FAILED":
            // An accepted payment whose credit failed: the customer's debit was reversed.
            icon = "xmark.circle.fill"; color = .red
            title = "Payment failed"
            message = "The credit to the merchant's bank failed and the customer's debit was reversed (CREDIT_FAILED)."
        case "APPROVED":
            icon = "checkmark.circle.fill"; color = .green
            title = "Payment successful"; message = "The customer's payment was approved."
        case "DECLINED":
            icon = "xmark.circle.fill"; color = .red
            title = "Payment declined"; message = "The customer's bank declined this payment."
        case "PENDING":
            // May have been charged — never take the payment again; the SDK resolves it.
            icon = "clock.fill"; color = .orange
            title = "Payment pending"; message = "We couldn't confirm the payment yet — we'll update the status shortly. Don't charge again."
        default: // FAILED / unknown
            icon = "xmark.circle.fill"; color = .red
            title = "Transaction failed"; message = "Something went wrong. Please ask the customer to tap again."
        }
    }
}
