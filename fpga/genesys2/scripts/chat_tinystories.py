#!/usr/bin/env python3
"""chat_tinystories.py —— 与板上 TinyStories-8M 交互聊天。

  你在终端打英文 → host 用 tokenizer 编码 → 串口发给板子 → 加速器生成 → 英文流式回吐。
  权重只传一次(首次),之后聊天不再传;板上程序常驻(TS_CHAT 版)。

  一次性把 权重 + 交互程序 灌进去并启动(照 send_image 的 loader 协议),
  然后进入聊天循环。板协议:板打 "<<READY>>" → host 发 [u16 n_prompt][u16 n_gen][int32 ids...]
  → 板打 "<<GEN>>" + 逐词英文 + "<<DONE>>"。

  用法:
    python chat_tinystories.py --port COM4 --baud 1000000 \
        --weights tinystories_weights_story.bin --prog tinystories_chat.bin \
        [--gen 40] [--tok <tokenizer目录>]
    首次带 --weights/--prog 会传权重+程序;之后板子还在跑就可省略(直接聊)。
"""
import argparse, struct, sys, time, os

#   ★Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

try:
    import serial
except ImportError:
    sys.exit("缺 pyserial:pip install pyserial")

CHUNK = 60000
WT_ADDR   = 0x82000000
PROG_ADDR = 0x80000000


def expect_k(ser, what):
    r = ser.read(1)
    if r != b"K":
        sys.exit(f"★{what} 失败:回应 {r!r}(期望 K)")


def cmd_load(ser, path, addr):
    data = open(path, "rb").read()
    print(f"[load] {os.path.basename(path)} → 0x{addr:08X}({len(data)} 字节)")
    t0 = time.time(); off = 0
    while off < len(data):
        seg = data[off:off + CHUNK]
        ser.write(b"R" + struct.pack("<II", addr + off, len(seg)))
        ser.write(seg)
        ser.write(struct.pack("<I", sum(seg) & 0xFFFFFFFF))
        expect_k(ser, f"段 0x{addr+off:08X}")
        off += len(seg)
        print(f"\r  {off*100//len(data)}%  {off//1024}KB  "
              f"{off/max(time.time()-t0,0.01)/1024:.0f}KB/s", end="")
    print(f"\n  完成,用时 {time.time()-t0:.1f}s")


def wait_marker(ser, marker, echo=True, timeout=120):
    """读串口直到看到 marker(如 b'<<DONE>>');echo=True 时把生成的英文流式打屏,
       但滤掉所有 <<...>> 协议标记(只显示故事本身)。"""
    import re
    buf = b""; shown = 0
    deadline = time.time() + timeout
    while time.time() < deadline:
        d = ser.read(64)
        if not d:
            continue
        buf += d
        if echo:
            # 只打 buf 中 shown 之后、且不含未闭合 '<' 的部分;滤掉 <<...>> 标记
            text = buf.decode("utf-8", "replace")
            # 保留可能跨块的 '<' 前缀:只处理到最后一个 '<' 之前(避免切断标记)
            cut = text.rfind("<")
            safe = text if cut < 0 else text[:cut]
            clean = re.sub(r"<<[^>]*>>", "", safe)
            if len(clean) > shown:
                sys.stdout.write(clean[shown:]); sys.stdout.flush()
                shown = len(clean)
        if marker in buf:
            return buf
    return None


def tokenize(tok, text):
    ids = tok(text).input_ids
    return ids


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", required=True)
    ap.add_argument("--baud", type=int, default=1000000)
    ap.add_argument("--weights", help="权重 bin(首次传);省略=板上权重还在,直接聊")
    ap.add_argument("--prog", help="交互程序 bin(首次传)")
    ap.add_argument("--gen", type=int, default=40, help="每次生成多少 token")
    ap.add_argument("--tok", default=None, help="tokenizer 目录(默认 models/tinystories8m_tok)")
    a = ap.parse_args()

    here = os.path.dirname(os.path.abspath(__file__))
    tokdir = a.tok or os.path.join(here, "..", "..", "..", "models", "tinystories8m_tok")
    from transformers import AutoTokenizer
    tok = AutoTokenizer.from_pretrained(tokdir)

    ser = serial.Serial(a.port, a.baud, timeout=0.3)
    ser.reset_input_buffer()
    print(f"[uart] {a.port} @ {a.baud}")

    # ---- 首次:传权重 + 程序 + 启动(照 loader 协议)----
    if a.weights or a.prog:
        # 等 bootloader 横幅
        ser.timeout = 0.2
        buf = b""; deadline = time.time() + 8
        while time.time() < deadline and b"LDR1" not in buf:
            buf += ser.read(64)
        print(f"[uart] {buf!r}" if buf else "[uart] 没等到横幅,继续")
        time.sleep(0.2); ser.reset_input_buffer(); ser.timeout = 10
        if a.weights:
            cmd_load(ser, a.weights, WT_ADDR)
        if a.prog:
            cmd_load(ser, a.prog, PROG_ADDR)
            print(f"[go] 启动交互程序 0x{PROG_ADDR:08X}")
            ser.write(b"G" + struct.pack("<I", PROG_ADDR))
        ser.timeout = 0.3

    print("\n=== 交互聊天开始(输入英文回车,加速器续写;Ctrl-C 退出)===")
    print("    提示:用英文,像 'Once upon a time, a cat' 这种故事开头效果最好。\n")

    # 启动后板子每轮循环都会先打 <<READY>> 再阻塞等 prompt。我们不逐轮去"等" READY
    # (它常和上一轮的 <<DONE>> 挨太近被一起读掉 → 误报超时);而是:每次发 prompt 前
    # 清空输入缓冲(丢掉残留的 READY/DONE),板子此刻正阻塞在 uart_getc 等我们发包。
    while True:
        try:
            text = input("\n你 > ").strip()
        except (EOFError, KeyboardInterrupt):
            print("\n再见！"); break
        if not text:
            continue
        ids = tokenize(tok, text)
        if len(ids) > 400:
            ids = ids[:400]
        # 发协议:[0xA5 0x5A 同步头][u16 n_prompt][u16 n_gen][int32 ids...]
        #   同步头让板子跳过任何残留/错位字节后再读头 → 永不因字节错位死锁。
        pkt = b"\xA5\x5A" + struct.pack("<HH", len(ids), a.gen)
        pkt += b"".join(struct.pack("<i", i) for i in ids)
        ser.reset_input_buffer()   # 丢掉残留的 <<READY>>/<<DONE>>,板子正阻塞等包
        ser.write(pkt)
        # 流式接收生成的英文(<<GEN>> 之后 → <<DONE>> 之前的都是故事)
        print("加速器 > ", end="", flush=True)
        wait_marker(ser, b"<<GEN>>", echo=False, timeout=15)
        wait_marker(ser, b"<<DONE>>", echo=True, timeout=300)
        print()


if __name__ == "__main__":
    main()
