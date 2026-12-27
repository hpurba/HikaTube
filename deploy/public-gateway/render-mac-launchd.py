#!/usr/bin/env python3
"""Render a launchd plist only. Does not create keys, connect, install, or load it."""
import argparse
import ipaddress
import os
import plistlib
import re
from pathlib import Path

LABEL = "app.hikatube.public-gateway-tunnel"


def gateway_host(value: str) -> str:
    try:
        ipaddress.ip_address(value)
        return value
    except ValueError:
        if (len(value) <= 253 and all(re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", part)
                                      for part in value.rstrip(".").split("."))):
            return value
    raise argparse.ArgumentTypeError("Use the gateway's plain IP address or DNS hostname, without a URL, port, or username.")


def absolute_path(value: str) -> str:
    path = Path(value).expanduser()
    if not path.is_absolute() or any(character in str(path) for character in "\r\n\x00"):
        raise argparse.ArgumentTypeError("Use a complete absolute file path.")
    return str(path)


def configuration(host: str, port: int, identity: str, known_hosts: str) -> dict:
    # -o values are parsed as SSH configuration; preserve spaces/quotes in paths.
    known_hosts_option = '"' + known_hosts.replace("%", "%%").replace("\\", "\\\\").replace('"', '\\"') + '"'
    return {
        "Label": LABEL,
        "ProgramArguments": [
            "/usr/bin/ssh", "-F", "/dev/null", "-N", "-T",
            "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
            "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={known_hosts_option}",
            "-o", "GlobalKnownHostsFile=/dev/null", "-o", "UpdateHostKeys=no",
            "-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=15",
            "-o", "ConnectionAttempts=1", "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "LogLevel=ERROR",
            "-i", identity.replace("%", "%%"), "-p", str(port), "-l", "hikatube-tunnel",
            "-R", "127.0.0.1:18765:127.0.0.1:8765", host,
        ],
        "RunAtLoad": True,
        "KeepAlive": True,
        "ThrottleInterval": 15,
        # SSH errors do not contain HTTP payloads. Discard repeated reconnect noise.
        "StandardOutPath": "/dev/null",
        "StandardErrorPath": "/dev/null",
        "ProcessType": "Background",
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gateway-host", required=True, type=gateway_host)
    parser.add_argument("--ssh-port", type=int, default=22)
    parser.add_argument("--identity-file", required=True, type=absolute_path)
    parser.add_argument("--known-hosts-file", required=True, type=absolute_path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if not 1 <= args.ssh_port <= 65535:
        parser.error("SSH port must be between 1 and 65535.")
    data = plistlib.dumps(configuration(args.gateway_host, args.ssh_port, args.identity_file, args.known_hosts_file))
    # Never overwrite an existing service/configuration. Review and replace explicitly.
    try:
        descriptor = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except OSError as error:
        parser.exit(1, f"Cannot create output; no existing file was replaced: {error}\n")
    with os.fdopen(descriptor, "wb") as output:
        output.write(data)
    print(f"Rendered {args.output}. No service was loaded or changed.")


if __name__ == "__main__":
    main()
