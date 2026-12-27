# Public HTTPS gateway templates

These templates define an optional dedicated HikaTube gateway. Follow [the deployment procedure](../../docs/PUBLIC_HTTPS.md) after the owner approves the provider, recurring cost, public hostname, and deployment.

Replace `video.example.org` in a private copy of `Caddyfile` with a dedicated hostname you control before validation or installation. For existing deployments, keep your configured hostname. Store the private copy, rendered keys and LaunchAgent settings outside Git.

- `Caddyfile` enables automatic HTTPS for the configured host and forwards requests to VM loopback port 18765. It excludes cookies and HTTP request/error logs.
- `sshd-hikatube-tunnel.conf` restricts a forwarding-only user to that VM loopback port. Include it at the end of `sshd_config`, after global settings.
- `render-authorized-key.py` accepts a dedicated public Ed25519 key and renders its restricted server entry. Never supply a private key.
- `render-mac-launchd.py` renders one reconnecting user LaunchAgent plist without installing or activating it. The plist contains key file paths and the gateway host.

The gateway terminates HTTPS, so its administrator can access in-flight application data and credentials. Keep it isolated from other services, patched, and under the owner's control. The Mac remains the backend and storage host. A sleeping/offline Mac or missing SSH tunnel produces an unavailable backend.

## Local verification

On November 6, 2026, Caddy 2.11.9 accepted this configuration in an isolated Docker container with networking disabled. An ephemeral HTTP variant exercised an unavailable upstream (502) and unknown route (404); its logs contained none of the test request path, signed query, bearer header, YouTube header, or cookie values. No ports were published. Native OpenSSH effective-configuration checks confirmed the dedicated user's forwarding/session restrictions and unchanged defaults for an unrelated administrator. Renderer checks covered plist syntax, protected output mode, overwrite refusal, malformed input, paths with spaces, strict host-key settings, and restricted Ed25519 key rendering. Temporary test keys/files/containers were removed.

These local checks do not verify a real VM, DNS, public TLS, SSH authentication, or an iPhone connection. Run the deployment acceptance checks after approval and installation.
