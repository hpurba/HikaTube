#!/usr/bin/env python3
"""Preflight an optional public Funnel route; publication requires --apply.

The iPhone uses ordinary HTTPS without Tailscale. Tailscale remains on the Mac.
Funnel is beta with non-configurable bandwidth limits; measure actual playback.
No credentials or .env files are read. No tailnet permissions are enabled here.
"""

from __future__ import annotations

import argparse
from copy import deepcopy
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

import setup_private_access as private

FUNNEL_ARGS = ("funnel", "--bg", "--https=443", private.TARGET)


def route_state(config: dict, hostname: str) -> str:
    """Permit only our exact root route and our own optional Funnel flag."""
    own_host = hostname + ":443"
    checked = deepcopy(config)
    flags = private.mapping(checked, "AllowFunnel")
    flag = flags.pop(own_host, False)
    if flag not in (True, False):
        raise private.SetupError("Unsupported Funnel flag; leaving serving configuration unchanged.")
    checked["AllowFunnel"] = flags
    owns = private.owns_route(checked, hostname)
    if flag and not owns:
        raise private.SetupError("Existing Funnel flag has no matching HikaTube route; leaving it unchanged.")
    return "public" if owns and flag else "private" if owns else "absent"


def funnel_ready(status: dict, hostname: str) -> bool:
    self_status = status.get("Self") or {}
    if not isinstance(self_status, dict):
        return False
    caps = set((self_status.get("CapMap") or {}).keys()) | set(self_status.get("Capabilities") or [])
    domains = status.get("CertDomains") or []
    if hostname not in domains or not {"https", "funnel"}.issubset(caps):
        return False
    for cap in caps:
        parsed = urllib.parse.urlsplit(cap)
        if parsed.scheme != "https" or parsed.netloc != "tailscale.com" or parsed.path != "/cap/funnel-ports":
            continue
        for part in urllib.parse.parse_qs(parsed.query).get("ports", [""])[0].split(","):
            endpoints = part.split("-")
            if all(value.isdecimal() for value in endpoints) and len(endpoints) in (1, 2):
                if int(endpoints[0]) <= 443 <= int(endpoints[-1]):
                    return True
    return False


def auth_required(origin: str) -> bool:
    """Fail closed if the unauthenticated library unexpectedly becomes readable."""
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), private.NoRedirect())
    try:
        with opener.open(origin + "/api/v1/queue", timeout=8):
            return False
    except urllib.error.HTTPError as error:
        return error.code in (401, 403)
    except OSError:
        return False


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="publish only HikaTube after owner-approved preflight")
    args = parser.parse_args(argv)
    try:
        cli = private.find_cli()
        status = private.cli_json(cli, "status", "--json", "--peers=false")
        hostname = private.connected_hostname(status, require_https=False)
        before = private.cli_json(cli, "serve", "status", "--json")
        existing = route_state(before, hostname)
        if not private.health(private.TARGET) or not auth_required(private.TARGET):
            raise private.SetupError("The loopback backend must be ready and require authentication before publication.")
        origin = "https://" + hostname
        ready = funnel_ready(status, hostname)
        print("Proposed public backend origin: " + origin)
        print("Mac backend is ready and its unauthenticated library request is denied.")
        print("Funnel permission and HTTPS certificates: " + ("ready" if ready else "owner enablement needed"))
        print("Funnel is beta with non-configurable bandwidth limits; verify video throughput from cellular.")
        if not args.apply:
            print("Read-only preflight: no serving routes, permissions, or settings changed.")
            print("HikaTube port 443 route: " + existing)
            return 0
        if not ready:
            raise private.SetupError(
                "The owner must first enable HTTPS certificates and allow Funnel for this Mac "
                "in Tailscale's DNS/access-control settings. This helper does not grant those permissions."
            )
        current_status = private.cli_json(cli, "status", "--json", "--peers=false")
        if private.connected_hostname(current_status) != hostname or not funnel_ready(current_status, hostname):
            raise private.SetupError("Tailscale identity or permissions changed during preflight; no route was requested.")
        latest = private.cli_json(cli, "serve", "status", "--json")
        if latest != before:
            raise private.SetupError("Serve configuration changed during preflight; no route was requested.")
        route_state(latest, hostname)
        if existing != "public":
            private.cli_run(cli, *FUNNEL_ARGS)
        after = private.cli_json(cli, "serve", "status", "--json")
        if route_state(after, hostname) != "public":
            raise private.SetupError("The requested public HikaTube route is absent; no reset was attempted.")
        if private.unrelated_config(after, hostname) != private.unrelated_config(before, hostname):
            raise private.SetupError("Other serving settings changed. Inspect them; no reset or rollback was attempted.")
        for attempt in range(4):
            if private.health(origin) and auth_required(origin):
                print("HTTPS readiness and unauthenticated-access denial passed from this Mac.")
                print("Other serving routes were preserved; .env, credentials and phone settings were not edited.")
                print("Set the backend public origin and iPhone URL to the origin above, then verify from cellular with phone VPN off.")
                return 0
            if attempt < 3:
                time.sleep(1)
        raise private.SetupError(
            "Funnel is configured but HTTPS/auth checks did not pass yet. DNS may take up to ten minutes. "
            "Inspect its status; no reset was attempted."
        )
    except private.SetupError as error:
        print("Public access setup: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
