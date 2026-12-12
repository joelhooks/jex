# Run Astra dictation on your own server

I use Jex as a personal keyboard. This is the setup behind the optional
**Settings → Labs → Dictation → Astra dictation** switch. Build [Jex for
your own iPhone](../../README.md#full-installation-instructions-ios) first
with a shared App Group. You can skip the Gboard model entirely.

## What happens to a recording

1. Jex captures audio on the phone. By default it recognizes speech locally.
   Enabling Astra makes your [relay](relay.mjs) the first choice for short
   recordings, including keyboard auto-start, Shortcuts and the Action Button. The relay checks the phone’s Tailscale StableID and
   owner login on every request.
2. With **Astra dictation** on, Jex sends the finished samples and style
   over HTTPS on Tailscale after you stop. **Stream while speaking** is a
   separate opt-in that sends samples to the relay during capture. This
   lets the connection open and most of the upload finish while you talk.
   The relay can receive up to 30 seconds (60 with Work context) even if you cancel or keep talking
   past the limit. Ordinary streaming never calls the model on an incomplete
   upload.
3. By default, the relay checks the completed recording on Stop and sends
   it to the CLIProxyAPI Responses endpoint in a single request. Turning on
   **Transcribe during pauses** lets the relay start sending audio to OpenAI
   before Stop. It sends up to two early pieces and one remaining piece.
   Cancelling cannot recall earlier calls. **Audio leaves your network.**
   Each request to Astra includes a WAV built
   in memory, `service_tier: "priority"`, low reasoning effort and
   `store: false`. The provider decides which tier actually runs.
   Your proxy may keep recordings or transcripts in logs, temporary files,
   backups or quoted error messages.
   Check retention on your own proxy and with your provider.
4. Jex applies the usual local formatting and corrections. Plain mode uses
   pauses for punctuation. Verbatim asks for `[pause]` and `[laughs]`.
   If you lose connectivity, hit a limit or get an empty result, Jex runs
   its local speech engine. A failed request can still have sent audio.

The keyboard requires Full Access and a visible, ordinary text field at
start and stop. If iOS omits the field ID, the same keyboard must remain
visible with unchanged field traits. Once iOS supplies an ID it must match.
During a warm session, the keyboard confirms the job and field after
each batch of samples is read in the app. If confirmation stalls before
any upload, Jex can send one clip on a permitted stop. Once an upload has
started it cannot retry. Incognito, protected fields, recovery and clips
over the selected limit use local recognition. Jex sends no typed words,
local vocabulary or partial text. The optional [work profile](#work-context)
comes from the relay.

A keyboard tap that opens Jex can hand off a named field via a fresh,
single-use App Group permit. Only a stop in the foreground app or the
same field can send that recording. A URL alone cannot authorize an upload.

On iOS 26 and later, **Settings → Dictation → Live words → In bar** can
show a local preview when the keyboard records with a supported language
model installed. The preview comes from the phone. The final transcript
can differ.

## 1. Check the model route

Use your own CLIProxyAPI server with an HTTPS `.ts.net` address. Give the
relay a dedicated client credential limited to the audio model. Confirm
that your provider account can use audio input with the Responses API.
The relay expects the returned model ID to match the configured ID exactly.

On a trusted Mac you can test with synthesized speech before installing
anything on the phone. From the repository root, compile the [smoke
test](../scripts/check-astra-audio.swift). It runs offline checks with no
arguments. For the live test, pipe a short-lived proxy client key from
your secret manager into stdin and pass the base URL ending in `/v1`.
Replace the example hostname. The smoke test uses `gpt-6.3-astra`.

```sh
swiftc -parse-as-library ios/scripts/check-astra-audio.swift -o /tmp/check-astra-audio
/tmp/check-astra-audio
# Example using a password manager on the trusted Mac
op read 'op://Personal/Jex/proxy-client' | /tmp/check-astra-audio https://proxy.example.ts.net/v1
```

The live test checks that every synthesized word comes back in order.
For other audio models, check their request schema and returned model ID.
The exact audio envelope is in `transcribe()` in [relay.mjs](relay.mjs).

To check the phone’s upload protocol on a Mac before configuring a proxy,
run `node ios/relay/check-stream.mjs` with Node 24 and Xcode installed.
This compiles the same [Swift uploader](../HEXShared/AstraUpload.swift)
used by the app and talks to the relay handler on localhost. The client
waits for the receiver to acknowledge six synthetic blocks individually
before it can send the final bytes. It also sends a phrase followed by
quiet and waits for the relay to start a test transcriber **before** it
sends the last piece. The test checks sample order, style and the assembled
response. It uses no microphone, credentials, Tailscale or external services.

## 2. Set up the relay

My relay runs on a Linux machine with Tailscale, systemd and Node 24.22+.
It listens directly on the machine’s Tailscale IPv4 address. A reverse
proxy would hide the TCP peer that the relay checks. Keep it private.
Use a phone-only network grant where practical. My existing tailnet
already connects the phones, so the relay checks identity on every GET
and POST. Other devices with network access receive 403.

Run the offline tests from this directory. The relay has no npm dependencies.

```sh
node --test relay.test.mjs
tailscale ip -4
tailscale whois --json --proto=tcp PHONE_TAILSCALE_IP
```

Use `Node.StableID` from the phone lookup and `UserProfile.LoginName` for
its owner. For two phones with the same owner, use two comma-separated
StableIDs without spaces. Recheck these if you re-enroll a phone.

The [sample systemd unit](jex-dictation.service) uses a dedicated
`jexrelay` user and group. Create them as a system account with no login.
Copy `relay.mjs` into a root-owned `/opt/jex-relay/` directory. Install
Node at `/opt/jex-relay/node/bin/node` or update both Node paths in the
unit. Make the Tailscale CLI available in the unit's PATH. Verify the
service account can perform the same read-only whois lookup.

Create a private `/etc/jex-dictation/relay.env` on the server. Replace
the sample values. The relay does not need a provider API key.

```ini
JEX_HOST=100.64.0.1
JEX_PORT=8465
JEX_NODES=firstPhoneID
JEX_LOGIN=owner@example.org
JEX_MODEL=gpt-6.3-astra
JEX_PROXY=https://proxy.example.ts.net/v1/responses
JEX_ACCEPT_PROXY_LOGGING=yes
```

That last line matches my personal setup. It acknowledges existing proxy
logging and does not change what CLIProxyAPI records. If you require
log-free operation, omit that line. Only set `JEX_PROXY_PRIVACY_VERIFIED=yes`
after verifying that large, failed and cancelled requests leave no audio
or transcripts in files, including errors quoting input. Without either
setting the relay will refuse to start.

- Provision the relay hostname’s TLS certificate and private key at
  `/etc/jex-dictation/tls-cert` and `/etc/jex-dictation/tls-key`. Tailscale
  HTTPS certificates work here. Arrange renewal and restart the service
  when credentials change.
- Use systemd encrypted credentials for `proxy-client`. On the relay host,
  pipe the dedicated CLIProxyAPI client key from your secret manager to
  `systemd-creds encrypt --name=proxy-client - /etc/credstore.encrypted/jex-relay-proxy-client`.
  Keep the key out of source, command arguments and the iOS bundle.
- Install the unit in `/etc/systemd/system/`. Run `systemctl daemon-reload`
  and `systemctl enable --now jex-dictation.service` as the host administrator.
  Its preflight loads the configuration and TLS credentials without making
  an upstream call. Check `systemctl status jex-dictation.service`.

Visit `https://relay.example.ts.net:8465/v1/dictate` from an allowed phone
using your real hostname. Expect `{"ready":true}`. This checks network,
TLS and device identity without audio. It does not test model access.

## Work context

**Settings → Labs → Dictation → Work context** is optional and starts off.
It gives Astra a reference for names and terminology in ordinary clips,
streams and individual phrases. For example, a project called Windward
might sound like “wind word.” Give the name a short description so the
model can distinguish a request about the project from a sailing lesson.
The model should transcribe the question as spoken. It should never answer
it or insert a name simply because the name appears in the list.

The profile lives on your relay. Every opted-in model call includes it,
up to three times in phrase mode, even before Stop if you enabled
**Transcribe during pauses**. Review it as data you are willing to share
with your proxy and OpenAI. They may retain the contents. Keep credentials,
host addresses, client records, conversations, agent instructions and
private documents out of it. Never commit your profile or put it in the app.

### Set up a profile

Create a private file outside your checkout. For example, save this as
`$HOME/.config/jex/context.json` with mode `0600` on the relay host.

```json
{
  "speaker": "Lee",
  "work": "Lee makes audio tools for sailors and works with an assistant called Fenn.",
  "projects": [
    { "name": "Windward", "about": "Audio editor for the sailing podcast" }
  ],
  "fleet": ["Rosebud", "Cranberry"],
  "vocabulary": ["Fenn", "SwiftUI", "Xcode"]
}
```

All five fields are optional. Include at least one. Keep the UTF-8 JSON file
within 8,192 bytes. The limits are 80 characters for `speaker`, 400 for
`work`, 24 projects with a 48-character name and 160-character description,
40 fleet names and 100 vocabulary terms of up to 48 characters each.
Use short words or sentences. The validator rejects unknown fields,
empty lists, control characters, URLs, addresses, paths and many strings
that look like credentials. Review the facts yourself before installing.

Run these commands on the server with the sample account and install paths.
The check reads standard input without loading service credentials, making
a network request or printing the profile. Validate the staged copy before
replacing the active file.

```sh
set -eu
dir=/etc/jex-dictation-context
sudo install -d -o root -g jexrelay -m 0750 "$dir"
sudo install -o root -g jexrelay -m 0640 "$HOME/.config/jex/context.json" "$dir/context.next"
sudo -u jexrelay sh -c '/opt/jex-relay/node/bin/node /opt/jex-relay/relay.mjs check-context < /etc/jex-dictation-context/context.next'
sudo mv -f "$dir/context.next" "$dir/context.json"
```

Update the descriptions when your projects change and repeat the install.
The relay reads one snapshot per authorized recording. All of its phrases
use that version. No restart is needed. The relay never scans repositories
or user directories. To roll back, reinstall a previous private copy.
To stop adding hints, switch off Work context on the phone or move the
file out of the directory. An unavailable profile leaves ordinary speech
recognition working. It cannot retract information already sent.

### Try it and check the result

Enable Astra first, then Work context. Jex checks the profile without
sending audio. Dictate a sentence containing a project name, then a
similar-sounding everyday word. Look for **Work context used** under
**Labs → Astra diagnostics** on the resulting Astra attempts. This means
the relay supplied the profile. A substitution can still be wrong.
The relay records only a boolean for profile availability. Neither the
profile nor the destination hint appears in diagnostics.

iOS exposes limited keyboard traits. A search field, Send key or social
keyboard can suggest a search, message or post. Other fields, shortcuts
and recordings started in Jex use the general profile. Jex sends no host
app name, document identifier, clipboard or surrounding text. It never
gets a live copy of the conversation.

### Protocol and limits

A bodyless GET with `X-Jex-Context: work-v1` must return `ready: true` and
`context: true` for setup. Combine it with either stream version if needed.
Use the same context header on the audio POST, optionally with a single
`X-Jex-Destination` of `message`, `search` or `post`. No other text is accepted
as a hint. On success the extra boolean `context` reports whether the
profile was supplied. Missing or invalid profiles give `context: false`.
A previously enabled phone can still transcribe in this case.

The standard limits apply without the header. With `work-v1` the
limit is 60 seconds of audio (1,920,000 bytes), plus the usual 33 bytes for
a streamed stop. The relay allows 25 seconds for a complete clip request,
or a 65-second upload followed by up to 20 seconds of inference. The phone
sets a 28-second or 90-second total deadline respectively. The server's
HTTP request ceiling is 65 seconds. The handler still enforces the shorter
deadlines on standard requests. The five-second idle limit, identity and
rate checks, maximum of three calls, and requirement for a deliberate stop
stay the same. Incognito and protected fields always stay local.

## 3. Build and try the Lab

From the repo root on your Mac, create the ignored configuration file.
Replace the URL with the one you just checked. Use a new file for this step.

```sh
plist=ios/HEXShared/JexDictationRelay.plist
plutil -create xml1 "$plist"
plutil -insert Endpoint -string 'https://relay.example.ts.net:8465/v1/dictate' "$plist"
git check-ignore "$plist"
cd ios
xcodegen generate
open HEXMobile.xcodeproj
```

Build the HEXMobile scheme for your iPhone. XcodeGen includes the plist in
both the app and keyboard. It contains only the endpoint. The Lab stays
hidden if the file is missing or the endpoint is invalid.

1. Keep Tailscale connected. Turn on **Settings → Labs → Dictation →
   Astra dictation** in Jex and confirm. The switch stays off if the
   phone cannot complete a fresh readiness check.
2. Tap the mic or use auto-start in a normal text field. Look for a cloud
   outline. Tap Done. A cloud with a checkmark beside **Undo dictation**
   or in the dictation bar means Astra supplied the transcript. The icon
   stays for four seconds. Tap it for details. Try Verbatim with a pause.
   Usage carries
   `X-Cliproxy-Agent: name=jex/dictation,row=dictation,role=relay`.
3. Turn on **Stream while speaking** below Astra in Labs and confirm. Jex
   checks that the relay supports streaming. Older relays still support
   dictating after stop. With an updated relay, speak for several seconds
   and watch for a cloud with an up arrow. Try cancelling mid-recording and check
   that no model call was made.
4. Optionally enable **Transcribe during pauses**. Confirm that you accept
   sending speech to OpenAI during capture, including phrases you may later
   cancel. Say a sentence, leave a clear pause and say a second sentence.
   Look for a filled cloud with an up arrow. Check **Astra diagnostics** for
   how many requests started before Stop. Speaking without a pause may
   produce one call after Stop. A failed part falls back to the complete
   recording on the phone.
5. Enable Incognito and expect a phone icon and no diagnostic report.
   Turn Incognito off, disconnect Tailscale and repeat. A slashed cloud
   means local recognition took over after a failed remote attempt.
   Turning off streaming also turns off phrase transcription. Turning off
   Astra clears both choices, Work context and local reports. Removing the plist and
   regenerating the project hides the switches in your next build.

### Check an attempt

**Settings → Labs → Astra diagnostics → Check relay** tests your device's
access with a GET. It sends no audio and consumes no inference quota.
Only a completed dictation with a checked cloud confirms model access.

Each eligible attempt gets a new random number. The phone keeps the last
20 reports, including connection failures, so you can check what happened
even when the relay heard nothing. To compare one against the relay, run
this on the server and look for the same number in `metadata.attempt`.

```sh
journalctl -u jex-dictation.service --since "15 min ago" -o cat | grep '^jex.dictation '
```

- `jex.dictation.relay` shows the HTTP outcome, identity check, upload and
  upstream times. A streamed upload overlaps the recording.
- `jex.dictation.phone` shows the build, how recording started, whether iOS
  supplied a field ID, upload mode, HTTP status, final engine or reason for
  fallback and whether a result was produced. `audioMs` is clip length.
  `decisionMs` and `resultMs` measure from stop to the engine decision and
  to the final text respectively. HTTP 0 means there was no known response.

The phone sends a best-effort JSON report to `POST /v1/dictate/metrics` on
the same private relay. The relay checks phone and owner, rejects unknown
fields and free-form strings, limits reports to 512 bytes and 12 per
minute, and uses a separate slot. A report never invokes the model. The
journal receives at most 48 events per minute and uses the host's retention.
Clearing the phone leaves the server journal alone. No report contains
audio, text, field IDs, network or device identifiers, or app names.
A disconnected phone may have only a local record. Previously received
uploads, including cancelled streams, can still have a relay timing event.

## 4. Implement another client

The relay listens on `/v1/dictate`. All modes send
`Content-Type: application/octet-stream` over HTTPS. The audio is 16 kHz
mono signed PCM16, little-endian, with no WAV header. Send 9,600 to
960,000 audio bytes in whole samples by default (0.3 to 30 seconds). A successful
response is HTTP 200 with a nonempty `text` field. Treat other responses as a
local fallback. The reference server accepts only its configured phones.
Building another client doesn't give it access to that server.

**After stop** send a POST with `Content-Length`, `X-Jex-Style: plain` or
`X-Jex-Style: verbatim`, and the entire audio body. The relay gives this
request 10 seconds in total by default. The [iOS client](../HEXShared/AstraDictation.swift)
caps it at 12 seconds.

**While recording** first check the relay with an empty GET carrying
`X-Jex-Stream: pcm16-v1`. Expect `{"ready":true,"streaming":true}`.
A response with only `ready` means the original mode is available.
The app checks once when enabling the switch. No polling is needed.

1. Start one HTTP/1.1 chunked POST with `X-Jex-Stream: pcm16-v1`.
   Omit `Content-Length` and `X-Jex-Style`. Send samples as they become
   available. HTTP chunk boundaries can fall anywhere.
2. On a deliberate stop, finish the local file and send any remaining
   samples. Append **one byte** for the final style (0 for plain or 1 for
   verbatim), then **32 raw bytes** of SHA-256 over the finalized PCM
   and that style byte. End the body. The digest lets the relay check
   that it received the same recording the phone finalized.
3. To cancel before stop, close the upload without the trailer. The
   relay discards the samples. After the complete trailer and body have
   arrived, the recording may already have gone to the provider.

With Work context off, the relay buffers up to 960,000 audio bytes and 33 trailer bytes in memory.
It cuts off a stalled upload after five idle seconds or 35 seconds total,
then allows 10 seconds for inference. The phone caps the streaming request
at 47 seconds. All modes share one slot and six starts per rolling minute,
including cancelled uploads. Jex never retries a failed upload. For a very
short clip that finishes before any upload has started, Jex can still send
one whole recording after stop.

### Transcribe during pauses

This third, separate opt-in lets Astra start **before Stop**. Existing iOS
settings and ordinary streaming requests never select it. An early phrase
can already have reached OpenAI and the proxy even if you later cancel,
change focus or style, exceed the recording limit or lose the connection.
The proxy may retain that audio or text. Aborting stops outstanding work
and discards partial results. It cannot recall earlier requests.

1. Ask for `X-Jex-Stream: pcm16-phrases-v1` on a bodyless GET. Require
   `{"ready":true,"streaming":true,"phrases":true}` before enabling.
2. Send one chunked POST with the same version header, plus
   `X-Jex-Style: plain` or `verbatim`. The PCM and stop trailer are the
   same as `pcm16-v1`. The initial style must match the final style.
3. The relay examines 20 ms frames for speech followed by quiet. It waits
   for a 600 ms pause in short pieces, 440 ms from four seconds and
   320 ms from seven seconds. It leaves quiet on both sides of each
   cut. Packet boundaries never determine where words are split.
4. Up to two early calls run one at a time. After a valid stop the
   remaining speech can run alongside the last pending call. If only
   quiet remains, the relay can use work already done. With no clear
   pause, Astra gets one recording after stop. Every call uses the
   same model, prompt for the chosen style and priority tier. The standard timeout is 10 s.
   The standard limits are one recording slot, six starts per minute,
   30 s audio cap, 5 s idle limit and 35 s upload deadline.
5. One successful response contains the assembled `text` and a `phrases`
   object. Its integer fields also appear on the relay event. `calls`
   counts model requests, `early` counts those started before stop and
   `overlapMs` measures time those requests ran during upload. The relay
   reports the remaining wait in `upstreamMs`. A failed piece fails the
   whole request. Jex then uses the original recording locally.

Each piece is transcribed independently with the same optional work profile. Punctuation can differ across a pause,
and a quiet speaker or background noise can affect pause detection.
Words spoken right up to Stop still need a model call. Count up to three
requests per recording against your provider allowance.
