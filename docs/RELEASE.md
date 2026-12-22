# Preparing a Widmut release

The local build is useful for development. A public release needs the following pieces before it can be presented as a trusted Mac download:

1. A **Developer ID Application** signing identity from the Apple Developer account.
2. A `notarytool` Keychain profile for the same developer team.
3. The existing Sparkle EdDSA private key in the login Keychain. The public key is embedded in `Info.plist` by `scripts/bundle.sh`; keep a secure offline backup of the private key.
4. A tested release build and the three matching GitHub release assets: `Widmut.dmg`, `Widmut.zip`, and `appcast.xml`.

Apple requires Developer ID signing and hardened runtime for software notarized for direct distribution. The `release.sh` script checks these credentials indirectly by running the signing, notarization, stapling, and Gatekeeper assessment commands. It builds artifacts but does not publish them.

## Compatibility

The app targets macOS 14.0 or later and ships as a universal arm64/x86_64 bundle. This covers Sonoma 14, Sequoia 15, Tahoe 26, and macOS 27 on compatible Apple silicon Macs. Intel users can install it on Intel-compatible macOS releases; macOS 27 itself requires Apple silicon.

## Local release build

Install the Developer ID Application certificate in the login Keychain, create a notary profile with `xcrun notarytool store-credentials`, and make sure the Sparkle private key is available to `sign_update`. Then run:

```bash
export WIDMUT_SIGNING_IDENTITY='Developer ID Application: Example Company (TEAMID)'
export WIDMUT_NOTARY_PROFILE='widmut-notary'
./scripts/release.sh
```

The notary profile name is not a password. Keep Apple credentials and signing private keys in Keychain or the release service’s secret store; never add them to the repository or print them in build logs.

After the command succeeds, publish all three files from `build/` together to a GitHub release tagged `v$(cat VERSION)`. Widmut’s Sparkle feed resolves the ZIP URL from that tag and downloads `appcast.xml` from the latest release. Do not publish an appcast without its exact matching ZIP, and do not reuse a version number for changed binaries.

## Automated checks

`.github/workflows/ci.yml` runs the test suite natively on arm64 and Intel macOS runners, then verifies that each universal app bundle contains both arm64 and x86_64 slices, the expected version, the Mole engine, Sparkle, and license notices. CI does not sign, notarize, or publish a production release.
