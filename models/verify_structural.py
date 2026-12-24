# verify_structural.py -- 结构性自检:核对生成工程/布局的结构约束(非数值对拍)。
#   用法: python verify_structural.py
#
# 本脚本的实测点全部取自【Tout8 / Tin16 / DRAM_DW=128】的 -DDSE_BENCH bench,
#   验的是【未标定的结构式】。所以这里强制 DSE_RAW=1 —— 逐算子标定按【交付档】
#   (CNN Tout32 / transformer Tout16,都是 DW=256)重写了 conv/pool/elem/ln/softmax 的形式,
#   拿标定后的公式去对 DW=128 的 bench 点必然对不上(conv 会显示 21.7%、fc 65%、pool 62%)。
#   交付档的标定误差用另一个脚本复算:python models/verify_calib.py --both
import os; os.environ["DSE_RAW"] = "1"
import sys; sys.path.insert(0,'models')
try:   # Windows 控制台默认 cp1252 / 936,打印中文或 ★ 会抛 UnicodeEncodeError
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass
import dse
assert not dse.CALIB_ON, "verify_structural 必须跑未标定模式(见文件头)"

def cost(L,tout=8,tin=16): return dse.layer_cost(L,tout=tout,tin=tin,buf_bytes=131072,dram_dw=128,reuse=(0,0))["op_latency"]
def show(name, pts, mk):
    print(f"=== {name} ===")
    es=[]
    for p in pts:
        L,meas=mk(p)
        pr=cost(L); e=(pr-meas)/meas*100; es.append(abs(e))
        print(f"  {p[0]:9s} pred={pr:6d} meas={meas:6d} {e:+6.1f}%")
    print(f"  平均{sum(es)/len(es):.1f}% 最大{max(es):.1f}%\n")
    return sum(es)/len(es)

# conv (measured convfp_fsm_dat, the roofline target)
show("CONV", [
 ('conv_s',1,8,8,8,3,966),('conv_m',16,32,16,16,3,10879),('conv_l',32,64,16,16,3,43301),
 ('conv_w',16,16,32,32,3,19508),('conv_88',64,64,8,8,3,27717)],
 lambda p:({"type":"conv","cin":p[1],"cout":p[2],"h":p[3],"w":p[4],"ky":p[5],"kx":p[5]},p[6]))
show("FC", [('fc_s',64,32,767),('fc_m',256,64,4968),('fc_w',512,128,18509),('fc_d',1024,64,19871),('fc_sq',128,128,4626)],
 lambda p:({"type":"fc","cin":p[1],"cout":p[2]},p[3]))
show("POOL", [('pool_s',8,8,286),('pool_m',16,28,4494),('pool_l',16,56,17768),('pool_c',64,14,4482),('pool_t',16,14,1141)],
 lambda p:({"type":"pool","cin":p[1],"h":p[2],"w":p[2]},p[3]))
show("MVM-f2w", [('f2w_16',16,16,311),('f2w_24',24,24,335),('f2w_32',32,32,491),('f2w_48',48,48,1101),('f2w_64',64,64,1714),('f2w_96',96,96,3716)],
 lambda p:({"type":"mvm","variant":"f2w","token":p[1],"width_in":p[2],"width_out":8},p[3]))
show("MVM-trp", [('trp_16',16,16,204),('trp_24',24,24,296),('trp_32',32,32,422),('trp_48',48,48,869),('trp_64',64,64,1343),('trp_96',96,96,2791)],
 lambda p:({"type":"mvm","variant":"trp","token":p[1],"width_in":8,"width_out":p[2]},p[3]))
show("SOFTMAX", [('sm_16',16,298),('sm_32',32,825),('sm_48',48,2017),('sm_64',64,3185),('sm_96',96,7106),('sm_128',128,12608)],
 lambda p:({"type":"softmax","token":p[1]},p[2]))
show("LN", [('ln_t16',16,32,435),('ln_t32',32,32,600),('ln_t64',64,32,1193),('ln_t128',128,32,2365),('ln_c16',64,16,666),('ln_c64',64,64,2247),('ln_c128',64,128,4361)],
 lambda p:({"type":"ln","token":p[1],"chin":p[2]},p[3]))
# 新算子——tb_soc 仿真 bench 实测 reg23(仿真=上板同源,conv_s 944 vs 上板 966 差<2%)
show("CHPOOL", [('chp_s',64,16,714),('chp_m',128,32,2573),('chp_v',250,32,5043),('chp_l',500,64,19305)],
 lambda p:({"type":"chpool","win":p[1],"chin":p[2]},p[3]))
show("ELEMWISE", [('ew_s',16,8,8,1219),('ew_m',64,1,64,4319),('ew_l',128,16,16,35360),('ew_w',64,32,32,68399)],
 lambda p:({"type":"elementwise","cin":p[1],"h":p[2],"w":p[3]},p[4]))
show("FILTER", [('flt_s',1000,167,12001),('flt_m',5000,167,54524),('flt_v',10000,167,107793)],
 lambda p:({"type":"filter","dat_num":p[1],"kx":p[2]},p[3]))
