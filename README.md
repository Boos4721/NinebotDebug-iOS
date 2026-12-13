# NinebotDebug for iOS

SwiftUI and CoreBluetooth port of [EVWD1337/NinebotDebug](https://github.com/EVWD1337/NinebotDebug). The firmware and model baseline follows upstream commit d5161aa822aff0bb3890391d7f3416dcca003dd8. Minimum deployment target: iOS 16.

## Features

- BLE discovery, Ninebot GATT setup, Encryption2 identity, saved-key login, temporary pairing, and Keychain key storage.
- Model profile suggestions, 38 integrity-checked firmware assets, document import/export, and TEA/XTEA conversion.
- DIS/TFT Bluetooth IAP and TFT Wi-Fi TCP OTA on port 16868. Read TFT hotspot credentials over BLE, then join that hotspot in iOS Settings before starting Wi-Fi OTA.
- MZMIX2024 F0/F1 lighting, F2/F3 throttle diagnostics/settings, F4 power diagnostics, F5 peak-light settings, and F7 display repair controls.
- Generic TFT profile for manually imported BIN files, without automatic firmware recommendations.
- Light and dark themes with a saved preference and an option to follow the system. The app is named NinebotDebug and includes an instrument-themed icon.
- iOS update metadata with a seven-day cache fallback. Legacy upstream startup notices are ignored.

## Build and test

    xcodebuild -project NinebotDebug.xcodeproj -scheme NinebotDebug \
      -destination 'platform=iOS Simulator,name=iPhone 17' CODE_SIGNING_ALLOWED=NO test

    xcodebuild -project NinebotDebug.xcodeproj -scheme NinebotDebug \
      -destination 'generic/platform=iOS' -configuration Release \
      -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO build

The unit tests cover crypto round trips, model ambiguity, firmware SHA-256/size, remote config URL validation, and protocol frame parsing. Simulator tests do not verify BLE, Wi-Fi association, firmware acceptance, or real vehicle behavior.

GitHub Actions runs the simulator build and unit tests on pushes and pull requests. Push a tag such as `ios-v2.8.5` to build an unsigned IPA and publish it with a SHA-256 checksum as a GitHub Release.

## Unsigned IPA for AltStore / SideStore

Run the packaging script to build the device app and create dist/NinebotDebug-iOS-unsigned.ipa:

    Scripts/package-unsigned-ipa.sh

The unsigned IPA is a re-signing input, not directly installable. Import it into AltStore/SideStore and sign with the user's Apple account. A developer-signed distribution can instead use .github/workflows/ios-ipa.yml with its documented signing secrets.

## TFT flash extraction status

The upstream app documents host-to-display IAP BEGIN, WRITE, CRC, and RESET but no verified display-flash read operation. The extraction action therefore reports unsupported and sends no guessed command. TEA/XTEA can decode firmware bytes already obtained elsewhere; it cannot dump TFT flash. No scooter hardware was available for this port's verification, so simulator and protocol tests must not be treated as real-device validation.

## Firmware handling

All 38 bundled assets have size and SHA-256 metadata in Sources/NinebotPortCore.swift; load bundled images through BundledFirmware.load. Profile 2PDA is ambiguous and requires manual selection. Third-party/unverified assets retain explanatory notes in the UI. Verify target board, keep an original recovery image, and maintain stable vehicle power during firmware writes.
