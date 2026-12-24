#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""term.py —— 板子 Linux 串口终端(纯 Python)。

运行它 = 直接进板子上的 Linux shell(~ #),你敲什么就是 Linux 命令。
开聊天:进去后敲   ts_linux   (交互模式) 或  ts_linux "Once upon a time" 40  (单次)

★为什么不用普通串口终端(PuTTY):板子 hvc0 控制台没有 RX FIFO,1Mbaud 下
  连续发字节会丢字。本脚本【逐字符发+等回显自同步】,不丢字。

用法(Windows PowerShell / cmd):
  python term.py                进 Linux shell,输入命令回车执行;敲 exit 退出脚本
  python term.py --port COM5    换串口
"""
import argparse, serial, time, sys, io

#   ★Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

try:
    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")
except Exception:
    pass

ap = argparse.ArgumentParser()
ap.add_argument("--port", default="COM4")
ap.add_argument("--baud", type=int, default=1000000)
a = ap.parse_args()

try:
    s = serial.Serial(a.port, a.baud, timeout=0.1)
except serial.SerialException as e:
    print(f"★打不开 {a.port}: {e}")
    print("  串口被占了——关掉其它连 COM4 的窗口(PuTTY / 之前的 python)再跑。")
    print("  或换口:python term.py --port COM5")
    sys.exit(1)


def read_board(maxsec):
    """读板子输出:回到提示符(#)或静默 0.5s 即返回(不再死等固定秒数→命令响应快)。"""
    buf = b""; t0 = time.time(); tlast = time.time()
    while time.time() - t0 < maxsec:
        if s.in_waiting:
            d = s.read(s.in_waiting)
            sys.stdout.buffer.write(d); sys.stdout.flush()
            buf += d; tlast = time.time()
            tail = buf.rstrip()
            if tail.endswith(b"#") or tail.endswith(b">"): break  # 回 ~ # 或 ts_linux 的 prompt>
        else:
            if time.time() - tlast > 1.5: break        # 静默 1.5s=结束(生成词间隔<0.5s不误判)
            time.sleep(0.002)
    return buf


def send_line(cmd):
    """逐字符发:in_waiting 立即读回显确认(快);没确认则重发(★防 hvc0 丢字,如首字符丢)。"""
    for ch in cmd.encode():
        for _ in range(4):                             # 丢了重发,直到回显确认
            s.write(bytes([ch])); s.flush(); t0 = time.time(); ok = False
            while time.time() - t0 < 0.06:             # 正常回显 <5ms 就确认;丢字才等满重发
                if s.in_waiting:
                    d = s.read(s.in_waiting)
                    sys.stdout.buffer.write(d); sys.stdout.flush()
                    if bytes([ch]) in d: ok = True; break
                else:
                    time.sleep(0.0005)
            if ok or ch in (10, 13): break
    s.write(b"\r"); s.flush()


print(f"=== 板子 Linux 终端({a.port}@{a.baud})===")
print("敲 Linux 命令回车执行;开聊天敲: ts_linux   ;退出本终端敲: exit\n")

# 唤醒,显示当前提示符
s.reset_input_buffer()
s.write(b"\r"); read_board(1.5)

while True:
    try:
        line = input()
    except (EOFError, KeyboardInterrupt):
        break
    if line.strip() == "exit":
        break
    send_line(line)
    # 统一给足上限;靠回到 ~ # 或 ts_linux 的 prompt> 提前返回(不再死等固定秒数)
    read_board(180)

s.close()
print("\n=== 已退出终端(板子 Linux 继续在跑)===")
