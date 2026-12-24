#!/usr/bin/env python3
"""chat_debug.py — 交互调试版:发包后把板子所有输出原样打屏(不滤<<...>>标记)。"""
import argparse,struct,sys,time,os
import serial
ap=argparse.ArgumentParser()
ap.add_argument("--port",required=True); ap.add_argument("--baud",type=int,default=1000000)
ap.add_argument("--gen",type=int,default=40); ap.add_argument("--tok",default="tok")
ap.add_argument("--prog",help="可选:先经 loader 传程序并启动(板子须在 bootloader,按过复位)")
a=ap.parse_args()
from transformers import AutoTokenizer
tok=AutoTokenizer.from_pretrained(a.tok)
ser=serial.Serial(a.port,a.baud,timeout=0.3); ser.reset_input_buffer()
if a.prog:
    # 照 loader 协议传程序+启动(R 段+校验和→K;G 跳转)。板子须在 bootloader。
    # ★先小包探测 loader 是否应答,活着才开始真传输——不对着还在跑程序的板子盲灌
    #   60KB(那会在程序 return_to_loader 后留下垃圾字节,可能把 loader 也搞僵)。
    #   探测失败自动等待重试(最多 90s,覆盖 ts_time 自检收尾回 loader 的时间)。
    ser.timeout=0.2; buf=b""; t0=time.time()
    while time.time()-t0<8 and b"LDR1" not in buf: buf+=ser.read(64)
    print(f"[uart] {buf[-24:]!r}" if buf else "[uart] 没等到 LDR1 横幅(可能早打过),继续探测")
    time.sleep(0.2); ser.reset_input_buffer(); ser.timeout=2
    probe=b"\x00\x00\x00\x00"   # 4 字节零写到 DRAM 无害角落 0x80F00000(A_OUT 区)
    t0=time.time(); alive=False
    while time.time()-t0<90:
        ser.reset_input_buffer()
        ser.write(b"R"+struct.pack("<II",0x80F00000,4)+probe+struct.pack("<I",0))
        if ser.read(1)==b"K": alive=True; break
        print("  [probe] loader 未应答,3s 后重试(板子可能还在跑上一个程序)…")
        time.sleep(3)
    if not alive:
        sys.exit("★90s 内 loader 无应答:板子不在 bootloader 且没自己回来 → 按复位键;"
                 "注意按复位后 DDR 权重不可信,须重跑 send_image 重传权重+自检")
    ser.timeout=10
    data=open(a.prog,"rb").read(); off=0; CHUNK=60000
    while off<len(data):
        seg=data[off:off+CHUNK]
        ser.write(b"R"+struct.pack("<II",0x80000000+off,len(seg))); ser.write(seg)
        ser.write(struct.pack("<I",sum(seg)&0xFFFFFFFF))
        r=ser.read(1)
        if r!=b"K": sys.exit(f"★传输失败 {r!r}(板子不在 bootloader?按复位重来)")
        off+=len(seg)
    print(f"[load] {a.prog} {len(data)}B → 0x80000000")
    ser.write(b"G"+struct.pack("<I",0x80000000)); print("[go] 启动")
    ser.timeout=0.3
    # 显示启动横幅+<<READY>>(原样,2 秒窗口)
    t0=time.time()
    while time.time()-t0<2:
        d=ser.read(256)
        if d: sys.stdout.write(d.decode("utf-8","replace")); sys.stdout.flush()
    print()
print(f"[uart] {a.port} @ {a.baud}  (板子程序应已在跑;直接发 prompt)")
print("  命令: /ldr = 无损回 bootloader(权重留 DRAM,换程序不重传) | "
      "gen=40 = 改本会话生成词数 | 直接打英文 = 生成")
cur_gen=a.gen
while True:
    try: text=input(f"\n你 (gen={cur_gen}) > ").strip()
    except (EOFError,KeyboardInterrupt): print("\n再见"); break
    if not text: continue
    # ---- 本地命令 ----
    if text.lower()=="/ldr":
        # 发退出码 np=0xFFFF → 板子 return_to_loader,权重不丢。★仅当板子在 <<READY>>
        # 阻塞等包时才生效;生成中发无效,须等 <<DONE>> 后再敲。
        pkt=b"\xA5\x5A"+struct.pack("<HH",0xFFFF,0)
        ser.reset_input_buffer(); ser.write(pkt); ser.flush()
        print("[/ldr] 请求回 bootloader…",end="",flush=True)
        buf=b""; t0=time.time()
        while time.time()-t0<5:
            d=ser.read(256); buf+=d
            if d: sys.stdout.write(d.decode("utf-8","replace")); sys.stdout.flush()
            if b"LDR1" in buf or b"BYE" in buf: break
        if b"LDR1" in buf or b"BYE" in buf:
            print("\n✓ 已回 LDR,权重留 DRAM;下次 --prog 秒进,无需重传"); break
        else:
            print("\n✗ 没确认(可能还在生成中)——等 <<DONE>> 后再敲 /ldr"); continue
    if text.lower().startswith("gen="):
        try:
            cur_gen=max(1,min(480,int(text[4:]))); print(f"[gen] 本会话生成词数改为 {cur_gen}")
        except ValueError: print("[gen] 用法: gen=40")
        continue
    ids=tok(text).input_ids[:400]
    pkt=b"\xA5\x5A"+struct.pack("<HH",len(ids),cur_gen)+b"".join(struct.pack("<i",i) for i in ids)
    print(f"[send] {len(ids)} tokens, gen={cur_gen}, {len(pkt)} bytes: {ids}")
    ser.reset_input_buffer(); ser.write(pkt); ser.flush()
    # 原样读板子输出(全显示,含 <<...>> 标记)。★无活动超时:有字节就一直等
    #  (Tout16 每 token 可能十几秒,按总时长掐会误判挂死→重发=错位之源)。
    deadline=time.time()+120; tail=b""
    while time.time() < deadline:
        d=ser.read(256)
        if d:
            deadline=time.time()+120
            sys.stdout.write(d.decode("utf-8","replace")); sys.stdout.flush()
            tail=(tail+d)[-64:]          # ★滚动尾巴跨块找 DONE(防标记被读窗切断漏检)
        # ★窗口须>len("<<DONE>>\n<<READY>>\n")=19:全硬件版两标记同 chunk 到达,16 字节窗
        #   会把 <<D 挤掉→永不匹配→白等 120s 超时(变快暴露的旧 bug)。同时认 READY 兜底。
        if b"<<DONE>>" in tail or b"<<READY>>" in tail: break
    print()
