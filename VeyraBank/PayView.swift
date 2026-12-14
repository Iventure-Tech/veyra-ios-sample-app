// Pay (wallet) — the wallet screen: Apple-Wallet-style stack of the
// tokens this device holds, with `+` to add more (bank → eligibility → digitise,
// AddCardView). Home "Pay" lands here; an empty wallet offers "Add your first token".
// The SDK's token registry drives the list; the active token wears a badge, and each
// token's context menu offers "Set as active" / "Deactivate" (deactivate wipes the token's
// on-device material and promotes the next token — watch the badge move).
import SwiftUI
import VeyraSDK
import VeyraWallet

struct PayView: View {
    enum CardsState {
        case loading
        case loaded([Token])
        case failed(String)
    }

    @State private var state: CardsState = .loading
    /// The token brought to the front (Apple-Wallet-style focus); nil = fanned stack.
    @State private var selectedID: String?
    @State private var actionError: String?
    /// The token queued for removal — drives the confirmation dialog.
    @State private var pendingRemoval: Token?
    @State private var working = false
    /// Payment-keys state for the focused token.

    /// A payment refused before anything was sent — shown to the payer, and kept apart from
    /// `actionError` because it is not an error in the call the user just made.
    @State private var refusal: String?
    /// The token whose refusals are currently observed, so the registration follows the selection.
    @State private var observedRefusalsFor: String?
    /// Re-derive token state when the app returns to the foreground — the SDK's
    /// scene-active lifecycle sync may have changed statuses (suspended/unfrozen/wiped).
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch state {
            case .loading:
                ProgressView("Loading your tokens…")
            case .failed(let message):
                VStack(spacing: 8) {
                    Text("Couldn't load your tokens")
                    Text(message).font(.footnote).foregroundStyle(Brand.crimson)
                    Button("Retry") { Task { await reload() } }
                }
                .padding()
            case .loaded(let cards) where cards.isEmpty:
                emptyState
            case .loaded(let cards):
                cardStack(cards)
            }
        }
        .navigationTitle("Wallet")
        .toolbar {
            // Scan to pay — only
            // meaningful with a token in the wallet (payments use the active token).
            ToolbarItem(placement: .navigationBarTrailing) {
                if case .loaded(let cards) = state, !cards.isEmpty {
                    NavigationLink {
                        ScanToPayView()
                    } label: {
                        Image(systemName: "qrcode.viewfinder")
                    }
                    .accessibilityLabel("Scan to pay")
                    // No pay affordance while the active token must go online
                    // first or is suspended server-side.
                    .disabled(activeCardBlocked(cards))
                }
            }
            // Show QR to pay (dynamic CPM): present a payment QR the merchant scans.
            ToolbarItem(placement: .navigationBarTrailing) {
                if case .loaded(let cards) = state, !cards.isEmpty {
                    NavigationLink {
                        ShowToPayView()
                    } label: {
                        Image(systemName: "qrcode")
                    }
                    .accessibilityLabel("Show QR to pay")
                    .disabled(activeCardBlocked(cards))
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                NavigationLink {
                    AddCardView()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add token")
            }
        }
        // Mode is SDK-managed: wallet payments claim WALLET at the point of use and the SDK
        // drops to inert by itself — no screen choreography needed here.
        .onAppear {
            Task { await reload() }
            observeCardState()
        }
        // The app-level scene hook runs the SDK's lifecycle sync; reload afterwards so
        // the wallet reflects any status change (suspended token greys, deactivated token leaves).
        //
        // This stays even though the SDK now pushes those changes: the observers below do not
        // replay, so a change applied while this app was suspended is learned here, on the way
        // back in. The push covers "while you are looking at it"; the read covers "while you
        // were away".
        .onChange(of: scenePhase) { phase in
            guard phase == .active else { return }
            Task { await reload() }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 20) {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8]))
                .foregroundStyle(.gray)
                .frame(width: 300, height: 190)
                .overlay(
                    VStack(spacing: 10) {
                        Image(systemName: "creditcard").font(.largeTitle)
                        Text("No tokens yet").font(.headline)
                    }
                    .foregroundStyle(.gray)
                )
            NavigationLink {
                AddCardView()
            } label: {
                Label("Add your first token", systemImage: "plus.circle.fill")
                    .font(.headline)
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .background(Brand.crimson, in: Capsule())
                    .foregroundStyle(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Apple-Wallet-style stack: fanned tokens peeking; tapping one brings it to the front and
    /// compresses the rest below; tapping again returns to the fan.
    private func cardStack(_ cards: [Token]) -> some View {
        ScrollView {
            ZStack(alignment: .top) {
                ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
                    CardFace(card: card)
                        .offset(y: offsetY(index: index, card: card, in: cards))
                        .zIndex(zIndex(index: index, card: card))
                        .onTapGesture {
                            withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) {
                                selectedID = selectedID == card.id ? nil : card.id
                            }
                        }
                        // Wallet management: pick the token payments use, or
                        // deactivate (server + full on-device wipe + promotion).
                        .contextMenu {
                            if !card.isSelected {
                                Button {
                                    Task { await setActive(card.tokenUniqueReference) }
                                } label: {
                                    Label("Set as active token", systemImage: "checkmark.circle")
                                }
                            }
                            Button(role: .destructive) {
                                Task { await deactivate(card.tokenUniqueReference) }
                            } label: {
                                Label("Deactivate (removes from device)", systemImage: "trash")
                            }
                        }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            // Room below the stack for the fanned/compressed offsets.
            .padding(.bottom, CGFloat(cards.count) * 84 + 260)
        }
        .safeAreaInset(edge: .bottom) {
            // Visible call-to-action bar for the focused token (tap a token to focus it) — the
            // discoverable home for Set-active / Remove, alongside the long-press context menu.
            if let selectedID, let card = cards.first(where: { $0.id == selectedID }) {
                cardActions(card)
            }
        }
        .overlay(alignment: .bottom) {
            // A refusal is about the payment, not about the call the user just made, so it gets
            // its own line rather than being folded into `actionError`.
            if let refusal {
                Text(refusal)
                    .font(.footnote).foregroundStyle(Brand.crimson)
                    .padding(.horizontal).padding(.bottom, 90)
                    .multilineTextAlignment(.center)
            } else if let actionError {
                Text(actionError)
                    .font(.footnote).foregroundStyle(Brand.crimson)
                    .padding(.horizontal).padding(.bottom, 90)
                    .multilineTextAlignment(.center)
            }
        }
        .confirmationDialog(
            "Remove this token?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { card in
            Button("Remove \(card.bankName ?? "token")", role: .destructive) {
                Task { await remove(card.tokenUniqueReference) }
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { _ in
            Text("This deactivates the token and deletes its payment data from this device.")
        }
    }

    private func cardActions(_ card: Token) -> some View {
        VStack(spacing: 10) {
            // Transaction history + receipts for this token.
            NavigationLink {
                TransactionsView(tokenUniqueReference: card.tokenUniqueReference, cardName: card.bankName ?? "Token")
            } label: {
                Label("Transactions & receipts", systemImage: "list.bullet.rectangle")
                    .font(.footnote.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 12) {
                if !card.isSelected {
                    Button {
                        Task { await setActive(card.tokenUniqueReference) }
                    } label: {
                        Label("Set as active", systemImage: "checkmark.circle")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .disabled(working)
                }
                Button {
                    pendingRemoval = card
                } label: {
                    Label("Remove token", systemImage: "trash")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Brand.crimson, in: Capsule())
                        .foregroundStyle(.white)
                }
                .disabled(working)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func setActive(_ tokenUniqueReference: String) async {
        actionError = nil
        refusal = nil
        working = true
        defer { working = false }
        do {
            let selection = try await VeyraWallet.shared.setActiveToken(tokenUniqueReference)
            // An answer: FAILED / CARD_NOT_FOUND when the token is no longer in this wallet.
            guard selection.selected else {
                actionError = "This token can't be selected (\(selection.responseStatusReason ?? selection.responseStatus))."
                await reload()
                return
            }
            observeRefusals(for: tokenUniqueReference)
            await reload()
        } catch {
            actionError = String(describing: error)
        }
    }

    /// Observe refusals **for one token** — a handler hears only its own token, so switching the
    /// active token moves the registration rather than accumulating listeners.
    ///
    /// The two causes stay apart on purpose, because the advice differs. Connecting fixes
    /// `onRequireOnline`; it can never fix `onAmountExceedCardLimit`, whose cap is provisioned
    /// with the token — so telling the payer to go online there would send them round a loop that
    /// cannot succeed.
    private func naira(_ minorUnits: Int64) -> String {
        "₦" + String(format: "%.2f", Double(minorUnits) / 100)
    }

    private func observeRefusals(for tokenUniqueReference: String) {
        guard observedRefusalsFor != tokenUniqueReference else { return }
        if let previous = observedRefusalsFor {
            try? VeyraWallet.shared.stopObservingPaymentRefusals(
                forTokenUniqueReference: previous
            )
        }
        try? VeyraWallet.shared.observePaymentRefusals(
            forTokenUniqueReference: tokenUniqueReference,
            onRequireOnline: { event in
                let amountMinorUnits = event.amountMinorUnits
                refusal = "Connect to the internet — this token needs to refresh before it can pay "
                    + naira(amountMinorUnits) + "."
            },
            onAmountExceedCardLimit: { event in
                let cardLimitMinorUnits = event.cardLimitMinorUnits
                refusal = cardLimitMinorUnits.map {
                    "This token can pay at most " + naira($0)
                        + " in one payment — try a smaller amount, or another token."
                } ?? "That amount is too large for this token — try a smaller amount, or another token."
            }
        )
        observedRefusalsFor = tokenUniqueReference
    }

    /// Deactivate (used by the long-press menu): backend deactivate + on-device wipe + promotion.
    private func deactivate(_ tokenUniqueReference: String) async {
        actionError = nil
        do {
            let removal = try await removeCard(tokenUniqueReference)
            // Only APPROVED removed the token; anything else leaves it in the wallet, so say why.
            guard removal.responseStatus == ResponseStatus.approved else {
                actionError = removalError(removal)
                return
            }
            await reload() // token gone, next one promoted — the Active badge moves
        } catch {
            actionError = String(describing: error)
        }
    }

    /// Remove (the visible CTA): backend deactivate, then the on-device wipe. If the backend call
    /// fails the token stays put and the error surfaces — the user retries. Wiping locally anyway
    /// would leave a token the backend still holds as live with no token on the device to show it.
    private func remove(_ tokenUniqueReference: String) async {
        pendingRemoval = nil
        actionError = nil
        working = true
        defer { working = false }
        do {
            let removal = try await removeCard(tokenUniqueReference)
            guard removal.responseStatus == ResponseStatus.approved else {
                actionError = removalError(removal)
                return
            }
            selectedID = nil
            await reload()
        } catch {
            actionError = String(describing: error)
        }
    }

    /// Removes a token by the add-token attempt that created it; on `APPROVED` the SDK removes the token
    /// from this phone. A token with no recorded ID is removed by its token reference.
    private func removeCard(_ tokenUniqueReference: String) async throws -> TokenStatusUpdateResponse {
        let removal: TokenStatusUpdateResponse
        if let clientRequestID = CardRequestIDs.get(tokenUniqueReference) {
            removal = try await VeyraWallet.shared.deactivateDigitise(clientRequestID: clientRequestID)
        } else {
            removal = try await VeyraWallet.shared.deactivateToken(tokenUniqueReference)
        }
        if removal.responseStatus == ResponseStatus.approved { CardRequestIDs.forget(tokenUniqueReference) }
        return removal
    }

    /// Why a token removal did not happen. Only a setup mistake throws; every other answer is an outcome.
    private func removalError(_ r: TokenStatusUpdateResponse) -> String {
        // Token removal is not a payment, so a request that never reached Veyra is FAILED with its
        // reason (never NOT_SENT): offline is the one worth its own wording.
        if r.responseStatusReason == "NO_NETWORK_CONNECTION" {
            return "No internet connection — connect and try again. The token was not removed."
        }
        switch r.responseStatus {
        case ResponseStatus.pending:
            return "We couldn't confirm the removal yet (\(r.responseStatusReason ?? "pending")). Check again shortly."
        default:
            return "The token could not be removed (\(r.responseStatusReason ?? r.responseStatus))."
        }
    }

    private func offsetY(index: Int, card: Token, in cards: [Token]) -> CGFloat {
        guard let selectedID else { return CGFloat(index) * 84 } // fanned: each peeks below the last
        if card.id == selectedID { return 0 }                    // focused token at the top
        // The rest compress into a tight stack under the focused token.
        let below = cards.filter { $0.id != selectedID }
        let position = below.firstIndex(where: { $0.id == card.id }) ?? 0
        return 250 + CGFloat(position) * 40
    }

    private func zIndex(index: Int, card: Token) -> Double {
        card.id == selectedID ? 1000 : Double(index)
    }

    /// The active token can't start a payment while it must go online (exhausted
    /// keys) or the issuer has suspended it (polled status; unfreezes on a later ACTIVE poll).
    private func activeCardBlocked(_ cards: [Token]) -> Bool {
        guard let active = cards.first(where: { $0.isSelected }) else { return false }
        return active.requiresOnline || active.cardDataMissing || active.status == .suspended
    }

    /// Subscribe to the two token-state pushes.
    ///
    /// Registered once here rather than per token: the issuer can suspend a token while this screen
    /// is *already up*, which is exactly when no re-read is coming and the token would otherwise
    /// stay drawn as usable until the customer taps it and it fails.
    ///
    /// Callbacks arrive on the main thread, so touching state here is safe. Registration is
    /// single-listener ("last registration wins"), so appearing twice replaces rather than stacks.
    private func observeCardState() {
        try? VeyraWallet.shared.observeTokenStatusChanged { _ in
            // Re-read rather than patching the row from the payload: the store is the source of
            // truth and one token changing can change the list (a DEACTIVATED token leaves it).
            Task { await reload() }
        }
        // Keys ran out, or a refresh replenished them — `requiresOnline` drives `activeCardBlocked`.
        try? VeyraWallet.shared.observeTokenKeyStateChanged { _ in
            Task { await reload() }
        }
    }

    private func reload() async {
        do {
            let cards = try await VeyraWallet.shared.tokens()
            withAnimation { state = .loaded(cards) }
            if let selectedID, !cards.contains(where: { $0.id == selectedID }) {
                self.selectedID = nil
            }
        } catch {
            state = .failed(String(describing: error))
        }
    }
}

/// One token face — bank name + contactless glyph, masked DPAN, holder + expiry, and an
/// activation badge when the token still needs activating.
private struct CardFace: View {
    let card: Token

    /// Polled issuer-side suspension (derived-not-sticky — clears on an ACTIVE poll).
    private var isSuspended: Bool { card.status == .suspended }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                Text(card.bankName ?? "Veyra")
                    .font(.headline.weight(.semibold))
                if isSuspended {
                    // Issuer-side suspension — non-payable until polled ACTIVE again.
                    Text("Suspended")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.red.opacity(0.85), in: Capsule())
                        .foregroundStyle(.white)
                } else if card.cardDataMissing {
                    // The token's payment data is not on this phone: remove it and add it again.
                    Text("Remove and add again")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.red.opacity(0.85), in: Capsule())
                        .foregroundStyle(.white)
                } else if card.requiresOnline {
                    // Frozen — the wallet must go online before this token can pay.
                    Text("Connect to internet")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.orange.opacity(0.9), in: Capsule())
                        .foregroundStyle(.black)
                } else if card.isSelected {
                    // The wallet's active token — the one payments use.
                    Text("Active")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.green.opacity(0.85), in: Capsule())
                        .foregroundStyle(.black)
                }
                Spacer()
                Image(systemName: "wave.3.right")
                    .font(.title3)
                    .opacity(0.85)
            }
            Spacer()
            Text(card.maskedPAN.isEmpty ? "•••• •••• •••• ••••" : card.maskedPAN)
                .font(.system(.title3, design: .monospaced).weight(.medium))
                .padding(.bottom, 14)
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("CARD HOLDER").font(.system(size: 9)).opacity(0.6)
                    // The SDK derives the token's display name — scheme label + masked last four,
                    // e.g. "AFRIGO ****1234". Blank on tokens digitised before it supplied one.
                    Text(card.cardHolderName.isEmpty ? "CARDHOLDER" : card.cardHolderName)
                        .font(.footnote.weight(.medium))
                }
                Spacer()
                if !card.expiry.isEmpty {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("EXPIRES").font(.system(size: 9)).opacity(0.6)
                        Text(card.expiry).font(.footnote.weight(.medium))
                    }
                }
                if card.requiresActivation {
                    Text("Needs activation")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.yellow.opacity(0.9), in: Capsule())
                        .foregroundStyle(.black)
                        .padding(.leading, 8)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .frame(height: 210)
        .background(gradient)
        // A requires-online or suspended token renders frozen — desaturated, dimmed.
        .saturation(card.requiresOnline || card.cardDataMissing || isSuspended ? 0 : 1)
        .opacity(card.requiresOnline || card.cardDataMissing || isSuspended ? 0.55 : 1)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 10, y: 6)
        .foregroundStyle(.white)
    }

    /// Stable per-token gradient (keyed by the TUR) from a small dark, brand-adjacent palette.
    private var gradient: LinearGradient {
        let palettes: [[Color]] = [
            [Color(red: 0.10, green: 0.10, blue: 0.12), Color(red: 0.30, green: 0.05, blue: 0.08)], // black → crimson
            [Color(red: 0.07, green: 0.10, blue: 0.20), Color(red: 0.12, green: 0.25, blue: 0.45)], // navy
            [Color(red: 0.05, green: 0.18, blue: 0.14), Color(red: 0.10, green: 0.35, blue: 0.24)], // green
            [Color(red: 0.16, green: 0.09, blue: 0.24), Color(red: 0.33, green: 0.16, blue: 0.45)], // purple
        ]
        var hash = 0
        for scalar in card.tokenUniqueReference.unicodeScalars { hash = (hash &* 31 &+ Int(scalar.value)) }
        let colors = palettes[abs(hash) % palettes.count]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}
