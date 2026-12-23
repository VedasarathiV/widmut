# Preparing a Widmut release

Widmut supports two direct-download paths. An ad-hoc signed release can be built and shared without a paid Apple Developer ID, though macOS may require the user to approve first launch. Apple Developer ID signing and notarization reduce that warning for users.

Both paths require the existing Sparkle EdDSA private key in the login Keychain. The public key is embedded in `Info.plist` by `scripts/bundle.sh`; keep a secure offline backup of the private key. Both paths also require matching `Widmut.dmg`, `Widmut.zip`, `appcast.xml`, and checksum assets.

Apple requires Developer ID signing and hardened runtime for software notarized for direct distribution. The `release.sh` script is the optional notarized path. It checks those credentials through the signing, notarization, stapling, and Gatekeeper assessment commands. It builds artifacts but does not publish them.

## Compatibility

The app targets macOS 14.0 or later and ships as a universal arm64/x86_64 bundle. This covers Sonoma 14, Sequoia 15, Tahoe 26, and macOS 27 on compatible Apple silicon Macs. Intel users can install it on Intel-compatible macOS releases; macOS 27 itself requires Apple silicon.

## Local release build

### No-cost ad-hoc build

Use this path when a paid Apple Developer ID is unavailable. It builds a universal app with an ad-hoc code signature; it is not notarized, and users may have to approve Widmut in **System Settings → Privacy & Security → Open Anyway**. Keep Gatekeeper enabled. The first release made with the current Sparkle key requires manual installation for users who have an older build with the previous public key.

```bash
swift build
./scripts/bundle.sh build
./scripts/release-check.sh build/Widmut.app
ditto -c -k --sequesterRsrc --keepParent build/Widmut.app build/Widmut.zip
./scripts/dmg.sh build
./scripts/appcast.sh build
shasum -a 256 build/Widmut.dmg build/Widmut.zip build/appcast.xml > build/SHA256SUMS.txt
```

Publish the four generated assets together on a GitHub release tagged `v$(cat VERSION)`. The appcast ZIP signature must verify with the public key embedded by `scripts/bundle.sh`. Do not reuse a version number for changed binaries.

### Notarized build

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
