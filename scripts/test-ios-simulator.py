#!/usr/bin/env python3
"""Run Memolight's hosted XCTest suite on a dedicated iOS simulator."""

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
DERIVED = ROOT / ".build/ios-simulator"
DEFAULT_DEVICE = "Memolight QA (iOS 26.5)"
REPORTS = Path.home() / "Library/Logs/DiagnosticReports"


def command(*args, timeout=300):
    subprocess.run(args, cwd=ROOT, timeout=timeout, check=True)


def read_json(*args):
    return json.loads(subprocess.check_output(args, cwd=ROOT, timeout=30))


def select_target(udid):
    inventory = read_json("xcrun", "simctl", "list", "-j")
    for runtime in inventory["runtimes"]:
        if runtime["platform"] != "iOS" or not runtime["isAvailable"]:
            continue
        if not udid and runtime["version"] != "26.5":
            continue
        devices = inventory["devices"].get(runtime["identifier"], [])
        matches = [d for d in devices if d["isAvailable"] and (
            d["udid"] == udid if udid else d["name"] == DEFAULT_DEVICE)]
        if len(matches) > 1:
            raise RuntimeError("存在同名的测试模拟器，请指定 UDID。")
        if matches:
            # Apple's XPCPeerRequirement traps on this build even before the test host launches.
            if runtime["buildversion"] == "24B8117":
                raise RuntimeError("iOS 27.2 (24B8117) 存在系统服务崩溃。请省略 UDID 使用专用 iOS 26.5 模拟器。")
            if matches[0]["state"] != "Shutdown":
                raise RuntimeError("请指定已关机的专用测试模拟器。")
            return matches[0]["udid"], runtime
        if not udid:
            return None, runtime
    if udid:
        raise RuntimeError("没有找到指定的可用 iOS 模拟器。")
    raise RuntimeError("请先用 Xcode 安装 iOS 26.5 模拟器运行时，或指定其他可用测试设备的 UDID。")


@contextmanager
def booted(udid):
    command("xcrun", "simctl", "boot", udid, timeout=60)
    try:
        command("xcrun", "simctl", "bootstatus", udid, timeout=120)
        yield
    finally:
        command("xcrun", "simctl", "shutdown", udid, timeout=60)


def prepare_new_device(udid):
    # simctl's Photos grant can leave PhotoKit readWrite access undetermined on 26.5.
    command("xcrun", "simctl", "addmedia", udid, ROOT / "Prototype/assets/lake.jpg")
    # Keep the initialized device for investigation even if a startup report interrupts testing.
    command("xcrun", "simctl", "rename", udid, DEFAULT_DEVICE)


def incidents(folder, udid, start):
    found = []
    for path in folder.glob("*.ips"):
        try:
            if path.stat().st_mtime < start:
                continue
            with path.open() as report:
                report.readline()  # The first line is the IPS metadata, followed by the report.
                body = json.load(report)
        except (FileNotFoundError, json.JSONDecodeError):
            continue  # CrashReporter can still be writing during the observation period.
        group = body.get("coalitionName")
        process = body.get("procName", "未知进程")
        if group == "com.apple.CoreSimulator.CoreSimulatorService":
            process = "主机共享服务 " + process
        elif group != "com.apple.CoreSimulator.SimDevice." + udid:
            continue
        reason = body.get("termination", {}).get("indicator")
        if reason != "XPC_EXIT_REASON_SIGTERM_TIMEOUT":
            reason = body.get("exception", {}).get("type", reason)
        found.append((process, reason))
    return found


def require_passed(summary):
    # Three pairing cases and the PhotoKit case must all run.
    if (summary["result"] != "Passed" or summary["skippedTests"] or summary["failedTests"]
            or summary["passedTests"] != summary["totalTestCount"] or summary["passedTests"] < 4):
        raise RuntimeError("测试未完整通过。请核对测试结果及样张。首次授权请使用 --request-photos。")


def run_tests(args, udid, start, request_photos=False):
    deadline = time.monotonic() + 300
    env = os.environ.copy()
    env["TEST_RUNNER_MEMOLIGHT_REQUEST_PHOTOS"] = "1" if request_photos else "0"
    with subprocess.Popen(args, cwd=ROOT, env=env) as process:
        try:
            while True:
                try:
                    code = process.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    if incidents(REPORTS, udid, start):
                        raise RuntimeError("测试期间检测到异常退出，停止本次测试。")
                    if time.monotonic() >= deadline:
                        raise RuntimeError("测试超时，请检查测试日志。")
                    continue
                if code:
                    raise subprocess.CalledProcessError(code, args)
                return
        finally:
            if process.poll() is None:
                process.send_signal(signal.SIGINT)
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()


def main():
    parser = argparse.ArgumentParser(description="运行 iOS 测试。首次运行会创建项目专用的 iOS 26.5 模拟器并配置测试相册。")
    parser.add_argument("udid", nargs="?", type=str.upper, help="也可指定已有样张和相册授权的已关机测试模拟器")
    parser.add_argument("--check", action="store_true", help="只检查运行时及目标，不创建或启动设备")
    parser.add_argument("--request-photos", action="store_true", help="在尚未授权的测试设备上显示系统相册授权请求")
    parser.add_argument("--observe-seconds", type=int, help="启动完成后观察的秒数，默认首次 65 秒，复用时 12 秒")
    args = parser.parse_args()
    if args.observe_seconds is not None and args.observe_seconds < 0:
        parser.error("观察时间不能为负数。")
    udid, runtime = select_target(args.udid)
    print(runtime["name"], runtime["buildversion"], "复用已有测试设备" if udid else "待创建专用测试设备", flush=True)
    if args.check:
        return

    build = ("xcodebuild", "-project", "Memolight.xcodeproj", "-scheme", "Memolight iOS",
             "-derivedDataPath", DERIVED, "-disableAutomaticPackageResolution", "CODE_SIGNING_ALLOWED=NO")
    command(*build, "build-for-testing", "-destination", "generic/platform=iOS Simulator", timeout=900)
    # Recheck ownership after compilation. Never shut down a session started by someone else.
    udid, runtime = select_target(args.udid)
    new_device = udid is None
    result = Path(tempfile.mkdtemp(prefix="ios-tests.", dir=ROOT / ".build")) / "Tests.xcresult"
    if new_device:
        # An interrupted first run must not leave an unprepared device under the reusable name.
        udid = subprocess.check_output(
            ["xcrun", "simctl", "create", "Memolight " + result.parent.name, "com.apple.CoreSimulator.SimDeviceType.iPhone-17e",
             runtime["identifier"]], text=True, timeout=60).strip()
    print("测试结果", result.relative_to(ROOT), flush=True)
    start = time.time()
    try:
        with booted(udid):
            if new_device:
                prepare_new_device(udid)
            if args.request_photos or new_device:
                print("请在 Device Hub 中选择该测试设备。若出现光影拾记的相册请求，请确认测试相册的完全访问。", flush=True)
            wait = args.observe_seconds if args.observe_seconds is not None else (65 if new_device else 12)
            end = time.monotonic() + wait
            while True:
                if incidents(REPORTS, udid, start):
                    raise RuntimeError("启动期间检测到异常退出，停止本次测试。")
                if time.monotonic() >= end:
                    break
                time.sleep(1)
            run_tests([*build, "test-without-building", "-destination", "id=" + udid,
                       "-parallel-testing-enabled", "NO", "-resultBundlePath", result], udid, start,
                      request_photos=args.request_photos or new_device)
            summary = read_json("xcrun", "xcresulttool", "get", "test-results", "summary", "--path", result)
            require_passed(summary)
            print("已通过的测试数", summary["passedTests"], flush=True)
    finally:
        time.sleep(4)  # Shutdown reports arrive after simctl exits.
        reports = incidents(REPORTS, udid, start)
        for process, reason in reports:
            print("异常退出", process, reason, file=sys.stderr)
    if reports:
        raise RuntimeError("本次模拟器会话出现异常退出，已保留诊断报告。")
    print("本次测试及关机期间未发现该模拟器及主机模拟器共享服务新增的异常退出报告。")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, subprocess.SubprocessError, OSError) as error:
        sys.exit(str(error))
