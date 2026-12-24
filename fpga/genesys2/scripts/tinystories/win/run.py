#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""run.py —— JTAG 下载 Linux+权重 + 流畅交互聊天(合体版,纯 Python,Windows)。

两部分:
  ① --jtag  用 JTAG(OpenOCD)灌 Linux+权重+引导(免 SW0/免复位/免 loader,~2min)。
             板子已在跑 Linux 时可省略(直接聊天)。
  ② 交互聊天:照 linux_ts_run.py 的流畅逻辑——逐字符 echo 自同步发 prompt,
             生成过程【实时逐词显示】,到提示符自动结束;可反复输入 prompt。

用法(Windows PowerShell / cmd):
  python run.py --jtag        先 JTAG 灌 Linux+权重,再进聊天(板子没跑 Linux 时用)
  python run.py               板子已在跑 Linux,直接进聊天
  python run.py --gen 40      改生成词数
★JTAG 前提:板已烧 wtbuf17.bit;SW0 无所谓(JTAG 不看它)。聊天走 UART(COM4)。
"""
import argparse, subprocess, serial, time, sys, os, io
import os

try:
    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")
except Exception:
    pass

#   ★2026-09-25:默认值改成环境变量可覆盖(S2 / OPENOCD,与 run_stage*.sh 同一批变量名)。
#     文档里的跑法是不带参数的 `python <本脚本>`,写死的默认值就等于「只有开发机能跑」;
#     命令行参数仍然优先。
ap = argparse.ArgumentParser()
ap.add_argument("--port", default="COM4")
ap.add_argument("--baud", type=int, default=1000000)
ap.add_argument("--gen", type=int, default=30)
ap.add_argument("--jtag", action="store_true", help="先 JTAG 灌 Linux+权重+引导")
ap.add_argument("--stage", default=os.environ.get("S2", r"C:\qsoc_fpga\stage2"))
ap.add_argument("--openocd", default=os.environ.get("OPENOCD", r"C:\qsoc_fpga\tools\nuclei_openocd\bin\openocd.exe"))
ap.add_argument("--speed", type=int, default=6000, help="JTAG TCK kHz(6000 实测稳)")
a = ap.parse_args()

S = a.stage.replace("\\", "/")
LOADS = [
    (f"{S}/linux_0_0x80000000.bin", 0x80000000),
    (f"{S}/linux_1_0x80400000.bin", 0x80400000),
    (f"{S}/linux_2_0x83000000.bin", 0x83000000),
    (f"{S}/disk.cpio.bin",          0x82000000),
    (f"{S}/ts_weights_prune_linux.bin", 0x84400000),
]


# ==================== ① JTAG 下载 ====================
def jtag_boot():
    for path, _ in LOADS:
        if not os.path.exists(path.replace("/", "\\")):
            sys.exit(f"★缺文件:{path}")
    lines = [
        "adapter driver ftdi", f"adapter speed {a.speed}",
        "ftdi vid_pid 0x0403 0x6010", "ftdi oscan1_mode off", "transport select jtag",
        "ftdi layout_init 0x0008 0x001b",
        "ftdi layout_signal TCK -data 0x0001", "ftdi layout_signal TDI -data 0x0002",
        "ftdi layout_signal TDO -input 0x0004", "ftdi layout_signal TMS -data 0x0008",
        "set _CHIPNAME riscv",
        "jtag newtap $_CHIPNAME cpu -irlen 5 -expected-id 0xdeb10001",
        "target create riscv.cpu riscv -chain-position riscv.cpu",
        "init", "reset halt",       # ★干净复位(CPU 状态干净,resume 后 Linux 才起得来)
        'echo "=== JTAG reset+halt, loading ==="',
    ]
    for path, addr in LOADS:
        lines.append(f'echo "load {os.path.basename(path)} @ 0x{addr:08X}"')
        lines.append(f'load_image {path} 0x{addr:08X} bin')
    lines += ['echo "=== booting (PC=0x80000000 + resume) ==="',
              "reg pc 0x80000000", "resume", "sleep 300", "shutdown"]
    cfg = os.path.join(os.path.dirname(os.path.abspath(__file__)), "_run_jtag.cfg")
    open(cfg, "w", encoding="utf-8").write("\n".join(lines) + "\n")

    print(f"=== JTAG 灌 Linux+权重(TCK {a.speed/1000:.0f}MHz,5段~2min,静默一会正常)===\n")
    t0 = time.time()
    proc = subprocess.Popen(f'"{a.openocd}" -f "{cfg}"', shell=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    n = 0
    for raw in iter(proc.stdout.readline, b""):
        ln = raw.decode("utf-8", "replace").rstrip()
        if "load " in ln:
            n += 1; print(f"  [{n}/5] {ln.split('load ', 1)[-1]}")
        elif any(k in ln for k in ("booting", "Error", "failed", "Examined RISC-V")):
            print("  " + ln.strip())
    proc.wait(); os.remove(cfg)
    print(f"=== JTAG 完成 {time.time()-t0:.0f}s,Linux 启动中… ===\n")


# ==================== ② 流畅交互(照 linux_ts_run.py)====================
def open_uart():
    return serial.Serial(a.port, a.baud, timeout=0.2)


def send_char_echo(ser, ch, per_to=0.3):
    """逐字符发+等回显自同步(hvc0 无 RX FIFO,防丢字)——照 linux_ts_run.py。"""
    ser.write(bytes([ch])); ser.flush()
    t0 = time.time(); got = b""
    while time.time() - t0 < per_to:
        d = ser.read(64)
        if d:
            got += d
            if bytes([ch]) in got or ch in (10, 13):
                return
    # 没等到回显=可能丢字,再发一次(比原版多一层保险)
    ser.write(bytes([ch])); ser.flush()


def type_line(ser, s):
    for ch in s.encode():
        send_char_echo(ser, ch)
    ser.write(b"\r"); ser.flush()


def run_prompt(ser, prompt, gen):
    """发 ts_linux "prompt" gen,实时逐词回显生成,到提示符结束——照 linux_ts_run.py。"""
    ser.reset_input_buffer()
    type_line(ser, f'ts_linux "{prompt}" {gen}')
    buf = b""; last = time.time()
    while time.time() - last < 180:
        d = ser.read(512)
        if d:
            last = time.time()
            sys.stdout.write(d.decode("utf-8", "replace")); sys.stdout.flush()
            buf += d
            if b"ts_linux" in buf:                     # 命令回显后再见提示符=结束
                tail = buf.split(b"ts_linux", 1)[1]
                if b"~ #" in tail or b"/ #" in tail or b"# " in tail[-4:]:
                    break
    print()


def main():
    if a.jtag:
        jtag_boot()
        time.sleep(3)   # 等 Linux 起来

    ser = open_uart()
    # 确认 shell
    ser.write(b"\r"); ser.flush()
    wk = b""; t0 = time.time()
    while time.time() - t0 < 8:
        d = ser.read(512)
        if d: wk += d
        if b"#" in wk: break
    if b"#" not in wk:
        print("★没看到 Linux shell。板子没跑 Linux?加 --jtag 先灌:python run.py --jtag")
        ser.close(); sys.exit(1)

    print("=== TinyStories 聊天(输入英文 prompt 回车生成故事;空行/q 退出)===")
    while True:
        try:
            p = input("\nprompt> ").strip()
        except (EOFError, KeyboardInterrupt):
            break
        if not p or p == "/q":
            break
        run_prompt(ser, p, a.gen)
    ser.close()
    print("\n=== 退出(板子 Linux 继续在跑)===")


if __name__ == "__main__":
    main()
