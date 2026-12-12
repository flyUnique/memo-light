import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

script = Path(__file__).resolve().parents[2] / "scripts/test-ios-simulator.py"
spec = importlib.util.spec_from_file_location("ios_tests", script)
ios = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ios)

DEVICE = "3C45DA96-7B43-45CB-B7B4-F4BA16590EC8"
RUNTIME = {"platform": "iOS", "version": "26.5", "buildversion": "23F77", "identifier": "stable",
           "isAvailable": True, "name": "iOS 26.5"}
BROKEN = {**RUNTIME, "identifier": "broken", "version": "27.2", "buildversion": "24B8117", "name": "iOS 27.2"}
PHONE = {"name": "Memolight QA (iOS 26.5)", "udid": DEVICE, "state": "Shutdown", "isAvailable": True}


class SimulatorTests(unittest.TestCase):
    def select(self, udid, devices, runtimes=(BROKEN, RUNTIME)):
        inventory = {"runtimes": runtimes, "devices": devices}
        with patch.object(ios, "read_json", return_value=inventory):
            return ios.select_target(udid)

    def test_rejects_the_affected_build_before_boot_but_not_a_new_patch(self):
        with self.assertRaisesRegex(RuntimeError, "24B8117"):
            self.select(DEVICE, {"broken": [PHONE]})
        patch_runtime = {**BROKEN, "buildversion": "24B8118"}
        self.assertEqual(self.select(DEVICE, {"broken": [PHONE]}, [patch_runtime]), (DEVICE, patch_runtime))

    def test_default_uses_only_project_device_on_selected_runtime(self):
        devices = {"broken": [{**PHONE, "udid": "other"}], "stable": [PHONE]}
        self.assertEqual(self.select(None, devices), (DEVICE, RUNTIME))
        devices["stable"] = [{**PHONE, "name": "My phone"}]
        self.assertEqual(self.select(None, devices), (None, RUNTIME))
        with self.assertRaisesRegex(RuntimeError, "26.5"):
            self.select(None, devices, [BROKEN])

    def test_preexisting_session_is_not_touched(self):
        for requested in (None, DEVICE):
            with self.assertRaisesRegex(RuntimeError, "关机"):
                self.select(requested, {"stable": [{**PHONE, "state": "Booted"}]})

    def test_ambiguous_name_never_selects_an_arbitrary_device(self):
        with self.assertRaisesRegex(RuntimeError, "UDID"):
            self.select(None, {"stable": [PHONE, {**PHONE, "udid": "other"}]})

    def test_failed_boot_does_not_claim_ownership_of_device(self):
        with patch.object(ios, "command", side_effect=RuntimeError("busy")) as run:
            with self.assertRaisesRegex(RuntimeError, "busy"):
                with ios.booted(DEVICE):
                    self.fail("Session started after failed boot")
        self.assertEqual(run.call_count, 1)

    def test_early_exit_closes_only_our_device_without_retry(self):
        with patch.object(ios, "command") as run:
            with self.assertRaisesRegex(RuntimeError, "failure"):
                with ios.booted(DEVICE):
                    raise RuntimeError("failure")
        actions = [c.args[2:4] for c in run.call_args_list]
        self.assertEqual(actions, [("boot", DEVICE), ("bootstatus", DEVICE), ("shutdown", DEVICE)])

    def test_seeded_device_remains_reusable_if_startup_diagnostics_stop_the_run(self):
        with patch.object(ios, "command") as run:
            ios.prepare_new_device(DEVICE)
        self.assertEqual([c.args[2] for c in run.call_args_list], ["addmedia", "rename"])
        self.assertEqual(run.call_args.args[3:], (DEVICE, ios.DEFAULT_DEVICE))

    def test_incomplete_setup_does_not_register_as_reusable(self):
        with patch.object(ios, "command", side_effect=RuntimeError("import failed")) as run:
            with self.assertRaisesRegex(RuntimeError, "import failed"):
                ios.prepare_new_device(DEVICE)
        self.assertEqual([c.args[2] for c in run.call_args_list], ["addmedia"])

    def test_shared_simulator_service_incident_is_distinct_from_a_device_crash(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            report = {"coalitionName": "com.apple.CoreSimulator.CoreSimulatorService",
                      "procName": "SimAudioProcessorService", "exception": {"type": "EXC_BAD_ACCESS"}}
            (folder / "host.ips").write_text("{}\n" + json.dumps(report))
            self.assertEqual(ios.incidents(folder, DEVICE, 0), [("主机共享服务 SimAudioProcessorService", "EXC_BAD_ACCESS")])

    def test_diagnostics_are_device_scoped_and_separate_shutdown(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            for process, device in [("intelligencetasksd", DEVICE), ("tccd", DEVICE), ("unrelated", "other")]:
                report = {"coalitionName": "com.apple.CoreSimulator.SimDevice." + device,
                          "procName": process, "exception": {"type": "EXC_BREAKPOINT"}}
                if process == "tccd":
                    report["termination"] = {"indicator": "XPC_EXIT_REASON_SIGTERM_TIMEOUT"}
                (folder / (process + ".ips")).write_text("{}\n" + json.dumps(report))
            self.assertEqual(sorted(ios.incidents(folder, DEVICE, 0)), [
                ("intelligencetasksd", "EXC_BREAKPOINT"), ("tccd", "XPC_EXIT_REASON_SIGTERM_TIMEOUT")])
            self.assertFalse(ios.incidents(folder, DEVICE, 10**12))

    def test_no_empty_or_skipped_success(self):
        good = {"result": "Passed", "passedTests": 4, "totalTestCount": 4, "skippedTests": 0, "failedTests": 0}
        ios.require_passed(good)
        for change in ({"result": "Failed"}, {"passedTests": 3, "skippedTests": 1},
                       {"totalTestCount": 3, "passedTests": 3},
                       {"totalTestCount": 0, "passedTests": 0}, {"failedTests": 1}):
            with self.assertRaises(RuntimeError):
                ios.require_passed({**good, **change})

    def test_crash_during_xctest_stops_the_started_process_once(self):
        with patch.object(ios.subprocess, "Popen") as start, patch.object(ios, "incidents") as incidents:
            process = start.return_value.__enter__.return_value
            process.poll.return_value = None
            process.wait.side_effect = [ios.subprocess.TimeoutExpired("xcodebuild", 1), 75]
            incidents.return_value = [("intelligencetasksd", "EXC_BREAKPOINT")]
            with self.assertRaisesRegex(RuntimeError, "异常退出"):
                ios.run_tests(["xcodebuild"], DEVICE, 0)
            process.send_signal.assert_called_once()
            start.assert_called_once()

    def test_reuse_does_not_request_photos_unless_explicitly_enabled(self):
        flag = "TEST_RUNNER_MEMOLIGHT_REQUEST_PHOTOS"
        with patch.dict(ios.os.environ, {flag: "1"}), patch.object(ios.subprocess, "Popen") as start:
            process = start.return_value.__enter__.return_value
            process.wait.return_value = process.poll.return_value = 0
            ios.run_tests(["xcodebuild"], DEVICE, 0)
            self.assertEqual(start.call_args.kwargs["env"][flag], "0")
            ios.run_tests(["xcodebuild"], DEVICE, 0, request_photos=True)
            self.assertEqual(start.call_args.kwargs["env"][flag], "1")
