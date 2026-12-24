# linux_ts_run.py —— 用"回显自同步"逐字符发命令(hvc0 无RX FIFO,1Mbaud 回显期丢字),
#   跑 ts_linux 并回显生成的故事。假定 Linux 已在跑(shell 活)。
#   用法: python linux_ts_run.py [--prompt "..."] [--gen 8]
import serial, time, sys, argparse

ap = argparse.ArgumentParser()
ap.add_argument("--port", default="COM4"); ap.add_argument("--baud", type=int, default=1000000)
ap.add_argument("--prompt", default="Once upon a time, there was a little")
ap.add_argument("--prompt-file", default=None, help="从文件读 prompt(绕开 cmd.exe 引号剥离)")
ap.add_argument("--gen", type=int, default=8)
a = ap.parse_args()
if a.prompt_file:
    with open(a.prompt_file, "r", encoding="utf-8") as f:
        a.prompt = f.read().strip()

ser = serial.Serial(a.port, a.baud, timeout=0.2)

def read_for(sec):
    buf = b""; t0 = time.time()
    while time.time() - t0 < sec:
        d = ser.read(512)
        if d: buf += d
    return buf

def send_char_echo(ch, per_to=0.3):
    ser.write(bytes([ch])); ser.flush()
    t0 = time.time(); got = b""
    while time.time() - t0 < per_to:
        d = ser.read(64)
        if d:
            got += d
            if bytes([ch]) in got or ch in (10, 13): return got
    return got

def type_line(s):
    for ch in s.encode():
        send_char_echo(ch)
    ser.write(b"\r"); ser.flush()

# 唤醒 + 确认 shell
ser.write(b"\r"); ser.flush()
wk = read_for(1.0)
if b"#" not in wk:
    print("★没看到 shell 提示符,先确认 Linux 已引导。收到:", repr(wk)); sys.exit(1)

# 组命令。prompt 里有空格,用引号包住;shell 会正确收(逐字符发,引号也逐字符)
cmd = f'ts_linux "{a.prompt}" {a.gen}'
print(f">>> {cmd}\n")
type_line(cmd)

# 持续回显生成过程;无活动 180s 结束(无cache软核推理慢,给足)
buf = b""; last = time.time()
while time.time() - last < 180:
    d = ser.read(512)
    if d:
        last = time.time()
        sys.stdout.write(d.decode("utf-8", "replace")); sys.stdout.flush()
        buf += d
        # 命令回显后再见提示符 = 结束
        if b"ts_linux" in buf:
            tail = buf.split(b"ts_linux", 1)[1]
            if b"~ #" in tail or b"/ #" in tail: break
print("\n[done]")
ser.close()
