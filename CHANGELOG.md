# Changelog

## 1.1.0

- A grownup who is with the player can approve on their own phone: `KIDAskAnAdult` and `KIDSettings` show a QR code and a code above the email form. Apps with their own screens read `parentCode` and call `refreshParentCode()` on `gate.ageGate` and `settings.permissionSettings`.
- `upgrade(names)` without an email, when the player has no linked grownup, shows a code instead of failing; calling it again with an email sends the request too.
- If that email fails, the request stays pending with its code, and asking again with the same permissions retries it.
- The code card shows the QR code, then the website, then the code in large spaced letters, with "Or" between it and the email card. The visible "Code:" label is gone; screen readers still hear it.

## 1.0.2

- **Breaking:** `SettingsChallengeStatus` has a new `fail` value for a sent request that failed, expired, wasn't approved, or passed with an asked permission still off. `error` now only means the request couldn't be sent.
- `KIDSettings` shows why a request failed, such as "We could not verify your age.", in every locale and to VoiceOver.
- Emails from k-ID, and the k-ID pages they link to, use the locale passed in `localization`.
- The App Attest warning says to register the Team ID in Kai and use the production App Attest environment.
- iOS README: App Attest works on any real device using the production App Attest environment, not only App Store or TestFlight builds.
- Added PERMISSIONS.md, listing each permission's ID, name and parent-facing description.

## 1.0.1

- Privacy manifest: the SDK ships a `PrivacyInfo.xcprivacy` that declares its use of `UserDefaults` and the data it sends to k-ID (age, session id and jurisdiction), so App Store Connect accepts apps that include it. See Privacy in the README.

## 1.0.0

First public release.

- Age gate with parent consent: `KIDAgeGate` collects the player's age and jurisdiction, and asks a parent for consent when the player needs it.
- Adults-only age verification: `KIDVerifyAge` verifies that the player is an adult on a product that only allows adults, and `KIDSessionVerifyAge` checks it later on any product.
- Permissions and settings: `KIDSettings` lets the player manage their permissions and ask a grownup to turn on more.
- Verify age for age-threshold features: a feature with a minimum age turns on only after the player verifies their age. `KIDSettings` sends them the check, and `upgrade()` does it from your own UI.
- Error codes: every failure is a `KIDError` with a fixed set of codes, including `.rateLimited` with `retryAfter`, the seconds to wait before trying again.
