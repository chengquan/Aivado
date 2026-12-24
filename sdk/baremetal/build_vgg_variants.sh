#!/bin/bash
# build_vgg_variants.sh -- VGG16 的【全部固件变体】一次编出来,并打 md5。
#   用法(WSL): bash sdk/baremetal/build_vgg_variants.sh
#   与 build_mbv2_variants.sh 同一模式:一律**委托 build_qwen.sh**,自己不拼 gcc 命令行。
#
# 为什么一律委托 build_qwen.sh:
#     ① 工具链路径由 build_qwen.sh 按 `$HOME` 找,不写死某个用户的绝对家目录(换机器/换用户/CI 都能跑)。
#     ② 编译行只有一份:build_qwen.sh 带 `-fno-strict-aliasing`(交付固件在 -O2 下到处做指针双关),
#        并给 vgg16 系列选 `link_lowstack.ld`(否则 blob 盖住裸机栈,踩坑总账 §9.32)。
#        自己拼的编译行编出来的不是交付口径的固件。
#     ③ 计时变体一律显式写 `-DCYC_PER_MS=100000`:源码里 `CYC_PER_MS` 默认 **25000**(25MHz),
#        而所有交付 bit 都是 **100MHz**,不写的话打印的 ms 放大 4 倍。
#
# 前两行是【交付固件】,md5 直接跟 models/deploy/*.json 对账 —— 期望值**从清单读**,
#   不在本脚本里写第二份(写两份会各自漂移,同 check_load_addrs.py 的做法)。
#   这两行对不上,就说明工具链/链接脚本变了,**后面那些变体的数字也别信**。
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
B=sdk/baremetal/build
LOG=/tmp/bvgg.log

#   计时变体的公共旗:PROF 打计数器,CYC_PER_MS 按真实 100MHz(见上 ③)。
PROF='-DPROF -DCYC_PER_MS=100000'

# python3 在 Windows 的 Git Bash 里常常是应用商店的占位符;先试 python3,不行用 python。
PY=python3; "$PY" -c "import sys" >/dev/null 2>&1 || PY=python
want_md5() {   # $1=清单名 -> 该清单记的 firmware_md5
    "$PY" - "$1" <<'PY'
import io, json, sys
print(json.load(io.open("models/deploy/%s.json" % sys.argv[1], encoding="utf-8"))["firmware_md5"])
PY
}

nfail=0
run() {   # $1=源文件名(examples/$1.c)  $2=tag  $3=defs  [$4=清单名(要对账 md5 的话)]
    local src="$1" tag="$2" defs="$3" want="${4:-}"
    bash sdk/baremetal/build_qwen.sh "$src" "$defs" > "$LOG" 2>&1
    local e m w note
    e=$(grep -cE ': error|: 错误' "$LOG")
    m=$(md5sum "$B/$src.bin" 2>/dev/null | cut -d' ' -f1)
    note=""
    if [ -n "$want" ]; then
        w=$(want_md5 "$want")
        if [ "$m" = "$w" ]; then note="== models/deploy/$want.json ✓"
        else note="★与 models/deploy/$want.json 不符(清单记 $w)"; nfail=$((nfail+1)); fi
    fi
    cp "$B/$src.bin" "$B/vgg_$tag.bin" 2>/dev/null
    printf '%-14s errors=%-3s md5=%s  %s\n' "$tag" "$e" "${m:-<没产物>}" "$note"
    if [ "$e" != "0" ]; then grep -E ': error' "$LOG" | head -4; nfail=$((nfail+1)); fi
}

echo "--- 交付固件(md5 与部署清单对账)---"
run acc_vgg16_pc_t64 t64_n130    '-DNRUN=130'    vgg16
run acc_vgg16_pc_t32 t32_deliver '-DDATREUSE=1'  vgg16_t32

echo "--- A/B 变体(权重驻留跨图批:1.88x 那组)---"
run acc_vgg16_pc_t32 t32_base    "$PROF -DDATREUSE=0"
run acc_vgg16_pc_t32 t32_reuse   "$PROF -DDATREUSE=1"
run acc_vgg16_pc_t32 t32_reuse20 "$PROF -DDATREUSE=1 -DNRUN=20"

echo "--- 诊断变体 ---"
run acc_vgg16_pc_t32 t32_diagl8  '-DDIAG_L8'

echo "-------------------------------------------------------------"
echo "产物:$B/vgg_<tag>.bin(每次 build_qwen.sh 都覆盖同名 .bin,所以逐个另存)"
[ "$nfail" -eq 0 ] && echo "全部 OK" || echo "★有 $nfail 处问题(见上)"
exit $([ "$nfail" -eq 0 ] && echo 0 || echo 1)
