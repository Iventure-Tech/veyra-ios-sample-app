// Merchant transaction history + receipts. The merchant side of the wallet's
// TransactionsView: every payment taken (tap / QR MPM / QR CPM) kept locally by the SDK, shown
// most-recent-first with a status + rail badge; a row tap builds the receipt QR the customer's
// wallet can scan. Nested inside the Get-paid flow (no top-level Home entry).
import SwiftUI
import CoreImage.CIFilterBuiltins
import VeyraSoftPOS

struct MerchantTransactionsView: View {
    let onBack: () -> Void

    @State private var transactions: [MerchantTransaction] = []
    @State private var loading = true
    @State private var receipt: MerchantReceipt?
    @State private var loadError: String?
    // A receipt that should exist but fails to load surfaces an alert, never a dead tap.
    @State private var receiptError = false
    // Which row's manual credit check is in flight, and each row's transient note (stayed
    // unconfirmed, or failed). Neither is durable state — the SDK's stored row is.
    @State private var checkingCredit: String?
    @State private var creditCheckNotes: [String: String] = [:]
    // In-flight reference for the manual "check status" ask, and its per-row note.
    @State private var checkingStatus: String?
    @State private var statusCheckNotes: [String: String] = [:]
    // Look up an order by your own order id (one call for every rail).
    @State private var lookupOrderID = ""
    @State private var lookingUp = false
    @State private var lookupResult: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: onBack) {
                    Label("Back", systemImage: "chevron.left").foregroundStyle(.white)
                }
                Spacer()
                Text("Transactions").font(.headline).foregroundStyle(.white)
                Spacer()
                Color.clear.frame(width: 44, height: 1) // balance the back button
            }
            .padding()

            // "What happened to this order?" — e.g. after the app restarted before a result arrived,
            // or for a PENDING sale. iOS 15 has no text field in alerts, so it lives inline.
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    TextField("Your order id", text: $lookupOrderID)
                        .textFieldStyle(.roundedBorder)
                        .autocapitalization(.none)
                    Button(lookingUp ? "Looking up…" : "Look up") { Task { await lookUpOrder() } }
                        .disabled(lookingUp || lookupOrderID.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let lookupResult {
                    Text(lookupResult).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)

            if loading {
                Spacer(); ProgressView().tint(.white); Spacer()
            } else if transactions.isEmpty {
                Spacer()
                Text(loadError ?? "No transactions yet")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                // ScrollView, not List: the sample targets iOS 15 and List's background can't be
                // cleared there (scrollContentBackground is iOS 16+).
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(transactions.enumerated()), id: \.offset) { _, tx in
                            row(tx)
                                .padding(.horizontal)
                            Divider().background(Color.white.opacity(0.15))
                        }
                    }
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .task { await load() }
        .sheet(item: Binding(get: { receipt.map { ReceiptBox(receipt: $0) } }, set: { if $0 == nil { receipt = nil } })) { box in
            ReceiptView(receipt: box.receipt) { receipt = nil }
        }
        .alert("Receipt unavailable", isPresented: $receiptError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Couldn't build the receipt for this transaction — please try again.")
        }
    }

    /// A read: never thrown (except a setup mistake). `failureReason` says why the gateway could not
    /// be asked; `value` is then what this phone holds for the order, if anything.
    private func lookUpOrder() async {
        let orderID = lookupOrderID.trimmingCharacters(in: .whitespaces)
        lookingUp = true
        defer { lookingUp = false }
        do {
            let lookup = try await VeyraSoftPOS.shared.paymentStatus(merchantOrderID: orderID)
            var text: String
            if let order = lookup.value {
                switch order.responseStatus {
                case ResponseStatus.approved:
                    text = "Paid — do not take another payment for this order."
                case ResponseStatus.pending:
                    text = "A payment may still be going through — do not take another payment yet."
                case ResponseStatus.accepted:
                    text = "A payment is accepted and waiting for approval — do not take another payment, and do not release goods yet."
                default:
                    text = "Not paid (\(order.responseStatus)\(order.responseStatusReason.map { " · \($0)" } ?? "")) — you can take a payment with the same order id."
                }
                text += " \(order.attempts.count) attempt(s), answered by \(order.answeredBy.lowercased())."
            } else {
                text = "No record of this order on this device."
            }
            if let reason = lookup.failureReason { text += " Could not ask the gateway: \(reason)." }
            lookupResult = text
        } catch {
            lookupResult = error.localizedDescription
        }
    }

    /// Only APPROVED, DECLINED and FAILED rows have receipts. A PENDING or ACCEPTED row has none
    /// (the SDK's `receipt(...)` returns nil for it) and neither does RETRY, so those show no
    /// control rather than a dead tap; the control appears once a status check turns the row
    /// APPROVED, DECLINED or FAILED.
    private static func hasReceipt(_ tx: MerchantTransaction) -> Bool {
        ["APPROVED", "DECLINED", "FAILED"].contains(tx.status)
    }

    private func row(_ tx: MerchantTransaction) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(amountText(tx)).font(.subheadline.weight(.medium)).foregroundStyle(.white)
                    Spacer()
                    Text(tx.status)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(statusColor(tx.status))
                }
                HStack(spacing: 8) {
                    Text(tx.railLabel)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Capsule())
                        .foregroundStyle(.white.opacity(0.85))
                    if let t = tx.transactionTime {
                        Text(t).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                // Your own order id — always a line, em-dash when the sale carried none (the
                // same labels and null rendering as the wallet's detail). This list *is* the
                // merchant's transaction detail on iOS.
                Text("Your order ID: \((tx.merchantOrderID?.isEmpty == false ? tx.merchantOrderID! : "—"))")
                    .font(.caption2).foregroundStyle(.secondary)
                // The outcome's stated cause + code, verbatim from the backend (e.g.
                // "51 · INSUFFICIENT_FUNDS"); unresolved/legacy rows carry neither.
                if let reason = tx.responseStatusReason, !reason.isEmpty {
                    Text([tx.responseCode, reason].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(.secondary)
                } else if let code = tx.responseCode, !code.isEmpty {
                    Text(code).font(.caption2).foregroundStyle(.secondary)
                }
                // Whether the merchant's bank confirmed receiving the funds. Absent
                // while unconfirmed — nothing is shown, never "not received". The SDK's own credit
                // sweep is app-scoped on iOS too, so this field is kept current in the background;
                // the row merely renders it.
                if let credit = tx.creditConfirmationStatus, !credit.isEmpty {
                    Text(credit == "RECEIVED" ? "Funds received by merchant bank" : "Bank credit could not be confirmed")
                        .font(.caption2)
                        .foregroundStyle(credit == "RECEIVED" ? Color.green : Color.secondary)
                }
                // The credit leg's own id — what you quote to a bank when chasing the settlement.
                // Shown only where the confirmation rail applies at all: with no rail there is
                // nothing to quote. Em-dash rather than a blank, matching the wallet's detail.
                if tx.isCreditConfirmationSupported == true {
                    Text("Credit transaction ID: \((tx.creditTransactionID?.isEmpty == false ? tx.creditTransactionID! : "—"))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                // "Check merchant credit" — the manual ask beside that sweep. Shown on exactly the
                // predicate the SDK enforces internally: approved, the merchant's bank on the
                // confirmation rail, and not already RECEIVED — which includes a row the 30-day
                // sweep gave up on, since "we stopped asking" was never "the funds were not paid".
                // It lives on the row because this list *is* the merchant's transaction detail on
                // iOS. On an approved row this is the button that applies; on a pending one,
                // "Check status" is.
                if Self.canCheckCredit(tx) {
                    if checkingCredit == tx.merchantTransactionReference {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.7)
                            Text("Checking whether the merchant's bank received the funds…")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    } else {
                        Button("Check merchant credit") {
                            Task { await checkMerchantCredit(tx.merchantTransactionReference) }
                        }
                        .font(.caption2)
                        // The SDK has no throttle by design — the screen disables its own button.
                        .disabled(checkingCredit != nil)
                    }
                }
                if let note = creditCheckNotes[tx.merchantTransactionReference] {
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                }
                // The token's display name — a Veyra token shows e.g. "AFRIGO ****1234". Off
                // EMV 5F20 on a tap, off the scanned QR on CPM, and from the gateway on QR-MPM.
                // Absent only on rows recorded before the SDK captured it.
                if let cardholder = tx.cardholderName, !cardholder.isEmpty {
                    Text(cardholder).font(.caption2).foregroundStyle(.secondary)
                }

                // "Check status" — the manual ask beside the SDK's own background poll. Shown ONLY
                // while the row is PENDING; it disappears the moment the payment resolves, because
                // a settled row has nothing left to ask. It lives on the row because this list *is*
                // the merchant's transaction detail on iOS. It is the documented route to an answer
                // past the SDK's 30-day give-up.
                // Accepted: the customer was debited and the credit is queued. Not final, so no
                // receipt and no credit check yet; the row says what the merchant must do.
                if tx.status == ResponseStatus.accepted {
                    Text("Customer debited. Wait for approval before releasing goods.")
                        .font(.caption2).foregroundStyle(.orange)
                }
                if Self.canCheckStatus(tx) {
                    if checkingStatus == tx.merchantTransactionReference {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.7)
                            Text("Checking the payment status…")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    } else {
                        Button("Check status") {
                            Task { await checkStatus(tx.merchantTransactionReference) }
                        }
                        .font(.caption2)
                        // The SDK has no throttle by design — the screen disables its own button.
                        .disabled(checkingStatus != nil)
                    }
                }
                if let note = statusCheckNotes[tx.merchantTransactionReference] {
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                }
            }
            // An explicit receipt CTA — an invisible whole-row tap reads as
            // "no capability" on device.
            if Self.hasReceipt(tx) {
                Button { Task { await loadReceipt(tx.merchantTransactionReference) } } label: {
                    Image(systemName: "qrcode")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .padding(8)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }
                .accessibilityLabel("View receipt")
            }
        }
        .padding(.vertical, 4)
    }

    private func load() async {
        do {
            transactions = try await VeyraSoftPOS.shared.transactions(limit: 50)
        } catch {
            loadError = "Couldn't load transactions"
        }
        loading = false
    }

    /// Only a still-`PENDING` sale has an outcome left to ask about. A settled row is deliberately
    /// excluded — offering the action would imply the outcome could still change.
    private static func canCheckStatus(_ tx: MerchantTransaction) -> Bool {
        tx.status == "PENDING" || tx.status == ResponseStatus.accepted
    }

    /// Ask now. A resolving answer is written to the SDK's store and re-read here so the row
    /// re-renders and the button disappears; anything else is "still processing", which is an
    /// answer rather than a failure. A failure says why — offline above all — and never changes the
    /// row.
    private func checkStatus(_ reference: String) async {
        checkingStatus = reference
        statusCheckNotes[reference] = nil
        defer { checkingStatus = nil }
        do {
            // A check that could not be made is not thrown: it says why, and the row is unchanged.
            let lookup = try await VeyraSoftPOS.shared
                .refreshTransactionStatus(merchantTransactionReference: reference)
            if let reason = lookup.failureReason {
                statusCheckNotes[reference] = reason == "NO_NETWORK_CONNECTION"
                    ? "No internet connection — connect and try again."
                    : "Could not check right now (\(reason))."
                return
            }
            let fresh = lookup.value
            if let fresh, let i = transactions.firstIndex(where: { $0.merchantTransactionReference == reference }) {
                transactions[i] = fresh
            }
            if fresh?.status == "PENDING" {
                statusCheckNotes[reference] = "Still processing — the SDK will keep checking."
            } else if fresh?.status == ResponseStatus.accepted {
                statusCheckNotes[reference] = "Accepted - still waiting for credit approval. The SDK will keep checking."
            }
        } catch {
            statusCheckNotes[reference] = "Could not check right now: \(error.localizedDescription)"
        }
    }

    /// The one predicate, shared with the button's visibility and with the SDK's own internal gate —
    /// approved, the merchant's bank on the confirmation rail, not already confirmed. A row outside
    /// it has nothing to ask, so offering the action would be a dead control.
    private static func canCheckCredit(_ tx: MerchantTransaction) -> Bool {
        tx.status == "APPROVED"
            && tx.isCreditConfirmationSupported == true
            && tx.creditConfirmationStatus != "RECEIVED"
    }

    /// Ask now. A confirming answer is written to the SDK's store and re-read here so the row
    /// re-renders and the button disappears; anything else is "not confirmed **yet**" and leaves the
    /// row alone. A failure says why — offline above all — and never changes the row.
    private func checkMerchantCredit(_ reference: String) async {
        checkingCredit = reference
        creditCheckNotes[reference] = nil
        defer { checkingCredit = nil }
        do {
            let lookup = try await VeyraSoftPOS.shared
                .refreshCreditConfirmation(merchantTransactionReference: reference)
            if let reason = lookup.failureReason {
                creditCheckNotes[reference] = reason == "NO_NETWORK_CONNECTION"
                    ? "No internet connection — connect and try again."
                    : "Could not check right now (\(reason))."
                return
            }
            let fresh = lookup.value
            if let fresh, let i = transactions.firstIndex(where: { $0.merchantTransactionReference == reference }) {
                transactions[i] = fresh
            }
            if fresh?.creditConfirmationStatus != "RECEIVED" {
                creditCheckNotes[reference] = "Still not confirmed — the SDK will keep checking."
            }
        } catch {
            creditCheckNotes[reference] = "Could not check right now: \(error.localizedDescription)"
        }
    }

    private func loadReceipt(_ reference: String) async {
        // Distinguish "load failed / no receipt" (alert) from success (sheet). Nil means no
        // receipt exists for the payment (it is not final), which the button's gate should
        // already have ruled out.
        if let loaded = try? await VeyraSoftPOS.shared.receipt(merchantTransactionReference: reference) {
            receipt = loaded
        } else {
            receiptError = true
        }
    }

    private func amountText(_ tx: MerchantTransaction) -> String {
        let major = Double(tx.amountMinorUnits) / 100
        return "₦" + String(format: "%.2f", major)
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "APPROVED": return .green
        // RETRY: final, nothing was charged; the same order ID can be used again.
        case "DECLINED", "FAILED", "RETRY": return .red
        // Still open: PENDING (outcome unknown) and ACCEPTED (debited, credit queued).
        case "PENDING", "ACCEPTED": return .yellow
        default: return .yellow
        }
    }
}

/// Identifiable wrapper so a `MerchantReceipt` can drive a `.sheet(item:)`.
/// Shared with GetPaidView's post-payment View-receipt CTA.
struct ReceiptBox: Identifiable {
    let receipt: MerchantReceipt
    var id: String { receipt.merchantTransactionReference }
}

/// The receipt QR (rendered on-device via CIFilter) + summary.
struct ReceiptView: View {
    let receipt: MerchantReceipt
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("Receipt").font(.headline)
                Spacer()
                Button("Done", action: onClose)
            }
            if let image = Self.makeQR(payload: receipt.qrPayload) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    // The customer's wallet camera must lock this — bigger than
                    // the payment QRs (those are read by a SoftPOS reader held close). Combined
                    // with the low-EC recipe below, the modules stay large enough to decode.
                    .frame(width: 300, height: 300)
            }
            Text(receipt.merchantName).font(.subheadline.weight(.semibold))
            Text("₦" + receipt.totalAmountFormatted).font(.title3.weight(.bold))
            Text(receipt.maskedToken).font(.footnote).foregroundStyle(.secondary)
            // The paying token's display name — merchant's copy only. Every rail can carry it
            // now: tap and CPM read it on the device, QR-MPM gets it from the gateway.
            if let cardholder = receipt.cardholderName, !cardholder.isEmpty {
                Text(cardholder).font(.footnote).foregroundStyle(.secondary)
            }
            Text("Show this to the customer to scan into their wallet")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
        }
        .padding()
    }

    /// Receipt QR recipe. Unlike the payment QRs (read by a SoftPOS reader held right against the
    /// screen), this one is scanned by the customer's phone camera at arm's length, so it must be
    /// as easy to decode as possible: error-correction "L" keeps a receipt-sized JSON payload at a
    /// lower QR version (fewer, larger modules) than the default "M" — the difference between the
    /// customer's wallet locking it and only "seeing" it.
    static func makeQR(payload: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "L"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
