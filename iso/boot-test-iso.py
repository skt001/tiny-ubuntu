#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Boot tiny-ubuntu.iso as a UEFI CD-ROM in QEMU+OVMF and screendump it.

Usage: ./boot-test-iso.py [seconds] [tag]

Environment:
  QEMU_BIN     qemu-system-x86_64 binary (default: PATH, else the
               copied tree under ../workdata/qemu-diag/root/usr/bin/)
  OVMF_CODE    OVMF code fd   (default /usr/share/OVMF/OVMF_CODE_4M.fd)
  OVMF_VARS    OVMF vars template (default .../OVMF_VARS_4M.fd)
  SMP          vCPUs (default 1, mirrors the reported VM; use 4 to
               speed up TCG-only hosts -- boot path is identical)
  CPU_MODEL    QEMU CPU model (default qemu64; "max" speeds TCG)

The broken ISO reset-looped: serial showed repeated
"BdsDxe: starting Boot... / Reset System" and screenshots stayed
on the TianoCore splash. A fixed ISO shows resets=0 in the
serial log and reaches the live desktop (final screenshot).
This uses TCG when /dev/kvm is absent; it is not VirtualBox.
"""
import os
import shutil
import signal
import socket
import subprocess
import sys
import time

ROOT = os.path.abspath(os.path.dirname(__file__))
WORKDATA = os.path.abspath(os.path.join(ROOT, "..", "workdata"))


def find_qemu():
    if os.environ.get("QEMU_BIN"):
        return os.environ["QEMU_BIN"]
    on_path = shutil.which("qemu-system-x86_64")
    if on_path:
        return on_path
    copied = os.path.join(WORKDATA, "qemu-diag/root/usr/bin/qemu-system-x86_64")
    if os.path.exists(copied):
        return copied
    sys.exit("qemu-system-x86_64 not found (install qemu-system-x86 or set QEMU_BIN)")


def find_ovmf(name):
    env = os.environ.get(name)
    if env:
        return env
    key = "OVMF_CODE" if name == "OVMF_CODE" else "OVMF_VARS"
    for cand in (
        f"/usr/share/OVMF/{key}_4M.fd",
        os.path.join(WORKDATA, "qemu-diag/root/usr/share/OVMF", f"{key}_4M.fd"),
        "/usr/share/qemu/OVMF.fd",
    ):
        if os.path.exists(cand):
            return cand
    sys.exit(f"{key} firmware not found (install ovmf or set {name})")


def mon_cmd(cmd):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(5)
    s.connect(("127.0.0.1", 14445))
    time.sleep(0.2)
    try:
        s.recv(65536)
    except Exception:
        pass
    s.sendall((cmd + "\n").encode())
    time.sleep(0.4)
    try:
        s.recv(65536)
    except Exception:
        pass
    s.close()


def main():
    secs = int(sys.argv[1]) if len(sys.argv) > 1 else 280
    tag = sys.argv[2] if len(sys.argv) > 2 else time.strftime("%Y%m%d-%H%M%S")
    outdir = os.path.join(WORKDATA, "iso-work/boot-test-out", tag)
    os.makedirs(outdir, exist_ok=True)
    tmpdir = os.path.join(WORKDATA, "iso-work/boot-test-out/tmp")
    os.makedirs(tmpdir, exist_ok=True)
    os.environ["TMPDIR"] = tmpdir
    vars_fd = os.path.join(outdir, "OVMF_VARS.fd")
    shutil.copyfile(find_ovmf("OVMF_VARS"), vars_fd)
    iso = os.path.join(ROOT, "tiny-ubuntu.iso")
    cmd = [
        find_qemu(), "-m", "4096", "-smp", os.environ.get("SMP", "1"),
        "-accel", "tcg", "-cpu", os.environ.get("CPU_MODEL", "qemu64"),
        "-display", "none", "-machine", "pc", "-vga", "std",
        "-drive", f"if=pflash,format=raw,readonly=on,file={find_ovmf('OVMF_CODE')}",
        "-drive", f"if=pflash,format=raw,file={vars_fd}",
        "-boot", "order=d,menu=on",
        "-drive", f"file={iso},format=raw,if=ide,readonly=on,media=cdrom",
        "-serial", f"file:{os.path.join(outdir, 'serial.log')}",
        "-monitor", "tcp:127.0.0.1:14445,server,nowait",
    ]
    print("CMD:", " ".join(cmd), flush=True)
    proc = subprocess.Popen(
        cmd, stdout=open(os.path.join(outdir, "qemu.out"), "w"),
        stderr=subprocess.STDOUT)
    shots = [s for s in (10, 25, 45, 70, 100, 140, 190, 250) if s < secs]
    start = time.time()
    si = 0
    try:
        while time.time() - start < secs:
            if proc.poll() is not None:
                break
            el = time.time() - start
            if si < len(shots) and el >= shots[si]:
                ppm = os.path.join(outdir, f"shot{si}_{shots[si]}s.ppm")
                try:
                    mon_cmd(f"screendump {ppm}")
                    print(f"t={el:.0f}s shot {ppm}", flush=True)
                except Exception as e:
                    print(f"t={el:.0f}s shot failed: {e}", flush=True)
                si += 1
            time.sleep(1)
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
    try:
        from PIL import Image
        import glob
        for p in glob.glob(os.path.join(outdir, "*.ppm")):
            Image.open(p).save(p[:-4] + ".png")
    except Exception as e:
        print("PNG conversion skipped:", e)
    serial = open(os.path.join(outdir, "serial.log"), errors="replace").read()
    resets = serial.count("Reset System")
    print(f"RESULT resets={resets} outdir={outdir}")
    print("Check the last shot*.png: fixed ISO reaches the live desktop;" \
          " broken ISO stays on the TianoCore splash with resets > 0.")


if __name__ == "__main__":
    main()
