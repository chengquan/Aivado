#!/usr/bin/env python3
"""board_ts_isa28.py —— TinyStories on 全系统 ISA28 Linux(Genesys2)一条龙。
前置:genesys2_ts_isa28.bit 已烧(50MHz/DIV49 或 25MHz/DIV24 → 都是 1M baud),COM4 空闲。
流程:探活→灌 3 段 Linux+磁盘(转码 ts_linux)+权重(41.9MB ~7min)→启动→跑故事。
"""
import argparse, os, struct, sys, time
import serial

STAGE = os.environ.get("TS_STAGE", r"C:\qsoc_fpga\stage_ts_isa28")   # TS_STAGE= 覆盖;COM 口用 TS_COM=
LOADS = [("tsl_0_0x80000000.bin",      0x80000000),
         ("tsl_1_0x80400000.bin",      0x80400000),
         ("tsl_2_0x83000000.bin",      0x83000000),
         ("disk_ts_isa28.cpio.bin",    0x82000000),
         ("ts_weights_prune_linux.bin", 0x84400000)]

ap = argparse.ArgumentParser()
ap.add_argument("--prompt", default="Once upon a time")
ap.add_argument("--gen", type=int, default=40)
ap.add_argument("--skip-load", action="store_true", help="Linux 已在跑,只发命令")
a = ap.parse_args()

ser = serial.Serial(os.environ.get("TS_COM", "COM4"), 1000000, timeout=0.05)
def read_avail():
    n = ser.in_waiting
    return ser.read(n) if n else b""
def log(s): print(s, flush=True)

if not a.skip_load:
    buf = b""
    deadline = time.time() + 15
    while time.time() < deadline and b"LDR1" not in buf:
        buf += read_avail(); time.sleep(0.02)
    log("[uart] LDR1 就绪" if b"LDR1" in buf else "[uart] 横幅已飞,直接探活")
    time.sleep(0.2); ser.reset_input_buffer()

    def expect_k(what):
        d = b""
        t0 = time.time()
        while time.time() - t0 < 15 and not d: d = ser.read(1)
        assert d == b"K", f"{what} 失败: {d!r}"
    ser.write(b"T" + struct.pack("<II", 0x80000000, 0x100000))
    expect_k("DDR 自测"); log("[test] DDR 自测 PASS")

    for fn, addr in LOADS:
        data = open(STAGE + "\\" + fn, "rb").read()
        t0, off = time.time(), 0
        while off < len(data):
            seg = data[off:off + 60000]
            ser.write(b"R" + struct.pack("<II", addr + off, len(seg)))
            ser.write(seg)
            ser.write(struct.pack("<I", sum(seg) & 0xFFFFFFFF))
            expect_k(f"段 0x{addr+off:08X}")
            off += len(seg)
        log(f"[load] {fn} → 0x{addr:08X} ({len(data)//1024}KB, {time.time()-t0:.0f}s)")

    log("[go] 启动 Linux...")
    ser.write(b"G" + struct.pack("<I", 0x80000000))
    out = b""
    t0 = time.time()
    while time.time() - t0 < 180:
        d = read_avail()
        if d:
            out += d
            sys.stdout.write(d.decode("utf-8", "replace")); sys.stdout.flush()
        if b"busybox shell ready" in out:
            break
        time.sleep(0.02)
    assert b"busybox shell ready" in out, "没到 shell"
    if b"ts_linux" not in out:
        log("\n[warn] init 输出里没看到虚拟磁盘挂载行,仍尝试执行")
    time.sleep(2); ser.reset_input_buffer()

cmd = f'ts_linux "{a.prompt}" {a.gen}\r'
log(f"\n[run] {cmd.strip()}")
# hvc0 自适应轮询 + uart RX 1 深:逐字符回显自同步(发1字符,等回显,再发下一个)
for ch in cmd.encode():
    ser.write(bytes([ch]))
    if ch in (0x0d, 0x0a):
        time.sleep(0.3); continue
    t0 = time.time(); got = b""
    while time.time() - t0 < 3:
        got += read_avail()
        if bytes([ch]) in got: break
        time.sleep(0.005)

story = b""
t0 = last = time.time()
while time.time() - t0 < 300:
    d = read_avail()
    if d:
        story += d
        sys.stdout.write(d.decode("utf-8", "replace")); sys.stdout.flush()
        last = time.time()
    if time.time() - last > 20 and b"~ #" in story[-64:]:
        break
    time.sleep(0.02)
open(STAGE + r"\ts_isa28_story.log", "wb").write(story)
ok = b"DONE" in story or b"little" in story or len(story) > 400
log("\nVERDICT: " + ("TS-ISA28-STORY-OK" if ok else "TS-ISA28-CHECK-LOG"))
