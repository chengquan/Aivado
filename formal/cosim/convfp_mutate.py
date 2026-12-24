#!/usr/bin/env python3
"""convfp_mutate.py <仓库根> <输出目录> <变异名> —— 浮点卷积对拍的反向对照(run_convfp_neg.sh 调用;formal/README.md §2.22 / §5.22):
把 src/operator 整个拷到 <输出目录>/operator,对 ops/conv(卷积骨架,两档共用)的一个文件做一处改动(每个变异必须恰好命中,否则报错退出),
打印改动。<输出目录> 当 SRCROOT 传给 formal/cosim/run_convfp.sh。

  SCALE    点积单元的 scale 从 1.0 改成 2.0(只改第一个单元)        LOADNEW  累加的第一项不从 0 加起(读暂存里的旧值)
  RELU     ReLU 截掉的是正数                                        PADX     取数的列坐标不减 Px
  STRIDEY  取数的行坐标把 Sy 当 1                                   KXKY     取数的坐标里 ky、kx 互换
  后处理(跑集合 3):
  BNSWAP   BN 的 w 取成 b 那一半        BNRELU   BN 的 ReLU 截反        BNPIX   一组 BN 参数少管一个像素(FP 档那一支)        RESMODE  残差的加 / 乘弄反
  档位和 reuse:
  DATW256      激活缓存读出的数据线写死 256 位(Tout 16 / Tin 32 时读出位宽不够;跑 Tout 16 / Tin 32)
  SLICES       一个 Tin 组只搬第一个 Tout 切片(跑 Tout 8 / Tin 16)
  SLICEOLD     最后一个 Tin 组的切片数减一按 ⌈(余数 − 1)/Tout⌉ − 1 算(余数 ≡ 1 mod Tout 时少一片;跑 Tout 8 / Tin 16、寄存器里的 CHin = 25)
  REUSEDATCLR  沿用特征图时 buf_init 照样清「已有数据」(跑集合 5:不结束)      REUSEWTCLR   权重一侧同样
  REUSEDATLOAD 沿用特征图时搬运照样启动(跑集合 5:读到的是新搬进来的)          REUSEWTLOAD  权重一侧同样
"""
import io
import os
import shutil
import sys

root, out, name = sys.argv[1], sys.argv[2], sys.argv[3]
src = os.path.join(root, "src", "operator")
dst = os.path.join(out, "operator")
if os.path.exists(out):
    shutil.rmtree(out)
shutil.copytree(src, dst)

M = {
    "SCALE": ("core/conv_core_col_pair.v", "        .wt_scale_i (16'h3c00),  // FP16 的 1.0", "        .wt_scale_i (16'h4000),  // FP16 的 1.0", 0),
    "LOADNEW": ("core/conv_core_acc_fp.v", "adder_in_0[j] = load_new_data ? 0 : tp_memory[addr][PSUM_DW*j+:PSUM_DW];",
                "adder_in_0[j] = tp_memory[addr][PSUM_DW*j+:PSUM_DW];", 0),
    "RELU": ("core/conv_core_acc_fp.v", "(relu & (tp_out[j][MAX_BN_DW-1])) ? 0 : $signed(tp_out[j]);",
             "(relu & ~(tp_out[j][MAX_BN_DW-1])) ? 0 : $signed(tp_out[j]);", 0),
    "PADX": ("fsm/conv_fsm_dat.v", "assign rd_feature_win = wout * Sx - Px + kx; // signed", "assign rd_feature_win = wout * Sx + kx; // signed", 0),
    "STRIDEY": ("fsm/conv_fsm_dat.v", "assign rd_feature_hin = hout * Sy - Py + ky; // signed", "assign rd_feature_hin = hout - Py + ky; // signed", 0),
    "KXKY": ("fsm/conv_fsm_dat.v", "assign rd_feature_hin = hout * Sy - Py + ky; // signed", "assign rd_feature_hin = hout * Sy - Py + kx; // signed", 0),
    # ---- 后处理(跑集合 3)----
    "BNSWAP": ("post/conv_post_bn_calc.v", "BN_wt[i]          <= BN_wt_and_bias[i][MAX_BN_DW*2-1:MAX_BN_DW*1];",
               "BN_wt[i]          <= BN_wt_and_bias[i][MAX_BN_DW-1:0];", 0),
    "BNRELU": ("post/conv_post_bn_calc.v", "(BN_relu & (BN_out[i][MAX_BN_DW-1])) ? 0 : $signed(BN_out[i]);",
               "(BN_relu & ~(BN_out[i][MAX_BN_DW-1])) ? 0 : $signed(BN_out[i]);", 0),
    "BNPIX": ("post/conv_post_bn_calc.v", "pixel_cnt_is_max_now = (pixel_cnt_q == stripe_n - 1);",
              "pixel_cnt_is_max_now = (pixel_cnt_q == stripe_n - 2);", 0),
    "RESMODE": ("post/conv_post_res_calc.v", "                if (ew_mode == 0)", "                if (ew_mode == 1)", 0),
    # ---- 档位和 reuse ----
    "DATW256": ("buf/conv_buf.v", "wire [TIN*DAT_DW-1:0]          DAT_buf_out_mux;", "wire [255:0]                   DAT_buf_out_mux;", 0),
    "SLICES": ("conv_top.v", "CHin_res_Tin_div_Tout_minus1_tp = CHin_res_Tin_zero ? TIN / TOUT - 1 :",
               "CHin_res_Tin_div_Tout_minus1_tp = CHin_res_Tin_zero ? 0 :", 0),
    "SLICEOLD": ("conv_top.v", "TIN / TOUT - 1 : (CHin_res_Tin_minus1 >> LOG2_TOUT);",
                 "TIN / TOUT - 1 : ((CHin_res_Tin_minus1 + TOUT - 1) >> LOG2_TOUT) - 1;", 0),
    "REUSEDATCLR": ("buf/conv_buf_dat_ack.v", "        if (buf_init & (~dma_dat_reuse))", "        if (buf_init)", 0),
    "REUSEWTCLR": ("buf/conv_buf_wt_ack.v", "        if (buf_init & (~dma_wt_reuse))", "        if (buf_init)", 0),
    "REUSEDATLOAD": ("dma/conv_dma.v", "(dma_DAT_start & (~dma_dat_reuse)),", "(dma_DAT_start),", 0),
    "REUSEWTLOAD": ("dma/conv_dma.v", "(dma_WT_start & (~dma_wt_reuse)),", "(dma_WT_start),", 0),
}
if name not in M:
    sys.exit("unknown mutation " + name)
f, old, new, first_only = M[name]
p = os.path.join(dst, "ops", "conv", f)
s = io.open(p, encoding="utf-8").read()
need = 2 if first_only else 1
if s.count(old) != need:
    sys.exit("mutation %s: pattern found %d times in %s (need exactly %d): %r" % (name, s.count(old), f, need, old[:60]))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new, 1))
sys.stdout.buffer.write(("  %s\n  - %s\n  + %s\n" % (f, old.strip()[:120], new.strip()[:120])).encode("utf-8"))
