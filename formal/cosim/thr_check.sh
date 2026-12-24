#!/bin/bash
# thr_check.sh —— thr_probe.sh 编出来的两份(2 笔 / 4 笔在途)各跑一次不停顿、一次随机停顿 60/128,看数值对拍、监视器、协议检查。
OUT=${OUT:-/tmp/hp2_thr}
for T in _thr _thr4; do
  echo "== $T"
  "$OUT/vl_mvm$T/mvm" +rgap=0 +rlat=32 +ops="$OUT/mvm_vectors/mvm_ops_b4.txt" +stall=0 +seed=1 +guard=1 | grep -E "LEAN-MON|LEAN-COSIM|LEAN-AXI (acc|dram):" | cut -c1-170
  echo "-- stall 60 seed 2"
  "$OUT/vl_mvm$T/mvm" +rgap=0 +rlat=32 +ops="$OUT/mvm_vectors/mvm_ops_b4.txt" +stall=60 +seed=2 +guard=1 | grep -E "LEAN-MON .*(PASS|FAIL)|LEAN-COSIM|TIMEOUT|MISMATCH" | cut -c1-120
done
