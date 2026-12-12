# Jex

Jex is an iOS keyboard fork of [anomalyco/hex](https://github.com/anomalyco/hex) (MIT), built for local on-device voice dictation and fast everyday typing.

> **No third-party weights or binaries are distributed in this repository.**
> Jex builds and runs out of the box on Hex's built-in typing model and on-device speech models. If you want the optional neural next-word/context LSTM (`jex-lm.bin`), see [Optional neural language model](#3-optional-neural-language-model-jex-lmbin) below for how to extract and convert it yourself from a signed Gboard Android APK.

## Optional Astra dictation

I use this as a personal keyboard. The source is here so you can build your
own version. The default build keeps dictation on your iPhone.

My **Settings → Labs → Dictation → Astra dictation** switch sends short
recordings over Tailscale to a relay I run, then through CLIProxyAPI to
OpenAI. Astra hears the original audio. In Verbatim mode it can mark pauses
and laughter. If the server is unavailable, Jex uses local speech recognition.

By default the phone waits until I stop to send the recording. I can also
turn on **Stream while speaking** to upload to my relay during recording.
My relay may already have part of a cancelled recording. With just these
two switches on, Astra gets one complete clip after I stop.

**Transcribe during pauses** is a separate opt-in. My relay can start
sending completed phrases to OpenAI while I’m still talking, even if
I later cancel. It makes up to three model calls, then joins the pieces
in order. Jex inserts one transcript after I stop. This can save time
on longer dictations. The last words still take time when I speak right
up to the button.

**[Work context](ios/relay/README.md#work-context)** gives Astra a short
reference for the projects, people and technical terms I talk about.
I keep that file on my relay and update it as projects change. The
keyboard can indicate a message, search or post. It sends no app name
or text around the cursor. Turning this on raises the audio limit from
30 to 60 seconds. The proxy and OpenAI get the profile on each model call.
The switch starts off. The setup guide includes a fictional example.

With the Lab on, Jex prefers Astra for eligible clips, including
auto-start and the Action Button. A cloud with a checkmark means Astra
supplied the words. Tap the [icon](ios/docs/keyboard.md#where-dictation-ran)
to see why the phone took over. **Labs → Astra diagnostics** shows the last
20 eligible attempts. My private relay receives matching timing and outcome
reports. They contain no audio or text.

[Set up your own relay and enable the Lab](ios/relay/README.md). The example
includes the server, tests and systemd unit. You supply your own private
endpoint, model access and signing. The switch stays hidden until you
configure a relay. Proxy logs can contain recordings or transcripts.

## What Jex adds over upstream Hex iOS

- **Gboard-style key hints** on English QWERTY letter keys (`1–0`, `@#$%&-():`, `"' ,.!?/`), with long-press callouts opening directly on the hint.
- **Space-bar cursor control** with a fixed character grid horizontally and line-by-line vertical movement (including across one-sided/nil proxy context at paragraph edges), plus configurable cursor speed and long-press delay.
- **Optional neural context LM (`ContextLanguageModel`)** that runs a compact int8 word-level LSTM over the sentence so far (via Accelerate, mmapped) to blend with Hex's spatial decoder and power next-word predictions in the strip.
- **Protected-field fencing & Passwords chip:** username, email, one-time-code, and card fields stay literal (no autocorrect or clipboard-history leakage), with a quick Passwords chip on sign-in fields to hand off to Apple's AutoFill keyboard.
- **Incognito mode** (nothing learned or kept while enabled), opt-in **Clipboard History**, swipe learning from tapped words, one-shot keep, and a pruned Labs surface.

### Teach the keyboard your words

- In **Settings › Labs › Typing**, enable **Pull down to undo autocorrect**.
  If Space changes a word, drag down from the suggestion bar about one key
  height to restore the original and keep the space.
- Enable **Don't suggest words** in the same section. Hold a suggestion and
  tap **Don't suggest**. Tap × beside the word in Labs to allow it again.
  Holding the word you typed still offers **Add to vocabulary**.
- Open **Typing insights** to edit or remove a learned fix individually.
- To [bring desktop vocabulary to Jex](ios/docs/keyboard.md#bring-your-desktop-vocabulary-to-jex),
  run this from the repository root with desktop Hex open. Open the resulting
  file in Jex and review the terms before adding them.

```sh
hex vocabulary list --json | python3 ios/scripts/export-vocabulary.py ~/my-words.hexwords
```

The file stays local until you move it. Sound-alikes become dictation replacements
on iPhone, so the exporter leaves them out unless you pass `--include-sounds-like`.

---

## Full installation instructions (iOS)

### Prerequisites

- macOS with **Xcode 26+** and iOS 18+ SDK (iOS 26+ recommended for in-keyboard Apple Speech dictation)
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.46.0+** (`brew install xcodegen`)
- An **Apple Developer account** (a paid membership is required for App Group sharing between the host app and keyboard extension; a free account can build in no-App-Group mode using `ios/Signing/none.entitlements`)
- Optional, for converting `jex-lm.bin`: **[uv](https://docs.astral.sh/uv/)** (for `uvx`), `xz`, `python3`, and [`apkeep`](https://github.com/EFForg/apkeep) (or any verified Gboard Android APK)

### 1. Clone the repo

```sh
git clone https://github.com/joelhooks/jex.git
cd jex
```

### 2. Configure signing, bundle IDs, and App Group

Jex defaults to placeholder identifiers (`com.example.jex` and `group.com.example.jex`) and Automatic signing. Replace them with your own reverse-DNS bundle ID prefix and Apple Developer Team ID:

1. Register App IDs in the Apple Developer portal (or let Xcode automatic signing register them for you):
   - `<YOUR_PREFIX>` (host app, with **App Groups** enabled)
   - `<YOUR_PREFIX>.keyboard` (keyboard extension, with **App Groups** enabled)
   - `<YOUR_PREFIX>.widgets` (Live Activity / Control Center widgets)
   - App Group identifier: `group.<YOUR_PREFIX>` assigned to both the host app and keyboard App IDs.
2. Update the identifier in these files (replacing `com.example.jex` with your prefix):
   - `ios/project.yml` (`DEVELOPMENT_TEAM` and `HEX_BUNDLE_ID_PREFIX`)
   - `ios/HEXMobile/HEXMobile.entitlements` (`group.<YOUR_PREFIX>`)
   - `ios/HEXKeyboard/HEXKeyboard.entitlements` (`group.<YOUR_PREFIX>`)
   - `ios/HEXShared/KeyboardBridge.swift` (`KeyboardBridge.appGroup`)
   - `ios/HEXMobile/KeyboardSetup.swift` (`KeyboardSetupMonitor.keyboardBundleID`)

See [`ios/Signing/README.md`](ios/Signing/README.md) for manual provisioning profile overrides and the **no-App-Group** mode (`ios/Signing/none.entitlements`, which lets the keyboard run standalone with Apple Speech if you don't have an App Group capability).

### 3. Optional: neural language model (`jex-lm.bin`)

Jex's `ContextLanguageModel` looks for `ios/NeuralLM/jex-lm.bin` at build time (`ios/project.yml` includes it as an optional resource in both `HEXMobile` and `HEXKeyboard`, and `ios/.gitignore` keeps `ios/NeuralLM/*.bin` out of Git). **Skip this step if you want to run on Hex's built-in typing model alone.**

To build `jex-lm.bin` yourself from Gboard's English (`en-840`) language pack:

#### 3a. Pull a signed Gboard Android APK

Download `com.google.android.inputmethod.latin` from a mirror that preserves Google's original signature, such as APKPure via [`apkeep`](https://github.com/EFForg/apkeep) or [APKMirror](https://www.apkmirror.com/apk/google-inc/gboard/):

```sh
mkdir -p /tmp/gboard-lm && cd /tmp/gboard-lm
apkeep -a com.google.android.inputmethod.latin -d apk-pure \
  -o acknowledge_dangers=true,arch=arm64-v8a .
```

If you downloaded an `.xapk` bundle, unzip it to extract the base `com.google.android.inputmethod.latin.apk`:

```sh
unzip -o com.google.android.inputmethod.latin*.xapk -d unpacked
APK=unpacked/com.google.android.inputmethod.latin.apk
```

Verify the APK signature before reading anything from it (treat APKs as untrusted data and never execute binaries from them):

```sh
apksigner verify --print-certs "$APK"
# Expected Google Gboard signing cert SHA-256:
# f0fd6c5b410f25cb25c3b53346c8972fae30f8ee7411df910480ad6b2d60db83
```

#### 3b. Read the `en-840` pack URL and checksums from the APK's manifest

Gboard stores its dictionary superpacks manifest as a JSON resource inside `res/` (the obfuscated filename varies across APK releases). Extract the `en-840` (US English) entry directly from the APK zip:

```sh
python3 - "$APK" <<'PY'
import json, sys, zipfile

with zipfile.ZipFile(sys.argv[1]) as z:
    for info in z.infolist():
        if not info.filename.endswith(".json") or info.file_size > 2_000_000:
            continue
        raw = z.read(info)
        if b'"en-840"' not in raw or b'"metadataEntries"' not in raw:
            continue
        manifest = json.loads(raw)
        for entry in manifest.get("metadataEntries", []):
            if entry.get("locale") == "en-840":
                print(json.dumps(entry, indent=2))
                raise SystemExit(0)
raise SystemExit("en-840 entry not found in APK")
PY
```

That prints a JSON object with `url`, `checksum` (MD5 of the downloaded xz-compressed file), and `md5_checksum` (MD5 of the decompressed `.dict` file).

#### 3c. Download, verify, and decompress the dictionary pack

```sh
curl -fsSL "<url from step 3b>" -o en-840.dict.xz

# Verify compressed MD5 matches `checksum` (use `md5 -q` on macOS, `md5sum` on Linux):
md5 -q en-840.dict.xz

# Decompress and verify uncompressed MD5 matches `md5_checksum`:
xz -dc en-840.dict.xz > en-840.dict
md5 -q en-840.dict
```

#### 3d. Convert to `ios/NeuralLM/jex-lm.bin`

From the root of your `jex` clone, run [`ios/scripts/convert-gboard-lm.py`](ios/scripts/convert-gboard-lm.py) via `uvx` (no global Python dependencies required):

```sh
uvx --from tflite --with numpy --with marisa-trie \
  python -I ios/scripts/convert-gboard-lm.py \
  /tmp/gboard-lm/en-840.dict \
  ios/NeuralLM/jex-lm.bin \
  --check
```

With `--check`, the script prints sample next-word predictions (for phrases like `"thank"`, `"see you"`, `"let me"`, `"I want to go"`, `"can you"`) to confirm the weights and vocabulary table decoded cleanly. The output is ~6.6 MB (`JXLM` v1 format). Clean up `/tmp/gboard-lm` once done.

### 4. Generate the Xcode project and install on your iPhone

```sh
cd ios
xcodegen generate
```

#### Option A: Install with Xcode (simplest)

1. Open `ios/HEXMobile.xcodeproj` in Xcode.
2. Select your Apple Developer Team under **Signing & Capabilities** for `HEXMobile`, `HEXKeyboard`, and `HEXWidgets` (if you didn't already set `DEVELOPMENT_TEAM` in `ios/project.yml`).
3. Plug in your iPhone, choose the `HEXMobile` scheme and your device, and press **Run** (`⌘R`).

#### Option B: Build from the command line

```sh
cd ios
xcodegen generate
xcodebuild -project HEXMobile.xcodeproj \
  -scheme HEXMobile \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  DEVELOPMENT_TEAM=<YOUR_TEAM_ID> \
  HEX_BUNDLE_ID_PREFIX=<YOUR_PREFIX> \
  -archivePath build/Jex.xcarchive \
  archive
```

For manual provisioning profiles (or CI/OTA signing), pass `HEX_CODE_SIGN_STYLE=Manual` along with `HEX_PROFILE_APP`, `HEX_PROFILE_KEYBOARD`, and `HEX_PROFILE_WIDGETS` (see [`ios/Signing/README.md`](ios/Signing/README.md)).

### 5. Enable Jex on your iPhone

1. Launch **Jex** once and complete onboarding (microphone permission and on-device speech model download).
2. Open iOS **Settings › General › Keyboard › Keyboards › Add New Keyboard…** and select **Jex**.
3. Tap **Jex** in your keyboard list and turn on **Allow Full Access** (required for on-device dictation, haptics, clipboard features, and App Group settings sharing).
4. Switch to Jex with the globe key (`🌐`).

---

## Other models, assets, and benchmarks

- **On-device speech & cleanup models:** Parakeet V2 (`FluidAudio`), Apple Speech, and `CleanupTaggerV3` are downloaded on demand by the host iOS app into the device container. You do not need to pre-fetch them before building.
- **Emoji index:** Pre-generated and committed under `ios/`. If you edit `ios/scripts/emoji-aliases-en.txt`, regenerate it with `ios/scripts/build-emoji-data.py`.
- **Unit tests (iOS Simulator):**
  ```sh
  cd ios
  xcodegen generate
  xcodebuild test -project HEXMobile.xcodeproj -scheme HEXMobile \
    -destination "id=<SIM_UDID>"
  ```
- **Typing accuracy gate & replay benchmarks:**
  - `ios/scripts/typing-gate.py` runs deterministic autocorrect benchmarks against the checked-in Tatoeba test set out of the box.
  - To compare with and without `jex-lm.bin`, run with `JEX_NEURAL_LM=0` (`TEST_RUNNER_JEX_NEURAL_LM=0` under `xcodebuild`).
  - To benchmark against your own sentence corpus, generate noisy tap sets with `ios/scripts/make-noisy-set.py` and point `HEX_GATE_HELD_OUT` at that directory.
  - To replay real recorded touch/swipe datasets, see [`ios/benchmark/typing-replay/README.md`](ios/benchmark/typing-replay/README.md).

---

## Maintaining your own fork & tracking upstream Hex

Jex is designed to be forked and maintained as a personal iOS keyboard build. Because Jex only touches `ios/` (plus `scripts/audit-ios-privacy.py` and docs) and preserves upstream `anomalyco/hex`'s full commit history, pulling upstream improvements is straightforward.

### 1. Set up your personal fork and remotes

If you want to commit your own Apple Developer Team ID, bundle IDs, and signing profiles, keep your personal fork **private** (or keep signing values out of Git by passing them on the `xcodebuild` command line).

Upstream Hex uses **`dev`** as its default branch (there is no `main` upstream). Configure remotes so you can pull from both upstream Hex and Jex:

```sh
git remote add upstream https://github.com/anomalyco/hex.git
git remote add jex https://github.com/joelhooks/jex.git   # if you forked into your own repo
git fetch upstream
```

### 2. Monitor upstream `anomalyco/hex`

Check what changed in iOS since your last merge:

```sh
git fetch upstream
git log --oneline HEAD..upstream/dev -- ios/
```

You can also watch [anomalyco/hex releases](https://github.com/anomalyco/hex/releases) and `docs/releases/` for major dictation, FluidAudio, or keyboard updates.

### 3. Merge upstream updates cleanly

Merge on a branch so you can test and benchmark before updating `main`:

```sh
git checkout -b sync/upstream-$(date +%Y%m%d)
git merge upstream/dev
```

Typical conflict hotspots to check during a merge:

- **`ios/project.yml`** — keep the parameterized signing variables (`HEX_BUNDLE_ID_PREFIX`, `HEX_CODE_SIGN_STYLE`), the optional `NeuralLM/jex-lm.bin` resource on both `HEXMobile` and `HEXKeyboard`, and `SWIFT_VERSION: 5.0` on `HEXMobileTests`.
- **`ios/HEXMobile/Settings/ExperimentsSettingsPage.swift` & `ios/HEXShared/RetiredLabs.swift`** — decide whether to expose new upstream Labs switches or retire them in `RetiredLabs`.
- **`ios/HEXShared/FullKeyboard/TypingDecoder.swift` & `AutocorrectEngine*.swift`** — preserve `ContextLanguageModel` blending and the protected-field literal fence (credential, email, OTP, and card fields must stay literal before any scorer runs).
- **`ios/HEXMobile/Localizable.xcstrings`** — update any new user-facing `"Hex"` strings to `"Jex"`.

### 4. Verify before installing on your phone

Run these checks after every upstream merge or Gboard pack refresh:

1. **Branding check:** `python3 ios/scripts/check-jex-name.py source ios` (fails if any user-facing `"Hex"` string slipped in).
2. **Project gen + unit tests:**
   ```sh
   cd ios && xcodegen generate
   xcodebuild test -project HEXMobile.xcodeproj -scheme HEXMobile -destination "id=<SIM_UDID>"
   ```
3. **Typing accuracy A/B:** run `ios/scripts/typing-gate.py` with `TEST_RUNNER_SWIFT_DETERMINISTIC_HASHING=1` and compare before vs. after (and `TEST_RUNNER_JEX_NEURAL_LM=0` vs. `1`). Upstream typing-model changes can occasionally regress accuracy when combined with `jex-lm.bin`, so measure before adopting them.
4. **On-device smoke test:** install on your iPhone and verify space-bar cursor movement (left/right and up/down at paragraph edges), the Passwords chip on email/login fields, voice dictation, and Full Access.

### 5. Refreshing the Gboard language pack later

Google periodically updates the `en-840` dictionary pack inside newer Gboard Android APKs. To refresh `jex-lm.bin`, re-run [Step 3](#3-optional-neural-language-model-jex-lmbin) on a newer signed Gboard APK, confirm sample predictions with `--check`, and run `ios/scripts/typing-gate.py` to make sure the new weights improve (or at least don't regress) word error rate before rebuilding.

---

## Principles & agent skills

If you're maintaining your own fork with an AI coding agent (or by hand), Jex ships its engineering principles and repeatable workflow skills in the repository:

- **[`PRINCIPLES.md`](PRINCIPLES.md)** — The seven design and engineering principles governing Jex (local-first privacy, typing feel & cursor physics, literal protected fields, deterministic benchmarking, BYO weights & clean licensing, narrow upstream merge lane, and keeping personal signing secrets out of public repos).
- **[`ios/AGENTS.md`](ios/AGENTS.md)** — Agent guide for the Jex iOS codebase, file map, invariants, and verification commands.
- **[`skills/jex-fork-setup/SKILL.md`](skills/jex-fork-setup/SKILL.md)** — Forking Jex, configuring signing/bundle IDs/App Group (or no-App-Group mode), building, and installing on an iPhone.
- **[`skills/jex-gboard-lm/SKILL.md`](skills/jex-gboard-lm/SKILL.md)** — Pulling a signed Gboard Android APK, verifying its signature and manifest checksums, converting `en-840` to `ios/NeuralLM/jex-lm.bin`, and A/B benchmarking it.
- **[`skills/jex-upstream-sync/SKILL.md`](skills/jex-upstream-sync/SKILL.md)** — Monitoring `anomalyco/hex` (`dev`), triaging and merging upstream commits, resolving Jex conflict hotspots, and running the verification gate.

---

## Documentation & upstream Hex

- iOS architecture, keyboard behavior, dictation, build/test, and verification docs live in [`ios/README.md`](ios/README.md) and [`ios/docs/`](ios/docs/).
- This repository is forked from [anomalyco/hex](https://github.com/anomalyco/hex) (MIT License; see [`LICENSE`](LICENSE) and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)). Desktop (macOS/Windows/Linux) and CLI sources from upstream remain intact; see [`docs/README.md`](docs/README.md) for upstream documentation.
