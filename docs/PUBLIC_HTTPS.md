# Optional paid public HTTPS gateway

Use this optional VPS and Caddy gateway if you need a dedicated HTTPS endpoint. The [private network guide](OPERATIONS.md#iphone-and-remote-access) and [CloudFront gateway](../deploy/cloudfront-free/README.md) describe two other options.

The instructions use `video.example.org` as a placeholder. Replace it with your own dedicated hostname throughout, including in a private copy of the [Caddyfile](../deploy/public-gateway/Caddyfile). Keep the checked-in template free of deployment details. Review hosting and bandwidth costs before provisioning a VM.

## Architecture and isolation

```text
iPhone → HTTPS video.example.org:443 → dedicated Linux VM / Caddy
       → VM 127.0.0.1:18765 → encrypted SSH reverse tunnel initiated by the Mac
       → Mac 127.0.0.1:8765 → existing HikaTube Docker backend and private storage
```

Use a small, separate Ubuntu 24.04 LTS or Debian 12+ VM with a stable public IPv4 address, supported OpenSSH, and Caddy 2. It stores only its own TLS certificate/key, SSH authorization, and system state; prepared media, provider secrets, and the database stay on the Mac. The gateway terminates TLS and can observe request contents, so it is part of HikaTube's trusted infrastructure. Do not reuse another application's web server, deployment role, certificate private key, application secrets, data directory, or routes.

Use only the new DNS record `video.example.org`. Leave the domain apex, `www`, nameservers, existing records, and application unchanged. The hostname and public certificate are discoverable. This provides normal HTTPS access from cellular/Wi-Fi without a phone VPN; every private API still requires HikaTube's existing bearer token, and playback uses expiring signed URLs. Health/readiness endpoints disclose basic availability. Caddy is not an additional authentication layer.

## Approve and prepare the VM

Choose the provider, region, VM price, IPv4/IP reservation cost, traffic allowance, backup policy, and monthly budget with the owner. This kit is provider-independent and does not assume or call an AWS account. Video traffic can exceed a small VM's included transfer; monitor usage after launch. Use a fixed IP so restarts do not require DNS or app changes.

At the provider firewall and VM firewall, allow TCP **80 and 443** publicly for Caddy's certificate challenges and HTTPS. Allow TCP **22** only from the Mac's current egress IP and an owner-controlled administration IP where practical. A changing Mac IP requires updating that narrow rule. Do not open 18765, 8765, 8000, or Caddy's administration port 2019. No inbound connection or router port forwarding to the Mac is needed. Outbound SSH to the VM and outbound HTTPS/DNS must work.

Use a dedicated administrative SSH key and retain console access. Install security updates, OpenSSH server, and Caddy through the OS/provider's supported package process; consult [Caddy's official installation instructions](https://caddyserver.com/docs/install). Use automatic security updates and a supported OS. Do not copy the Mac's `.env` to the VM.

## Create the restricted tunnel identity

After approval, create a new key on the Mac solely for this tunnel. It is separate from the VM administrator key and HikaTube's API token. An unattended LaunchAgent requires a protected key readable without an interactive password; keep the Mac protected with FileVault and normal account security.

```sh
install -d -m 700 "$HOME/.ssh/hikatube-gateway"
ssh-keygen -t ed25519 -N '' -C hikatube-tunnel -f "$HOME/.ssh/hikatube-gateway/id_ed25519"
python3 deploy/public-gateway/render-authorized-key.py "$HOME/.ssh/hikatube-gateway/id_ed25519.pub" > /tmp/hikatube-authorized-key
```

If that directory or key already exists, inspect and reuse the intended dedicated key instead of overwriting it. Transfer **only the rendered public-key entry** to the gateway using the admin connection. Never transfer the private key or backend token.

On the dedicated VM, create a forwarding-only system user with no interactive login shell, then a root-controlled key directory:

```sh
sudo adduser --system --group --home /var/lib/hikatube-tunnel --shell /usr/sbin/nologin hikatube-tunnel
sudo install -d -o root -g root -m 755 /etc/ssh/hikatube-tunnel
sudo install -o root -g root -m 600 /tmp/hikatube-authorized-key /etc/ssh/hikatube-tunnel/authorized_keys
sudo install -o root -g root -m 644 sshd-hikatube-tunnel.conf /etc/ssh/sshd_config.hikatube-tunnel
```

The commands assume the reviewed template and rendered public key have been transferred to the VM. Confirm `/usr/sbin/nologin` exists. Keep Ubuntu/Debian's normal PAM account handling; do not weaken authentication or enable password login if the account setup differs. Check effective configuration and authentication logs instead.

Review the existing SSH configuration and any `AllowUsers`, `AllowGroups`, `DenyUsers`, forwarding, or authentication rules. Retain the global default `PermitUserEnvironment no` (this directive cannot be placed inside a `Match` block). Add exactly one line at the **end** of `/etc/ssh/sshd_config`, after global directives:

```text
Include /etc/ssh/sshd_config.hikatube-tunnel
```

The template uses a `Match User` block; placing it in an early global drop-in directory can make later global directives invalid. Do not replace the existing SSH configuration. Keep the current administrator session open and validate before reload:

```sh
sudo sshd -t
sudo sshd -T -C user=hikatube-tunnel,host=gateway,addr=192.0.2.10
```

Substitute the Mac's actual egress address for the documentation address when checking any address-dependent rules. Confirm the effective tunnel account has `allowtcpforwarding remote`, `permitlisten 127.0.0.1:18765`, `permitopen none`, `gatewayports no`, `maxsessions 0`, and password/TTY/agent/X11/stream-local forwarding disabled. Separately check the real administrator's effective settings and verify they remain usable. Reload the OS SSH service only after syntax/effective checks pass (`sudo systemctl reload ssh` on standard Ubuntu/Debian), then open a fresh administrator connection before closing the original.

The restrictions are complementary: the public key permits only the one remote listen address; server settings allow remote TCP forwarding only and reject command/subsystem sessions. See [OpenSSH server configuration](https://man.openbsd.org/sshd_config) and [authorized_keys options](https://man.openbsd.org/sshd). OpenSSH cannot restrict the Mac-side destination of a reverse forward, so possession of this key permits supplying data to this one gateway port. Keep the key exclusive to this Mac and revoke it if exposed.

## Pin the VM host key and render the Mac service

Obtain the gateway's Ed25519 SSH **host-key fingerprint** through the provider console or another independently authenticated administrator channel. `ssh-keyscan` alone does not authenticate a host. Compare the scanned fingerprint with that independent value before trusting it:

```sh
ssh-keyscan -t ed25519 GATEWAY_IP > /tmp/hikatube-gateway-scanned-host-key
ssh-keygen -lf /tmp/hikatube-gateway-scanned-host-key
```

After the fingerprints match, install the scanned public host-key record at `$HOME/.ssh/hikatube-gateway/known_hosts` with mode 600. Use the same IP/hostname consistently; a nonstandard SSH port needs the corresponding `[host]:port` known-hosts entry. Never disable strict host-key checking to get past a failure.

Render locally, replacing `GATEWAY_IP` with the approved stable IP and using the actual absolute key paths:

```sh
python3 deploy/public-gateway/render-mac-launchd.py \
  --gateway-host GATEWAY_IP \
  --identity-file "$HOME/.ssh/hikatube-gateway/id_ed25519" \
  --known-hosts-file "$HOME/.ssh/hikatube-gateway/known_hosts" \
  --output /tmp/app.hikatube.public-gateway-tunnel.plist
plutil -lint /tmp/app.hikatube.public-gateway-tunnel.plist
```

The renderer refuses to overwrite its output and does not create credentials, install a service, or connect to anything. Review the generated plist. It runs system SSH with no user SSH config, agent, command, terminal, password prompt, or connection multiplexing, pins the host key, and requests exactly `-R 127.0.0.1:18765:127.0.0.1:8765`. SSH keepalives detect a broken connection; launchd retries after exit with a 15-second throttle. No backend token appears in the plist or command arguments. SSH output is discarded to avoid an unbounded reconnect log; inspect `launchctl print` for status and run the reviewed SSH argument list interactively for connection diagnostics when necessary.

After approval, install and load **only this new label**:

```sh
install -d -m 700 "$HOME/Library/LaunchAgents"
install -m 600 /tmp/app.hikatube.public-gateway-tunnel.plist "$HOME/Library/LaunchAgents/app.hikatube.public-gateway-tunnel.plist"
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/app.hikatube.public-gateway-tunnel.plist"
launchctl print "gui/$(id -u)/app.hikatube.public-gateway-tunnel"
```

If this exact label is already installed, review it and use `launchctl bootout "gui/$(id -u)/app.hikatube.public-gateway-tunnel"` before replacing/reloading it. Do not unload any other LaunchAgent. A user LaunchAgent starts after login, not before first login after a reboot. The Mac must stay awake, logged in, and connected with Docker/backend running. After reboot/log-out/sleep, verify availability again; a tunnel cannot make an offline Mac serve videos.

On the VM, verify `ss -ltn` shows only `127.0.0.1:18765` for the tunnel and `curl --fail http://127.0.0.1:18765/readyz` reaches the Mac. A wildcard listener is a failed check: stop the tunnel and correct SSH restrictions before proceeding.

## Add the isolated DNS record and enable Caddy

After confirming no existing record/owner conflict, create only an **A** record for `video.example.org` pointing to the VM's reserved IPv4 address, with a short initial TTL such as 300 seconds. Add AAAA only if the gateway actually serves working IPv6 and its firewall is configured accordingly. Do not change the parent zone's nameservers, apex, `www`, MX, or wildcard records. Keep a copy of the exact record added for rollback. Recheck authoritative/public resolution before starting certificate issuance.

On this dedicated VM, review and install your configured copy of the `Caddyfile` at `/etc/caddy/Caddyfile`; keep the original file if it is not a fresh default. Validate before reload:

```sh
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
sudo systemctl reload caddy
sudo systemctl status caddy
```

Caddy obtains and renews a separate publicly trusted certificate for the exact hostname using its normal ACME flow. It needs reachable ports 80/443 and correct DNS. Preserve its certificate storage across reboots. Keep this certificate and private key separate from other sites. [Caddy automatic HTTPS](https://caddyserver.com/docs/automatic-https) describes certificate automation and challenge requirements.

No access-log directive is enabled. The default logger also excludes `http.log` and `http.handlers.reverse_proxy`, since failed proxy requests/debug logs can contain a full signed URL or custom YouTube header. Do not add debug, tracing, access logs, packet capture, or credential logging during normal use. TLS/startup logs remain available; backend Uvicorn already disables access logs. Review any provider/CDN logging separately before adding another proxy. See [Caddy logging options](https://caddyserver.com/docs/caddyfile/options#log) and [reverse proxy behavior](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy).

The gateway strips Cookie and Set-Cookie and does not use browser cookie authentication. Sibling subdomains are different origins but can be same-site; parent-domain cookies are shared more broadly. Keep any future session cookies host-only with the `__Host-` prefix and avoid parent-domain cookie scope. Do not add wildcard CORS for any website. [RFC 6265 §8.6](https://www.rfc-editor.org/rfc/rfc6265.html#section-8.6), [MDN Set-Cookie](https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Set-Cookie), and [same-site vs same-origin](https://web.dev/articles/same-site-same-origin) explain these boundaries.

## Connect and verify the full path

On the Mac, set only `HIKATUBE_PUBLIC_BASE_URL=https://video.example.org` in the private backend environment and recreate the existing backend with its normal Compose procedure. Keep its published bind address at `127.0.0.1`; do not expose Docker ports. Preserve all existing secrets. This public base URL makes signed media links use the reachable HTTPS hostname rather than the tunnel's loopback address.

Verify from both the Mac and iPhone cellular network:

1. `https://video.example.org/readyz` returns ready with all workers healthy and a valid matching TLS certificate.
2. An unauthenticated `/api/v1/config` request returns 401; authenticated connection testing in the app succeeds. Enter the token only in the app's secure field or a protected test tool input, never in command arguments, a URL, shell history, or a screenshot.
3. Queue an authorized short test video and verify prepared playback, seeking/range requests, transcript/overview when the provider credentials are configured, and watch-event sync. Confirm its returned stream URL starts with the new HTTPS origin and that an expired/invalid signature is rejected.
4. Check the VM cannot be reached externally on 18765/8765/8000/2019. Confirm shell/SFTP/local forwards under the tunnel key fail while the intended reverse forward works. Test reconnect after deliberately stopping only this LaunchAgent/tunnel, then verify readiness again.
5. Run the project's existing smoke tests and automatic-removal checks, then remove only the synthetic test item. Confirm no API headers or signed URLs appeared in gateway journals.

For an optional iPhone default URL, set the nonsecret `HIKATUBE_DEFAULT_BACKEND_URL = https:/$()/video.example.org` in ignored `ios/Config/Local.xcconfig`, rebuild, and update the installed app while preserving its bundle identity/signing. This migrates the phone's old loopback origin while preserving the stored token. This endpoint does not configure Google OAuth or AI provider accounts; complete and verify those separately before calling the entire product operational.

## Stop or roll back

Stop only `app.hikatube.public-gateway-tunnel` with the exact `launchctl bootout` command above; remove its plist if autostart should remain disabled. On the dedicated VM, stop Caddy, remove only the newly created DNS record, and revoke the dedicated tunnel public key if retiring the gateway. Restore the previous `HIKATUBE_PUBLIC_BASE_URL` value on the Mac and recreate the backend if needed. Keep the Mac's data and existing services intact. Release/delete the approved VM/IP through the provider only after explicit owner authorization and retain any required backups; stopped resources may still incur charges.
