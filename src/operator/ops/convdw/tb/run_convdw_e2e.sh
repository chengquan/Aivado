#!/bin/bash
# run_convdw_e2e.sh -- 拿 convint8 的端到端 tb 跑【融合壳】,fuse_en=0 时必须逐字节相同。
#   "编译过"不等于"行为一致":派生动了 39 条 AXI 连接并插了一个 2->1 crossbar,
#     必须用功能对拍证明合流没改数据/时序。判据 = 与 conv_shell 同一份 tb 同样全对。
#   做法:把 tb 里的 DUT 换成 convdw_shell。2026-12-09 起(662f1c50)tb 例化的是 conv_shell #(.WT_RD_DW(TB_WT_RD_DW)),
#     还接了单独的权重读口 M_AXI_WT_* 九根线;融合壳没有这个口(权重和激活走同一个 M_AXI),所以换名时把参数和这九根线一起去掉,
#     缺省(不带 TB_WT_RD512 / TB_WT_RD_SEP)时 conv_shell 也不用这个口,两边比的是同一件事。
#     带 TB_WT_RD512 / TB_WT_RD_SEP 的 TIER 直接拒绝:「卷积 rd512 + 融合」这种组合硬件上没有(生成器同样拒绝,
#     见 models/premise_check.py 的 fuse.no_wide_wt;2026-12-10 冻结回归 D9)。
#
#   iverilog -> Verilator;dram128.v 改用【仓库内】那份。
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # 先取绝对路径:下面 cd 走了就找不着了
cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
CI8=operator/ops/conv
OUT=${OUT:-/tmp/convdw_e2e}; mkdir -p "$OUT"
case " ${TIER:-} " in *TB_WT_RD512*|*TB_WT_RD_SEP*) echo "融合壳没有单独的权重读口:TB_WT_RD512 / TB_WT_RD_SEP 不支持"; exit 1;; esac
python3 - $CI8/tb/tb_convint8_pc.v "$OUT/tb_convdw.v" <<'SWAP'
import io, re, sys
s = io.open(sys.argv[1], encoding='utf-8').read()
# conv_shell [#(参数)] u_dut ( … ); —— 换成 convdw_shell u_dut,去掉 .M_AXI_WT_* 的连线和最后一条连线后面多出来的逗号
m = re.search(r'conv_shell\s*(#\(.*?\)\)\s*)?u_dut\s*\(', s)
assert m, 'tb 里找不到 conv_shell u_dut'
end = s.index('\n    );', m.end())
body = '\n'.join(l for l in s[m.end():end].split('\n') if not l.strip().startswith('.M_AXI_WT_'))
body = re.sub(r',(\s*(//[^\n]*)?)$', r'\1', body.rstrip())
s = s[:m.start()] + 'convdw_shell u_dut (' + body + s[end:]
io.open(sys.argv[2], 'w', encoding='utf-8', newline='\n').write(s)
SWAP
# 注释里也提到 M_AXI_WT_,只看行首的连线
grep -q "convdw_shell u_dut" "$OUT/tb_convdw.v" && ! grep -qE '^[[:space:]]*\.M_AXI_WT_' "$OUT/tb_convdw.v" || { echo "DUT 替换失败"; exit 1; }
# 探针:三个计数器一次区分"xbar 没转发"和"转发了但 R 回不来"。
#   全 X 的症状既可能是前者也可能是后者,靠猜会来回试好几轮(每轮编译十分钟)。
if [ "${PROBE:-0}" = "1" ]; then
python3 - "$OUT/tb_convdw.v" <<'PYEOF'
import io,sys
f=sys.argv[1]; s=io.open(f,encoding='utf-8',errors='ignore').read()
probe = """
    // ---- 融合壳合流探针(PROBE=1 时插入)----
    integer p_slv_ar=0, p_ext_ar=0, p_ext_r=0, p_slv_r=0;
    integer p_slv_aw=0, p_ext_aw=0, p_slv_w=0, p_aw_no_w=0;
    always @(posedge clk) if (rst_n) begin
        if (u_dut.c_ARVALID    & u_dut.c_ARREADY)    p_slv_ar = p_slv_ar + 1;
        if (u_dut.M_AXI_ARVALID& u_dut.M_AXI_ARREADY)p_ext_ar = p_ext_ar + 1;
        if (u_dut.M_AXI_RVALID & u_dut.M_AXI_RREADY) p_ext_r  = p_ext_r  + 1;
        if (u_dut.c_RVALID     & u_dut.c_RREADY)     p_slv_r  = p_slv_r  + 1;
        if (u_dut.c_AWVALID    & u_dut.c_AWREADY)    p_slv_aw = p_slv_aw + 1;
        if (u_dut.M_AXI_AWVALID& u_dut.M_AXI_AWREADY)p_ext_aw = p_ext_aw + 1;
        if (u_dut.c_WVALID     & u_dut.c_WREADY)     p_slv_w  = p_slv_w  + 1;
        // ★确凿证据:xbar 的写授权要求 AW 与 W【同拍】有效(axi_xbar_Nto1 里 wr_grant 的那个 always)。
        //   若这个数很大而 p_ext_aw=0,就是"MCIF 先发 AW、后发 W"导致永不授权。
        if (u_dut.c_AWVALID & ~u_dut.c_WVALID)       p_aw_no_w = p_aw_no_w + 1;
    end
    initial begin #100000000;
        $display("##### PROBE rd: slave_AR=%0d ext_AR=%0d ext_R=%0d slave_R=%0d",
                 p_slv_ar, p_ext_ar, p_ext_r, p_slv_r);
        $display("##### PROBE wr: slave_AW=%0d ext_AW=%0d slave_W=%0d  AWvld_without_Wvld_cycles=%0d",
                 p_slv_aw, p_ext_aw, p_slv_w, p_aw_no_w);
    end
endmodule
"""
k=s.rfind("endmodule")
s=s[:k]+probe
io.open(f,'w',encoding='utf-8',newline='').write(s)
print("probe inserted")
PYEOF
fi
SRCS="operator/ops/convdw/convdw_shell.v"
for f in $(find $CI8 operator/ops/dw -name '*.v' | grep -v '/build/' | grep -v '/tb/'); do
  case "$(basename "$f")" in
    conv_shell.v|dw_shell.v) continue;;
  esac
  SRCS="$SRCS $f"
done
SRCS="$SRCS $CI8/tb/fp16_stubs_for_int8_sim.v"
YDIRS=""
for d in operator/common/mcif operator/common/dma operator/common/misc operator/common/axi operator/common/core operator/ops/pool; do
  [ -d "$d" ] && YDIRS="$YDIRS -y $d"
done
INCS="+incdir+$CI8 +incdir+operator/common +incdir+operator/group/elem +incdir+operator/group/matrix +incdir+operator/ops/mx +incdir+operator/ops/pool"
TIER=${TIER:-'-DTOUT_T32 -DCI8_TIN_T32 -DTIN_T32 -DCI8_NARROW_ACC -DDRAM_WIDE -DTS_WIDE -DI8_PC_GRP_FROM_DAT -DI8_PC_PARAM_INTERLOCK -DI8_DAT_ADDR'}
$VERILATOR $VL_COMMON --top-module tb_convint8_pc -o e2e --Mdir "$OUT/vl" $INCS $TIER "$OUT/tb_convdw.v" "$VL_DRAM128" $SRCS $YDIRS +libext+.v 2>"$OUT/c.err"
if [ $? -ne 0 ]; then echo "=== COMPILE ERRORS ==="; grep -E '^%Error' "$OUT/c.err" | head -20; exit 1; fi
SIMOUT=$("$OUT/vl/e2e" 2>&1)
printf '%s\n' "$SIMOUT" | grep -iE 'PASS|FAIL|TIMEOUT|done @|PROBE|=====|#####' | head -20
# 退出码 = 判据行在不在(不能以 `… | grep | head` 结尾:那样退出码是 head 的,失败也是 0;见 formal/cosim/cosim_verdict.sh 的规矩)
printf '%s\n' "$SIMOUT" | grep -qaF "端到端 PASS"
