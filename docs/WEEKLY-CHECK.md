# Weekly diagnostics check

Homecell keeps a small, local problem log on the Android phone (`phone`) and iPhone (`client`). Each app uploads it to the relay once per 24 hours, even when there are no new problems, so the report can distinguish a quiet device from one that has stopped checking in. An upload contains entries changed since the last successful upload. If upload fails, entries stay on the device; it records one deduplicated `diag.upload_failed` warning and retries at the next opportunity.

Uploads always go to the relay saved when the room was created. Switching on **Iran relay (test)** does not redirect diagnostics. The relay authenticates an upload with that role's room secret and the weekly reader with the enrollment token. It keeps at most 30 uploads per role and removes uploads older than 35 days.

## What's logged

Each problem entry contains the last occurrence time (`t`), first occurrence (`first`), severity (`sev`), code, a short scrubbed message (`msg`, at most 200 characters), and occurrence count (`n`). Repeated entries with the same code and message are combined when their first occurrence is within the last hour.

| Code | Meaning |
| --- | --- |
| `crash` | The app crashed. |
| `hang` | The app stopped responding. |
| `exit.anr` | Android reported an application-not-responding exit. |
| `exit.native_crash` | Android reported a native crash exit. |
| `exit.lowmem` | Android reported that the process exited under memory pressure. |
| `relay.connect_failed` | The app could not establish its relay connection. |
| `relay.auth` | The relay rejected authentication. |
| `relay.stall` | Relay traffic stopped making progress. |
| `turn.fetch_failed` | Fetching WebRTC TURN credentials failed. |
| `call.failed` | A call could not be established. |
| `call.dropped` | A call ended unexpectedly. |
| `call.audio_fallback` | Call audio switched to a fallback route or method. |
| `call.audio_poor` | At call end, filled-in audio or gaps exceeded 3%, or the worst gap exceeded 400 ms. The message includes the route and audio measurements. |
| `push.failed` | A push notification could not be sent or handled. |
| `sms.send_failed` | Sending an SMS failed. |
| `audio.helper_down` | The Android call-audio helper was unavailable. |
| `diag.upload_failed` | Uploading diagnostics failed. |

New codes should use the `area.what` form and be added to this table.

## What's never logged

Problem entries must not contain phone numbers, names, contact information, message text, room IDs, or secrets. Before recording an entry, each app replaces every run of five or more digits (allowing spaces, dashes, or `+` within a number) with `#`, then truncates the message to 200 characters. The relay never decrypts call or message traffic. Its diagnostic log line contains only the event, role, and number of entries—never diagnostic contents, room secrets, or upload tokens.

## Run the weekly check

Create `~/.config/homecell/weekly.env` with the relay URL and room ID. The enrollment token itself stays in a separate file; by default the script reads `~/.config/tether-relay/enroll_token`.

```sh
mkdir -p ~/.config/homecell
cat > ~/.config/homecell/weekly.env <<'EOF'
RELAY_URL=https://relay.example.test
ROOM=replace-with-your-22-character-room-id
# Optional; this is the default path.
ENROLL_TOKEN_FILE=~/.config/tether-relay/enroll_token
EOF
python3 tools/weekly-check.py
```

For a self-signed certificate on an IP-address relay, pin the leaf certificate's DER SHA-256 digest in unpadded base64url form:

```text
RELAY_URL=https://203.0.113.10#sha256=<base64url-sha256>
```

The script checks the certificate pin before sending the request and refuses a mismatch. A pinned URL must use HTTPS and an IP address. Normal HTTPS URLs use the system trust store.

Options:

```text
--relay URL   Override RELAY_URL
--room ID     Override ROOM
--days N      Report window in days (default: 7)
--json        Print the report as JSON
--write       Save Markdown to reports/weekly-<local-date>.md
```

The report window applies to problems' last-occurrence time. The device table shows app versions seen in that window and each role's most recent upload. **WARNING** is shown when a device has not uploaded in more than two days, including when it has never uploaded. Problems are grouped by code, errors first and then by descending total `n`; each group shows first/last seen in local time and up to three distinct sample messages.

Exit status is `0` with no errors, `1` when the report contains errors, and `2` when config, TLS, or fetching fails. A stale-device warning alone does not change the exit status to `1`.

## The repair loop

Run the check weekly, fix the highest-impact problems, then add a user-facing note under `## Unreleased` in `CHANGELOG.md`. When the release is ready, use `tools/release.sh <version>`; see [RELEASING.md](RELEASING.md) for the release process.
