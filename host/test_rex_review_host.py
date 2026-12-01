import io
import json
import os
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HOST = Path(__file__).with_name("rex_review_host.py")

# A stand-in for the rex CLI. It records its arguments, then prints what FAKE_REX_STDOUT says and
# exits with FAKE_REX_CODE.
FAKE_REX = """#!/bin/sh
printf '%s\\n' "$@" > "$FAKE_REX_ARGV"
printf '%s' "$FAKE_REX_STDOUT"
exit "${FAKE_REX_CODE:-0}"
"""


def frame(message):
    data = json.dumps(message).encode()

    return struct.pack("=I", len(data)) + data


def unframe(data):
    (length,) = struct.unpack("=I", data[:4])

    return json.loads(data[4 : 4 + length])


class HostTest(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.rex = self.dir / "rex"
        self.rex.write_text(FAKE_REX)
        self.rex.chmod(self.rex.stat().st_mode | stat.S_IEXEC)
        self.argv = self.dir / "argv"
        self.config = self.dir / "config.json"
        self.config.write_text(
            json.dumps({"rex": str(self.rex), "script": "/review.lua", "settings": {"x": 1}})
        )

    def run_host(self, stdin, **env):
        environ = {
            **os.environ,
            "REX_REVIEW_CONFIG": str(self.config),
            "FAKE_REX_ARGV": str(self.argv),
            "FAKE_REX_STDOUT": '{"tab": "new"}',
            **env,
        }
        done = subprocess.run(
            [sys.executable, str(HOST)],
            check=False,
            input=stdin,
            capture_output=True,
            env=environ,
        )

        self.assertEqual(done.returncode, 0, done.stderr)

        return unframe(done.stdout)

    def test_forwards_the_pull_request_and_settings(self):
        message = {"owner": "o", "repo": "r", "number": 7, "extra": "dropped"}
        reply = self.run_host(frame(message))

        self.assertEqual(reply, {"ok": True, "result": {"tab": "new"}})

        argv = self.argv.read_text().splitlines()

        self.assertEqual(argv[:4], ["do", "/review.lua", "--json", "--args"])
        self.assertEqual(
            json.loads(argv[4]),
            {"owner": "o", "repo": "r", "number": 7, "settings": {"x": 1}},
        )

    def test_reports_the_script_error_without_its_prefix(self):
        reply = self.run_host(
            frame({"owner": "o", "repo": "r", "number": 7}),
            FAKE_REX_CODE="1",
            FAKE_REX_STDOUT="Error: no clone",
        )

        self.assertEqual(reply, {"ok": False, "error": "no clone"})

    def test_reports_a_truncated_message(self):
        reply = self.run_host(b"\x01\x00")

        self.assertFalse(reply["ok"])
        self.assertIn("closed stdin", reply["error"])

    def test_reports_a_missing_config(self):
        reply = self.run_host(frame({"owner": "o", "repo": "r", "number": 7}), REX_REVIEW_CONFIG="")

        self.assertFalse(reply["ok"])
        self.assertIn("REX_REVIEW_CONFIG", reply["error"])

    def test_reports_output_that_isnt_json(self):
        reply = self.run_host(
            frame({"owner": "o", "repo": "r", "number": 7}), FAKE_REX_STDOUT="not json"
        )

        self.assertFalse(reply["ok"])
        self.assertIn("JSONDecodeError", reply["error"])


class FramingTest(unittest.TestCase):
    def test_round_trips_a_message(self):
        sys.path.insert(0, str(HOST.parent))
        import rex_review_host

        stream = io.BytesIO()
        rex_review_host.write_message(stream, {"a": "ü"})
        stream.seek(0)

        self.assertEqual(rex_review_host.read_message(stream), {"a": "ü"})


if __name__ == "__main__":
    unittest.main()
