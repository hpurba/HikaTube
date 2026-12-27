"""Launch the unsigned app in a CI simulator and capture its actual first-run UI."""
import json
import re
import subprocess
import time
from pathlib import Path

BUNDLE_IDENTIFIER = "app.hikatube.ios"


def run(*arguments, timeout=120):
    print("Running:", " ".join(arguments), flush=True)
    return subprocess.check_output(arguments, text=True, timeout=timeout).strip()


def live_app_processes(launchctl_output):
    """Ignore other apps, similarly named bundles, and jobs without a live PID."""
    label = re.compile(r"UIKitApplication:" + re.escape(BUNDLE_IDENTIFIER) + r"(?:\[[^\[\]\s]+\])+")
    processes = []
    for line in launchctl_output.splitlines():
        fields = line.split()
        if (len(fields) == 3 and re.fullmatch(r"[0-9]+", fields[0])
                and int(fields[0]) > 0 and label.fullmatch(fields[2])):
            processes.append(int(fields[0]))
    return tuple(processes)


def app_processes(identifier, *, runner=run):
    # Inspect the listing without printing unrelated simulator processes.
    output = runner("xcrun", "simctl", "spawn", identifier, "launchctl", "list", timeout=20)
    return live_app_processes(output)


def launch_verified_app(identifier, *, runner=run):
    for attempt in (1, 2):
        try:
            runner("xcrun", "simctl", "launch", identifier, BUNDLE_IDENTIFIER, timeout=120)
        except subprocess.TimeoutExpired:
            print("Launch request timed out; checking whether HikaTube is actually running.", flush=True)
        # An explicit launch error or a failed process query remains a failure.
        processes = app_processes(identifier, runner=runner)
        if processes:
            print("Verified HikaTube live process after launch attempt", attempt, flush=True)
            return processes
        if attempt == 1:
            print("No live HikaTube process; retrying the exact bundle once.", flush=True)
    raise RuntimeError("HikaTube has no live process after two launch attempts")


def main():
    root = Path(__file__).resolve().parents[1]
    app = root / ".artifacts/DerivedData/Build/Products/Debug-iphonesimulator/HikaTube.app"
    device_record = root / ".artifacts/simulator-device-id.txt"
    device_record.unlink(missing_ok=True)
    available = json.loads(run("xcrun", "simctl", "list", "devices", "available", "--json"))
    phones = [
        device
        for runtime, devices in available["devices"].items() if "iOS" in runtime
        for device in devices if "iPhone" in device["name"] and device.get("isAvailable")
    ]
    if not phones:
        raise SystemExit("No available iPhone simulator")
    device = next((phone for phone in phones if phone.get("state") == "Booted"), phones[0])
    identifier = device["udid"]
    if device.get("state") != "Booted":
        run("xcrun", "simctl", "boot", identifier)
    run("xcrun", "simctl", "bootstatus", identifier, "-b", timeout=420)
    run("xcrun", "simctl", "ui", identifier, "appearance", "dark")
    run("xcrun", "simctl", "install", identifier, str(app))
    # Native diagnostics may proceed after preview failure only once host setup succeeded.
    device_record.parent.mkdir(parents=True, exist_ok=True)
    device_record.write_text(identifier + "\n")
    device_record.chmod(0o600)
    launch_verified_app(identifier)
    time.sleep(4)
    if not app_processes(identifier):
        raise RuntimeError("HikaTube exited before its preview could be captured")
    screenshot = root / ".artifacts/ios-first-run.png"
    screenshot.unlink(missing_ok=True)
    run("xcrun", "simctl", "io", identifier, "screenshot", str(screenshot))
    if not screenshot.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
        raise RuntimeError("The simulator did not capture a PNG preview")
    run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(app), str(root / ".artifacts/HikaTube-simulator.zip"))
    print("Captured actual first-run UI on", device["name"])


if __name__ == "__main__":
    main()
