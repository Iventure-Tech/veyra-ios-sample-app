# Veyra Bank — iOS sample app

A complete working integration of the **Veyra SDK** on iOS, built against the published
Swift package exactly the way a third-party app consumes it. One app demonstrates both
sides of a contactless payment:

- **Get paid (SoftPOS merchant):** registration & profile, NFC tap acceptance, get-paid QR
  (merchant-presented), charging a customer's payment QR (consumer-presented), transaction
  history and receipt QRs.
- **Pay (wallet customer):** add token (account tokenisation), token activation, scan-to-pay,
  show-QR-to-pay, token states, transaction history and receipts.

> Tap-to-**pay** (card emulation) is not available on iOS — Apple restricts card emulation —
> so the iOS wallet pays by QR. Tap **acceptance** works on NFC-capable iPhones.

The full **[Developer Guide](DEVELOPER-GUIDE.md)** — platform requirements, install steps,
the complete public API reference with async/closure samples, and the error catalogue with
per-outcome guidance — lives in this repository.

> **Building with React Native? Do not integrate the SDK's framework directly — use the
> official React Native SDK (`veyra-sdk-react-native`) instead.** The SDK manages the
> device's payment modes automatically by following native screen lifecycle, which a
> React Native app's JavaScript navigation does not exercise — and React Native's iOS
> dependency tooling (CocoaPods autolinking) cannot consume this Swift package. The React
> Native SDK bridges screen focus into the SDK's mode management and ships the framework
> in a CocoaPods-compatible form. See
> https://github.com/Iventure-Tech/veyra-react-native-sample-app.

## Prerequisites

- Xcode 15+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
- A physical iPhone running iOS 15+ — App Attest and NFC don't work on the simulator.
- **Veyra onboarding credentials**: artifact-repository username/password (the SDK's binary
  is hosted on an authenticated server), payment app provider id, token requestor id,
  whatever your [provider](#choose-a-provider) needs — plus your Apple
  Developer Team ID. The app talks to the Veyra TEST
  environment.
- The test account details from your onboarding pack (the prefill identity in
  `VeyraBank/SampleData.swift` is a placeholder — digitisation is checked against the
  issuer's test records).

## Run it (5 minutes)

1. Clone this repository.
2. Add the Veyra repository credentials to `~/.netrc` (SwiftPM reads it when downloading
   the SDK's binary):

   ```
   machine repo.veyra.co
     login your-repo-username
     password your-repo-password
   ```

   ```bash
   chmod 600 ~/.netrc
   ```

3. Copy the configuration template and fill in your onboarding values:

   ```bash
   cp Config/Veyra.xcconfig.example Config/Veyra.xcconfig
   # edit Config/Veyra.xcconfig
   ```

   The sample ships using the proxy provider (`VeyraProxyProvider`): every SDK call goes through
   your bank backend, so set `VEYRA_BANK_BACKEND_BASE_URL`, `VEYRA_BANK_CLIENT_ID`,
   `VEYRA_BANK_CLIENT_SECRET`, `VEYRA_USERNAME` and `VEYRA_PASSWORD`. To use another provider,
   change the one line in `AppProvider.provider()` (see [Choose a provider](#choose-a-provider)).

4. Optionally update `VeyraBank/SampleData.swift` with your test account details so the
   forms prefill usefully.
5. Generate the project and open it:

   ```bash
   xcodegen
   open VeyraBank.xcodeproj
   ```

6. Select your device and press Run.

The SDK resolves as a Swift package from
`https://github.com/Iventure-Tech/veyra-sdk-ios` at a pinned version; its binary downloads
from the Veyra artifact server using your `~/.netrc` credentials — no local files.

## Choose a provider

Both SDKs share one **provider** — how they reach Veyra. There is no mode to set: the SDK works
out the method from the kind of provider it is given. The sample picks one in code —
`AppProvider.provider()` in `VeyraBank/AppProvider.swift` returns it — and switching is
returning a different one:

| `provider()` returns | Provider | What it needs (`Config/Veyra.xcconfig`) | Your bank backend serves |
|---|---|---|---|
| `assertionProvider()` (recommended) | `VeyraAssertionProvider` | `VEYRA_CLIENT_ID` (to the SDK); `VEYRA_BANK_BACKEND_BASE_URL`, `VEYRA_BANK_CLIENT_ID`, `VEYRA_BANK_CLIENT_SECRET`, `VEYRA_USERNAME`, `VEYRA_PASSWORD` (never to the SDK) | `POST /oauth2/token`: an RFC 8693 token exchange of the user's session for the assertion, authenticated with your bank client (HTTP Basic) → `{"access_token": "<JWT>"}` (401 when nobody is signed in) |
| `proxyProvider()` (what the sample ships with) | `VeyraProxyProvider` | `VEYRA_BANK_BACKEND_BASE_URL`, `VEYRA_BANK_CLIENT_ID`, `VEYRA_BANK_CLIENT_SECRET`, `VEYRA_USERNAME`, `VEYRA_PASSWORD` | `POST /issuertokengateway/v1/proxy` for every method — your API gateway removes the `/issuertokengateway/v1` context and forwards the SDK's envelope to your issuer token gateway's `/proxy`, which calls Veyra and answers with Veyra's body |
| `clientSecretProvider()` (**deprecated**, testing only) | `VeyraClientSecretProvider` | `VEYRA_CLIENT_ID`, `VEYRA_CLIENT_SECRET` | nothing — the secret sits in the app, which is why this provider is being retired |

xcconfig reads `//` as a comment, so write the backend URL as `https:/$()/your-backend.example`.
`VEYRA_BANK_CLIENT_ID` / `VEYRA_BANK_CLIENT_SECRET` are your bank's **own** OAuth client at its
authorization server, not the Veyra client. **The bank session:** both
providers that call your bank first log the user in — `POST {VEYRA_BANK_BACKEND_BASE_URL}/oauth2/token`
with your bank's client as HTTP Basic and `grant_type=password`, `username`, `password` — and use the
access token as the bank session (cached until it expires): the token exchange's `subject_token`, and
the proxy provider's bearer token. For now the sample reads `VEYRA_USERNAME` / `VEYRA_PASSWORD` from
`Config/Veyra.xcconfig`; a real app takes them from its login screen and never stores the password. The two providers that call your backend are in
`VeyraBank/AppProvider.swift` — short, and meant to be copied. The proxy provider is called from the SDK's
background work too, not only from screens. The full contract — the assertion's claims, the request
envelope, and how a proxy provider reports a failure — is in
[Connecting to Veyra](DEVELOPER-GUIDE.md#connecting-to-veyra).

## Where things are

| Path | What it shows |
|---|---|
| `VeyraBank/VeyraBankApp.swift` | SDK configuration & initialisation (both SDKs via the combined facade), Home |
| `VeyraBank/AppProvider.swift` | How the SDKs reach Veyra: the one provider the app passes (`AppProvider.provider()`), and the two providers (`VeyraAssertionProvider`, `VeyraProxyProvider`) that call your bank backend |
| `VeyraBank/GetPaidView.swift` | The merchant (Get paid) flow — all three acceptance rails |
| `VeyraBank/PayView.swift` + `AddCardView` / `ScanToPayView` / `ShowToPayView` | The wallet (Pay) flow |
| `VeyraBank/TransactionsView.swift` + `TransactionDetailView` | Wallet history & receipts |
| `DEVELOPER-GUIDE.md` | The full iOS developer guide |

Building for **Android**? See https://github.com/Iventure-Tech/veyra-android-sample-app.
