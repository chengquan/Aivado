#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""jtag_boot.py —— 用 JTAG(OpenOCD)一键启动板子 Linux(纯 Python,Windows)。

相比 UART 灌载(boot.py)的优势:
  ★免 SW0/免复位/免 loader ——JTAG 直接 halt CPU、写 DRAM、设 PC resume 引导。
    你远程时不用碰任何物理开关。
  ★快 ~2×(6MHz TCK,65MB≈3min;UART 5-7min)。

做的事:openocd 连板(6MHz)→ halt → load_image 灌 3段Linux+disk+权重 →
        设 PC=0x80000000 → resume(引导)→ openocd 退出释放 JTAG。
        之后用 term.py / chat.py 经 UART 控制聊天。

★前提:板子已烧好 wtbuf17.bit(JTAG 只灌内存,不烧 bit;bit 掉电才需重烧)。
        FT2232:A 通道=JTAG(本脚本用),B 通道=UART/COM4(聊天用),互不冲突。

用法(Windows PowerShell / cmd):
  python jtag_boot.py            JTAG 灌 Linux+权重 + 引导
  python jtag_boot.py --chat     引导后直接进聊天(UART)
"""
import argparse, subprocess, sys, os, io, time

try:
    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")
except Exception:
    pass

#   ★2026-09-25:下面几个默认值改成【环境变量可覆盖】(S2 / OPENOCD / VIVADO_WIN,
#     与 run_stage*.sh 用的是同一批变量名)。文档里的跑法是不带参数的 `python <本脚本>`,
#     所以写死的默认值就等于「只有开发机能跑」;命令行参数仍然优先。
ap = argparse.ArgumentParser()
ap.add_argument("--stage", default=os.environ.get("S2", r"C:\qsoc_fpga\stage2"))
ap.add_argument("--openocd", default=os.environ.get("OPENOCD", r"C:\qsoc_fpga\tools\nuclei_openocd\bin\openocd.exe"))
ap.add_argument("--speed", type=int, default=6000, help="TCK kHz(6000 实测稳,别超~6MHz)")
a = ap.parse_args()

S = a.stage.replace("\\", "/")
# (文件, 物理地址)。权重用裁词版 42MB。
LOADS = [
    (f"{S}/linux_0_0x80000000.bin", 0x80000000),
    (f"{S}/linux_1_0x80400000.bin", 0x80400000),
    (f"{S}/linux_2_0x83000000.bin", 0x83000000),
    (f"{S}/disk.cpio.bin",          0x82000000),
    (f"{S}/ts_weights_prune_linux.bin", 0x84400000),
]

for path, _ in LOADS:
    if not os.path.exists(path.replace("/", "\\")):
        sys.exit(f"★缺文件:{path}(先在 WSL 备好 stage2 产物)")

# 生成 openocd 脚本:连→halt→逐个 load_image→设PC→resume→退出
lines = [
    "adapter driver ftdi",
    f"adapter speed {a.speed}",
    "ftdi vid_pid 0x0403 0x6010",
    "ftdi oscan1_mode off",
    "transport select jtag",
    "ftdi layout_init 0x0008 0x001b",
    "ftdi layout_signal TCK -data 0x0001",
    "ftdi layout_signal TDI -data 0x0002",
    "ftdi layout_signal TDO -input 0x0004",
    "ftdi layout_signal TMS -data 0x0008",
    "set _CHIPNAME riscv",
    "jtag newtap $_CHIPNAME cpu -irlen 5 -expected-id 0xdeb10001",
    "target create riscv.cpu riscv -chain-position riscv.cpu",
    "init",
    # ★干净复位:reset halt 让 CPU 回复位态(所有 CSR 归位,cache/流水线干净)。
    #   PC 会停在 reset_vector=0x8F000000(loader),但我们灌完后手动改 PC=0x80000000
    #   跳过 loader 直接进 Linux。这比"从任意 debug-request 态 resume"可靠得多
    #   (那样 CPU 停在半路、状态脏,resume 后 Linux 起不来=之前静默的原因)。
    "reset halt",
    'echo "=== JTAG reset+halt(干净态), loading ==="',
]
for path, addr in LOADS:
    lines.append(f'echo "load {os.path.basename(path)} @ 0x{addr:08X}"')
    lines.append(f'load_image {path} 0x{addr:08X} bin')
# 引导:CPU 已是干净复位态,设 PC=0x80000000(跳过 loader)→ resume → 释放 JTAG
lines += [
    'echo "=== loaded, booting (set PC=0x80000000 + resume) ==="',
    "reg pc 0x80000000",
    "resume",
    "sleep 300",
    "shutdown",   # 退出 openocd,释放 JTAG;Linux 已在 resume 后自己跑
]

cfg = os.path.join(os.path.dirname(os.path.abspath(__file__)), "_jtag_boot.cfg")
open(cfg, "w", encoding="utf-8").write("\n".join(lines) + "\n")

print(f"=== JTAG 灌载(TCK {a.speed/1000:.0f}MHz,5段~2min)===")
print("(免 SW0/免复位——JTAG halt CPU 直接引导)")
print("★灌载中会静默一会,每段几十秒,别以为卡死——看下面实时进度:\n")
t0 = time.time()
# 实时流式读 openocd 输出(边灌边显示每段进度,不再静默 2min)
proc = subprocess.Popen(f'"{a.openocd}" -f "{cfg}"', shell=True,
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
seg_n = 0
for raw in iter(proc.stdout.readline, b""):
    ln = raw.decode("utf-8", "replace").rstrip()
    if "load " in ln:
        seg_n += 1
        print(f"  [{seg_n}/5] {ln.split('load ',1)[-1]} … 灌载中(几十秒)")
    elif "downloaded" in ln:
        print(f"        ✓ {ln.strip()}")
    elif any(k in ln for k in ("halted", "booting", "Error", "error", "failed", "Examined RISC-V")):
        print("  " + ln.strip())
proc.wait()
print(f"\n=== JTAG 灌载+引导完成,用时 {time.time()-t0:.0f}s ===")
os.remove(cfg)

# ============================================================
# JTAG 已退,Linux 在 resume 后经 UART 启动。下面用 UART(COM4)进【交互终端】:
#   ①看开机日志一行行打出来 → ②进 Linux shell(~ #)→ ③你直接敲命令
#   开聊天:进去后敲  ts_linux  或  ts_linux "Once upon a time" 40
# ============================================================
import serial

#   ★Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

print("\n=== 连 UART 看 Linux 开机(COM4)===\n")
ser = serial.Serial("COM4", a.baud if hasattr(a, "baud") else 1000000, timeout=0.1)


def board_read(maxsec):
    buf = b""; t0 = time.time(); tlast = time.time()
    while time.time() - t0 < maxsec:
        if ser.in_waiting:
            d = ser.read(ser.in_waiting)
            sys.stdout.buffer.write(d); sys.stdout.flush()
            buf += d; tlast = time.time()
            if buf.rstrip().endswith(b"#"): break     # 回到 ~ # 立即返回
        else:
            if time.time() - tlast > 0.5: break
            time.sleep(0.002)
    return buf


def board_send(cmd):
    """逐字符发:in_waiting 立即读回显确认(快);没确认则重发(★防 hvc0 丢字)。"""
    for ch in cmd.encode():
        for _ in range(4):
            ser.write(bytes([ch])); ser.flush(); tt = time.time(); ok = False
            while time.time() - tt < 0.06:
                if ser.in_waiting:
                    d = ser.read(ser.in_waiting)
                    sys.stdout.buffer.write(d); sys.stdout.flush()
                    if bytes([ch]) in d: ok = True; break
                else:
                    time.sleep(0.0005)
            if ok or ch in (10, 13): break
    ser.write(b"\r"); ser.flush()


# 等开机日志到 shell(~ #)。★宽容:边等边周期敲回车,即使错过首个 ~ # 也能触发新提示符,
#   避免"开机日志在 JTAG 期间已打完→UART 接管时干等超时"。
buf = b""; t0 = time.time(); last_cr = 0
while time.time() - t0 < 25:
    d = ser.read(256)
    if d:
        sys.stdout.buffer.write(d); sys.stdout.flush()
        buf += d
        if b"~ #" in buf or b"/ #" in buf:
            break
    # 每 2 秒敲个回车:若 shell 已就绪但没在打日志,回车会回一个 ~ #
    if time.time() - last_cr > 2:
        ser.write(b"\r"); last_cr = time.time()

print("\n" + "=" * 55)
print("★进入板子 Linux!敲命令回车执行。")
print("  开聊天:  ts_linux            (交互,反复输 prompt)")
print("           ts_linux \"Once upon a time\" 40   (单次)")
print("  退出脚本:敲  exit")
print("=" * 55)

while True:
    try:
        line = input()
    except (EOFError, KeyboardInterrupt):
        break
    if line.strip() == "exit":
        break
    board_send(line)
    board_read(120 if line.strip().startswith("ts_linux") else 5)

ser.close()
print("\n=== 已退出(板子 Linux 继续在跑;下次直接 python term.py 再进)===")
