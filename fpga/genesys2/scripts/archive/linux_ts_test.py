# linux_ts_test.py —— 引导/接入 Linux,自动跑 ts_linux,回显全程。
#   前提:三段 Linux 镜像 + 权重(@0x84400000)已经 send_image --load 完。
#   智能:先探活。若 shell 已在跑(之前引导过)→ 不重发 GO,直接用;否则发 GO 引导。
#   用法: python linux_ts_test.py [--prompt "Once upon a time"] [--gen 8]
import serial, struct, time, sys, argparse

ap = argparse.ArgumentParser()
ap.add_argument("--port", default="COM4"); ap.add_argument("--baud", type=int, default=1000000)
ap.add_argument("--prompt", default="Once upon a time, there was a little")
ap.add_argument("--gen", type=int, default=8)
ap.add_argument("--go", default="0x80000000")
ap.add_argument("--force-go", action="store_true", help="即使 shell 在跑也重发 GO(重新引导)")
a = ap.parse_args()

ser = serial.Serial(a.port, a.baud, timeout=0.2)

def drain(sec):
    """读 sec 秒,回显,返回累积字节。"""
    buf = b""; t0 = time.time()
    while time.time() - t0 < sec:
        d = ser.read(512)
        if d:
            sys.stdout.write(d.decode("utf-8", "replace")); sys.stdout.flush()
            buf += d
    return buf

def is_prompt(buf):
    return b"~ #" in buf or b"/ #" in buf

# 0) 探活:敲一个回车,看有没有 shell 提示符回来
ser.reset_input_buffer()
ser.write(b"\n"); ser.flush()
probe = drain(1.5)
live = is_prompt(probe) and not a.force_go

if live:
    print("\n[探活] Linux shell 已在运行,跳过 GO,直接用。")
else:
    print(f"\n[go] 0x{int(a.go,0):08X} 引导 Linux…(等 shell,~10-30s)")
    ser.reset_input_buffer()
    ser.write(b"G" + struct.pack("<I", int(a.go, 0))); ser.flush()
    # 等 busybox 提示符(root 家目录是 "~ #",不是 "/ #")
    buf = b""; t0 = time.time(); ok = False
    while time.time() - t0 < 90:
        d = ser.read(512)
        if d:
            sys.stdout.write(d.decode("utf-8", "replace")); sys.stdout.flush()
            buf += d
            if is_prompt(buf): ok = True; break
    if not ok:
        print("\n★超时:没等到 shell 提示符"); sys.exit(1)
    print("\n[ok] Linux shell 就绪。")

time.sleep(0.5)
ser.reset_input_buffer()

# 跑 ts_linux。生成期间持续回显;无活动 120s 或回到提示符即结束
#   (无 cache 软核推理慢,给足空窗)
cmd = f'ts_linux "{a.prompt}" {a.gen}\n'
print(f"\n[run] {cmd.strip()}")
ser.write(cmd.encode()); ser.flush()
buf = b""; last = time.time()
while time.time() - last < 120:
    d = ser.read(512)
    if d:
        last = time.time()
        sys.stdout.write(d.decode("utf-8", "replace")); sys.stdout.flush()
        buf += d
        # 命令回显后再见到提示符 = 结束
        if b"ts_linux" in buf and is_prompt(buf.split(b"ts_linux", 1)[1]):
            break
print("\n[done] 测试会话结束(板上 Linux 仍在跑,可用 send_image 交互终端继续玩)")
ser.close()
