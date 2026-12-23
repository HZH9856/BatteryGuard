#!/usr/bin/env python3
"""Test installer policy and CLI routing without a daemon, privileges or power changes."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
PKG = HERE.parent / "Packaging"
LABEL = "com.local.batteryguard.batt"
MANAGED = "/Library/PrivilegedHelperTools/" + LABEL
FAKE = b"inert test file, not an executable\n"


# Only run a reviewed, rewritten copy. Re-review all new commands and filesystem
# paths before updating this checksum. No system command search path is inherited.
REVIEWED = "76d9317033016357c4573f1051c6a97088a404be74253f8ab4892b941621457c"
STUBS = r'''
mock_owner() { [[ -e "$1" ]] || return 1; if [[ "$1" = "$UNOWNED" ]]; then echo 501; else echo 0; fi; }
mock_install() {
    echo "file $*" >> trace
    local directory=no
    if [[ $1 = -d ]]; then directory=yes; shift; fi
    [[ "$1 $2 $3 $4 $5" = "-o root -g wheel -m" ]] || exit 71
    shift 6
    if [[ $directory = yes ]]; then /bin/mkdir -p "$1"; else /bin/cp "$1" "$2"; fi
}
mock_chmod() { echo "mode $*" >> trace; }
mock_job() {
    case "$1" in
        print) [[ -f "./jobs/$2" ]] ;;
        bootstrap)
            [[ $2 = system && $3 = "$plist" ]] || exit 72
            echo bootstrap >> trace
            [[ $OUTCOME != blocked ]] || return 1
            : > "./jobs/system/$label"
            if [[ $OUTCOME != nosocket ]]; then : > "$socket"; fi ;;
        bootout)
            [[ $# = 2 && $2 = "system/$label" && -f "./jobs/$2" ]] || exit 75
            echo bootout >> trace
            /bin/mv "./jobs/$2" "./stopped" ;;
        *) exit 73 ;;
    esac
}
mock_status() {
    [[ $# = 2 && $1 = "--daemon-socket=$socket" && $2 = status ]] || exit 74
    echo status >> trace
    [[ "$OUTCOME" != offline ]]
}
'''


def simulated_installer():
    src = (PKG / "postinstall").read_bytes()
    if os.geteuid() == 0 or hashlib.sha256(src).hexdigest() != REVIEWED:
        raise RuntimeError("Run unprivileged and review changed postinstall before testing")
    script = src.decode()
    replacements = {
        "export PATH=/usr/bin:/bin:/usr/sbin:/sbin": "export PATH=./empty",
        'assets=$(cd "$(dirname "$0")" && pwd -P)': "assets=./assets",
        "/Library/": "./lib/",
        "/var/run/": "./run/",
        "$EUID": "$TEST_UID",
        "/usr/bin/stat -f '%u'": "mock_owner",
        "$(/usr/bin/stat -f '%Su' /dev/console)": "$ACCOUNT",
        '$(/usr/bin/id -u "$account")': "$ACCOUNT_UID",
        "/usr/bin/install": "mock_install",
        "/bin/chmod": "mock_chmod",
        "/bin/launchctl": "mock_job",
        '/bin/sleep 1': 'echo delay >> trace',
        '[[ -S "$socket" ]]': '[[ -f "$socket" ]]',
        '"$base/batt" --daemon-socket=': 'mock_status --daemon-socket=',
        "5c2106741d881844ed6fbaf656a61f58c16bea2cbed93270ee75203f9af65100":
            hashlib.sha256(FAKE).hexdigest(),
    }
    for old, new in replacements.items():
        if old not in script:
            raise RuntimeError("Missing fixture substitution: " + old)
        script = script.replace(old, new)
    for path in ("/Library/", "/var/", "/dev/console", "launchctl", "/usr/bin/install",
                 "/bin/chmod", '"$base/batt" --', "/usr/bin/id", "/usr/bin/stat"):
        if path in script:
            raise RuntimeError("Unmocked dependency: " + path)
    return STUBS + script


class PackagingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="packaging tests ", dir=HERE)
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for path in ("assets", "lib/LaunchDaemons", "run", "jobs/system", "empty"):
            (self.root / path).mkdir(parents=True)
        self.base = self.root / "lib/PrivilegedHelperTools" / LABEL
        self.plist = self.root / "lib/LaunchDaemons" / (LABEL + ".plist")
        self.job = self.root / "jobs/system" / LABEL
        self.inactive = self.base / "service.plist.inactive"
        self.payload = self.root / "assets/batt"
        self.payload.write_bytes(FAKE)
        self.service = (PKG / "service.plist").read_bytes()
        (self.root / "assets/service.plist").write_bytes(self.service)

    def run_fixture(self, expected=0, volume="/", **overrides):
        env = dict(TEST_UID="0", ACCOUNT="desktop_user", ACCOUNT_UID="501",
                   OUTCOME="ready", UNOWNED="", PATH="./empty")
        env.update(overrides)
        log = self.root / "trace"
        log.write_text("")
        result = subprocess.run(
            ["/bin/bash", "--noprofile", "--norc", "-c", simulated_installer(),
             "test", "package", "destination", volume],
            cwd=self.root, env=env, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        self.events = log.read_text().splitlines()
        return result.stdout + result.stderr

    def test_service_definition(self):
        data = plistlib.loads(self.service)
        self.assertEqual(data["Label"], LABEL)
        self.assertEqual(data["ProgramArguments"], [
            MANAGED + "/batt", "daemon", "--config=" + MANAGED + "/batt.json",
            "--daemon-socket=" + MANAGED + "/run/batt.sock", "--always-allow-non-root-access"])
        self.assertTrue(data["RunAtLoad"] and data["KeepAlive"])
        self.assertGreaterEqual(data["ThrottleInterval"], 10)

    def test_fresh_and_repeat(self):
        self.assertIn("is ready", self.run_fixture())
        self.assertEqual((self.base / "batt").read_bytes(), FAKE)
        self.assertEqual(self.plist.read_bytes(), self.service)
        config = self.base / "batt.json"
        self.assertEqual(json.loads(config.read_text()), {
            "limit": 100, "preventIdleSleep": False, "disableChargingPreSleep": False})
        self.assertTrue(any(" -m 700 " in e and e.endswith("/run") for e in self.events))
        self.assertTrue(any(e.startswith("mode +a user:desktop_user allow search ") for e in self.events))
        self.assertEqual(self.events[-2:], ["bootstrap", "status"])
        config.write_text('{"limit":77}')
        self.assertIn("is ready", self.run_fixture())
        self.assertEqual(self.events, ["status"])
        self.assertEqual(config.read_text(), '{"limit":77}')

    def test_existing_service(self):
        for path in ("lib/LaunchDaemons/sh.brew.batt.plist", "jobs/system/homebrew.mxcl.batt",
                     "jobs/system/cc.chlc.batt", "run/batt.sock"):
            with self.subTest(path=path):
                item = self.root / path
                item.write_text("untouched")
                self.assertIn("Existing batt", self.run_fixture())
                self.assertEqual(self.events, [])
                self.assertFalse(self.base.exists() or self.plist.exists())
                self.assertEqual(item.read_text(), "untouched")
                item.unlink()

    def test_conflict(self):
        self.run_fixture()
        (self.root / "run/batt.sock").touch()
        self.assertIn("Conflicting", self.run_fixture(1))
        self.assertEqual(self.events, [])

    def test_invalid_context(self):
        for args in ({"TEST_UID": "501"}, {"volume": "/Other"}, {"ACCOUNT": "bad name"},
                     {"ACCOUNT_UID": "0"}):
            with self.subTest(args=args):
                self.assertIn("BatteryGuard:", self.run_fixture(1, **args))
                self.assertFalse(self.base.exists() or self.plist.exists())

    def test_bad_payload(self):
        self.payload.write_bytes(FAKE + b"changed")
        self.assertIn("Corrupt", self.run_fixture(1))
        self.assertEqual(self.events, [])
        self.assertFalse(self.base.exists() or self.plist.exists())

    def test_symlinked_directory(self):
        (self.root / "lib/PrivilegedHelperTools").symlink_to(self.root / "empty")
        self.assertIn("Unexpected helper", self.run_fixture(1))
        self.assertFalse(self.plist.exists() or list((self.root / "empty").iterdir()))

    def test_untrusted_existing_files(self):
        self.run_fixture()
        self.assertIn("Existing helper", self.run_fixture(1, UNOWNED="./lib/PrivilegedHelperTools/" + LABEL))
        self.plist.write_text("other daemon")
        self.assertIn("Unexpected existing launch", self.run_fixture(1))
        self.assertEqual(self.plist.read_text(), "other daemon")
        helper = self.base / "batt"
        helper.write_text("changed")
        self.assertIn("Existing helper", self.run_fixture(1))
        helper.unlink()
        helper.symlink_to(self.payload)
        self.assertIn("Existing helper", self.run_fixture(1))
        self.assertEqual(self.events, [])

    def test_bootstrap_blocked_and_retry(self):
        self.assertIn("Background Items", self.run_fixture(1, OUTCOME="blocked"))
        self.assertNotIn("status", self.events)
        self.assertNotIn("bootout", self.events)
        self.check_unwound_and_retry()

    def check_unwound_and_retry(self):
        self.assertFalse(self.job.exists() or self.plist.exists())
        self.assertEqual(self.inactive.read_bytes(), self.service)
        self.assertIn("is ready", self.run_fixture())
        self.assertEqual(self.events[-2:], ["bootstrap", "status"])
        self.assertTrue(self.job.is_file())
        self.assertEqual(self.plist.read_bytes(), self.service)

    def test_preserve_existing_job_on_timeout(self):
        self.run_fixture()
        self.job.write_text("previous job")
        self.assertIn("did not respond", self.run_fixture(1, OUTCOME="offline"))
        self.assertEqual(self.events, ["status", "delay"] * 12)
        self.assertEqual(self.job.read_text(), "previous job")
        self.assertEqual(self.plist.read_bytes(), self.service)
        self.assertFalse(self.inactive.exists())
        self.assertIn("is ready", self.run_fixture())
        self.assertEqual(self.events, ["status"])

    def test_preserve_existing_plist_on_timeout(self):
        self.run_fixture()
        self.job.unlink()
        self.assertIn("did not respond", self.run_fixture(1, OUTCOME="offline"))
        self.assertEqual(self.events, ["bootstrap"] + ["status", "delay"] * 12 + ["bootout"])
        self.assertFalse(self.job.exists() or self.inactive.exists())
        self.assertEqual(self.plist.read_bytes(), self.service)
        self.assertIn("is ready", self.run_fixture())
        self.assertEqual(self.events, ["bootstrap", "status"])

    def test_offline(self):
        self.assertIn("did not respond", self.run_fixture(1, OUTCOME="offline"))
        self.assertEqual(self.events.count("bootstrap"), 1)
        self.assertEqual(self.events.count("status"), 12)
        self.assertEqual(self.events.count("delay"), 12)
        self.assertEqual(self.events[-1], "bootout")
        self.check_unwound_and_retry()

    def test_no_socket(self):
        self.assertIn("did not respond", self.run_fixture(1, OUTCOME="nosocket"))
        self.assertNotIn("status", self.events)
        self.assertEqual(self.events.count("delay"), 12)
        self.assertEqual(self.events[-1], "bootout")
        self.check_unwound_and_retry()

    def test_cli_routing(self):
        # Compile only the pure routing function, without FileManager, runner or app.
        source = (HERE.parent / "Sources/main.swift").read_text()
        body = source.split("enum BattControl {\n", 1)[1].split("    static var isInstalled:", 1)[0]
        self.assertEqual(hashlib.sha256(body.encode()).hexdigest(),
                         "ea8f95243bea2ccba5b740e363396e6038d5925640925943c3f76ca4d7ee44b9",
                         "Review changes to the pure command selection slice before running")
        checks = r'''
let managed = "/Library/PrivilegedHelperTools/com.local.batteryguard.batt"
let helper = managed + "/batt"
let brew = "/opt/homebrew/bin/batt"
let solo = "/usr/local/bin/batt"
for args in [["status"], ["adapter", "enable"], ["limit", "100"]] {
    precondition(BattControl.command(args, managedRegistered: true, executable: { _ in false }) == nil)
    precondition(BattControl.command(args, managedRegistered: false, executable: { $0 == helper }) == nil)
    precondition(BattControl.command(args, managedRegistered: false, executable: [helper, brew].contains)?.0 == brew)
    for paths in [[helper], [helper, brew, solo], [brew, solo], [solo]] {
        let result = BattControl.command(args, managedRegistered: true, executable: paths.contains)!
        let prefix = paths[0] == helper ? ["--daemon-socket=\(managed)/run/batt.sock"] : []
        precondition(result.0 == paths[0] && result.1 == prefix + args)
    }
}
'''
        swift = self.root / "routing.swift"
        swift.write_text("enum BattControl {\n" + body + "}\n" + checks)
        executable = self.root / "routing"
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "6", "-module-cache-path",
                        self.root / "modules", swift, "-o", executable], cwd=self.root, check=True,
                       env={"PATH": "/usr/bin:/bin", "TMPDIR": str(self.root)}, timeout=90)
        subprocess.run([executable], cwd=self.root, check=True, timeout=5)


if __name__ == "__main__":
    unittest.main(verbosity=2)
