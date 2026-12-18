#!/usr/bin/env python3
"""Run the installer against isolated app fixtures without replacing FocusBeacon."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid

project = Path(__file__).resolve().parent.parent
root = Path(tempfile.mkdtemp(prefix="focusbeacon-installer-")).resolve()
identifier = "local.yjl.FocusBeacon.UpdateTest." + uuid.uuid4().hex
live_pids = set()


def command(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True, timeout=120)


def wait_for(predicate, seconds=15):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        result = predicate()
        if result:
            return result
        time.sleep(0.1)
    raise AssertionError("Timed out waiting for fixture")


def current():
    path = root / "running.json"
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text())
        pid = data["pid"]
        args = command("/bin/ps", "-p", str(pid), "-o", "args=").stdout.strip()
        if args.startswith(str(destination / "Contents/MacOS/FocusBeacon")):
            live_pids.add(pid)
            return data
    except (ValueError, KeyError, subprocess.CalledProcessError, FileNotFoundError):
        return None
    return None


def stop(pid, child=None):
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    if child:
        child.wait(timeout=5)
    else:
        def exited():
            try:
                os.kill(pid, 0)
                return False
            except ProcessLookupError:
                return True
        wait_for(exited, 5)
    live_pids.discard(pid)


def bundle(path, version):
    (path / "Contents/MacOS").mkdir(parents=True)
    shutil.copy2(root / "fixture", path / "Contents/MacOS/FocusBeacon")
    metadata = {
        "CFBundleIdentifier": identifier, "CFBundleExecutable": "FocusBeacon",
        "CFBundleName": "Update Test", "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version, "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "14.0", "LSUIElement": True,
        "FixtureDirectory": str(root)
    }
    (path / "Contents/Info.plist").write_bytes(plistlib.dumps(metadata))
    command("/usr/bin/codesign", "--force", "--sign", "-", str(path))


def transaction(version, pid):
    job = root / ("job-" + version)
    app = job / "payload/焦点灯.app"
    bundle(app, version)
    plan = {
        "parentPID": pid, "destination": destination.as_uri(),
        "prepared": {
            "directory": job.as_uri(),
            "release": {
                "version": version, "download": "https://github.com/ryder-001/FocusBeacon",
                "releasePage": "https://github.com/ryder-001/FocusBeacon",
                "bytes": 1, "sha256": "0" * 64
            }
        }
    }
    file = job / "plan.json"
    file.write_text(json.dumps(plan))
    process = subprocess.Popen([str(root / "installer"), str(file)],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    def ready():
        if (job / "installer-ready").exists():
            return True
        if process.poll() is not None:
            receipt = job / "installation.json"
            raise AssertionError(receipt.read_text() if receipt.exists() else "Installer rejected plan")
        return False
    wait_for(ready)
    return process, job


try:
    source = project.joinpath("UpdateCore.swift").read_text()
    source = source.replace('static let identifier = "local.yjl.FocusBeacon"',
                            'static let identifier = "' + identifier + '"')
    assert identifier in source
    (root / "UpdateCore.swift").write_text(source)
    command("swiftc", str(root / "UpdateCore.swift"),
            str(project / "Tools/UpdateInstaller.swift"), "-o", str(root / "installer"))
    (root / "Fixture.swift").write_text(r"""
import Cocoa
@main struct Fixture {
    @MainActor static func main() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as! String
        if version == "1.2" { exit(7) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let directory = Bundle.main.object(forInfoDictionaryKey: "FixtureDirectory") as! String
        let data = try! JSONSerialization.data(withJSONObject: ["version": version, "pid": ProcessInfo.processInfo.processIdentifier])
        try! data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("running.json"), options: .atomic)
        app.run()
    }
}
""")
    command("swiftc", "-parse-as-library", str(root / "Fixture.swift"), "-o", str(root / "fixture"))
    destination = root / "Installed/焦点灯.app"
    bundle(destination, "1.0")
    child = subprocess.Popen([str(destination / "Contents/MacOS/FocusBeacon")],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    first = wait_for(lambda: current())
    assert first["version"] == "1.0" and first["pid"] == child.pid
    installer, job = transaction("1.1", child.pid)
    stop(child.pid, child)
    assert installer.wait(timeout=35) == 0
    receipt = json.loads((job / "installation.json").read_text())
    assert receipt["status"] == "installed"
    second = wait_for(lambda: (value := current()) and value["version"] == "1.1" and value)
    installer, failed_job = transaction("1.2", second["pid"])
    stop(second["pid"])
    assert installer.wait(timeout=40) == 1
    failure = json.loads((failed_job / "installation.json").read_text())
    assert failure["status"] == "rolledBack", failure
    restored = wait_for(lambda: (value := current()) and value["version"] == "1.1" and value)
    stop(restored["pid"])
    print("通过：安装助手握手、等待旧版退出、替换、重启成功；新版退出失败后自动回退并重开旧版。")
    print("测试应用标识", identifier)
    shutil.rmtree(root)
except Exception:
    print("安装测试未通过，保留现场", root, file=sys.stderr)
    raise
finally:
    for pid in list(live_pids):
        try:
            stop(pid)
        except (ProcessLookupError, AssertionError):
            pass
