#!/bin/bash
# run_mx_mut.sh -- 变异对照:往 MX 档的 MXINT8 / MXFP4、NVFP4、MXFP6 那几支里各埋一处错,单元台(run_mx_acc.sh)必须报 FAIL。
#   证明 nv / f6 两组用例真的盯着这些地方(全 PASS 的台,可能只是什么都没比)。每个变异:把 src/ 拷到临时目录,改一处,
#   用编进那种格式的掩码重编,跑几个用例;至少一个 FAIL(或该报的配置错误没报)= 抓到。
#   用法(WSL):bash src/operator/ops/mx/tb/run_mx_mut.sh [ocp|nv|f6|e4|m5|lane|all]    默认 all
#   lane 一组用读口 512 位编(MX_RD_DW=512):高半那份的拍号、两份的累加值相加、激活取半拍、数据拍数减半、
#     读突发的 4 KB 边界按 64 字节拍算、激活缓存第二个读口、两份的 NaN / Inf 旗标取或
#   ocp 一组确认 MXINT8 / MXFP4 的用例真的盯着出口偏移和半行选择(输出几乎全是 ±Inf 的向量只在比 Inf 对 Inf,
#   什么都验不到;向量生成要避开这种情形)。
#   环境:OUT=临时目录(默认每次新建一个 /tmp/mxmut.XXXXXX;给了 OUT 时同一个 OUT 不许两份同时用)
#   结果分三种:caught(有用例 FAIL 或者编不过)、MISSED(这一次真的跑完了 —— 有 MX_ACC / kmax 的汇总行、至少一个用例 —— 而且全过)、
#   ERROR(没跑完:锁被占、没有汇总行、一个用例都没跑)。ERROR 不算抓到也不算漏掉,出现就整体失败、要重跑
#   (只看「没有 FAIL 行」会把被 run_mx_acc.sh 的 OUT 锁拒掉的那次记成漏掉)。
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$_HERE/../../../../.." && pwd)"
if [ -z "${OUT:-}" ]; then OUT=$(mktemp -d /tmp/mxmut.XXXXXX); else mkdir -p "$OUT"; fi
exec 8>"$OUT/.mutlock"
flock -n 8 || { echo "run_mx_mut: $OUT 正被另一份 run_mx_mut 用着,换一个 OUT"; exit 2; }
WHICH=${1:-all}
M=operator/ops/mx
PY=python3

caught=0; missed=0; errors=0
mutate() {   # 名字 掩码模式(nv|f6) 用例 文件 原文 改成
    local name=$1 mode=$2 cases=$3 file=$4 old=$5 new=$6
    local src="$OUT/src_$name"
    rm -rf "${src:?}"; cp -r "$REPO/src" "$src"
    if ! $PY - "$src/$file" "$old" "$new" <<'PYEOF'
import io, sys
p, old, new = sys.argv[1:4]
s = io.open(p, encoding="utf-8").read()
if s.count(old) != 1:
    sys.exit("原文在 %s 里出现 %d 次(要恰好 1 次)" % (p, s.count(old)))
io.open(p, "w", encoding="utf-8", newline="\n").write(s.replace(old, new))
PYEOF
    then echo "ERROR $name:原文对不上(RTL 改过了,更新这里的片段;不是覆盖的问题)"; errors=$((errors+1)); return; fi
    local log; log=$(MXSRC="$src" OUT="$OUT/run_$name" ONLY="$cases" bash "$_HERE/run_mx_acc.sh" "$mode" 2>&1)
    rm -rf "${src:?}"
    if echo "$log" | grep -qE '^FAIL|compile errors'; then
        caught=$((caught+1)); echo "caught $name: $(echo "$log" | grep -E '^FAIL|compile errors' | head -1 | cut -c1-120)"
    elif echo "$log" | grep -qE '^(MX_ACC: pass [1-9]|kmax: pass=[1-9])'; then
        missed=$((missed+1)); echo "MISSED $name(用例全过:$(echo "$log" | grep -E 'MX_ACC:|kmax:'))"
    else
        errors=$((errors+1)); echo "ERROR $name(没跑完,不算抓到也不算漏掉:$(echo "$log" | tail -1 | cut -c1-120))"
    fi
}

OCP_CASES="q_fp4_896 q_int8_896 q_fp4_feat3 q_int8_feat2"
NV_CASES="v_nv4_896 v_nv4_feat3 v_nv4_nan"
F6_CASES="s_f6_896 s_f6_feat3 s_f6_8192 s_kerr"
if [ "$WHICH" = ocp ] || [ "$WHICH" = all ]; then
    mutate ocp_e2off   quick "$OCP_CASES" $M/mx_post.v     "is_i8 ? 9'd282 : 9'd277;" "is_i8 ? 9'd282 : 9'd278;"
    mutate ocp_i8off   quick "$OCP_CASES" $M/mx_post.v     "is_i8 ? 9'd282 : 9'd277;" "is_i8 ? 9'd281 : 9'd277;"
    mutate ocp_half    quick "$OCP_CASES" $M/mx_core_mac.v "d1_half  <= dat_idx[0];" "d1_half  <= 1'b0;"
    mutate ocp_shift   quick "$OCP_CASES" $M/mx_core_mac.v "c0      <= p0w >>> sh0;" "c0      <= p0w >>> sh1;"
fi
if [ "$WHICH" = nv ] || [ "$WHICH" = all ]; then
    mutate nv_e2off    nv "$NV_CASES" $M/mx_post.v      "assign e2off = is_nv ? 9'd159 : is_i8 ? 9'd282 : 9'd277;" "assign e2off = is_nv ? 9'd160 : is_i8 ? 9'd282 : 9'd277;"
    mutate nv_sm_uns   nv "$NV_CASES" $M/mx_core_dot.v  "s4[j] * \$signed(sc_sm[9*j +: 5])" "s4[j] * sc_sm[9*j +: 5]"
    mutate nv_noalign  nv "$NV_CASES" $M/mx_core_dot.v  "(h0 <<< sc_d[5  +: 4])" "h0"
    mutate nv_sarow    nv "$NV_CASES" $M/mx_shell.v     "cfg_fmt[FB_NV] ? scl_idx[SIW-1:1] : scl_idx[SRW-1:0]" "scl_idx[SRW-1:0]"
    mutate nv_rownan   nv "$NV_CASES" $M/mx_core_mac.v  "assign row_nan = nan[0];" "assign row_nan = 1'b0;"
fi
if [ "$WHICH" = f6 ] || [ "$WHICH" = all ]; then
    mutate f6_e2off    f6 "$F6_CASES" $M/mx_post.v      "is_f6 ? 9'd279 : 9'd277;" "is_f6 ? 9'd277 : 9'd277;"
    mutate f6_h1half   f6 "$F6_CASES" $M/mx_core_mac.v  "gb_h1 <= wt_beat[255:128];" "gb_h1 <= wt_beat[127:0];"
    mutate f6_e_noreset f6 "$F6_CASES" $M/mx_core_mac.v "gb_e     <= dat_first ? {ABW{1'b0}} : emit ? gb_e + 1'b1 : gb_e;" "gb_e     <= emit ? gb_e + 1'b1 : gb_e;"
    mutate f6_first    f6 "$F6_CASES" $M/mx_core_mac.v  "assign in_first = is_f6 ? gb_first : dat_first;" "assign in_first = dat_first;"
    mutate f6_lane5    f6 "$F6_CASES" $M/mx_core_dot.v  "{2'b0, w[6*g+5 -: 6]}" "{3'b0, w[6*g+4 -: 5]}"
    mutate f6_db       f6 "$F6_CASES" $M/mx_fsm.v       "cfg_f6 ? {1'b0, cfg_k[KW-1:7], 1'b0} + {2'b0, cfg_k[KW-1:7]} : " ""
    mutate f6_kcheck   f6 "$F6_CASES" $M/mx_fsm.v       "| (fmt_f6 & K[6]);" ";"
fi
F8_CASES="e_f8_896 e_f8_feat3 e_f8_nan e_f8_ctg9"
M8_CASES="g_m8_896 g_m8_feat3 g_m8_nan"
if [ "$WHICH" = e4 ] || [ "$WHICH" = all ]; then
    # FP8 E4M3 按通道 / MXFP8 E4M3:出口偏移、行缩放取错半字、T_max 差一、元素符号丢掉、NaN 元素不并进行、
    #   字节格式的数据拍数、MXFP8 的块缩放(当成 FP8 按通道)
    mutate f8_e2off    f8 "$F8_CASES" $M/mx_post.v       "(is_f8 | is_m8) ? 9'd285" "(is_f8 | is_m8) ? 9'd284"
    mutate f8_rscale   f8 "$F8_CASES" $M/mx_core_scale.v "rs1 <= wt_beat[31:0];" "rs1 <= wt_beat[63:32];"
    #   (T_max 整体加 1 是等价变异:每块多右移 1 位、出口指数也大 1,预移位的 16 个 0 位把它吃掉;所以改块的 T,不改 T_max)
    mutate f8_t        f8 "$F8_CASES" $M/mx_core_scale.v "assign tv_f8[9*gb +: 9] = {1'b0, sa[256*gr + 8*gb +: 8]} + 9'd127;" "assign tv_f8[9*gb +: 9] = {1'b0, sa[256*gr + 8*gb +: 8]} + 9'd126;"
    mutate f8_sign     f8 "$F8_CASES" $M/mx_core_dot.v   "aq[j] <= lane_sgn[j] ? -\$signed" "aq[j] <= 1'b0 ? -\$signed"
    mutate f8_nan      f8 "$F8_CASES" $M/mx_core_mac.v   "row_en <= (~sh_first & row_en) | sh_nan;" "row_en <= 1'b0;"
    #   各行的 SA 最大值不分行:只有一组多个 token 时才看得出,所以按 3 行编
    MX_ROWS=3 mutate f8_slot f8 "$F8_CASES" $M/mx_core_scale.v "if (sa_we & (sa_wslot == gr))" "if (sa_we)"
    mutate m8_db       m8 "$M8_CASES" $M/mx_fsm.v        "wire           cfg_b8 = cfg_i8 | cfg_f8 | cfg_m8 | cfg_m5;" "wire           cfg_b8 = cfg_i8 | cfg_f8 | cfg_m5;"
    mutate m8_e2off    m8 "$M8_CASES" $M/mx_post.v       "(is_f8 | is_m8) ? 9'd285" "is_f8 ? 9'd285"
    mutate m8_nan      m8 "$M8_CASES" $M/mx_post.v       "wire       f_nan = o_flg[2] | (o_flg[1] & o_flg[0]);" "wire       f_nan = o_flg[1] & o_flg[0];"
fi
M5_CASES="j_m5_896 j_m5_feat3 j_m5_spec j_m5_spec9 j_m5_inf2"
if [ "$WHICH" = m5 ] || [ "$WHICH" = all ]; then
    # MXFP8 E5M2:乘积之后的 2^16、累加器的 G = 11、出口偏移、±Inf 的符号、Inf×0、NaN 码不并进行、两种 Inf 同时出现
    mutate m5_wh       m5 "$M5_CASES" $M/mx_core_dot.v   "pr[j] <= whq[j] ? ((wq[j] * aq[j]) <<< 16) : (wq[j] * aq[j]);" "pr[j] <= wq[j] * aq[j];"
    mutate m5_g        m5 "$M5_CASES" $M/mx_core_mac.v   "(HAS_M5 && is_m5) ? (p0x <<< 11)" "(HAS_M5 && is_m5) ? (p0x <<< 12)"
    mutate m5_e2off    m5 "$M5_CASES" $M/mx_post.v       "is_m5 ? 9'd287" "is_m5 ? 9'd286"
    mutate m5_infsign  m5 "$M5_CASES" $M/mx_core_dot.v   "fp = fp | (infq[fj] & (aq[fj] > 0));" "fp = fp | (infq[fj] & (aq[fj] < 0));"
    mutate m5_infzero  m5 "$M5_CASES" $M/mx_core_dot.v   "fz = fz | (infq[fj] & (aq[fj] == 0));" "fz = 1'b0;"
    mutate m5_nancode  m5 "$M5_CASES" $M/mx_core_mac.v   "row_en <= (~sh_first & row_en) | sh_nan;" "row_en <= 1'b0;"
    mutate m5_bothinf  m5 "$M5_CASES" $M/mx_post.v       "wire       f_nan = o_flg[2] | (o_flg[1] & o_flg[0]);" "wire       f_nan = o_flg[2];"
    MX_ROWS=3 mutate m5_rowflg m5 "$M5_CASES" $M/mx_core_mac.v "sh_f <= {dot_pinf[gr], dot_ninf[gr], dot_znan[gr]};" "sh_f <= {dot_pinf[0], dot_ninf[0], dot_znan[0]};"
fi
L_CASES="q_fp4_896 q_int8_896 q_fp4_feat3 q_int8_feat2 q_int8_8192 q_fp4_8192"
if [ "$WHICH" = lane ] || [ "$WHICH" = all ]; then
    MX_RD_DW=512 mutate l_hi_idx   quick "$L_CASES" $M/mx_shell.v ".dat_idx   ({dat_idx[BW-2:0], 1'b1})," ".dat_idx   ({dat_idx[BW-2:0], 1'b0}),"
    MX_RD_DW=512 mutate l_acc_sum  quick "$L_CASES" $M/mx_shell.v "row_acc_a[ACC_W*ga +: ACC_W] + row_acc_b[ACC_W*ga +: ACC_W];" "row_acc_a[ACC_W*ga +: ACC_W];"
    MX_RD_DW=512 mutate l_act_half quick "$L_CASES" $M/mx_shell.v "assign act_beat256 = act_half ? rd_resp_pkt[511:256] : rd_resp_pkt[255:0];" "assign act_beat256 = rd_resp_pkt[255:0];"
    MX_RD_DW=512 mutate l_db_half  quick "$L_CASES" $M/mx_fsm.v "k256 : {1'b0, db_raw[BW-1:1]};" "k256 : db_raw;"
    MX_RD_DW=512 mutate l_hq_bit   quick "$L_CASES" $M/mx_dma_rd.v "hq[hq_wp] <= {rq_addr[5], rq_adv[7:0]};" "hq[hq_wp] <= {1'b0, rq_adv[7:0]};"
    MX_RD_DW=512 mutate l_lasthalf quick "$L_CASES" $M/mx_dma_rd.v "assign act_last_half = act_half | last;" "assign act_last_half = 1'b1;"
    MX_RD_DW=512 mutate l_adv      quick "$L_CASES" $M/mx_dma_rd.v "({23'd0, a_n64, 1'b0} - {31'd0, a_o})" "({23'd0, a_n64, 1'b0})"
    MX_RD_DW=512 mutate l_f6_lane  f6 "s_f6_896 s_f6_4864 s_f6_feat3" $M/mx_core_mac.v "assign gb_eg = {gb_e[ABW-2:1], LANE[0], gb_e[0]};" "assign gb_eg = {gb_e[ABW-2:1], 1'b0, gb_e[0]};"
    MX_RD_DW=512 mutate l_f6_db    f6 "s_f6_896 s_f6_4864 s_f6_feat3" $M/mx_fsm.v "db_f6 ? {k256[BW-2:0], 1'b0} + k256" "db_f6 ? {1'b0, db_raw[BW-1:1]}"
    MX_RD_DW=512 mutate l_to4k     quick "$L_CASES" $M/mx_dma_rd.v "wire [7:0] to4k        = (RD_DW == 512) ? 8'd64 - {2'b0, rq_addr[11:6]}" "wire [7:0] to4k        = (RD_DW == 512) ? 8'd128 - {1'b0, rq_addr[11:5]}"
    MX_RD_DW=512 mutate l_rd2      quick "$L_CASES" $M/mx_buf_act.v "dout_q <= mem[ab_raddr2];" "dout_q <= mem[ab_raddr];"
    MX_RD_DW=512 mutate l_nan_or   m8 "g_m8_896 g_m8_nan g_m8_feat3" $M/mx_shell.v "assign row_nan   = row_nan_a | row_nan_b;" "assign row_nan   = row_nan_a;"
    MX_RD_DW=512 mutate l_flg_or   m5 "j_m5_spec j_m5_spec9 j_m5_inf2" $M/mx_shell.v "assign row_flg   = row_flg_a | row_flg_b;" "assign row_flg   = row_flg_a;"
    #   行缩放只用一个寄存器(mx_core_scale 里说明为什么不行):512 位时 K = 64 一行只有 2 拍,下一行的缩放拍先盖掉它
    MX_RD_DW=512 mutate l_a4k      quick "$L_CASES" $M/mx_dma_rd.v "wire [7:0]  a_4k   = 8'd64 - {2'b0, rq_addr[11:6]};" "wire [7:0]  a_4k   = 8'd128 - {1'b0, rq_addr[11:5]};"
    #   起跑检查的对齐:去掉它,zero 模式里不对齐的用例在台上报读 / 写地址不对齐
    MX_RD_DW=512 mutate l_align    zero "z_ua z_ugs z_uot z_uob z_uwt" $M/mx_fsm.v "if (cfg_bad | cfg_bad_dw | cfg_bad_al)" "if (cfg_bad | cfg_bad_dw)"
    MX_RD_DW=512 mutate l_rs_pipe  f8 "e_f8_64 e_f8_896" $M/mx_core_scale.v "rsq[tm_wp[2:0]] <= rs3;" "rsq[tm_wp[2:0]] <= rs1;"
fi
echo "MX_MUT: caught $caught  missed $missed  errors $errors"
[ "$missed" -eq 0 ] && [ "$errors" -eq 0 ] && [ "$caught" -gt 0 ]
