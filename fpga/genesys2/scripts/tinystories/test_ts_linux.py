#!/usr/bin/env python3
"""test_ts_linux.py —— Linux 版 ts_linux(KV cache O(n))一键板级测试。

★前置(只需你物理做一件事):
  1. 板子上电、USB 插好(COM4)。
  2. ★SW0 拨到「上」(UART 装载器模式 —— loader.c 实测:SW0=1 打 LDR1,SW0=0 走 flash 自启)。

然后本脚本自动:
  ① (可选 --flash) 重烧 genesys2_wtbuf17.bit(拉全局复位 → CPU 进 loader 打 LDR1);
     若不烧,请你按一下 CPU_RESET 键(R19)让 loader 报到。
  ② 等 LDR1 → send_image 灌:3 段 Linux 镜像 + disk.cpio(含新 ts_linux) + 权重 blob@0x84400000 → --go;
  ③ 等 Linux shell(~ #)→ 逐字符 echo 自同步发 `ts_linux "<prompt>" <gen>` → 回显生成的故事。

用法(在能拨 SW0 的机器上):
  python test_ts_linux.py --flash --prompt "Once upon a time, there was a little" --gen 40
  python test_ts_linux.py         # 不重烧(已在 loader),默认 prompt

产物路径默认 C:/qsoc_fpga/stage2/(可 --stage 改)。COM4 / 1Mbaud。
★hvc0 无 RX FIFO,1M 下连续发丢字 → 发命令必须逐字符 echo 自同步(send_line)。
"""
import argparse, struct, subprocess, sys, time, os

try:
    import serial
except ImportError:
    sys.exit("缺 pyserial:pip install pyserial")

ap = argparse.ArgumentParser()
ap.add_argument("--port", default="COM4")
ap.add_argument("--baud", type=int, default=1000000)
ap.add_argument("--stage", default="C:/qsoc_fpga/stage2")
ap.add_argument("--prompt", default="Once upon a time, there was a little")
ap.add_argument("--gen", type=int, default=40)
ap.add_argument("--flash", action="store_true", help="先重烧 bit(拉复位进 loader);否则你手动按 CPU_RESET")
ap.add_argument("--vivado", default="C:/AMDDesignTools/2025.2/Vivado/bin/vivado.bat")
ap.add_argument("--go", default="0x80000000")
a = ap.parse_args()

S = a.stage.rstrip("/")
WEIGHT_ADDR = 0x84400000  # ts_linux 权重区(WT_PHYS);KV cache 在 0x88600000(CPU 不碰,无需灌)


def flash_bit():
    tcl = f"{S}/program_wtbuf17.tcl"
    print(f"[flash] 烧 {S}/genesys2_wtbuf17.bit(约 7s,拉全局复位→CPU 进 loader)…")
    r = subprocess.run(["cmd.exe", "/c", f'"{a.vivado}" -mode batch -source {tcl}'],
                       capture_output=True, text=True)
    if "End of startup status: HIGH" in r.stdout:
        print("[flash] OK(startup HIGH)")
    else:
        print("[flash] ⚠ 未见 startup HIGH,输出尾:\n", r.stdout[-400:])


def main():
    if a.flash:
        flash_bit()
    else:
        print("[提示] 未 --flash;请确认已按 CPU_RESET 键让 loader 报到(或加 --flash 自动烧)。")

    ser = serial.Serial(a.port, a.baud, timeout=0.2)

    # ---- 等 LDR1 ----
    print(f"[uart] {a.port}@{a.baud} 等 LDR1(30s;若无:检查 SW0 是否拨上、是否按了复位)…")
    buf = b""; t0 = time.time()
    while time.time() - t0 < 30 and b"LDR1" not in buf:
        d = ser.read(256)
        if d:
            sys.stdout.buffer.write(d); sys.stdout.flush(); buf += d
    if b"LDR1" not in buf:
        if b"FBOOT" in buf:
            sys.exit("\n★收到 FBOOT = SW0 在「下」(flash 模式)。请拨 SW0 到「上」再来。")
        sys.exit("\n★没等到 LDR1。多半 SW0 没拨上,或没按 CPU_RESET。")
    print("\n[uart] LDR1 收到,开始灌镜像+权重…")

    # ---- send_image 灌(复用 send_image.py 的 R/T/G 协议) ----
    here = os.path.dirname(os.path.abspath(__file__))
    send_image = os.path.join(here, "..", "send_image.py")
    ser.close()  # 交给 send_image 独占串口
    loads = [
        f"{S}/linux_0_0x80000000.bin@0x80000000",
        f"{S}/linux_1_0x80400000.bin@0x80400000",
        f"{S}/linux_2_0x83000000.bin@0x83000000",
        f"{S}/disk.cpio.bin@0x82000000",
        f"{S}/ts_weights_linux.bin@0x{WEIGHT_ADDR:08X}",  # 65MB ~7min
    ]
    cmd = [sys.executable, send_image, "--port", a.port, "--baud", str(a.baud)]
    for l in loads:
        cmd += ["--load", l]
    cmd += ["--go", a.go]
    print("[load] 灌 3 段 Linux + disk + 权重(65MB ~7min)…")
    subprocess.run(cmd, check=True)

    # ---- 等 shell,跑 ts_linux ----
    ser = serial.Serial(a.port, a.baud, timeout=0.3)
    print("[boot] 等 Linux shell(~ #)…")
    buf = b""; t0 = time.time()
    while time.time() - t0 < 90 and b"~ #" not in buf and b"/ #" not in buf:
        d = ser.read(512)
        if d:
            sys.stdout.buffer.write(d); sys.stdout.flush(); buf += d
    if b"#" not in buf:
        sys.exit("\n★超时没等到 shell。")
    print("\n[shell] 就绪,发 ts_linux…")

    def send_line(cmd):
        for ch in cmd.encode():
            ser.write(bytes([ch])); ser.flush()
            t = time.time()
            while time.time() - t < 0.3:
                d = ser.read(16)
                if d and (bytes([ch]) in d or ch in (10, 13)): break
        ser.write(b"\r"); ser.flush()

    time.sleep(0.5); ser.reset_input_buffer()
    send_line(f'ts_linux "{a.prompt}" {a.gen}')
    print(f"[run] ts_linux \"{a.prompt}\" {a.gen}\n---- 故事 ----")
    t0 = time.time(); last = t0
    while time.time() - last < 120:
        d = ser.read(512)
        if d:
            sys.stdout.buffer.write(d); sys.stdout.flush(); last = time.time()
            if b"~ #" in d and time.time() - t0 > 3: break
    ser.close()
    print("\n---- 完 ----")


if __name__ == "__main__":
    main()
