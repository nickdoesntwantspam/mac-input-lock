# Contributing

Mac Input Lock deliberately does one thing. Changes should preserve the small native codebase, local input processing, and single Accessibility permission. Network access is limited to transparent software-update checks.

## Development

```sh
swift test
SIGNING_IDENTITY=- ./Scripts/build-app.sh
```

Test input suppression on real hardware before submitting behavioral changes. Unit tests are not sufficient for changes involving the event tap, hotkey, lock state, or unlock behavior. Before merging or releasing any such change, test the signed app while a different application has focus and verify all of the following together:

1. Ordinary keyboard input does not reach the focused application.
2. Mouse and trackpad clicks, scrolling, and dragging do not reach the focused application.
3. The configured unlock sequence restores keyboard and pointer input.
4. The global hotkey locks and unlocks reliably.

A forced reboot is the last-resort recovery path during manual testing.

## Pull requests

- Keep changes surgical and explain their user-visible effect.
- Add tests for pure logic and document hardware verification where macOS permission state prevents automation.
- Do not add analytics, accounts, telemetry, unrelated network calls, background services, or new permissions without an explicit project decision.
- Never commit certificates, `.p12` archives, App Store Connect keys, or passwords.
- Develop behavioral changes test-first: demonstrate the failing test, add the smallest implementation, then run the full suite.

## Distribution rule

The public repository and every public GitHub Release must remain source-only, with one required exception: attach the signed Sparkle `appcast.xml` to every tagged release. Never attach or commit a built `.app`, `.dmg`, `.pkg`, update ZIP, or binary checksum. GitHub's automatically generated source archives are expected.

Installed 1.3.x apps have `SUFeedURL` baked to `https://github.com/nickdoesntwantspam/mac-input-lock/releases/latest/download/appcast.xml`. Deleting `appcast.xml` or publishing a newer tag without one would stop in-app updates. Do not make the repository private. Do not point a signed appcast enclosure at a GitHub Release asset.

Update ZIPs are hosted at `https://macinputlock.com/updates/` (override with `UPDATE_DOWNLOAD_URL_PREFIX` when generating an appcast). The polished ready-to-install build remains part of the paid convenience product and is delivered only through the Stripe-gated website flow. Do not publish a `.pkg` or an unpackaged `.app`.

A user-visible feature is not released until all of the following are true:

1. The feature and its tests are merged and tagged.
2. The release workflow produces and validates the signed, notarized official build, the update ZIP and checksum (retained as a short-lived private Actions artifact), and the signed appcast.
3. That exact official build is encrypted and installed in the private website repository, the protected download version is updated, and the matching download-decryption secret is deployed.
4. The update ZIP for that version is published at `https://macinputlock.com/updates/` and matches the appcast enclosure length and checksum before the release is announced.
5. The Stripe-gated purchase and download flow is verified before public documentation describes the feature as available.
6. The corresponding GitHub Release contains only `appcast.xml` (plus GitHub's source archives); it has no ZIP, checksum, or DMG.

This rule applies to every feature release, including small fixes. The paid product is convenience: source remains freely available, while the maintained ready-to-install build is delivered after payment.

## Maintainer release setup

The release workflow requires a Developer ID Application certificate and an App Store Connect API key with notarization access. These credentials are maintained by the project owner and are not required to build or test the app locally.

Configure these GitHub Actions secrets:

| Secret | Value |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | Base64-encoded exported Developer ID certificate and private key |
| `DEVELOPER_ID_P12_PASSWORD` | Password used when exporting the `.p12` |
| `APPLE_API_KEY_P8` | Complete App Store Connect `.p8` private-key contents |
| `APPLE_API_KEY_ID` | App Store Connect API key ID |
| `APPLE_API_ISSUER_ID` | App Store Connect issuer ID |
| `APPLE_TEAM_ID` | Apple Developer team identifier used for signing and notarization |
| `SPARKLE_PRIVATE_KEY` | Exported EdDSA private key used only to sign update archives and appcasts |

To release:

1. Confirm CI passes on `main`.
2. Tag the release commit, for example `git tag v1.0.0`.
3. Push the tag. GitHub Actions builds and validates the notarized official build, retains the DMG, update ZIP, checksums, and appcast as a short-lived private maintainer artifact, and publishes a GitHub Release that contains only the signed `appcast.xml`.
4. Download the validated artifact. Publish the official build through the private website repository, and host the update ZIP at `https://macinputlock.com/updates/` so it matches the appcast enclosure.
5. Update the website's version, file size, checksum, and download copy, then verify the Stripe purchase and fulfillment flow and an in-app Check Now before announcing the release.

Never print `SPARKLE_PRIVATE_KEY`. Re-sign an appcast only in CI.

Never rotate the Sparkle key casually. Existing installations trust the public key embedded in the app; follow Sparkle's documented key-rotation process if the signing key is lost or compromised.
