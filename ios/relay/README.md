# Run Astra dictation on your own server

I use Jex as a personal keyboard. This is the setup behind the optional
**Settings → Labs → Dictation → Astra dictation** switch. Build [Jex for
your own iPhone](../../README.md#full-installation-instructions-ios) first
with a shared App Group. You can skip the Gboard model entirely.

## What happens to a recording

1. Jex captures audio on the phone. Local speech recognition handles live
   previews. Only a short recording you manually start and stop is eligible.
2. With the Lab on, Jex sends the finished samples and a style choice over
   HTTPS on Tailscale. The [relay](relay.mjs) checks the phone's Tailscale
   StableID and owner login, then wraps the samples in a WAV in memory.
3. The relay calls your CLIProxyAPI Responses endpoint with audio input.
   My setup uses OpenAI’s GPT-6.3 Astra. **Audio leaves your network.**
   The relay requests `store: false`. Your proxy may keep recordings or
   transcripts in logs, temporary files, backups or quoted error messages.
   Check retention on your own proxy and with your provider.
4. Jex applies the usual local formatting and corrections. Plain mode uses
   pauses for punctuation. Verbatim asks for `[pause]` and `[laughs]`.
   If you lose connectivity, hit a limit or get an empty result, Jex runs
   its local speech engine. A failed request can still have sent audio.

The keyboard requires Full Access and the same identified field at start
and stop. Incognito, sensitive fields, automatic starts, cold handoffs,
shortcuts, recovery and recordings over 30 seconds use local recognition.
Jex sends no keyboard context, vocabulary or partial audio to this relay.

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
2. Dictate a short test phrase and tap Done. Check usage for
   `X-Cliproxy-Agent: name=jex/dictation,row=dictation,role=relay`. Try Verbatim with a pause.
3. Disconnect Tailscale and repeat. You should still get local text.
   Turn off the Lab to keep future dictations on-device. Removing the
   plist and regenerating the project hides it in your next build.

The wire format is a POST to `/v1/dictate` with Content-Length,
`application/octet-stream`, `X-Jex-Style: plain` or `verbatim`, and 16 kHz
mono PCM16 little-endian audio (9,600–960,000 bytes). The response is
`{"text":"…"}`. The relay allows one outstanding request and six starts
per rolling minute, with a 10-second deadline and no retry. The
[iOS client](../HEXShared/AstraDictation.swift) caps the request at 12 seconds.
