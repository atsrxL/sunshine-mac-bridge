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
#include <fstream>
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
  if (kind == "deferred" || kind == "deferred-fixed" || kind == "deferred-reject") {
    auto claim = lease::acquire(0, 0, 0, false, argv[2]);
    assert(claim && claim->prepared && target() == 73);
    assert(claim->confirm(1516, 1904, 60, false) == (kind != "deferred-reject"));
    if (kind == "deferred") {
      assert(video_size() == std::make_pair(1516, 1904) && target() == 88);
    } else if (kind == "deferred-fixed") {
      assert(video_size() == std::make_pair(1600, 1002) && target() == 73);
    }
    return 0;
  }
  if (kind == "rates") {
    auto claim = lease::acquire(3040, 1904, 90000, false, argv[2]);
    assert(claim);
    for (int invalid : {-1, 0, 1, 1001, 59940}) {
      assert(!claim->confirm(3040, 1904, invalid, false));
    }
    for (int fps : {24, 30, 90, 120, 144, 240}) {
      assert(claim->confirm(3040, 1904, fps, false));
    }
    return 0;
  }
  std::string failure = "stale";
  auto a = lease::acquire(3040, 1904, 60000, false, argv[2], &failure);
  if (kind == "diagnostic" || kind == "redact") {
    assert(!a && failure == (kind == "diagnostic" ? "virtual_not_active" : ""));
    return 0;
  }
  if (kind == "reject") {
    assert(!a && !target());
    return 0;
  }
  assert(a && a->prepared && target() == 73 && failure.empty());
  const auto original = a->resize_token;
  assert(can_resize(original) && !can_resize(0));
  assert(!owns_generation("") && !owns_generation("retired"));
  std::string generation;
  std::ifstream("fixture-generation") >> generation;
  assert(owns_generation(generation));
  const auto resize = [original](int w, int h) { return reconfigure(original, w, h); };
  if (kind == "confirm-fails") {
    assert(!a->confirm(3040, 1904, 60, false));
    return 0;
  }
  assert(a->confirm(3040, 1904, 60, false));
  if (kind == "remembered") {
    assert(video_size() == std::make_pair(1488, 2266));
    const auto before = mode_generation();
    assert(sync_mode(before) == sync_status_e::reinit);
    assert(video_size() == std::make_pair(1488, 2266));
    return 0;
  }
  if (kind == "dynamic") {
    assert(mirror_sink() == 3);
    const auto g0 = mode_generation();
    assert(video_size() == std::make_pair(3040, 1904));
    // Even a same-size request is remembered by the bridge without restarting capture.
    assert(resize(3040, 1904));
    assert(mode_generation() == g0);
    // A fixed size can also return the original mode for a different request.
    assert(resize(1516, 1904));
    assert(mode_generation() == g0 && video_size() == std::make_pair(3040, 1904));
    // Reject invalid dimensions locally.
    assert(!resize(0, 1080) && !resize(1920, -2));
    // Reconfigure rotates 3040x1904 -> 1904x3040 and can move display ID.
    assert(resize(1904, 3040));
    assert(!mirror_sink());
    const auto g1 = mode_generation();
    assert(g1 > g0 && target() == 88 && video_size() == std::make_pair(1904, 3040));
    // sync_mode sees generation already advanced relative to g0 without IPC.
    assert(sync_mode(g0) == sync_status_e::reinit);
    // sync_mode at current generation queries bridge: unchanged, then external change, then invalid.
    assert(sync_mode(g1) == sync_status_e::unchanged);
    assert(sync_mode(g1) == sync_status_e::reinit);
    const auto g2 = mode_generation();
    assert(g2 > g1 && target() == 88 && video_size() == std::make_pair(2560, 1440));
    assert(sync_mode(g2) == sync_status_e::invalid);
    // Multi-owner rejects client-driven reconfigure.
    auto b = lease::acquire(2560, 1440, 60, false, "");
    assert(b && !b->prepared && !can_resize(original) && !can_resize(b->resize_token));
    assert(!resize(1920, 1080));
    b.reset();
    assert(can_resize(original));
    // Bridge rejection keeps existing target and size intact.
    assert(!resize(1920, 1080));
    assert(target() == 88 && video_size() == std::make_pair(2560, 1440));
    wait_for_reconfigure();
    a.reset();
    assert(!target());
    return 0;
  }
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
  assert(!can_resize(original) && !can_resize(b->resize_token));
  assert(!resize(3040, 1904));
  assert(target() == 73 && b->confirm(3040, 1904, 60, false));
  b.reset();
  assert(!target());
  auto c = lease::acquire(0, 0, 0, false, "");
  assert(c && c->prepared && c->confirm(1920, 1080, 60, false));
  assert(can_resize(c->resize_token) && !can_resize(original));
  assert(!owns_generation(generation));
  std::ifstream("fixture-generation") >> generation;
  assert(owns_generation(generation));
  // Late callbacks must fail even when the new session uses the same display ID and size.
  assert(!resize(1920, 1080) && !resize(1080, 1920));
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
                            if case == "dynamic":
                                assert (r["width"], r["height"], r["fps"]) == (2560, 1440, 60)
                            else:
                                assert (r["width"], r["height"], r["fps"]) == (1920, 1080, 60)
                        elif generations or case.startswith("deferred"):
                            assert r["session"] not in generations and r["width"] == r["height"] == r["fps"] == 0
                        else:
                            assert (r["width"], r["height"], r["fps"]) == (3040, 1904, 90000 if case == "rates" else 60000)
                        assert r["hdr"] is False and r["client"] == (expected_name if not generations else "")
                        assert r["rememberMode"] is bool(generations or not name or expected_name)
                        generations.append(r["session"])
                        Path("fixture-generation").write_text(r["session"])
                    elif op == "reconfigure":
                        if case.startswith("deferred"):
                            assert (r["width"], r["height"]) == (1516, 1904)
                        elif len(generations) > 1:
                            assert (r["width"], r["height"]) == (1920, 1080)
                        assert set(r) == {"v", "id", "session", "op", "width", "height"}
                        assert r["session"] == generations[-1]
                    elif op == "sync":
                        assert set(r) == {"v", "id", "session", "op"}
                        assert r["session"] == generations[-1]
                    else:
                        if op == "confirm":
                            assert r.pop("fps") == (mutation if case == "rates" else 120 if mutation == "join-rejected" else 60)
                        assert set(r) == {"v", "id", "session", "op"}
                        assert r["session"] == generations[-1]
                    reply = {"v": 1, "id": r["id"], "ok": True}
                    if op != "restore":
                        reply["display"] = 73
                    if mutation == "mirror-switch":
                        # Sync waits behind the physical mirror transaction in the same Swift queue.
                        time.sleep(2.1)
                        reply.update(display=88, width=1904, height=3040, fps=60, hiDPI=True, generation=2)
                    if mutation == "join-rejected":
                        reply["ok"] = False
                    if isinstance(mutation, dict):
                        reply.update(mutation)
                    payload = json.dumps(reply).encode()
                    if mutation in ("limit", "oversize"):
                        payload = payload.ljust(4095 if mutation == "limit" else 4096)
                    if mutation == "extra":
                        payload += b"\n{}"
                    if mutation == "stall":
                        time.sleep(11.8 if op == "prepare" else 1.8)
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
            run(work, exe, "rates", [("prepare", None)] +
                [("confirm", fps) for fps in (24, 30, 90, 120, 144, 240)] + [("restore", None)])
            for case, reason in [("diagnostic", "virtual_not_active:rollback:no_recovery_output"),
                                 ("redact", "<untrusted>"), ("redact", "a" * 65)]:
                run(work, exe, case, [("prepare", {"ok": False, "error": reason}), ("restore", None)])
            steps = [("prepare", "limit"), ("confirm", None), ("prepare", None), ("confirm", "join-rejected"), ("confirm", None),
                     ("restore", None), ("prepare", None), ("confirm", None),
                     ("reconfigure", dict(width=1920, height=1080)), ("restore", None)]
            for case, result in [
                ("deferred", dict(width=1516, height=1904, display=88, generation=2)),
                ("deferred-fixed", dict(width=1600, height=1002, generation=1)),
                ("deferred-reject", dict(ok=False, error="unsupported_dimensions")),
            ]:
                initial = dict(width=1600, height=1002, generation=1) if case == "deferred-fixed" else dict(width=3040, height=1904, generation=1)
                run(work, exe, case, [("prepare", initial), ("confirm", initial),
                                      ("reconfigure", result), ("restore", None)], "Tablet", "Tablet")
            run(work, exe, "ok", steps, "平板", "平板")
            run(work, exe, "ok", steps, "é" * 64, "é" * 64)
            run(work, exe, "ok", steps, "é" * 65)
            run(work, exe, "ok", steps, "bad\nname")
            dynamic_steps = [
                ("prepare", {"display": 73, "mirrorSink": 3, "width": 3040, "height": 1904, "fps": 60, "hiDPI": True, "generation": 1}),
                ("confirm", {"display": 73, "mirrorSink": 3, "width": 3040, "height": 1904, "fps": 60, "hiDPI": True, "generation": 1}),
                ("reconfigure", {"display": 73, "mirrorSink": 3, "width": 3040, "height": 1904, "generation": 1}),
                ("reconfigure", {"display": 73, "mirrorSink": 3, "width": 3040, "height": 1904, "generation": 1}),
                ("reconfigure", {"display": 88, "width": 1904, "height": 3040, "fps": 60, "hiDPI": True, "generation": 2}),
                ("sync", "mirror-switch"),
                ("sync", {"display": 88, "width": 2560, "height": 1440, "fps": 60, "hiDPI": True, "generation": 3}),
                ("sync", {"ok": False, "error": "display_changed"}),
                ("prepare", {"display": 88, "width": 2560, "height": 1440, "fps": 60, "hiDPI": True, "generation": 3}),
                ("reconfigure", {"ok": False, "error": "virtual_reconfigure"}),
                ("restore", None),
            ]
            run(work, exe, "dynamic", dynamic_steps, "roth", "roth")
            remembered = dict(width=1488, height=2266, fps=60, hiDPI=False, generation=1)
            run(work, exe, "remembered", [
                ("prepare", remembered), ("confirm", remembered),
                ("sync", dict(remembered, hiDPI=True, generation=2)), ("restore", None),
            ], "Tablet", "Tablet")
            run(work, exe, "retry", [("prepare", None), ("confirm", None),
                                     ("restore", "close"), ("restore", None)])
            run(work, exe, "off", [])
            run(work, exe, "reject", [], perm=0o660)
            root.chmod(0o750)
            run(work, exe, "reject", [])
            root.chmod(0o700)
            for bad in ["oversize", "extra", "close", "stall", {"id": "old"}, {"v": 2}, {"v": True},
                        {"ok": False, "error": "busy"}, {"ok": 1}, {"display": 0},
                        {"mirrorSink": 73}, {"mirrorSink": True}, {"mirrorSink": 0},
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
