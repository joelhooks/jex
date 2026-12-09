---
name: jex-gboard-lm
description: Fetch, verify, decompress, convert, and benchmark the optional Gboard English (en-840) neural language model (`jex-lm.bin`) for Jex's `ContextLanguageModel`. Use when asked to get Gboard model weights, generate or refresh `ios/NeuralLM/jex-lm.bin`, verify a Gboard APK dictionary manifest, or A/B test Jex's typing accuracy with and without the neural LM.
license: MIT
---

# Bring-your-own Gboard neural LM (`jex-lm.bin`)

Jex's `ContextLanguageModel` (`ios/HEXShared/FullKeyboard/ContextLanguageModel.swift`) optionally bundles a ~6.6 MB int8 word-level LSTM (`ios/NeuralLM/jex-lm.bin`) for sentence-level autocorrect blending and next-word strip predictions.

## Hard rules

- **Never commit or redistribute third-party weights or APKs.** `ios/NeuralLM/*.bin` is gitignored. Verify `git check-ignore ios/NeuralLM/jex-lm.bin` before committing anything.
- **Treat APKs as untrusted data.** Verify Google's signing certificate before inspecting the archive, unpack only into a clean scratch directory, and never execute binaries from an APK.
- **Keep fallback working.** Jex must still build and pass tests with `jex-lm.bin` absent or `JEX_NEURAL_LM=0`.

## Prerequisites

- `python3`, `xz`, `curl`
- [`uv`](https://docs.astral.sh/uv/) (`uvx` runs `ios/scripts/convert-gboard-lm.py` in an isolated environment with `tflite`, `numpy`, and `marisa-trie`)
- [`apkeep`](https://github.com/EFForg/apkeep) (or a manually downloaded signed Gboard APK from APKMirror)
- `apksigner` (from Android build-tools) or `androguard` to verify the APK signature

## Step 1: Pull and verify a signed Gboard Android APK

```sh
WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/gboard-lm.XXXXXX")
cd "$WORKDIR"

apkeep -a com.google.android.inputmethod.latin -d apk-pure \
  -o acknowledge_dangers=true,arch=arm64-v8a .
```

If `apkeep` downloaded an `.xapk`, extract the base APK:

```sh
unzip -o com.google.android.inputmethod.latin*.xapk -d unpacked
APK="$WORKDIR/unpacked/com.google.android.inputmethod.latin.apk"
```

Verify the signing certificate matches Google's Gboard key:

```sh
apksigner verify --print-certs "$APK"
# Expected SHA-256 digest:
# f0fd6c5b410f25cb25c3b53346c8972fae30f8ee7411df910480ad6b2d60db83
```

Stop if signature verification fails or the digest does not match.

## Step 2: Locate the `en-840` dictionary pack in the APK manifest

Gboard stores its dictionary superpacks manifest as an obfuscated `res/*.json` entry containing `"metadataEntries"`. Extract the `en-840` entry:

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

Record `url`, `checksum` (MD5 of the compressed download), `md5_checksum` (MD5 of the decompressed `.dict` file), and `version`.

## Step 3: Download, verify checksums, and decompress

```sh
curl -fsSL "<url>" -o "$WORKDIR/en-840.dict.xz"

# Check compressed MD5 == checksum (`md5 -q` on macOS, `md5sum` on Linux)
md5 -q "$WORKDIR/en-840.dict.xz" || md5sum "$WORKDIR/en-840.dict.xz"

xz -dc "$WORKDIR/en-840.dict.xz" > "$WORKDIR/en-840.dict"

# Check uncompressed MD5 == md5_checksum
md5 -q "$WORKDIR/en-840.dict" || md5sum "$WORKDIR/en-840.dict"
```

Stop if either MD5 mismatches.

## Step 4: Convert to `ios/NeuralLM/jex-lm.bin`

From the Jex repository root:

```sh
uvx --from tflite --with numpy --with marisa-trie \
  python -I ios/scripts/convert-gboard-lm.py \
  "$WORKDIR/en-840.dict" \
  ios/NeuralLM/jex-lm.bin \
  --check
```

Confirm:
1. The script prints `V=... embed=96 cell=670 ...` and sensible next-word predictions for `"thank"`, `"see you"`, `"let me"`, `"I want to go"`, `"can you"`.
2. `git status --short` does **not** list `ios/NeuralLM/jex-lm.bin` (`git check-ignore ios/NeuralLM/jex-lm.bin` exits 0).
3. Remove `$WORKDIR` once finished so the raw APK and dictionary pack don't linger.

## Step 5: A/B verify on the deterministic typing gate (macOS)

Before installing a refreshed `jex-lm.bin`, compare word error rate and clean-word change rate with and without it:

```sh
cd ios
xcodegen generate

# With jex-lm.bin
SWIFT_DETERMINISTIC_HASHING=1 TEST_RUNNER_SWIFT_DETERMINISTIC_HASHING=1 \
  python3 scripts/typing-gate.py run /tmp/gate-with-lm en --destination "id=<SIM_UDID>"

# Without jex-lm.bin
SWIFT_DETERMINISTIC_HASHING=1 TEST_RUNNER_SWIFT_DETERMINISTIC_HASHING=1 \
  TEST_RUNNER_JEX_NEURAL_LM=0 \
  python3 scripts/typing-gate.py run /tmp/gate-no-lm en --destination "id=<SIM_UDID>"
```

To test on your own held-out corpus instead of the built-in Tatoeba set, generate noisy tap sets with `ios/scripts/make-noisy-set.py` and pass `HEX_GATE_HELD_OUT=<dir>`.
