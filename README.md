# NinebotDebug for iOS

SwiftUI and CoreBluetooth port of [EVWD1337/NinebotDebug](https://github.com/EVWD1337/NinebotDebug). The firmware and model baseline follows upstream commit d5161aa822aff0bb3890391d7f3416dcca003dd8. Minimum deployment target: iOS 16.

## Download for iOS

**[Download IPA directly from GitHub](https://github.com/Boos4721/NinebotDebug-iOS/releases/download/ios-v2.8.8/NinebotDebug-iOS-unsigned.ipa)** · **[Download through gh-proxy.com](https://gh-proxy.com/https://github.com/Boos4721/NinebotDebug-iOS/releases/download/ios-v2.8.8/NinebotDebug-iOS-unsigned.ipa)** · [All releases](https://github.com/Boos4721/NinebotDebug-iOS/releases)

The IPA is unsigned. Import it into AltStore or SideStore, then sign it with your Apple account before installing. [SHA-256 checksum](https://github.com/Boos4721/NinebotDebug-iOS/releases/download/ios-v2.8.8/NinebotDebug-iOS-unsigned.ipa.sha256).

## Features

- BLE discovery, Ninebot GATT setup, Encryption2 identity, saved-key login, temporary pairing, and Keychain key storage.
- Model profile suggestions, 41 integrity-checked firmware assets downloaded on demand from this repository, BIN document import/export, and TEA/XTEA conversion. The app fetches `package_firmware.json` at startup and when you refresh the list; firmware binaries are not embedded in the IPA.
- DIS/TFT Bluetooth IAP and TFT Wi-Fi TCP OTA on port 16868. Read TFT hotspot credentials over BLE, then join that hotspot in iOS Settings before starting Wi-Fi OTA.
- MZMIX2024 F0/F1 lighting, F2/F3 throttle diagnostics/settings, F4 power diagnostics, F5 peak-light settings, and F7 display repair controls.
- Generic TFT profile for manually imported BIN files or TFT 2.5.15 Xiaomi-theme, stock, and optimized images.
- Light and dark themes with a saved preference and an option to follow the system. The app is named NinebotDebug and includes an instrument-themed icon.
- iOS update metadata with a seven-day cache fallback. Legacy upstream startup notices are ignored.

## Build and test

    xcodebuild -project NinebotDebug.xcodeproj -scheme NinebotDebug \
      -destination 'platform=iOS Simulator,name=iPhone 17' CODE_SIGNING_ALLOWED=NO test

    xcodebuild -project NinebotDebug.xcodeproj -scheme NinebotDebug \
      -destination 'generic/platform=iOS' -configuration Release \
      -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO build

The unit tests cover BIN import and read errors, crypto round trips, model ambiguity, firmware SHA-256/size, remote config URL validation, and protocol frame parsing. Simulator tests do not verify file-provider behavior on a self-signed device, BLE, Wi-Fi association, firmware acceptance, or real vehicle behavior.

GitHub Actions runs the simulator build and unit tests on pushes and pull requests. Push a tag such as `ios-v2.8.8` to build an unsigned IPA and publish it as a GitHub Release. Firmware metadata lives in `package_firmware.json`, while binaries live in `FirmwareAssets/`; they can be updated independently of an IPA release.

The **Sync Upstream Releases** workflow checks `EVWD1337/NinebotDebug` every six hours and can also run from Actions manually. It mirrors published upstream releases and their assets using `upstream-<tag>` names, keeps iOS releases separate, verifies downloaded asset hashes when GitHub provides them, and skips unchanged releases. The optional `tag` input syncs only that upstream version; omitting it checks all published releases.

## Unsigned IPA for AltStore / SideStore

Run the packaging script to build the device app and create dist/NinebotDebug-iOS-unsigned.ipa:

    Scripts/package-unsigned-ipa.sh

The unsigned IPA is a re-signing input, not directly installable. Import it into AltStore/SideStore and sign with the user's Apple account. A developer-signed distribution can instead use .github/workflows/ios-ipa.yml with its documented signing secrets.

## TFT flash extraction status

The upstream app documents host-to-display IAP BEGIN, WRITE, CRC, and RESET but no verified display-flash read operation. The extraction action therefore reports unsupported and sends no guessed command. TEA/XTEA can decode firmware bytes already obtained elsewhere; it cannot dump TFT flash. No scooter hardware was available for this port's verification, so simulator and protocol tests must not be treated as real-device validation.

## Firmware handling

`package_firmware.json` lists each firmware's profile, repository path, size, SHA-256, and encryption status. To publish a firmware-only update, add or replace a BIN under `FirmwareAssets/`, update its JSON entry and revision, then push the change; the app refreshes the manifest without requiring a new IPA. The app downloads a selected image only when requested, validates it, and caches verified bytes locally. Choose GitHub or one of the proxy routes (`gh-proxy.com`, `github.tbap.top`, `ghm.078465.xyz`, or `cdn.gh-proxy.org`); `gh-proxy.com` is the default. Profile 2PDA is ambiguous and requires manual selection. Third-party/unverified assets retain explanatory notes in the UI. Verify target board, keep an original recovery image, and maintain stable vehicle power during firmware writes.
