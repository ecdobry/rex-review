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
from unittest import mock

HOST = Path(__file__).with_name("rex_review_host.py")

# A stand-in for the rex CLI. It records its arguments, sleeps for FAKE_REX_SLEEP seconds if that is
# set, prints FAKE_REX_STDOUT and FAKE_REX_STDERR, and exits with FAKE_REX_CODE.
FAKE_REX = """#!/bin/sh
printf '%s\\n' "$@" > "$FAKE_REX_ARGV"
[ -n "$FAKE_REX_SLEEP" ] && exec sleep "$FAKE_REX_SLEEP"
printf '%s' "$FAKE_REX_STDOUT"
printf '%s' "$FAKE_REX_STDERR" >&2
exit "${FAKE_REX_CODE:-0}"
"""


def host_module():
    sys.path.insert(0, str(HOST.parent))
    import rex_review_host

    return rex_review_host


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
        message = {"owner": "o", "repo": "r", "number": 7, "focus": False, "extra": "dropped"}
        reply = self.run_host(frame(message))

        self.assertEqual(reply, {"ok": True, "result": {"tab": "new"}})

        argv = self.argv.read_text().splitlines()

        self.assertEqual(argv[:4], ["do", "/review.lua", "--json", "--args"])
        self.assertEqual(
            json.loads(argv[4]),
            {"owner": "o", "repo": "r", "number": 7, "focus": False, "settings": {"x": 1}},
        )

    def test_leaves_out_a_field_the_message_doesnt_have(self):
        self.run_host(frame({"owner": "o", "repo": "r", "number": 7}))

        self.assertNotIn("focus", json.loads(self.argv.read_text().splitlines()[4]))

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

    def test_reports_stdout_when_stderr_is_only_whitespace(self):
        reply = self.run_host(
            frame({"owner": "o", "repo": "r", "number": 7}),
            FAKE_REX_CODE="1",
            FAKE_REX_STDOUT="Error: no clone",
            FAKE_REX_STDERR="\n",
        )

        self.assertEqual(reply, {"ok": False, "error": "no clone"})

    def test_reports_a_failure_that_printed_nothing(self):
        reply = self.run_host(
            frame({"owner": "o", "repo": "r", "number": 7}), FAKE_REX_CODE="3", FAKE_REX_STDOUT=""
        )

        self.assertFalse(reply["ok"])
        self.assertIn("exited with status 3 and printed nothing", reply["error"])

    def test_names_the_config_file_and_the_missing_key(self):
        self.config.write_text(json.dumps({"rex": str(self.rex), "settings": {}}))

        reply = self.run_host(frame({"owner": "o", "repo": "r", "number": 7}))

        self.assertFalse(reply["ok"])
        self.assertIn(f"{self.config} has no script.", reply["error"])

    def test_reports_a_timeout(self):
        host = host_module()
        config = json.loads(self.config.read_text())
        env = {"FAKE_REX_ARGV": str(self.argv), "FAKE_REX_SLEEP": "5"}

        with mock.patch.dict(os.environ, env), mock.patch.object(host, "TIMEOUT_SECONDS", 0.2):
            reply = host.open_review({"owner": "o", "repo": "r", "number": 7}, config)

        self.assertEqual(
            reply, {"ok": False, "error": "Rex didn't open the pull request within 0.2 seconds."}
        )


class FramingTest(unittest.TestCase):
    def test_round_trips_a_message(self):
        host = host_module()
        stream = io.BytesIO()
        host.write_message(stream, {"a": "ü"})
        stream.seek(0)

        self.assertEqual(host.read_message(stream), {"a": "ü"})


if __name__ == "__main__":
    unittest.main()
