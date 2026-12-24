#!/usr/bin/env python3
"""send_image.py —— 经 UART 给板上装载器(fpga/genesys2/sw/loader.c)灌镜像并启动。

协议(小端): 'R'+addr+len+data+csum → 'K'/'E';'T'+addr+len → 'K'/'E';'G'+addr → 跳转。
用法:
  python3 send_image.py --port COM5 --baud 1000000 \
      --test 0x80000000:0x100000 \
      --load image.bin@0x80000000 --load disk.bin@0x82000000 \
      --go 0x80000000
Windows 上 --port COMx;WSL 里若用 usbipd 直通则 /dev/ttyUSBx。需要 pyserial。
"""
import argparse, struct, sys, time

#   ★Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError,而这是上板路径上的工具,崩在「还没碰到板子」的位置。
#     (2026-10-02 实测:send_image.py 第一行 print 就崩。)
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

try:
    import serial
except ImportError:
    sys.exit("缺 pyserial:pip install pyserial")

CHUNK = 60000     # 单段大小(loader 逐字节收,分段给进度和重试留粒度)


def expect_k(ser, what):
    r = ser.read(1)
    if r != b"K":
        sys.exit(f"★{what} 失败:回应 {r!r}(期望 K)")


def cmd_load(ser, path, addr):
    data = open(path, "rb").read()
    print(f"[load] {path} → 0x{addr:08X}({len(data)} 字节)")
    t0 = time.time()
    off = 0
    while off < len(data):
        seg = data[off:off + CHUNK]
        ser.write(b"R" + struct.pack("<II", addr + off, len(seg)))
        ser.write(seg)
        ser.write(struct.pack("<I", sum(seg) & 0xFFFFFFFF))
        expect_k(ser, f"段 0x{addr+off:08X}")
        off += len(seg)
        done = off * 100 // len(data)
        print(f"\r  {done}%  {off//1024}KB  {off/max(time.time()-t0,0.01)/1024:.0f}KB/s", end="")
    print(f"\n  完成,用时 {time.time()-t0:.1f}s")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", required=True)
    #   2026-10-03 默认从 2000000 改成 1000000。
    #     两块板烧出来的 UART 都是 1M baud(Genesys2 25.00MHz/BIT_DIV=24、
    #     ZCU102 100.01MHz/BIT_DIV=99), 全仓 36 条文档命令写的也都是 --baud 1000000,
    #     只有这个默认值和本文件开头的用法示例写着 2000000 —— 不带 --baud 跑就是错的,
    #     症状是「收不到回应」, 最像板子坏了。守卫: check_mmcm_divide.py 判据6。
    ap.add_argument("--baud", type=int, default=1000000,
                    help="default 1000000 = both boards actual baud")
    ap.add_argument("--test", action="append", default=[], help="addr:len DDR 自测")
    ap.add_argument("--load", action="append", default=[], help="file@addr")
    ap.add_argument("--go", help="跳转地址")
    a = ap.parse_args()

    ser = serial.Serial(a.port, a.baud, timeout=10)
    ser.reset_input_buffer()
    print(f"[uart] {a.port} @ {a.baud}(按一下板上复位键看 LDR1 横幅)")
    # ★等横幅:read_until 第二参是"字节数上限"不是超时——旧写法只吃 4 字节,
    #   横幅尾部换行残留缓冲区,被误当第一段命令的应答(期望 K 收到 \r)。
    #   正确姿势:限时轮询等 LDR1 出现,然后静默 0.2s 并清空残留再发命令。
    ser.timeout = 0.2
    deadline = time.time() + 8
    buf = b""
    while time.time() < deadline and b"LDR1" not in buf:
        buf += ser.read(64)
    print(f"[uart] 收到: {buf!r}" if buf else "[uart] 没等到横幅(可能早已启动),继续")
    time.sleep(0.2)
    ser.reset_input_buffer()
    ser.timeout = 10

    for t in a.test:
        addr, ln = (int(x, 0) for x in t.split(":"))
        print(f"[test] DDR 自测 0x{addr:08X} 长 0x{ln:X} ...", end="", flush=True)
        ser.write(b"T" + struct.pack("<II", addr, ln))
        expect_k(ser, "DDR 自测")
        print(" PASS")

    for l in a.load:
        path, addr = l.rsplit("@", 1)
        cmd_load(ser, path, int(addr, 0))

    if a.go:
        addr = int(a.go, 0)
        print(f"[go] 跳转 0x{addr:08X},进入交互终端(退出:Ctrl-] 或 Ctrl-T q)")
        ser.write(b"G" + struct.pack("<I", addr))
        ser.timeout = 0.05
        try:
            # 全双工交互:pyserial 自带 miniterm(键盘 → 串口,串口 → 屏幕)
            from serial.tools.miniterm import Miniterm
            term = Miniterm(ser, echo=False)
            term.exit_character = chr(0x1D)      # Ctrl-]
            term.set_rx_encoding("utf-8", errors="replace")
            term.set_tx_encoding("utf-8")
            term.start()
            term.join()
        except ImportError:
            print("[warn] miniterm 不可用,退化为只读输出(Ctrl-C 退出)")
            try:
                while True:
                    d = ser.read(4096)
                    if d:
                        sys.stdout.write(d.decode("utf-8", "replace")); sys.stdout.flush()
            except KeyboardInterrupt:
                pass


if __name__ == "__main__":
    main()
