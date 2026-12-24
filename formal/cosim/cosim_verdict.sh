# cosim_verdict.sh —— formal/cosim 下各 run_*.sh 共用的退出码判定(source 进来用,不单独跑)。
#
# 规矩:下面任何一种情况,脚本都必须【非零退出】——
#   ① 生成向量 / 编译失败;② 仿真没跑完(进程崩、没有结果行);③ 判据的 PASS 行缺;④ 计数为 0(0 个 op 或 0 个输出)。
#   调用者(cosim 全集、tb/regress_*、check_all 的 cosim-exit)只看退出码,打印出来的行不算数。
#   脚本不能以 `if [ $NRUN -gt 1 ]; then … fi` 这类语句结尾(失败时退出码是 0),读不到 LUT、没有结果行也必须非零
#   (台账第 2 节)。
#   反向对照:scripts/check_cosim_exit.py 把这里的函数和各脚本的退出判定喂坏输入,必须非零。
#
#   cosim_mvm_stamp <仓库根>      矩阵族仿真程序(run_mvm.sh 编的 vl_mvm<TAG>/mvm)的「源码指纹」:源码根、宏(EXTRA_DEFS / TOUT_DEF / WTBITS /
#                                 FABRIC_SRCS)和加速器 RTL、cosim 台、tb/common 下每个文件的 md5。run_mvm.sh 编完写进 <Mdir>/.src_stamp。
#   cosim_mvm_fresh <仓库根> <Mdir>  那个仿真程序在、而且指纹和现在的源码一致时返回 0。softmax / ln / chpool / elem / filter 五个脚本
#                                 不一致就重编(除 REBUILD=1 / SRCROOT 之外):共用的 /tmp/lean_cosim/vl_mvm 可能是别的工作树、
#                                 旧寄存器布局编的,拿它跑新布局的向量会整串卡死、报 FAIL,和被测 RTL 无关。
#   cosim_gen <日志> <命令 …>   跑向量生成器并把输出 tee 进日志;返回【生成器自己】的退出码
#                                 (`gen | tee log || exit 1` 拿到的是 tee 的退出码,生成器失败也是 0)。
#   cosim_ops_ok "<结果文本>"   结果里要有 "lean_xxx: N ops, M outputs" 这一行,且 N > 0、M > 0;否则打印原因、返回 1。
#   cosim_finish <名字>          NRUN > 0 且 ALLOK = 1 时退出 0;否则打印 "LEAN-COSIM <名字>: FAIL (…)" 并退出 1。
#   cosim_b4ops <族> <向量文件>  Lean 写的向量用的是 B4 之前的寄存器号;用 csr_legacy.py 翻成 B4 的「窗口 + 偏移 + CTRL」格式,
#                                 写到 <向量文件去掉 .txt>_b4.txt 并打印这个路径;翻不了返回非零(族:matrix / elem / conv / pool / dw)。
#                                 新规格里没有的旧寄存器(RTL 本来就不读的)记在 <新文件>.log 里。

cosim_mvm_stamp() {
  local root="$1" src="${SRCROOT:-$1/src}"
  { echo "src=$src defs=${EXTRA_DEFS:-} tout=${TOUT_DEF-unset} wt=${WTBITS:-17} fabric=${FABRIC_SRCS:-}"
    find "$src/operator" "$root/formal/cosim" "$root/tb/common" "$root/tb/tb_acc_csrdrop" -type f \
         \( -name '*.v' -o -name '*.vh' -o -name '*.sv' \) | sort | xargs md5sum
  } | md5sum | cut -c1-32
}

cosim_mvm_fresh() {
  local root="$1" mdir="$2"
  [ -x "$mdir/mvm" ] && [ -f "$mdir/.src_stamp" ] && [ "$(cat "$mdir/.src_stamp")" = "$(cosim_mvm_stamp "$root")" ]
}

cosim_gen() {
  local log="$1"; shift
  "$@" | tee "$log"
  return "${PIPESTATUS[0]}"
}

cosim_ops_ok() {
  local l n m
  l=$(printf '%s\n' "$1" | grep -oE 'lean_[a-z0-9]+: [0-9]+ ops, [0-9]+ outputs' | head -1)
  if [ -z "$l" ]; then
    echo "COSIM-VERDICT: 结果里没有 \"lean_*: N ops, M outputs\" 这一行(仿真没跑完?)"
    return 1
  fi
  n=$(printf '%s' "$l" | sed -E 's/^.*: ([0-9]+) ops.*$/\1/')
  m=$(printf '%s' "$l" | sed -E 's/^.* ([0-9]+) outputs$/\1/')
  if [ "$n" -le 0 ] || [ "$m" -le 0 ]; then
    echo "COSIM-VERDICT: 计数为 0($l)"
    return 1
  fi
  return 0
}

cosim_finish() {
  if [ "${NRUN:-0}" -gt 0 ] && [ "${ALLOK:-0}" = 1 ]; then
    exit 0
  fi
  echo "LEAN-COSIM $1: FAIL (退出码判定:runs=${NRUN:-0} allok=${ALLOK:-0})"
  exit 1
}

cosim_b4ops() {
  local out="${2%.txt}_b4.txt"
  python3 "$(dirname "${BASH_SOURCE[0]}")/csr_legacy.py" "$1" "$2" "$out" 2>"$out.log" || { cat "$out.log"; return 1; }
  echo "$out"
}
