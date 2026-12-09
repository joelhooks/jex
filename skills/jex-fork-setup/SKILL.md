---
name: jex-fork-setup
description: Set up a personal fork of Jex (the iOS keyboard fork of anomalyco/hex), wire git remotes, configure Apple Developer signing, bundle IDs, and App Groups (or no-App-Group mode), generate the Xcode project with XcodeGen, and build/install Jex on an iPhone. Use when someone asks to fork Jex, set up their own personal Jex build, change bundle IDs or App Groups, fix iOS signing or provisioning profiles, or install Jex on a device.
license: MIT
---

# Jex personal fork & iOS build setup

Use this skill to take a fresh clone or fork of Jex all the way to a signed build installed on an iPhone, while keeping personal signing details safe and keeping the upstream merge path clean.

## Guardrails

- **Public vs. private fork:** Never commit a real Apple Developer Team ID, provisioning profile name, device UDID, or private server hostname to a **public** repository. If the user wants those committed for one-command builds, ensure their personal fork is **private**; otherwise pass signing overrides on the `xcodebuild` command line or configure them in Xcode locally.
- **No model weights in Git:** `ios/NeuralLM/*.bin` is gitignored. Never commit `jex-lm.bin` (use `jex-gboard-lm` if the user wants it locally).

## Step 1: Check prerequisites

Verify the macOS build host has:

```sh
xcodebuild -version     # Xcode 26+
xcodegen --version      # XcodeGen 2.46.0+ (brew install xcodegen)
```

If the user is on Linux, you can edit config, docs, and scripts locally, then sync or push to a macOS host for `xcodegen` and `xcodebuild`.

## Step 2: Configure remotes

Set up remotes so the personal fork can pull from upstream Hex (`dev` branch — there is no `main` upstream) and optionally from `joelhooks/jex`:

```sh
git remote -v
git remote add upstream https://github.com/anomalyco/hex.git
git fetch upstream
```

## Step 3: Choose App Group mode vs. no-App-Group mode

| Mode | Apple account | What works | Entitlements |
| --- | --- | --- | --- |
| **App Group (recommended)** | Paid Apple Developer membership | Shared settings between host app and keyboard, on-device Parakeet V2 dictation in keyboard, Full Access status sync | `HEXMobile/HEXMobile.entitlements` + `HEXKeyboard/HEXKeyboard.entitlements` |
| **No App Group** | Free or paid (wildcard profile) | Standalone keyboard container; Apple Speech dictation works, settings are not shared with host app | `Signing/none.entitlements` for both targets |

### Wiring your own bundle ID prefix & App Group

Pick a reverse-DNS prefix you own (e.g. `com.yourname.jex`).

1. In Apple Developer Portal (or via Xcode Automatic Signing), ensure:
   - App ID `<prefix>` with **App Groups** capability
   - App ID `<prefix>.keyboard` with **App Groups** capability
   - App ID `<prefix>.widgets`
   - App Group `group.<prefix>` assigned to both `<prefix>` and `<prefix>.keyboard`
2. Update the placeholder `com.example.jex` / `group.com.example.jex` in these five files:
   - `ios/project.yml` (`DEVELOPMENT_TEAM` and `HEX_BUNDLE_ID_PREFIX`)
   - `ios/HEXMobile/HEXMobile.entitlements` (`group.<prefix>`)
   - `ios/HEXKeyboard/HEXKeyboard.entitlements` (`group.<prefix>`)
   - `ios/HEXShared/KeyboardBridge.swift` (`KeyboardBridge.appGroup`)
   - `ios/HEXMobile/KeyboardSetup.swift` (`KeyboardSetupMonitor.keyboardBundleID`)

If using **no-App-Group mode**, you can skip App Group portal setup and pass `HEX_APP_ENTITLEMENTS=Signing/none.entitlements HEX_KEYBOARD_ENTITLEMENTS=Signing/none.entitlements` at build time.

## Step 4: Generate the project and build

```sh
cd ios
xcodegen generate
```

### Automatic signing (Xcode GUI or CLI)

Open `ios/HEXMobile.xcodeproj` in Xcode, verify your Team under **Signing & Capabilities** for `HEXMobile`, `HEXKeyboard`, and `HEXWidgets`, select your connected iPhone, and run the `HEXMobile` scheme.

Or archive from CLI:

```sh
xcodebuild -project HEXMobile.xcodeproj \
  -scheme HEXMobile \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  DEVELOPMENT_TEAM=<YOUR_TEAM_ID> \
  HEX_BUNDLE_ID_PREFIX=<YOUR_PREFIX> \
  -archivePath build/Jex.xcarchive \
  archive
```

### Manual provisioning profiles (CI / OTA builds)

Override the build settings exposed in `ios/project.yml`:

```sh
xcodebuild -project HEXMobile.xcodeproj \
  -scheme HEXMobile \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  DEVELOPMENT_TEAM=<YOUR_TEAM_ID> \
  HEX_BUNDLE_ID_PREFIX=<YOUR_PREFIX> \
  HEX_CODE_SIGN_STYLE=Manual \
  HEX_PROFILE_APP="<app profile name>" \
  HEX_PROFILE_KEYBOARD="<keyboard profile name>" \
  HEX_PROFILE_WIDGETS="<widgets profile name>" \
  -archivePath build/Jex.xcarchive \
  archive
```

## Step 5: Verify before installing

1. Branding check: `python3 ios/scripts/check-jex-name.py source ios`
2. Privacy boundary check (Release builds run this automatically as a post-build script; set `HEX_BUNDLE_ID_PREFIX` to your prefix if running manually):
   `HEX_BUNDLE_ID_PREFIX=<YOUR_PREFIX> ./scripts/audit-ios-privacy.sh --source-only`
3. Simulator unit tests:
   `xcodebuild test -project ios/HEXMobile.xcodeproj -scheme HEXMobile -destination "id=<SIM_UDID>"`

## Step 6: On-device activation

1. Launch **Jex** once on the iPhone and finish onboarding (microphone access + speech model download).
2. Enable **Settings › General › Keyboard › Keyboards › Add New Keyboard… › Jex**.
3. Open **Jex** in that list and toggle **Allow Full Access** on.
4. Confirm the Passwords chip on a login field, space-bar horizontal + vertical cursor movement, and voice dictation.
