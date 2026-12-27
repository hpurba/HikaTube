#!/usr/bin/env python3
"""Render a restricted authorized_keys entry from a dedicated Ed25519 PUBLIC key."""
import argparse
import base64
import struct
from pathlib import Path


def restricted_entry(public_key: str) -> str:
    fields = public_key.strip().split()
    if len(fields) < 2 or fields[0] != "ssh-ed25519":
        raise ValueError("Supply a dedicated ssh-ed25519 public key, not a private key or existing authorized_keys entry.")
    data = base64.b64decode(fields[1], validate=True)
    expected = struct.pack(">I", 11) + b"ssh-ed25519" + struct.pack(">I", 32)
    if len(data) != len(expected) + 32 or not data.startswith(expected):
        raise ValueError("Invalid Ed25519 public key.")
    # Ignore the input's comment; use a fixed comment with no operator information.
    return 'restrict,port-forwarding,permitlisten="127.0.0.1:18765" ' + " ".join(fields[:2]) + " hikatube-tunnel\n"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("public_key", type=Path)
    args = parser.parse_args()
    try:
        print(restricted_entry(args.public_key.read_text()), end="")
    except (ValueError, OSError) as error:
        parser.exit(1, f"Cannot render public key: {error}\n")


if __name__ == "__main__":
    main()
