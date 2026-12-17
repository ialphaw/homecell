# Self-hosted Homecell relay

This guide is for Homecell users whose Cloudflare relay domain is filtered or unreachable from their network (for example, in Iran). It installs the Node relay and coturn on an Ubuntu 24.04 VM with a public IPv4 address. A 1 vCPU / 1 GB VM has been enough for this relay.

The VM runs:

- The Homecell relay over HTTPS on TCP 443, using a self-signed ECDSA certificate. The apps trust its exact certificate through the URL's `sha256` pin.
- coturn for WebRTC audio on TCP/UDP 3478, with UDP relay ports 49152–65535.

## Install

1. On the Mac, build the standalone Node bundle:

   ```sh
   cd relay
   npm install
   npm run build:node
   ```

   The output is `relay/dist/relay-node.mjs`; it needs Node 22 on the VM but does not need `node_modules` there.

2. Copy the bundle, installer, and its two templates to the VM. Create the remote directory first:

   ```sh
   ssh <VM_USER>@<VM_IP> 'mkdir -p /tmp/homecell-relay'
   scp relay/dist/relay-node.mjs relay/selfhost/setup.sh \
     relay/selfhost/homecell-relay.service relay/selfhost/turnserver.conf \
     <VM_USER>@<VM_IP>:/tmp/homecell-relay/
   ```

3. On the VM, run the installer as root. It accepts a public IPv4 address with `--ip`; otherwise it checks the default route and then public-IP echo services. The installer generates an enrollment token on the first run and prints it once—save it securely.

   ```sh
   sudo bash /tmp/homecell-relay/setup.sh \
     --bundle /tmp/homecell-relay/relay-node.mjs
   ```

   To supply your own enrollment token, add `--enroll-token '<TOKEN>'`. To preview actions without changing the VM, add `--dry-run` (and optionally `--ip <VM_IP>`). The installer preserves an existing TURN secret and certificate when re-run. To install a newer bundle, copy it over and run the same command again; the relay restarts when systemd is available. `--no-start` installs the configuration without enabling or starting services, for example in a container.

   The script installs Node 22 from nodejs.org and verifies the archive against the official `SHASUMS256.txt`; it installs coturn with apt. If ufw is already active, it allows the ports listed above. Also allow them in the VM provider's firewall/security group.

4. The installer prints an app URL of the form:

   ```text
   https://<VM_IP>#sha256=<CERT_PIN>
   ```

   The pin is unpadded base64url SHA-256 of the certificate DER. Both apps must be built with this exact self-hosted URL and pin for their **Iran relay (test)** switch to reach this VM; the switch does not discover an arbitrary host. They are kept out of the repository, in the same git-ignored files as your other local settings:

   - Android, `android/local.properties`: `homecell.testRelayUrl=https://<ip>#sha256=<pin>`
   - iPhone, `ios/Config/Local.xcconfig`: `HOMECELL_TEST_RELAY_HOST = <ip>` and `HOMECELL_TEST_RELAY_PIN = <pin>`

   Rebuild and reinstall both apps afterwards. Without these values the apps don't offer the switch.

## Add an existing room

The existing paired room can be registered on the self-hosted relay without pairing again. The simpler option is in the Android app: open **Relay**, enter the installer's enrollment token, enable **Iran relay (test)**, and enable the same switch on the iPhone. The Android app registers the existing room on the test relay before switching; without the token, that room must already have been registered there. Keep the token secret.

Alternatively, from a Mac, verify the VM certificate pin before making the request. Calculate the pin from the presented certificate and compare it character-for-character with `<CERT_PIN>` printed by the installer:

```sh
VM_IP='<VM_IP>'
openssl s_client -connect "$VM_IP:443" -servername "$VM_IP" </dev/null 2>/dev/null \
  | openssl x509 -outform der \
  | openssl dgst -sha256 -binary \
  | base64 | tr '+/' '-_' | tr -d '=\n'
```

Only after it matches, POST the existing room ID and the SHA-256 hex hashes of its phone and client secrets. `curl -k` is used because the certificate is self-signed; do not skip the pin comparison.

```sh
curl -k -sS -X POST "https://$VM_IP/v1/rooms" \
  -H 'Authorization: Bearer <ENROLL_TOKEN>' \
  -H 'Content-Type: application/json' \
  --data '{"room":"<ROOM_ID>","phoneHash":"<PHONE_SECRET_SHA256_HEX>","clientHash":"<CLIENT_SECRET_SHA256_HEX>"}'
```

Use the existing room's 22-character ID and lowercase 64-character SHA-256 hex hashes. Do not send the phone or client secrets themselves. To calculate each hash locally without adding a newline:

```sh
printf %s '<PHONE_SECRET>' | shasum -a 256 | awk '{print $1}'
printf %s '<CLIENT_SECRET>' | shasum -a 256 | awk '{print $1}'
```

## App switches

- **Iran relay (test)** moves the already-paired room's relay connection to the configured self-hosted relay; enable it on both phones. It does not create a new room or change the pairing.
- **Audio through Iran relay (test)** forces call audio through this relay's coturn TURN server rather than trying the direct WebRTC audio path. Enable it on both phones; it takes effect on the next call. Leave it off to allow direct WebRTC audio where available.

## Updating and operations

To update the relay code, rebuild `relay/dist/relay-node.mjs` on the Mac, copy the new bundle to the VM, and rerun `setup.sh --bundle /path/to/relay-node.mjs`. The installer retains the enrollment token, TURN secret, and TLS certificate, updates the bundle/configuration, and restarts the services when systemd is running. Keeping the certificate also keeps the app pin stable.

Useful logs and checks:

```sh
sudo journalctl -u homecell-relay -f
sudo journalctl -u coturn -f
curl -k -i "https://<VM_IP>/v1/rooms"
```

`GET /v1/rooms` intentionally returns HTTP 405 with a small JSON error; that proves the request reached the Node relay. Verify the TLS pin before relying on `curl -k`. The installer runs this protocol-level check locally after starting the service.

## Troubleshooting

- **Connection or pin failure in an app:** confirm both app builds contain the installer's exact `https://<VM_IP>#sha256=<CERT_PIN>` URL. Replacing the certificate changes the pin; rebuild the apps with the new one.
- **A port probe from the Mac disagrees with the app:** a VPN on the Mac can route probes differently or make them misleading. Check the real HTTPS protocol request above from the same network as the phone, with the VPN state noted, rather than relying only on a generic TCP port probe.
- **The relay answers but calls have no audio:** check coturn's journal, the `Audio through Iran relay (test)` switch on both phones, UDP/TCP 3478, UDP 49152–65535, and the VM provider firewall. TURN needs those relay UDP ports as well as 3478.
- **Service not running:** check `systemctl status homecell-relay coturn`, `journalctl -u homecell-relay`, and `journalctl -u coturn`. In a container without systemd, the installer writes files but intentionally skips service startup; use a systemd-enabled Ubuntu VM for normal operation.
