#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""boot.py —— 一键启动板子 Linux(纯 Python,Windows)。

做的事:①烧 bit(拉复位进 loader)→ ②灌 Linux 镜像+disk+权重 → ③GO 引导,
        你会看到内核开机日志一行行打出来,最后进 shell(~ #)。

★前提:板上 SW0 拨到「上」(UART 装载器模式),否则进不了 loader。

灌完后聊天:另开一个窗口跑  python term.py  进 Linux,敲 ts_linux。
  或本脚本 --chat 灌完直接进聊天。

用法(Windows PowerShell / cmd):
  python boot.py            烧 bit + 灌 + 引导(约 5min)
  python boot.py --no-flash 跳过烧 bit(bit 已在跑,只重灌 Linux)
  python boot.py --chat     引导后直接进聊天
"""
import argparse, struct, subprocess, serial, time, sys, io, os

try:
    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")
except Exception:
    pass

#   ★2026-09-25:下面几个默认值改成【环境变量可覆盖】(S2 / OPENOCD / VIVADO_WIN,
#     与 run_stage*.sh 用的是同一批变量名)。文档里的跑法是不带参数的 `python <本脚本>`,
#     所以写死的默认值就等于「只有开发机能跑」;命令行参数仍然优先。
ap = argparse.ArgumentParser()
ap.add_argument("--port", default="COM4")
ap.add_argument("--baud", type=int, default=1000000)
ap.add_argument("--stage", default=os.environ.get("S2", r"C:\qsoc_fpga\stage2"))
ap.add_argument("--vivado", default=os.environ.get("VIVADO_WIN", r"C:\AMDDesignTools\2025.2\Vivado\bin\vivado.bat"))
ap.add_argument("--no-flash", action="store_true", help="跳过烧 bit(只重灌)")
ap.add_argument("--chat", action="store_true", help="引导后直接进聊天")
a = ap.parse_args()

S = a.stage
LOADS = [
    (rf"{S}\linux_0_0x80000000.bin", 0x80000000),
    (rf"{S}\linux_1_0x80400000.bin", 0x80400000),
    (rf"{S}\linux_2_0x83000000.bin", 0x83000000),
    (rf"{S}\disk.cpio.bin",          0x82000000),
    (rf"{S}\ts_weights_prune_linux.bin", 0x84400000),   # 42MB 裁词权重
]
CHUNK = 60000


def expect_k(ser, what):
    r = ser.read(1)
    if r != b"K":
        sys.exit(f"★{what} 失败:回应 {r!r}(期望 K)。串口/loader 有问题。")


def load_one(ser, path, addr):
    data = open(path, "rb").read()
    print(f"[灌] {os.path.basename(path)} → 0x{addr:08X}  ({len(data)/1e6:.1f}MB)")
    off = 0
    while off < len(data):
        seg = data[off:off + CHUNK]
        ser.write(b"R" + struct.pack("<II", addr + off, len(seg)))
        ser.write(seg)
        ser.write(struct.pack("<I", sum(seg) & 0xFFFFFFFF))
        expect_k(ser, f"写 0x{addr+off:08X}")
        off += len(seg)
        print(f"    {off/len(data)*100:5.1f}%", end="\r")
    print("    100.0%   ")


def flash_bit():
    tcl = rf"{S}\program_wtbuf17.tcl"
    print("[1/3] 烧 bit(拉复位→进 loader,约 10s)…")
    r = subprocess.run(f'"{a.vivado}" -mode batch -source {tcl}',
                       shell=True, capture_output=True)   # 拿 bytes,自己解码免 cp1252 崩
    out = (r.stdout or b"").decode("utf-8", "replace")
    if "End of startup status: HIGH" in out:
        print("      烧完 ✓")
    else:
        print("      ⚠ 未见 startup HIGH;继续试灌。输出尾:")
        print(out[-300:])


def main():
    if not a.no_flash:
        flash_bit()
    else:
        print("[跳过烧 bit] 假设 bit 已在跑、CPU 在 loader。")

    ser = serial.Serial(a.port, a.baud, timeout=1.0)

    # loader 探活:发个错 R 应回 E(证明 loader 在)
    print("[2/3] 连 loader…")
    ser.reset_input_buffer()
    ser.write(b"R" + struct.pack("<II", 0x80000000, 4) + b"\x00\x00\x00\x00" + struct.pack("<I", 999))
    if ser.read(1) not in (b"K", b"E"):
        sys.exit("★loader 没响应。检查:①SW0 拨『上』②已按复位/刚烧完 bit ③COM 口对。")
    print("      loader 活着 ✓")

    print("[3/3] 灌 Linux 镜像 + disk + 权重(42MB ~5min)…")
    for path, addr in LOADS:
        if not os.path.exists(path):
            sys.exit(f"★缺文件:{path}")
        load_one(ser, path, addr)

    print("\n[GO] 引导 Linux,开机日志:\n" + "=" * 55)
    ser.write(b"G" + struct.pack("<I", 0x80000000))

    # 看开机日志到 shell
    buf = b""; t0 = time.time()
    while time.time() - t0 < 90:
        d = ser.read(512)
        if d:
            sys.stdout.buffer.write(d); sys.stdout.flush()
            buf += d
            if b"~ #" in buf or b"/ #" in buf:
                break
    print("\n" + "=" * 55)
    print("★Linux 已启动到 shell!")
    ser.close()

    if a.chat:
        print("\n进聊天(python chat.py 的等价)…敲 Ctrl+C 退出\n")
        os.system(f'"{sys.executable}" "{os.path.join(os.path.dirname(__file__), "chat.py")}"')
    else:
        print("聊天:另开窗口跑  python term.py  进 Linux 敲 ts_linux")
        print("  或直接:python chat.py")


if __name__ == "__main__":
    main()
