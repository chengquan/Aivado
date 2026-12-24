# ab_lmhead.py —— A/B 对拍 lm_head 多-tile(A) vs 单-tile(B)。
#   前提:板在 loader(刚复位)。流程:
#     1) 传权重 t16_bf@0x82000000(慢,~10min)+ B版程序 ts_single.bin@0x80000000
#     2) GO → B版跑 TS_GEN token,打 TS_PROF 段计时(lmv 基线),return_to_loader
#     3) 传 A版程序 ts_headed.bin@0x80000000(小,秒级),GO → A版(lmv 优化),对比
#   逐字符 echo 自同步不需要(这是 loader 协议,非 Linux shell;send_image 走自己的协议)。
import serial, struct, sys, time, subprocess, os

PORT="COM4"; BAUD=1000000
HERE=r"C:\qsoc_fpga\tinystories"
WEIGHTS="tinystories_weights_t16_bf.bin"
IDS="tinystories_ids.bin"   # prompt token ids @0x81700000
PROG_B="ts_single.bin"    # 单-tile 基线
PROG_A="ts_headed.bin"    # 多-tile 优化

def send_image(loads, go=None):
    args=["python", os.path.join(HERE,"send_image.py"), "--port",PORT,"--baud",str(BAUD)]
    for f,a in loads: args += ["--load", f"{f}@{a}"]
    if go: args += ["--go", go]
    print(">>>", " ".join(args)); sys.stdout.flush()
    subprocess.run(args, cwd=HERE, check=True)

def watch(tag, idle=20, hard=600):
    """GO 之后监听 UART,回显,直到 return_to_loader(见 'LDR' 提示)或空闲超时。
       idle 短(20s):程序跑完打 'inference done' + 'LDR1' 即结束,不干等。"""
    ser=serial.Serial(PORT,BAUD,timeout=0.3)
    buf=b""; last=time.time(); t0=time.time()
    print(f"--- watch {tag} ---")
    while time.time()-last<idle and time.time()-t0<hard:
        d=ser.read(512)
        if d:
            last=time.time()
            sys.stdout.write(d.decode("utf-8","replace")); sys.stdout.flush()
            buf+=d
            # return_to_loader 后 loader 打印 'LDR1';或 'inference done'
            tail=buf[-80:]
            if b"LDR" in tail or b"inference done" in tail:
                time.sleep(1.0)
                # 读净残余
                d2=ser.read(512)
                if d2: sys.stdout.write(d2.decode("utf-8","replace")); sys.stdout.flush(); buf+=d2
                break
    ser.close()
    return buf.decode("utf-8","replace")

if __name__=="__main__":
    # 步骤1+2:传权重+B版,GO
    print("\n########## 传权重(慢)+ ids + B版单-tile,GO ##########")
    send_image([(WEIGHTS,"0x82000000"),(IDS,"0x81700000"),(PROG_B,"0x80000000")], go="0x80000000")
    b_out = watch("B(单-tile 基线)", idle=120)

    # 步骤3:传 A版(小),GO(权重已驻留)
    print("\n########## 传 A版多-tile(权重复用),GO ##########")
    send_image([(PROG_A,"0x80000000")], go="0x80000000")
    a_out = watch("A(多-tile 优化)", idle=120)

    print("\n\n================ A/B 对比小结 ================")
    import re
    def grab_lmv(txt):
        # TS_PROF 段名:ln qkv attn wo bias res f1g f2 lmv larg
        m=re.findall(r"lmv[=:\s]+(\d+)", txt)
        return m
    print("B(单-tile) lmv 采样:", grab_lmv(b_out))
    print("A(多-tile) lmv 采样:", grab_lmv(a_out))
    print("(完整段计时见上面各自输出)")
