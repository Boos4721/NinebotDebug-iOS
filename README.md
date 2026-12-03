# NinebotDebug for iOS

SwiftUI / CoreBluetooth port target: iOS 16 and newer. Open `NinebotDebug.xcodeproj` in Xcode, or let the repository GitHub Actions workflow build and run its unit tests on a macOS runner.

## Current implementation

- BLE scan, Ninebot GATT discovery, Encryption2 identity request and authentication using a saved key.
- Temporary button-confirmed pairing and Keychain storage.
- Custom DIS/TFT BIN import, checksummed original TFT v341 asset, DIS/TFT IAP write, and RGB presets.
- Ninebot classic TEA and XTEA firmware container decode/encode support with checksum validation.
- Original and decrypted file export through the iOS Files interface.

## TFT firmware extraction status

The target is the five-inch TFT board profile `Z019CYX25E8C8297 v341`. The Android source only implements IAP BEGIN, TRANSFER, VERIFY/CRC, and RESET for sending firmware to the board. The published protocol's firmware transfer section likewise describes host-to-board transfer; it does not document a flash-read/dump command. See [NinebotDebug BLE implementation](https://github.com/EVWD1337/NinebotDebug/blob/main/app/src/main/java/com/reawork/tftpatcher/VehicleBleClient.java) and the [Ninebot protocol document](https://cloud.scooterhacking.org/release/nbdoc.pdf#page=5).

The iOS app therefore does not send an undocumented read command. The extraction action currently reports that BLE extraction is unavailable pending protocol verification on the actual TFT hardware. TEA/XTEA support can decrypt a firmware image after bytes are obtained; it cannot read flash from the display. A verified read command, address/length format, response framing, and practical hardware validation are required before enabling the dump flow.

## Firmware safety

The bundled TFT package is the exact `TFT_Z019CYX25E8C8297_v341_blueEncrypt.bin` asset from the source repository. The app checks its expected size and SHA-256 before offering it for IAP. All custom firmware should be checked against the exact display board and backed up before writing. The source project's README documents an experimental TFT boot-hook package that can prevent the display and local BLE service from starting; that experimental package is not included.

## Build in GitHub Actions

`.github/workflows/ios-build.yml` builds the simulator target, runs its unit tests on `macos-15-intel`, and uploads the simulator `.app` as an Actions artifact. Local Xcode is not required to run CI. A successful simulator build does not replace BLE testing on the target five-inch TFT.

To create an installable development-signed IPA, configure these repository Actions secrets and run the **Signed iOS IPA** workflow manually: `IOS_CERTIFICATE_P12_BASE64`, `IOS_CERTIFICATE_PASSWORD`, `IOS_PROVISIONING_PROFILE_BASE64`, `IOS_TEAM_ID`, and `IOS_KEYCHAIN_PASSWORD`. The provisioning profile must match this app's bundle identifier and include the iPhone UDID where it will be installed. Export the Apple Development certificate as a password-protected `.p12`, then base64-encode the `.p12` and `.mobileprovision` files before adding their contents as secrets. The resulting IPA is uploaded as the `NinebotDebug-iOS-IPA` Actions artifact.
