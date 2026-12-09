---
name: jex-upstream-sync
description: Monitor upstream anomalyco/hex (`dev`) and merge upstream iOS keyboard and dictation updates into a Jex fork without breaking Jex's neural LM, Gboard-style hints, vertical space-bar cursor, protected-field fencing, Passwords chip, or Jex branding. Use when asked to check upstream Hex, sync or merge upstream dev, triage new upstream commits, or resolve Jex merge conflicts.
license: MIT
---

# Syncing Jex with upstream `anomalyco/hex`

Use this skill to monitor upstream Hex, decide what to take or decline, merge cleanly on a branch, and verify every Jex invariant before updating `main` or shipping to a phone.

## Step 1: Inspect what changed upstream

Upstream Hex uses **`dev`** (never `main`). Ensure `upstream` is configured and inspect new commits, focusing on `ios/` first:

```sh
git remote get-url upstream || git remote add upstream https://github.com/anomalyco/hex.git
git fetch upstream

# Overview of all new commits vs. iOS-only commits
git rev-list --count HEAD..upstream/dev
git log --oneline HEAD..upstream/dev -- ios/
```

Also skim `docs/releases/` in `upstream/dev` for major dictation, FluidAudio, or keyboard changes.

## Step 2: Triage before merging

Categorize upstream `ios/` commits against [`PRINCIPLES.md`](../../PRINCIPLES.md):

- **Take normally:** bug fixes, dictation/FluidAudio improvements, iOS compatibility fixes, clipboard/emoji/accessibility fixes, and test additions.
- **Evaluate with the typing gate before adopting:** any change to typing models (e.g. Core ML typing LMs, fitted key Gaussians, autocorrect thresholds, or retroactive repair). Jex blends Hex's spatial decoder with `ContextLanguageModel` (`jex-lm.bin`), and upstream model changes can regress accuracy when combined with `jex-lm.bin`. Keep or revert based on deterministic A/B numbers, not assumptions.
- **Retire rather than delete:** if upstream adds a new Labs switch Jex doesn't want exposed, keep upstream's code path intact and add its settings key to `ios/HEXShared/RetiredLabs.swift` so future merges stay conflict-free.
- **Keep protected fields fenced:** if upstream adds new keyboard surfaces (clipboard history, smart suggestions, auto-formatting), ensure credential, email, OTP, and card fields stay literal and isolated before the new surface runs.

## Step 3: Merge on a dedicated branch

Never merge directly onto `main` without passing verification first:

```sh
git checkout -b sync/upstream-$(date +%Y%m%d)
git merge upstream/dev
```

### Known conflict hotspots

Check these files carefully even when Git auto-merges them:

1. **`ios/project.yml`**
   - Preserve Jex's parameterized signing settings (`DEVELOPMENT_TEAM`, `HEX_BUNDLE_ID_PREFIX`, `HEX_CODE_SIGN_STYLE`, `HEX_PROFILE_*`, `HEX_*_ENTITLEMENTS`).
   - Preserve the optional `NeuralLM/jex-lm.bin` resource on **both** `HEXMobile` and `HEXKeyboard`.
   - Preserve `check-jex-name.py` pre/post build scripts.
   - Preserve `SWIFT_VERSION: 5.0` on `HEXMobileTests` (workaround for Swift 6.3.3 compiler crash on nested mutable test helpers).
   - Preserve `postGenCommand` FluidAudio pin seeding if present.
2. **`ios/HEXShared/FullKeyboard/TypingDecoder.swift` & `Autocorrect/`**
   - Verify `ContextLanguageModel` (`NeuralContext`) blending is still wired and still falls back cleanly when `jex-lm.bin` is absent or `JEX_NEURAL_LM=0`.
   - Verify typed taps vs. swipes keep their intended Gaussian behavior.
   - Verify protected-field checks run **before** either typing scorer can modify text.
3. **`ios/HEXShared/FullKeyboard/SpaceCursor*.swift` & `Engine/FullKeyboardEngine+Trackpad.swift`**
   - Verify fixed-grid horizontal stepping and vertical line stepping still handle `nil` / one-sided `documentContextBeforeInput` / `documentContextAfterInput` at paragraph edges.
4. **`ios/HEXMobile/Settings/ExperimentsSettingsPage.swift` & `ios/HEXShared/RetiredLabs.swift`**
   - Confirm retired Labs switches stay out of the UI and `RetiredLabsTests` still passes.
5. **`ios/HEXMobile/Localizable.xcstrings` & user-facing Swift views**
   - Rename any new user-facing `"Hex"` strings to `"Jex"` (leave internal identifiers, file extensions like `.hexwords`, and licence notices intact).

## Step 4: Full verification gate

Run every check before merging your sync branch into `main`:

```sh
# 1. Branding check (must report zero user-facing "Hex")
python3 ios/scripts/check-jex-name.py source ios

# 2. Regenerate project and run full iOS unit test suite (macOS)
cd ios
xcodegen generate
xcodebuild test -project HEXMobile.xcodeproj -scheme HEXMobile \
  -destination "id=<SIM_UDID>"

# 3. Deterministic typing accuracy gate (compare against pre-merge baseline)
SWIFT_DETERMINISTIC_HASHING=1 TEST_RUNNER_SWIFT_DETERMINISTIC_HASHING=1 \
  python3 scripts/typing-gate.py run /tmp/gate-after en --destination "id=<SIM_UDID>"
```

Pay special attention to:
- `SpaceCursorTests`, `SpaceCursorLinesTests`, `SpaceCursorProbeTests`
- `PasswordsChipTests`, `KeyboardClipboardTests`, `KeyboardIncognitoTests`, `RetiredLabsTests`, `OneShotKeepTests`
- Word error rate and clean-word change rate (must stay within the gate ceiling, both with and without `jex-lm.bin`).

## Step 5: Device smoke test

Before calling a sync done on a physical iPhone, verify:
- Space-bar hold drags horizontally and vertically (including at paragraph/field edges)
- Passwords chip appears on email/username fields and hands off cleanly to Apple AutoFill
- Clipboard History stays suppressed on sign-in fields
- Voice dictation works in-keyboard with Full Access on
- No keyboard extension crashes or noticeable typing lag on space
