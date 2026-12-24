#!/bin/bash
# build_qwen_serve.sh -- 板端 A5 5A 常驻服务固件(agent 后端搭档)的正式构建。
#   = build_qwen.sh 默认全旗 + -DTMAX=256(总上下文 256;prefill 单趟仍受硬件 120 夹断)。
#   产物 build/acc_qwen_serve.bin;灌板:BYE(A5 5A FF FF 00 00)退 serve → runcap_qwen.ps1 -SkipWeights。
#   同时重建默认 acc_qwen.bin(golden 跑批版)做 md5 对账:它应等于 models/deploy/qwen05b.json 的
#   firmware_md5(从清单现读,不在这里抄第二份);serve 版没有部署清单,只打出 md5。
set -e
cd "$(dirname "$0")"
D='-DINVAL_FENCE -DBOARD -DMULTITILE -DHW_RMS -DKV_CACHE -DKT_CACHE -DNO_SETTLE -DHW_ARGMAX -DHW_SILU -DROPE_TAB'
bash build_qwen.sh acc_qwen >/dev/null
bash build_qwen.sh acc_qwen_serve "$D -DTMAX=256" >/dev/null
WANT=$(grep -o '"firmware_md5": *"[0-9a-f]*"' ../../models/deploy/qwen05b.json | grep -o '[0-9a-f]\{32\}' || true)
echo "--- md5(acc_qwen 应 = models/deploy/qwen05b.json firmware_md5 = ${WANT:-?}) ---"
md5sum build/acc_qwen.bin build/acc_qwen_serve.bin
