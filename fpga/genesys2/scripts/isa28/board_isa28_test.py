#!/usr/bin/env python3
"""board_isa28_test.py —— ISA28 板级三场景无人值守测试(Windows py,SW0=上)。
UART 走 FTDI D2XX 直通(通道 B,序列号 *B)——不依赖 VCP 虚拟串口。

场景(每场景先 JTAG 重烧 bit=硬复位,loader 重打 LDR1):
  1. hello_isa28.bin      转码 hello        → 应正常打印
  2. hello_isa28_flip.bin 0x80000040 注1bit → 应与场景1一致(取指实时纠正,timer行除外)
  3. hello_plain.bin      未转码对照        → 应无输出(窗内标准编码全 fatal)
"""
import argparse, os, struct, subprocess, sys, time
import serial

#   ★2026-10-03:这两行原来写死开发机路径(check_portable_paths 判据(2) 抓到的),
#     换机器 / clone 下来都跑不了。改成:环境变量优先,默认值**从本文件位置推导**。
#     ☆守卫认单行的 os.environ.get("VAR", 默认) 这个形式,但**默认值本身也必须可移植** ——
#       只满足守卫、默认值还写死开发机,等于没修。
_HERE = os.path.dirname(os.path.abspath(__file__))
_ROOT = os.path.normpath(os.path.join(_HERE, "..", "..", "..", ".."))
VIVADO = os.environ.get("VIVADO", "vivado")   # 先按 PATH 找;装在别处就 VIVADO=<路径>
STAGE  = os.environ.get("STAGE", os.path.join(_ROOT, "build_fpga_isa28"))
PORT_DEFAULT = "COM4"               # Genesys2 独立 UART 口(FT232R),须插 UART USB 线

def program_bit():
    print("[jtag] 烧写 genesys2_isa28.bit ...", flush=True)
    r = subprocess.run(
        ["cmd.exe", "/c", VIVADO, "-mode", "batch", "-source",
         STAGE + r"\program_isa28.tcl", "-log", STAGE + r"\prog_isa28.log",
         "-journal", STAGE + r"\prog_isa28.jou"],
        capture_output=True, text=True, timeout=600)
    ok = "烧写完成" in (r.stdout or "")
    print("[jtag] " + ("OK" if ok else "FAILED:\n" + (r.stdout or "")[-2000:]))
    # hw_server 烧完常驻并独占整只 FT2232(含 B 通道 UART)→ 必须杀掉才能开串口
    subprocess.run(["cmd.exe", "/c", "taskkill /IM hw_server.exe /F"],
                   capture_output=True, text=True)
    time.sleep(1.0)
    return ok

def open_uart(port, baud):
    d = serial.Serial(port, baud, timeout=0.05)
    d.reset_input_buffer()
    return d

def read_avail(d):
    n = d.in_waiting
    return d.read(n) if n else b""

def read_exact(d, n, timeout_s):
    buf = b""
    deadline = time.time() + timeout_s
    while len(buf) < n and time.time() < deadline:
        got = read_avail(d)
        if got: buf += got
        else: time.sleep(0.01)
    return buf

def expect_k(d, what):
    r = read_exact(d, 1, 10)
    if r != b"K":
        raise RuntimeError(f"{what} 失败:回应 {r!r}(期望 K)")

def load(d, path, addr):
    data = open(path, "rb").read()
    off = 0
    while off < len(data):
        seg = data[off:off + 60000]
        d.write(b"R" + struct.pack("<II", addr + off, len(seg)))
        d.write(bytes(seg))
        d.write(struct.pack("<I", sum(seg) & 0xFFFFFFFF))
        expect_k(d, f"段 0x{addr+off:08X}")
        off += len(seg)
    print(f"[load] {path} → 0x{addr:08X} ({len(data)}B) OK")

def scenario(port, baud, binfile, capture_s=4.0, skip_program=False, banner_wait=10, at=0x80000000):
    if not skip_program and not program_bit():
        return None
    d = open_uart(port, baud)
    try:
        buf = b""
        deadline = time.time() + banner_wait
        while time.time() < deadline and b"LDR1" not in buf:
            buf += read_avail(d)
            time.sleep(0.02)
        if b"LDR1" not in buf:
            print(f"[uart] 没收到 LDR1 横幅(收到 {buf!r}),直接用 DDR 自测探活")
        else:
            print("[uart] LDR1 就绪")
        time.sleep(0.2)
        d.reset_input_buffer()
        d.write(b"T" + struct.pack("<II", 0x80000000, 0x100000))
        expect_k(d, "DDR 自测")
        print("[test] DDR 自测 PASS")
        load(d, STAGE + "\\" + binfile, at)
        d.write(b"G" + struct.pack("<I", at))
        out = b""
        t0 = time.time()
        while time.time() - t0 < capture_s:
            out += read_avail(d)
            time.sleep(0.02)
        return out
    finally:
        d.close()

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default=PORT_DEFAULT)
    ap.add_argument("--baud", type=int, default=250000)  # BIT_DIV=99: 25MHz/100
    ap.add_argument("--skip-program", action="store_true")
    ap.add_argument("--only", help="只跑一个场景: isa28/flip/plain")
    ap.add_argument("--at", type=lambda x: int(x, 0), default=0x80000000,
                    help="装载+跳转地址(默认 0x80000000;icache 冷行测试用别的地址)")
    ap.add_argument("--banner-wait", type=int, default=10, help="等 LDR1 横幅秒数(手工按复位时调大)")
    a = ap.parse_args()

    results = {}
    for name, binfile in [("isa28", "hello_isa28.bin"),
                          ("flip",  "hello_isa28_flip.bin"),
                          ("plain", "hello_plain.bin")]:
        if a.only and name != a.only:
            continue
        print(f"\n===== 场景 {name}: {binfile} =====", flush=True)
        try:
            out = scenario(a.port, a.baud, binfile, skip_program=a.skip_program,
                           banner_wait=a.banner_wait, at=a.at)
        except Exception as e:
            print(f"[err] {e}")
            out = None
        results[name] = out
        print(f"[out] {len(out) if out is not None else 'N/A'} 字节: "
              f"{out.decode('utf-8', 'replace') if out else '(无输出)'}")

    def norm(b):
        return b"\n".join(ln for ln in (b or b"").split(b"\n") if b"timer" not in ln)

    print("\n===== 判定 =====")
    ok1 = results.get("isa28") and b"hello" in results["isa28"].lower()
    ok2 = results.get("flip") is not None and norm(results["flip"]) == norm(results["isa28"])
    ok3 = results.get("plain") is not None and len(results["plain"]) == 0
    print(f"① 转码 hello 正常打印: {'PASS' if ok1 else 'FAIL'}")
    print(f"② 注1bit 输出与①一致(实时纠正): {'PASS' if ok2 else 'FAIL'}")
    print(f"③ 未转码对照无输出(checker真在查): {'PASS' if ok3 else 'FAIL'}")
    print("ISA28-BOARD-ALL-PASS" if (ok1 and ok2 and ok3) else "ISA28-BOARD-SOME-FAIL")

if __name__ == "__main__":
    main()
