#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""TinyStories Linux 版聊天(纯 Python,Windows/WSL 通用)。

前提:板子已在跑 Linux(串口有 shell)。若刚上电没起,先重灌(见仓库 REPRODUCE §5b)。

用法(Windows PowerShell 或 cmd):
  python chat.py                          进交互模式,反复输入英文 prompt
  python chat.py "Once upon a time" 40    单次:prompt + 生成词数
  python chat.py --port COM5              换串口
"""
import argparse, serial, time, sys, re, io

# Windows 控制台默认 cp1252,强制 UTF-8 避免中文报错
try:
    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")
except Exception:
    pass

ap = argparse.ArgumentParser()
ap.add_argument("prompt", nargs="?", default="", help="英文 prompt(不给则进交互模式)")
ap.add_argument("gen", nargs="?", type=int, default=40, help="生成词数(默认 40)")
ap.add_argument("--port", default="COM4", help="串口(默认 COM4)")
ap.add_argument("--baud", type=int, default=1000000)
a = ap.parse_args()

try:
    s = serial.Serial(a.port, a.baud, timeout=0.3)
except serial.SerialException as e:
    print(f"★打不开 {a.port}: {e}")
    print("  常见原因:①串口被别的程序占用(关掉其它串口终端/python)")
    print("            ②串口号不对(设备管理器看,用 --port COMx 指定)")
    sys.exit(1)


def send_line(cmd):
    """逐字符发:in_waiting 立即读回显确认(快);没确认则重发(★防 hvc0 丢字)。"""
    for ch in cmd.encode():
        for _ in range(4):
            s.write(bytes([ch])); s.flush(); t0 = time.time(); ok = False
            while time.time() - t0 < 0.06:
                if s.in_waiting:
                    if bytes([ch]) in s.read(s.in_waiting): ok = True; break
                else:
                    time.sleep(0.0005)
            if ok or ch in (10, 13): break
    s.write(b"\r"); s.flush()


def drain(sec):
    b = b""; t0 = time.time()
    while time.time() - t0 < sec:
        d = s.read(512)
        if d: b += d
    return b


def clean(b):
    t = b.decode("utf-8", "replace")
    t = re.sub(r"\s*\[t\d+ \d+ms\]", "", t)          # 去每 token 计时标记
    return re.sub(r"\[稳态[^\]]*\]", "", t).replace("====", "")


def run(prompt, gen):
    send_line(f'ts_linux "{prompt}" {gen}')
    out = drain(max(30, gen))
    print(clean(out).strip()[-600:])
    m = re.search(r"稳态均值 (\d+)ms", out.decode("utf-8", "replace"))
    if m: print(f"\n[速度: {m.group(1)}ms/token]")


# 探活:确认板子有 Linux shell
s.reset_input_buffer(); s.write(b"\r"); time.sleep(0.5)
if b"#" not in drain(1.5):
    print("★板子串口没有 Linux shell(可能没起/掉电)。先重灌(见 REPRODUCE §5b)。")
    sys.exit(1)

if a.prompt:
    run(a.prompt, a.gen)
else:
    print("=== TinyStories 聊天(输入英文 prompt 回车生成;空行退出)===")
    while True:
        try:
            p = input("\nprompt> ").strip()
        except (EOFError, KeyboardInterrupt):
            break
        if not p:
            break
        run(p, 40)

s.close()
