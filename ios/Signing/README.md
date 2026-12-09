# Jex iOS signing

This fork of [anomalyco/hex](https://github.com/anomalyco/hex) (MIT, Copyright (c) 2026 Christopher
Langton; see `LICENSE`) is configured for self-signing under your own Apple Developer account.

## Bundle IDs and App Group

By default the repo uses placeholder identifiers (`com.example.jex` and `group.com.example.jex`).
Before building for a physical device, replace them with your own reverse-DNS prefix:

- Bundle IDs: `HEX_BUNDLE_ID_PREFIX` in `ios/project.yml` sets `<prefix>`, `<prefix>.keyboard`,
  and `<prefix>.widgets`.
- App Group: `group.<prefix>` in `ios/HEXMobile/HEXMobile.entitlements`,
  `ios/HEXKeyboard/HEXKeyboard.entitlements`, and `KeyboardBridge.appGroup` in
  `ios/HEXShared/KeyboardBridge.swift`.
- Setup check: `KeyboardSetupMonitor.keyboardBundleID` in `ios/HEXMobile/KeyboardSetup.swift`
  should match `<prefix>.keyboard`.

## Automatic signing (default)

`ios/project.yml` defaults to `HEX_CODE_SIGN_STYLE: Automatic`. Set `DEVELOPMENT_TEAM` in
`ios/project.yml`, on the `xcodebuild` command line, or in Xcode's **Signing & Capabilities** tab
after running `xcodegen generate`.

## Manual signing & no-App-Group mode

`ios/project.yml` also exposes per-target overrides for scripted or CLI builds:

- `HEX_CODE_SIGN_STYLE=Manual`
- `HEX_PROFILE_APP`, `HEX_PROFILE_KEYBOARD`, `HEX_PROFILE_WIDGETS`
- `HEX_APP_ENTITLEMENTS`, `HEX_KEYBOARD_ENTITLEMENTS`

Two entitlements modes are supported:

- **With App Group (default):** `HEXMobile/HEXMobile.entitlements` and
  `HEXKeyboard/HEXKeyboard.entitlements` share settings and Parakeet models between the app and
  keyboard extension.
- **Without App Group:** pass `HEX_APP_ENTITLEMENTS=Signing/none.entitlements` and
  `HEX_KEYBOARD_ENTITLEMENTS=Signing/none.entitlements`. The keyboard falls back to its own
  container (Apple Speech for dictation, no settings shared with the host app), which lets you
  sign all targets with a wildcard or free personal provisioning profile.
