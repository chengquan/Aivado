#!/bin/bash
# run_mx_acc.sh -- mx_shell 单元台:编译一次,然后跑一组随机用例,每个用例与 models/mx/mx_gemv_ref.py 逐位比对。
#   用法(WSL,仓库根目录或任意目录):bash src/operator/ops/mx/tb/run_mx_acc.sh [quick|full|perf|nv|nvperf|f6|f6perf|all4]
#     quick :十几个用例(两种权重格式、连续 / 特征图布局、多 token(组满、组不满、多组)、K 跨 1024、配置错误),交付的掩码(MXINT8 | MXFP4)
#     full  :quick + 更多随机种子和形状
#     perf  :hostile=0,量满速下的拍数(K=896/4864,N=256;另有一个 8 token 的)
#     nv    :编进 NVFP4 的掩码(-DMX_WT_FMT_SET=16'h3080)另编一份:NVFP4 的用例(各种 K、多 token、NaN 块缩放、
#            张量缩放是 0 / NaN / Inf / 次正规 / 很大)+ 同一份上 MXFP4 / MXINT8 的回归;NVFP4 的期望值来自 models/mx/mx_mac_ref.py
#     nvperf:nv 那一份上 hostile=0 的拍数(三种格式,K=896/4864;另有一个 8 token 的)
#     f6    :编进 MXFP6 E2M3 的掩码(-DMX_WT_FMT_SET=16'h1880)另编一份:MXFP6 的用例(K = 128 … 8192、多 token、特征图布局、
#            连调两次、写回压慢、K 不是 128 的倍数要报错)+ 同一份上 MXFP4 / MXINT8 的回归;期望值来自 models/mx/mx_mac_ref.py
#     f6perf:f6 那一份上 hostile=0 的拍数(三种格式,K=896/4864;另有一个 8 token 的)
#     all4  :四种格式都编进(16'h3880,NVFP4 和 MXFP6 的旗标同时在)的一份,每种格式两组
#     f8    :编进 FP8 E4M3 按通道(16'h1090)另编一份:FP8 的用例(各种 K、多 token、特征图布局、NaN 元素、行缩放有极端值)+ 交付格式的回归
#     m8    :编进 MXFP8 E4M3(16'h1180)另编一份:MXFP8 的用例 + 交付格式的回归
#     m5    :编进 MXFP8 E5M2(16'h1280)另编一份:E5M2 的用例(含 ±Inf / NaN 元素)+ 交付格式的回归
#     all7  :七种都编进(16'h3B90)
#     all6  :六种都编进(16'h3990):每种格式几个用例,检查格式之间的位宽 / 旗标互不干扰
#     kmax  :四种格式都编进、激活缓存参数 KMAX = 16384(-DMX_KMAX=16384)另编一份:K = 9216 / 12288 / 16384 的用例(四种格式、多 token)、
#            K = 8192 的回归,以及 K = 16448(超过 2^14)要报错
#     nv / f6 / all4 也都有 token 数大于 8 的用例(MX_ROWS > 1 时是多组、最后一组不满)。
#   环境:OUT=输出目录(默认 /tmp/mxacc);MX_ROWS=阵列行数(缺省用 MATRIX_defines.vh 里的 1);
#         MX_RD_DW=512:读口一拍 512 位(两份乘加;生成器用 512 位的权重布局)。
#         MX_TB_2PATH=1(要 MX_RD_DW=512;multi-hp 研究):读口经 src/soc/axi_rd_2path.v 拆成两条 256 位读路,各接一个 tb_mx_rdpath.v
#           (板上是 HP2 / HP3 两条链);台自带的读模型不用。
#         XPLUS="+… +…" 追加到每个用例的运行参数(各档自己会设 PLUS、把外面给的 PLUS 盖掉,要从外面加参数用 XPLUS;
#           例:拆路模式注入读错误 XPLUS="+rerr_path=0 +rerr_beat=4")
#         ONLY="名字 名字 …" 只跑这几个用例(run_mx_mut.sh 用);MXSRC=换一棵 src(变异用)
set -u
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$_HERE/../../../../.." && pwd)"
cd "${MXSRC:-$REPO/src}" || exit 1
. "$_HERE/../../../tb_common/verilator_env.sh" || exit 1
OUT=${OUT:-/tmp/mxacc}; mkdir -p "$OUT"
# 同一个 OUT 不许两份同时用:每次调用都会重编 $OUT/obj*,另一份正在跑的仿真程序会被换掉,用例读回空的结果
#   (并行共用一个 OUT 时会出现空的比对结果,所以下面用 flock 互斥)
exec 9>"$OUT/.lock"
flock -n 9 || { echo "run_mx_acc: $OUT 正被另一份 run_mx_acc 用着,换一个 OUT"; exit 1; }
MODE=${1:-quick}
GEN="python3 $REPO/models/mx/mx_tb_gen.py"
MX=operator/ops/mx   # GEMM 的 MX 档:mx_*.v 是壳、生成的 CSR 和各层;另用共享格式库的两个件

case "$MODE" in
    nv|nvperf|selftest_nv) OBJ="$OUT/obj_nv";  FMTDEF="-DMX_WT_FMT_SET=16'h3080" ;;
    f6|f6perf|selftest_f6) OBJ="$OUT/obj_f6";  FMTDEF="-DMX_WT_FMT_SET=16'h1880" ;;
    all4)      OBJ="$OUT/obj_all"; FMTDEF="-DMX_WT_FMT_SET=16'h3880" ;;
    kmax)      OBJ="$OUT/obj_kmax"; FMTDEF="-DMX_WT_FMT_SET=16'h3880 -DMX_KMAX=16384" ;;
    f8)        OBJ="$OUT/obj_f8";  FMTDEF="-DMX_WT_FMT_SET=16'h1090" ;;
    m8)        OBJ="$OUT/obj_m8";  FMTDEF="-DMX_WT_FMT_SET=16'h1180" ;;
    all6)      OBJ="$OUT/obj_all6"; FMTDEF="-DMX_WT_FMT_SET=16'h3990" ;;
    m5)        OBJ="$OUT/obj_m5";  FMTDEF="-DMX_WT_FMT_SET=16'h1280" ;;
    all7)      OBJ="$OUT/obj_all7"; FMTDEF="-DMX_WT_FMT_SET=16'h3B90" ;;
    *)         OBJ="$OUT/obj";     FMTDEF="" ;;
esac
if [ -n "${MX_RD_DW:-}" ] && [ "$MX_RD_DW" != 256 ]; then
    OBJ="${OBJ}_dw$MX_RD_DW"
fi
if [ -n "${MX_TB_2PATH:-}" ]; then
    [ "${MX_RD_DW:-256}" = 512 ] || { echo "MX_TB_2PATH 要 MX_RD_DW=512"; exit 1; }
    OBJ="${OBJ}_2p"; TB2P="-DMX_TB_2PATH $MX/tb/tb_mx_rdpath.v soc/axi_rd_2path.v"
fi
export MX_DW=${MX_RD_DW:-256}   # 生成器按它排权重流
$VERILATOR $VL_COMMON --top-module tb_mx_acc -o a --Mdir "$OBJ" \
  +incdir+operator/common +incdir+operator/group/matrix +incdir+operator/ops/mx -DMCIF_CREDIT_2X $FMTDEF ${MX_ROWS:+-DMX_ROWS=$MX_ROWS} ${MX_RD_DW:+-DMX_RD_DW=$MX_RD_DW} \
  $MX/tb/tb_mx_acc.v $MX/mx_*.v ${TB2P:-} \
  operator/common/fmt/fmt_elem_dec.v operator/common/fmt/fmt_acc_to_fp16.v operator/common/fmt/fmt_out_scale.v \
  operator/common/mcif/mcif_rd_1r.v operator/common/mcif/mcif_wr_1w.v \
  operator/common/misc/common_misc_hs_fifo.v operator/common/misc/common_misc_fifo_dff.v 2>"$OUT/c.err"
if [ $? -ne 0 ]; then echo "=== compile errors ==="; grep -E '^%Error' "$OUT/c.err" | head -30; exit 1; fi

pass=0; fail=0
run_case() {   # name seed K N fmt NT layout [err] -- plus extra plusargs in $PLUS
    if [ -n "${ONLY:-}" ] && [[ " $ONLY " != *" $1 "* ]]; then return; fi
    local d="$OUT/$1"; shift
    $GEN gen "$d" "$@" >/dev/null || { echo "gen failed $d"; fail=$((fail+1)); return; }
    rm -f "$d/out.hex"   # 不让上一次的读回冒充这一次(生成器把用例改成「应当报错」、仿真不写 out.hex 时,旧文件会被当成结果比)
    local log; log=$("$OBJ/a" +dir="$d" ${PLUS:-} ${XPLUS:-} 2>&1)
    if echo "$log" | grep -q 'MXTB ERROR'; then echo "FAIL $d: $(echo "$log" | grep 'MXTB ERROR' | head -2)"; fail=$((fail+1)); return; fi
    #   要不要报配置错由生成器决定(cfg.hex 第 14 行):参数里写了 err / kerr,或者读口 512 位时 4 位格式的 K 不是 128 的倍数
    if [ "$(sed -n 14p "$d/cfg.hex")" != "00000000" ]; then
        if echo "$log" | grep -q 'PASS-ERR'; then pass=$((pass+1)); echo "ok   $(basename $d): config error flagged"; else echo "FAIL $d: no err"; fail=$((fail+1)); fi
        return
    fi
    # 仿真没写出结果(进程被杀、程序被换掉……)时直接说清楚,别拿空的比对结果当 FAIL 的全部信息
    if [ ! -s "$d/out.hex" ]; then fail=$((fail+1)); echo "FAIL $(basename $d): 仿真没写出 out.hex;日志末行:$(echo "$log" | tail -1)"; return; fi
    local r; r=$($GEN check "$d")
    [ -n "$r" ] || r="(比对脚本没有输出)"
    local cy; cy=$(echo "$log" | grep 'MXTB done' | sed 's/.*cycles=\([0-9]*\).*/\1/' | tr '\n' ' ')
    local bm=""; echo "$log" | grep -q 'STATUS.berr = 1' && bm="  [tb] STATUS.berr = 1"
    if echo "$r" | grep -q PASS; then pass=$((pass+1)); echo "ok   $(basename $d): $r  cycles $cy$bm"; else fail=$((fail+1)); echo "FAIL $(basename $d): $r"; fi
}

if [ "$MODE" = f8 ]; then
    run_case e_f8_64      81 64   16 f8   1 contig
    run_case e_f8_896     82 896  48 f8   1 contig
    run_case e_f8_1088    83 1088 32 f8   1 contig
    run_case e_f8_4864    84 4864 16 f8   1 contig
    run_case e_f8_8192    85 8192 16 f8   1 contig
    run_case e_f8_feat3   86 640  32 f8   3 feat
    run_case e_f8_ctg9    87 512  16 f8   9 contig
    run_case e_f8_nan     88 896  32 f8   1 contig nan
    PLUS="+hostile=1 +seed=12 +calls=2" run_case e_f8_twice 89 256 32 f8 1 contig
    PLUS="+hostile=1 +seed=13 +wslow=7" run_case e_f8_slow 90 1024 64 f8 2 feat
    run_case e_fp4_896    3 896  48 fp4  1 contig
    run_case e_int8_896   4 896  48 int8 1 contig
    run_case e_int8_feat9 7 640  32 int8 9 feat
    echo "MX_ACC: pass $pass  fail $fail"; [ $fail -eq 0 ]; exit $?
fi
if [ "$MODE" = m8 ]; then
    run_case g_m8_64      91 64   16 m8   1 contig
    run_case g_m8_896     92 896  48 m8   1 contig
    run_case g_m8_1088    93 1088 32 m8   1 contig
    run_case g_m8_4864    94 4864 16 m8   1 contig
    run_case g_m8_8192    95 8192 16 m8   1 contig
    run_case g_m8_feat3   96 640  32 m8   3 feat
    run_case g_m8_ctg9    97 512  16 m8   9 contig
    run_case g_m8_nan     98 896  32 m8   1 contig nan
    PLUS="+hostile=1 +seed=14 +calls=2" run_case g_m8_twice 99 256 32 m8 1 contig
    run_case g_fp4_896    3 896  48 fp4  1 contig
    run_case g_int8_896   4 896  48 int8 1 contig
    echo "MX_ACC: pass $pass  fail $fail"; [ $fail -eq 0 ]; exit $?
fi
if [ "$MODE" = m5 ]; then
    run_case j_m5_64      111 64   16 m5   1 contig
    run_case j_m5_896     112 896  48 m5   1 contig
    run_case j_m5_1088    113 1088 32 m5   1 contig
    run_case j_m5_4864    114 4864 16 m5   1 contig
    run_case j_m5_8192    115 8192 16 m5   1 contig
    run_case j_m5_feat3   116 640  32 m5   3 feat
    run_case j_m5_ctg9    117 512  16 m5   9 contig
    run_case j_m5_spec    118 896  32 m5   1 contig nan
    run_case j_m5_spec9   119 256  16 m5   9 feat nan
    run_case j_m5_inf2    121 896  32 m5   2 contig inf2
    PLUS="+hostile=1 +seed=15 +calls=2" run_case j_m5_twice 120 256 32 m5 1 contig
    run_case j_fp4_896    3 896  48 fp4  1 contig
    run_case j_int8_896   4 896  48 int8 1 contig
    echo "MX_ACC: pass $pass  fail $fail"; [ $fail -eq 0 ]; exit $?
fi
if [ "$MODE" = all7 ]; then
    for f in fp4 int8 nv4 f6 f8 m8 m5; do
        run_case k7_${f}_1024   131 1024 32 $f 1 contig
        run_case k7_${f}_feat10 132 512  16 $f 10 feat
    done
    echo "MX_ACC: pass $pass  fail $fail"; [ $fail -eq 0 ]; exit $?
fi
if [ "$MODE" = all6 ]; then
    for f in fp4 int8 nv4 f6 f8 m8; do
        run_case h_${f}_1024   101 1024 32 $f 1 contig
        run_case h_${f}_feat10 102 512  16 $f 10 feat
    done
    echo "MX_ACC: pass $pass  fail $fail"; [ $fail -eq 0 ]; exit $?
fi
if [ "$MODE" = selftest_nv ] || [ "$MODE" = selftest_f6 ]; then
    # 研究用的 NVFP4 / MXFP6 那两颗 bit 的板上自测(mx_fw_gen.py 的 CASES + NV_CASES / F6_CASES)的形状,在对应的格式掩码下先跑一遍;
    #   随机码和缩放(固件那边另有量化器出的权重、NaN 块缩放两种,形状相同)。读口 512 位时 MXFP4 用 K = 1152、K = 1088 应当被拒绝。
    run_case s_i8_896    101 896  64 int8 1 contig
    if [ "${MX_RD_DW:-256}" = 512 ]; then
        run_case s_f4_1152 102 1152 32 fp4  1 contig
        run_case s_f4_1088 102 1088 32 fp4  1 contig
    else
        run_case s_f4_1088 102 1088 32 fp4  1 contig
    fi
    run_case s_i8_feat2  103 640  32 int8 2 feat
    run_case s_f4_4864   104 4864 16 fp4  1 contig
    run_case s_err       105 64   16 fp4  1 contig err   # err:生成器把 K 写成 0(同固件的 bad-config 那一项)
    if [ "$MODE" = selftest_nv ]; then
        run_case s_nv_896    201 896  64 nv4 1 contig
        run_case s_nv_4864   202 4864 16 nv4 1 contig
        run_case s_nv_896b   203 896  32 nv4 1 contig
        run_case s_nv_feat2  204 640  32 nv4 2 feat
    else
        run_case s_f6_896    301 896  64 f6  1 contig
        run_case s_f6_4864   302 4864 16 f6  1 contig
        run_case s_f6_feat2  303 640  32 f6  2 feat
        run_case s_f6_kerr   304 192  16 f6  1 contig kerr   # MXFP6 K = 192 不是 128 的倍数,应当被拒绝(同固件的 mxfp6-k192)
    fi
    echo "$MODE: pass=$pass fail=$fail"; [ $fail -eq 0 ]; exit $?
fi
if [ "$MODE" = selftest ]; then
    # 板上 MX 自测(models/mx/mx_fw_gen.py 的 CASES)的形状,在台里先跑一遍;读口 512 位时 MXFP4 用 K = 1152,
    #   K = 1088 应当被起跑检查拒绝(固件的 MX_SELFTEST_RD512 那一项)。上板之前用它确认交付 bit 的自测用例都对。
    run_case s_i8_896    101 896  64 int8 1 contig
    if [ "${MX_RD_DW:-256}" = 512 ]; then
        run_case s_f4_1152 102 1152 32 fp4  1 contig
        run_case s_f4_1088 102 1088 32 fp4  1 contig
    else
        run_case s_f4_1088 102 1088 32 fp4  1 contig
    fi
    run_case s_i8_feat2  103 640  32 int8 2 feat
    run_case s_f4_4864   104 4864 16 fp4  1 contig
    run_case s_err       105 64   16 fp4  1 contig err   # err:生成器把 K 写成 0(同固件的 bad-config 那一项)
    echo "selftest: pass=$pass fail=$fail"; [ $fail -eq 0 ]; exit $?
fi
if [ "$MODE" = kmax ]; then
    run_case k_fp4_16384   71 16384 16 fp4  1 contig
    run_case k_int8_16384  72 16384 16 int8 1 contig
    run_case k_nv4_16384   73 16384 16 nv4  1 contig
    run_case k_f6_16384    74 16384 16 f6   1 contig
    run_case k_fp4_9216    75 9216  32 fp4  3 feat
    run_case k_int8_12288  76 12288 16 int8 9 contig
    run_case k_nv4_12288   77 12288 16 nv4  2 contig
    run_case k_f6_9216     78 9216  16 f6   2 feat
    run_case k_fp4_8192    11 8192  16 fp4  1 contig
    run_case k_int8_8192   12 8192  16 int8 1 contig
    run_case k_kerr        79 16448 16 fp4  1 contig kerr
    echo "kmax: pass=$pass fail=$fail"; [ $fail -eq 0 ]; exit $?
fi
if [ "$MODE" = zero ]; then
    # 维度为 0 / 不合规的配置:每个循环 / DMA 计数器都由 K、N、NT 来,K、N 为 0 或不是 64 / 16 的倍数起跑就拒绝,
    #   NT = 0 当 1 —— 这一组把这几条钉成用例
    run_case z_k0      61 64  16 fp4  1 contig err
    run_case z_n0      62 64  16 fp4  1 contig nerr
    run_case z_k0_i8   63 64  16 int8 1 contig err
    run_case z_nt0     64 256 16 int8 1 contig nt0
    run_case z_nt0_fp4 65 512 32 fp4  1 contig nt0
    # 地址 / 步长不对齐:起跑检查拒绝(不拒的话读突发跨 4 KB 页或读错权重)
    run_case z_ua      66 896 48 int8 1 contig ua
    run_case z_ugs     67 896 48 fp4  2 contig ugs
    run_case z_uot     68 256 16 int8 2 contig uot
    run_case z_uob     69 256 16 fp4  1 contig uob
    run_case z_uwt     70 896 48 int8 1 contig uwt
    echo "MX_ACC: pass $pass  fail $fail"; [ $fail -eq 0 ]; exit $?
fi
if [ "$MODE" = aperf ]; then
    # 激活读的拍数(提示词那种调法:几个 token、激活占的比例大);hostile=0。读口 512 位时连续布局按 64 字节突发读
    PLUS="+hostile=0 +rlat=30 +maxout=4"
    run_case a_int8_896_c8   21 896  64  int8 8 contig
    run_case a_fp4_896_c8    22 896  64  fp4  8 contig
    run_case a_int8_4864_c8  23 4864 16  int8 8 contig
    run_case a_fp4_4864_c8   24 4864 16  fp4  8 contig
    run_case a_int8_896_f8   25 896  64  int8 8 feat
    run_case a_int8_896_c1   26 896  64  int8 1 contig
    echo "MX_ACC: pass $pass  fail $fail"; [ $fail -eq 0 ]; exit $?
fi
if [ "$MODE" = nvperf ]; then
    PLUS="+hostile=0 +rlat=30 +maxout=4"
    run_case n_nv4_896   1 896  256 nv4  1 contig
    run_case n_fp4_896   1 896  256 fp4  1 contig
    run_case n_int8_896  2 896  256 int8 1 contig
    run_case n_nv4_4864  3 4864 64  nv4  1 contig
    run_case n_fp4_4864  3 4864 64  fp4  1 contig
    run_case n_nv4_896_t8 5 896 256 nv4  8 feat
elif [ "$MODE" = nv ]; then
    PLUS="+hostile=1 +seed=11"
    run_case v_nv4_64      31 64   16 nv4  1 contig
    run_case v_nv4_512     32 512  32 nv4  1 contig
    run_case v_nv4_896     33 896  48 nv4  1 contig
    run_case v_nv4_1088    34 1088 32 nv4  1 contig
    run_case v_nv4_4864    35 4864 16 nv4  1 contig
    run_case v_nv4_8192    36 8192 16 nv4  1 contig
    run_case v_nv4_feat3   37 640  32 nv4  3 feat
    run_case v_nv4_ctg2    38 320  16 nv4  2 contig
    run_case v_nv4_nan     39 896  32 nv4  1 contig nan
    run_case v_nv4_s2zero  40 256  16 nv4  1 contig s2=00000000
    run_case v_nv4_s2nan   41 256  16 nv4  1 contig s2=7fc00000
    run_case v_nv4_s2inf   42 256  16 nv4  1 contig s2=ff800000
    run_case v_nv4_s2sub   43 256  16 nv4  1 contig s2=00000123
    run_case v_nv4_s2big   44 256  16 nv4  1 contig s2=7f000000
    PLUS="+hostile=1 +seed=12 +calls=2" run_case v_nv4_twice 45 256 32 nv4 1 contig
    PLUS="+hostile=1 +seed=13 +wslow=7" run_case v_nv4_slow 46 1024 64 nv4 1 contig
    # 多 token:多组、最后一组不满(MX_ROWS > 1 时一组 token 共用一遍权重流)
    run_case v_nv4_feat9   47 640  32 nv4  9 feat
    PLUS="+hostile=1 +seed=48 +calls=2" run_case v_nv4_ctg11 48 512 16 nv4 11 contig
    # 同一份(编进 NVFP4)上的 MXFP4 / MXINT8 回归:累加器 64 位、多了输出缩放那 4 拍,结果仍要和 mx_gemv_ref.py 逐位相同
    run_case v_fp4_896     3 896  48 fp4  1 contig
    run_case v_int8_896    4 896  48 int8 1 contig
    run_case v_fp4_feat3   7 640  32 fp4  3 feat
    run_case v_int8_8192  12 8192 16 int8 1 contig
    run_case v_fp4_8192   11 8192 16 fp4  1 contig
    run_case v_err        13 64   16 nv4  1 contig err
elif [ "$MODE" = f6perf ]; then
    PLUS="+hostile=0 +rlat=30 +maxout=4"
    run_case n_f6_896    1 896  256 f6   1 contig
    run_case n_fp4_896   1 896  256 fp4  1 contig
    run_case n_int8_896  2 896  256 int8 1 contig
    run_case n_f6_4864   3 4864 64  f6   1 contig
    run_case n_fp4_4864  3 4864 64  fp4  1 contig
    run_case n_f6_896_t8 5 896 256 f6   8 feat
elif [ "$MODE" = f6 ]; then
    PLUS="+hostile=1 +seed=11"
    run_case s_f6_128      51 128  16 f6   1 contig
    run_case s_f6_384      52 384  32 f6   1 contig
    run_case s_f6_896      53 896  48 f6   1 contig
    run_case s_f6_1152     54 1152 32 f6   1 contig
    run_case s_f6_4864     55 4864 16 f6   1 contig
    run_case s_f6_8192     56 8192 16 f6   1 contig
    run_case s_f6_feat3    57 640  32 f6   3 feat
    run_case s_f6_ctg2     58 256  16 f6   2 contig
    PLUS="+hostile=1 +seed=12 +calls=2" run_case s_f6_twice 59 256 32 f6 1 contig
    PLUS="+hostile=1 +seed=13 +wslow=7" run_case s_f6_slow 60 1024 64 f6 1 contig
    PLUS="+hostile=1 +seed=14 +maxout=1" run_case s_f6_out1 61 768 48 f6 1 contig
    # 多 token:多组、最后一组不满(MX_ROWS > 1 时一组 token 共用一遍权重流)
    run_case s_f6_feat9    64 640  32 f6   9 feat
    PLUS="+hostile=1 +seed=65 +calls=2" run_case s_f6_ctg11 65 384 16 f6 11 contig
    # 同一份(编进 MXFP6)上的 MXFP4 / MXINT8 回归:多了变速箱和 384 位的点积口,结果仍要和 mx_gemv_ref.py 逐位相同
    run_case s_fp4_896     3 896  48 fp4  1 contig
    run_case s_int8_896    4 896  48 int8 1 contig
    run_case s_fp4_feat3   7 640  32 fp4  3 feat
    run_case s_fp4_8192   11 8192 16 fp4  1 contig
    run_case s_int8_8192  12 8192 16 int8 1 contig
    run_case s_err        13 64   16 f6   1 contig err
    run_case s_kerr       62 192  16 f6   1 contig kerr
    run_case s_fp4_192    63 192  16 fp4  1 contig
elif [ "$MODE" = all4 ]; then
    PLUS="+hostile=1 +seed=11"
    run_case a_f6_896      53 896  48 f6   1 contig
    run_case a_f6_feat3    57 640  32 f6   3 feat
    run_case a_nv4_896     33 896  48 nv4  1 contig
    run_case a_nv4_feat3   37 640  32 nv4  3 feat
    run_case a_fp4_896      3 896  48 fp4  1 contig
    run_case a_fp4_8192    11 8192 16 fp4  1 contig
    run_case a_int8_896     4 896  48 int8 1 contig
    run_case a_int8_feat2   8 768  32 int8 2 feat
    run_case a_kerr        62 192  16 f6   1 contig kerr
    run_case a_nv4_feat10  66 512  32 nv4 10 feat
    run_case a_f6_ctg9     67 640  16 f6   9 contig
    run_case a_int8_feat9  68 896  32 int8 9 feat
elif [ "$MODE" = perf ]; then
    PLUS="+hostile=0 +rlat=30 +maxout=4"
    run_case p_fp4_896   1 896  256 fp4  1 contig
    run_case p_int8_896  2 896  256 int8 1 contig
    run_case p_fp4_4864  3 4864 64  fp4  1 contig
    run_case p_int8_4864 4 4864 64  int8 1 contig
    run_case p_int8_896_t8 5 896 256 int8 8 feat
else
    PLUS="+hostile=1 +seed=11"
    run_case q_fp4_64      1 64   16 fp4  1 contig
    run_case q_int8_64     2 64   16 int8 1 contig
    run_case q_fp4_896     3 896  48 fp4  1 contig
    run_case q_int8_896    4 896  48 int8 1 contig
    run_case q_fp4_1088    5 1088 32 fp4  1 contig
    run_case q_int8_2112   6 2112 16 int8 1 contig
    run_case q_fp4_feat3   7 640  32 fp4  3 feat
    run_case q_int8_feat2  8 768  32 int8 2 feat
    run_case q_int8_ctg2   9 320  16 int8 2 contig
    PLUS="+hostile=1 +seed=12 +calls=2" run_case q_fp4_twice 10 256 32 fp4 1 contig
    run_case q_fp4_8192   11 8192 16 fp4  1 contig
    run_case q_int8_8192  12 8192 16 int8 1 contig
    run_case q_err        13 64   16 fp4  1 contig err
    # 多 token:组满、组不满、多组(MX_ROWS > 1 时一组 token 共用一遍权重流;MX_ROWS = 1 时就是逐个 token)
    run_case q_int8_feat5 14 896  32 int8 5 feat
    run_case q_fp4_feat8  15 640  32 fp4  8 feat
    run_case q_int8_ctg9  16 320  48 int8 9 contig
    PLUS="+hostile=1 +seed=17 +calls=2" run_case q_fp4_feat11 17 256 16 fp4 11 feat
    if [ "$MODE" = full ]; then
        for s in 21 22 23 24 25 26 27 28; do
            K=$(( (s % 7 + 1) * 192 )); N=$(( (s % 3 + 1) * 16 )); NT=$(( s % 3 + 1 ))
            f=fp4; [ $((s % 2)) = 0 ] && f=int8
            l=contig; [ $((s % 4)) -ge 2 ] && l=feat
            PLUS="+hostile=1 +seed=$s +maxout=$(( s % 4 + 1 ))" run_case f_$s $s $K $N $f $NT $l
        done
    fi
fi
echo "MX_ACC: pass $pass  fail $fail"
[ "$pass" -gt 0 ] && [ "$fail" -eq 0 ]   # 退出码:至少一个用例、没有失败
