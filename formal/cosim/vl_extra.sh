#!/bin/bash
# vl_extra.sh —— 给不带「额外文件」钩子的 tb 脚本用的 Verilator 包装(第五十六轮):VERILATOR=这个文件 时,
#   编译命令(带 --top-module 的那次)后面追加 $VL_EXTRA(文件 / 宏),其余调用(--version 等)原样转给真的 Verilator。
#   真的 Verilator:$REAL_VERILATOR,否则按 tb_common/verilator_env.sh 的找法。
REAL="${REAL_VERILATOR:-$(command -v verilator 2>/dev/null)}"
[ -z "$REAL" ] && REAL="$(ls -d /nix/store/*-verilator-5.*/bin/verilator 2>/dev/null | sort -V | tail -1)"
case " $* " in
  *" --top-module "*) exec "$REAL" "$@" ${VL_EXTRA:-} ;;
  *) exec "$REAL" "$@" ;;
esac
