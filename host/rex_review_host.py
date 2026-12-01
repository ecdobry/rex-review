#!/usr/bin/env python3
"""Chrome native messaging host that opens a GitHub pull request in Rex.

The extension sends one message, {"owner", "repo", "number", "focus"}. The host runs
review.lua with it and with the settings from the JSON file that
REX_REVIEW_CONFIG names:

    {"rex": "/path/to/rex", "script": "/path/to/review.lua", "settings": {...}}

It replies with {"ok": true, "result": ...} or {"ok": false, "error": "..."}.
review.lua checks the arguments.
"""

import json
import os
import struct
import subprocess
import sys

FIELDS = ("owner", "repo", "number", "focus")
CONFIG_KEYS = ("rex", "script", "settings")

# review.lua's own time limits add up to about 1200 seconds: 300 to fetch, 600 to make a checkout,
# and 30 for each other command. A longer limit lets the script report its own timeouts.
TIMEOUT_SECONDS = 1500


def read_message(stream):
    header = stream.read(4)

    if len(header) != 4:
        raise ValueError("Chrome closed stdin before it sent a message.")

    (length,) = struct.unpack("=I", header)

    return json.loads(stream.read(length))


def write_message(stream, message):
    data = json.dumps(message).encode()

    stream.write(struct.pack("=I", len(data)))
    stream.write(data)
    stream.flush()


def load_config():
    path = os.environ.get("REX_REVIEW_CONFIG")

    if not path:
        raise RuntimeError("REX_REVIEW_CONFIG isn't set. Install the host with the Nix module.")

    with open(path) as file:
        config = json.load(file)

    missing = [key for key in CONFIG_KEYS if not isinstance(config, dict) or key not in config]

    if missing:
        raise RuntimeError(
            f"{path} has no {', '.join(missing)}. Add it, or reinstall the host with the Nix module."
        )

    return config


def open_review(message, config):
    args = {key: message[key] for key in FIELDS if key in message}
    args["settings"] = config["settings"]
    command = [config["rex"], "do", config["script"], "--json", "--args", json.dumps(args)]

    try:
        done = subprocess.run(
            command, check=False, capture_output=True, text=True, timeout=TIMEOUT_SECONDS
        )
    except subprocess.TimeoutExpired:
        return {
            "ok": False,
            "error": f"Rex didn't open the pull request within {TIMEOUT_SECONDS} seconds.",
        }

    if done.returncode != 0:
        why = done.stderr.strip() or done.stdout.strip()
        why = why or f"{config['rex']} exited with status {done.returncode} and printed nothing."

        return {"ok": False, "error": why.removeprefix("Error: ")}

    return {"ok": True, "result": json.loads(done.stdout)}


def main():
    try:
        reply = open_review(read_message(sys.stdin.buffer), load_config())
    # Chrome drops a host's stderr, so every failure goes to the extension.
    except Exception as error:  # noqa: BLE001
        reply = {"ok": False, "error": f"{type(error).__name__}: {error}"}

    write_message(sys.stdout.buffer, reply)


if __name__ == "__main__":
    main()
