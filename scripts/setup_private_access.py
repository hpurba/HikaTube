#!/usr/bin/env python3
"""Preflight HikaTube's private HTTPS route; mutate Serve only with --apply.

Requires owner-installed, signed-in Tailscale with HTTPS already enabled. Never
reads credentials, edits .env, configures Funnel, or resets an existing service.
"""

from __future__ import annotations

import argparse
from copy import deepcopy
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request

TARGET = "http://127.0.0.1:8765"
SERVE_ARGS = ("serve", "--bg", "--https=443", TARGET)


class SetupError(Exception):
    pass


def find_cli() -> str:
    candidates = [
        shutil.which("tailscale"),
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/usr/local/bin/tailscale",
    ]
    for candidate in candidates:
        if candidate and Path(candidate).is_file() and os.access(candidate, os.X_OK):
            return candidate
    raise SetupError(
        "Tailscale is not installed. Install the official macOS app, approve its VPN "
        "configuration, and sign in on the Mac and iPhone with your own account."
    )


def cli_run(cli: str, *args: str) -> str:
    try:
        result = subprocess.run(
            [cli, *args], capture_output=True, text=True, stdin=subprocess.DEVNULL,
            timeout=30, env=dict(os.environ, TAILSCALE_BE_CLI="1"), check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise SetupError("Tailscale did not respond. Open its app and check its connection.") from error
    if result.returncode:
        # Status/output can contain account information or authorization URLs.
        raise SetupError(
            "Tailscale could not complete the command. Check its app and owner setup; "
            "no command output or account information was printed."
        )
    return result.stdout


def cli_json(cli: str, *args: str) -> dict:
    try:
        value = json.loads(cli_run(cli, *args))
    except json.JSONDecodeError as error:
        raise SetupError("Tailscale returned an unsupported response; no changes were requested.") from error
    if value is None and args == ("serve", "status", "--json"):
        return {}
    if not isinstance(value, dict):
        raise SetupError("Tailscale returned an unsupported configuration.")
    return value


def connected_hostname(status: dict, *, require_https: bool = True) -> str:
    if status.get("BackendState") != "Running" or not status.get("TailscaleIPs"):
        raise SetupError("Tailscale is not connected. Finish owner sign-in and VPN setup in its app.")
    self_status = status.get("Self") or {}
    hostname = self_status.get("DNSName", "") if isinstance(self_status, dict) else ""
    if not isinstance(hostname, str):
        hostname = ""
    hostname = hostname.rstrip(".").lower()
    if not hostname.endswith(".ts.net") or not all(
        re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
        for label in hostname.split(".")
    ):
        raise SetupError("Tailscale has no supported private ts.net hostname. Check MagicDNS setup.")
    cert_domains = status.get("CertDomains") or []
    if require_https and hostname not in [name.rstrip(".").lower() for name in cert_domains if isinstance(name, str)]:
        raise SetupError(
            "Private HTTPS certificates are not enabled for this Mac. The tailnet owner must "
            "enable HTTPS in Tailscale's DNS settings before applying this route."
        )
    return hostname


def mapping(config: dict, key: str) -> dict:
    value = config.get(key) or {}
    if not isinstance(value, dict):
        raise SetupError("Unsupported Tailscale configuration; leaving it unchanged.")
    return value


def reject_funnel(config: dict) -> None:
    if any(value is not False for value in mapping(config, "AllowFunnel").values()):
        raise SetupError("Existing Funnel configuration detected; leaving all serving routes unchanged.")
    for key in ("Foreground", "Services"):
        for nested in mapping(config, key).values():
            if not isinstance(nested, dict):
                raise SetupError("Unsupported Tailscale configuration; leaving it unchanged.")
            reject_funnel(nested)


def owns_route(config: dict, hostname: str) -> bool:
    """Refuse any unrelated node-level port 443 route, including foregrounds."""
    reject_funnel(config)
    for foreground in mapping(config, "Foreground").values():
        if "443" in mapping(foreground, "TCP") or any(
            key.endswith(":443") for key in mapping(foreground, "Web")
        ):
            raise SetupError("A foreground Serve route uses port 443; leaving it unchanged.")
    tcp = mapping(config, "TCP").get("443")
    web443 = {key: value for key, value in mapping(config, "Web").items() if key.endswith(":443")}
    if tcp is None and not web443:
        return False
    expected_web = {f"{hostname}:443": {"Handlers": {"/": {"Proxy": TARGET}}}}
    # The CLI sometimes normalizes an origin to include its root slash.
    alternate_web = {f"{hostname}:443": {"Handlers": {"/": {"Proxy": TARGET + "/"}}}}
    if tcp != {"HTTPS": True} or web443 not in (expected_web, alternate_web):
        raise SetupError("An unrelated Serve route uses port 443; leaving it unchanged.")
    return True


def unrelated_config(config: dict, hostname: str) -> dict:
    result = deepcopy(config)
    for key, managed in (("TCP", "443"), ("Web", f"{hostname}:443"), ("AllowFunnel", f"{hostname}:443")):
        entries = mapping(result, key)
        entries.pop(managed, None)
        if entries:
            result[key] = entries
        else:
            result.pop(key, None)
    return result


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def health(origin: str) -> bool:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    try:
        with opener.open(origin + "/readyz", timeout=8) as response:
            body = json.loads(response.read(65536))
            return response.status == 200 and isinstance(body, dict) and body.get("status") == "ready"
    except (OSError, ValueError, urllib.error.URLError):
        return False


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="configure this private Serve route after preflight")
    args = parser.parse_args(argv)
    try:
        cli = find_cli()
        hostname = connected_hostname(cli_json(cli, "status", "--json", "--peers=false"))
        before = cli_json(cli, "serve", "status", "--json")
        configured = owns_route(before, hostname)
        if not health(TARGET):
            raise SetupError("HikaTube is not ready at 127.0.0.1:8765. Start its backend before configuring access.")
        origin = "https://" + hostname
        print("Backend ready on loopback. Tailscale connected; private HTTPS certificates enabled.")
        print("Private backend origin: " + origin)
        if not args.apply:
            print("Read-only preflight: no settings changed.")
            if configured:
                if not health(origin):
                    raise SetupError("The existing private HTTPS route did not pass readiness. Check Tailscale and its certificate.")
                print("Existing HikaTube HTTPS route is ready.")
            else:
                print("Port 443 is available in Serve. Run this script with --apply to configure HikaTube.")
            return 0
        # Recheck immediately before mutation; do not overwrite a concurrently changed setup.
        if connected_hostname(cli_json(cli, "status", "--json", "--peers=false")) != hostname:
            raise SetupError("Tailscale identity changed during preflight; no route was requested.")
        latest = cli_json(cli, "serve", "status", "--json")
        if latest != before:
            raise SetupError("Serve configuration changed during preflight; no route was requested. Retry after reviewing it.")
        owns_route(latest, hostname)
        if not configured:
            cli_run(cli, *SERVE_ARGS)
        after = cli_json(cli, "serve", "status", "--json")
        if not owns_route(after, hostname):
            raise SetupError("The requested HikaTube route is absent. Inspect Serve status; no reset was attempted.")
        if unrelated_config(after, hostname) != unrelated_config(before, hostname):
            raise SetupError("Other Serve settings changed during setup. Inspect them; no reset or rollback was attempted.")
        for attempt in range(4):
            if health(origin):
                print("Private HTTPS readiness passed. Other serving routes were preserved.")
                print("Set HIKATUBE_PUBLIC_BASE_URL and the iPhone backend URL to the origin above.")
                print("This script did not edit .env, Compose, credentials, tailnet ACLs, or phone settings.")
                return 0
            if attempt < 3:
                time.sleep(1)
        raise SetupError("Serve is configured, but HTTPS readiness failed. Check Tailscale connectivity/certificates; no reset was attempted.")
    except SetupError as error:
        print("Private access setup: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
