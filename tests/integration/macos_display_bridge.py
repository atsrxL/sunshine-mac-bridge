"""Build and exercise the macOS IPC client against a private fake bridge.

Run from the Sunshine root with one argument, a scratch directory.
Only the test binary links a substitute for getpwuid_r().
"""
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import time


DRIVER = r"""
#import <Foundation/Foundation.h>
#include "display_bridge.h"
#include <cassert>
#include <thread>

#include <pwd.h>
#include <unistd.h>
int SDBTestUser(uid_t uid, passwd *entry, char *buf, size_t size, passwd **result) {
  assert(uid == geteuid() && size >= 2);
  buf[0] = '.';
  buf[1] = 0;
  entry->pw_dir = buf;
  *result = entry;
  return 0;
}
int main(int argc, char **argv) {
  using namespace display_bridge;
  assert(!startup_probe_active());
  assert(probe_at_startup(+[] {
    assert(startup_probe_active());
    std::thread other([] { assert(!startup_probe_active()); });
    other.join();
    return 42;
  }) == 42);
  assert(!startup_probe_active());
  std::string_view kind(argv[1]);
  if (kind == "off") {
    assert(!enabled() && !admission_lock().owns_lock() && !target());
    return 0;
  }
  assert(enabled());
  auto a = lease::acquire(3040, 1904, 60000, false, argv[2]);
  if (kind == "reject") {
    assert(!a && !target());
    return 0;
  }
  assert(a && a->prepared && target() == 73);
  if (kind == "confirm-fails") {
    assert(!a->confirm(3040, 1904, 60, false));
    return 0;
  }
  assert(a->confirm(3040, 1904, 60, false));
  if (kind == "retry") {
    a.reset();
    std::this_thread::sleep_for(std::chrono::seconds(2));
    assert(!target());
    return 0;
  }
  auto b = lease::acquire(1920, 1080, 60, false, "");
  assert(b && !b->prepared);
  assert(!b->confirm(1920, 1080, 60, false));
  assert(!b->confirm(3040, 1904, 120, false));
  assert(!b->confirm(3040, 1904, 60, true));
  a.reset();
  assert(target() == 73 && b->confirm(3040, 1904, 60, false));
  b.reset();
  assert(!target());
  auto c = lease::acquire(0, 0, 0, false, "");
  assert(c && c->prepared && c->confirm(1920, 1080, 60, false));
}
"""


def run(work, exe, case, responses, name="", expected_name="", perm=0o600):
    path = ".sunshine-display-bridge/control.sock"
    server = socket.socket(socket.AF_UNIX)
    seen_ids = set()
    generations = []
    try:
        server.bind(path)
        os.chmod(path, perm)
        server.listen()
        server.settimeout(6)
        env = dict(os.environ, HOME=str(work / "sunshine-state"), SUNSHINE_DISPLAY_BRIDGE="01" if case == "off" else "1")
        child = subprocess.Popen([exe, case, name], cwd=work, env=env)
        try:
            for op, mutation in responses:
                conn, _ = server.accept()
                with conn, conn.makefile("rb") as reader:
                    conn.settimeout(3)
                    line = reader.readline(4097)
                    assert len(line) <= 4096 and line.endswith(b"\n")
                    r = json.loads(line)
                    assert r["op"] == op and r["v"] == 1
                    assert r["id"] not in seen_ids
                    seen_ids.add(r["id"])
                    for k in ["id", "session"]:
                        assert re.fullmatch(r"[A-Za-z0-9_-]{1,64}", r[k])
                    if op == "prepare":
                        if generations and r["session"] == generations[-1]:
                            assert (r["width"], r["height"], r["fps"]) == (1920, 1080, 60)
                        elif generations:
                            assert r["session"] != generations[-1] and r["width"] == r["height"] == r["fps"] == 0
                        else:
                            assert (r["width"], r["height"], r["fps"]) == (3040, 1904, 60000)
                        assert r["hdr"] is False and r["client"] == (expected_name if not generations else "")
                        generations.append(r["session"])
                    else:
                        if op == "confirm":
                            assert r.pop("fps") == (120 if mutation == "too-fast" else 60)
                        assert set(r) == {"v", "id", "session", "op"}
                        assert r["session"] == generations[-1]
                    reply = {"v": 1, "id": r["id"], "ok": True}
                    if op != "restore":
                        reply["display"] = 73
                    if mutation == "too-fast":
                        reply["ok"] = False
                    if isinstance(mutation, dict):
                        reply.update(mutation)
                    payload = json.dumps(reply).encode()
                    if mutation in ("limit", "oversize"):
                        payload = payload.ljust(4095 if mutation == "limit" else 4096)
                    if mutation == "extra":
                        payload += b"\n{}"
                    if mutation == "stall":
                        time.sleep(8.3 if op == "prepare" else 1.8)
                        conn.settimeout(0.1)
                        assert conn.recv(1) == b""  # The client's deadline closed the socket.
                        continue
                    if mutation == "close":
                        continue
                    conn.sendall(payload[:2])
                    conn.sendall(payload[2:] + b"\n")
            assert child.wait(timeout=4) == 0
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
    finally:
        server.close()
        os.unlink(path)


def main():
    source = Path("src/platform/macos").resolve()
    scratch = Path(sys.argv[1]).resolve()
    scratch.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=scratch) as name:
        work = Path(name)
        os.chdir(work)
        root = Path(".sunshine-display-bridge")
        root.mkdir(mode=0o700)
        driver = work / "driver.mm"
        driver.write_text(DRIVER)
        exe = work / "driver"
        subprocess.run(["xcrun", "clang++", "-std=c++23", "-Dgetpwuid_r=SDBTestUser",
                        "-I", source, source / "display_bridge.mm", driver,
                        "-framework", "AppKit", "-o", exe], check=True)
        try:
            steps = [("prepare", "limit"), ("confirm", None), ("prepare", None), ("confirm", "too-fast"), ("confirm", None),
                     ("restore", None), ("prepare", None), ("confirm", None), ("restore", None)]
            run(work, exe, "ok", steps, "平板", "平板")
            run(work, exe, "ok", steps, "é" * 64, "é" * 64)
            run(work, exe, "ok", steps, "é" * 65)
            run(work, exe, "ok", steps, "bad\nname")
            run(work, exe, "retry", [("prepare", None), ("confirm", None),
                                     ("restore", "close"), ("restore", None)])
            run(work, exe, "off", [])
            run(work, exe, "reject", [], perm=0o660)
            root.chmod(0o750)
            run(work, exe, "reject", [])
            root.chmod(0o700)
            for bad in ["oversize", "extra", "close", "stall", {"id": "old"}, {"v": 2}, {"v": True},
                        {"ok": False, "error": "busy"}, {"ok": 1}, {"display": 0},
                        {"display": 2**32}, {"display": -1}, {"display": True}, {"display": 73.1}]:
                run(work, exe, "reject", [("prepare", bad), ("restore", None)])
            for bad in ["stall", {"display": 72}]:
                run(work, exe, "confirm-fails", [("prepare", None), ("confirm", bad), ("restore", None)])

            # A split host must never be able to supply the integrated build's
            # display, even when it owns a private socket under the same UID.
            subprocess.run(["xcrun", "clang++", "-std=c++23", "-Dgetpwuid_r=SDBTestUser",
                            "-DSUNSHINE_MACOS_BRIDGE=1", "-I", source,
                            source / "display_bridge.mm", driver, "-framework", "AppKit", "-o", exe], check=True)
            run(work, exe, "reject", [])
            subprocess.run([exe, "off", ""], env=dict(os.environ, SUNSHINE_DISPLAY_BRIDGE="0"), check=True)
            print("PASS: startup scope, enable switch, framing, credentials path permissions, "
                  "request correlation, field types, names, timeouts, host PID and shared lease lifetime")
        finally:
            os.chdir(scratch)


if __name__ == "__main__":
    main()
