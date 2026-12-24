# run_prune.py —— 上板跑裁词表版,读 lmv 段计时 + 故事。
#   传裁词表 blob(42MB)@0x82000000 + ids@0x81700000 + ts_prune.bin@0x80000000,GO。
import serial, sys, time, subprocess, os, re
PORT="COM4"; BAUD=1000000; HERE=r"C:\qsoc_fpga\tinystories"

subprocess.run(["python",os.path.join(HERE,"send_image.py"),"--port",PORT,"--baud",str(BAUD),
    "--load","ts_weights_prune.bin@0x82000000",
    "--load","tinystories_ids.bin@0x81700000",
    "--load","ts_prune.bin@0x80000000","--go","0x80000000"], cwd=HERE, check=True)

ser=serial.Serial(PORT,BAUD,timeout=0.3); buf=b""; last=time.time()
while time.time()-last<60:
    d=ser.read(512)
    if d:
        last=time.time(); sys.stdout.write(d.decode("utf-8","replace")); sys.stdout.flush(); buf+=d
        if b"LDR" in buf[-60:]: time.sleep(1.0); break
ser.close()
txt=buf.decode("utf-8","replace")
print("\n\n===== 裁词表版小结 =====")
print("lmv(ms):", re.findall(r"lmv=(\d+)", txt))
print("larg(ms):", re.findall(r"larg=(\d+)", txt))
m=re.search(r"==== 完整故事 ====\s*(.+?)====", txt, re.S)
print("故事:", m.group(1).strip() if m else "(未捕获)")
