#!/usr/bin/env python3
"""board_p2b_linux.py —— 全系统 ISA28 Linux 上板:等串口→等LDR1→灌镜像→跳转→采集+交互。
前置:genesys2_isa28_linux.bit 已烧(BIT_DIV=24→1M baud),好线在 UART 口,SW0=上。
"""
import struct, sys, time
import serial

STAGE = r"C:\qsoc_fpga\stage2"
import argparse
_ap = argparse.ArgumentParser()
_ap.add_argument("--kernel-seg", default="p2b_linux_1_0x80400000.bin")
_a = _ap.parse_args()
SEGS = [("p2b_linux_0_0x80000000.bin", 0x80000000),
        (_a.kernel_seg, 0x80400000),
        ("p2b_linux_2_0x83000000.bin", 0x83000000)]

def log(s):
    print(s, flush=True)

# 等 COM4 出现(用户换线中)
ser = None
deadline = time.time() + 600
while time.time() < deadline and ser is None:
    try:
        ser = serial.Serial("COM4", 1000000, timeout=0.05)
    except Exception:
        time.sleep(2)
assert ser, "600 秒内没等到 COM4——UART 线插好了吗?"
log("[uart] COM4 已打开 @1M baud,等 LDR1(请按板上复位键)...")

def read_avail():
    n = ser.in_waiting
    return ser.read(n) if n else b""

buf = b""
deadline = time.time() + 20
while time.time() < deadline and b"LDR1" not in buf:
    buf += read_avail()
    time.sleep(0.02)
if b"LDR1" in buf:
    log("[uart] LDR1 就绪")
else:
    log(f"[uart] 没收到 LDR1(烧写复位时端口未开,横幅已飞),直接探活")
time.sleep(0.2)
ser.reset_input_buffer()

def expect_k(what):
    d = b""
    t0 = time.time()
    while time.time() - t0 < 15 and not d:
        d = ser.read(1)
    assert d == b"K", f"{what} 失败: {d!r}"

ser.write(b"T" + struct.pack("<II", 0x80000000, 0x100000))
expect_k("DDR 自测")
log("[test] DDR 自测 PASS")

for fn, addr in SEGS:
    data = open(STAGE + "\\" + fn, "rb").read()
    t0 = time.time()
    off = 0
    while off < len(data):
        seg = data[off:off + 60000]
        ser.write(b"R" + struct.pack("<II", addr + off, len(seg)))
        ser.write(seg)
        ser.write(struct.pack("<I", sum(seg) & 0xFFFFFFFF))
        expect_k(f"段 0x{addr+off:08X}")
        off += len(seg)
    log(f"[load] {fn} → 0x{addr:08X} ({len(data)}B, {time.time()-t0:.0f}s)")

log("[go] 跳转 0x80000000,采集启动输出...")
ser.write(b"G" + struct.pack("<I", 0x80000000))

out = b""
t0 = time.time()
shell_seen = False
cmds = [b"uname -a\r", b"echo ISA28_$((1+1))_OK\r", b"ls /bin | head -3\r"]
next_cmd = 0
last_rx = time.time()
while time.time() - t0 < 240:
    d = read_avail()
    if d:
        out += d
        sys.stdout.write(d.decode("utf-8", "replace")); sys.stdout.flush()
        last_rx = time.time()
    if not shell_seen and b"busybox shell ready" in out:
        shell_seen = True
        log("\n[shell] ★ shell 就绪,开始交互测试")
        time.sleep(2)
    if shell_seen and next_cmd < len(cmds) and time.time() - last_rx > 2:
        for ch in cmds[next_cmd]:
            ser.write(bytes([ch])); time.sleep(0.01)
        next_cmd += 1
        last_rx = time.time()
    if shell_seen and next_cmd >= len(cmds) and time.time() - last_rx > 8:
        break
    time.sleep(0.02)

open(STAGE + r"\p2b_board_capture.log", "wb").write(out)
log(f"\n[done] 共采集 {len(out)} 字节 → p2b_board_capture.log")
log("VERDICT: " + ("P2B-BOARD-SHELL-OK" if shell_seen and b"Linux" in out else "P2B-BOARD-CHECK-LOG"))
