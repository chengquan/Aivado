#!/bin/bash
# 续跑 Linux 阶段一:复用已生成的镜像,重编窗口版 SoC,三仿真并行 9 亿周期。
set -e
#   路径按本文件位置推出，不写死任何机器上的目录。
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CYC=900000000
cd "$HERE"

echo "== ④ 重建窗口版 ISA28 SoC(续跑:从这一步重新编)=="
EXTRA_DEF="+define+UART_BIT_DIV=24 +define+ISA28 +define+ISA28_WIN_BASE=32'h80000000 +define+ISA28_WIN_END=32'h80000f90" ./build.sh

echo "== ⑥准备:生成注错镜像(0x80000040 bit4 翻转)=="
python3 - <<'EOF'
import re
lines = open('image_linux_isa28.hex').read().splitlines()
n = -1
for i, ln in enumerate(lines):
    if re.fullmatch(r'[0-9a-fA-F]{8}', ln.strip()):
        n += 1
        if n == 16:
            lines[i] = '%08x' % (int(ln, 16) ^ (1 << 4))
            print('注错 @0x80000040: bit4 翻转')
            break
open('image_linux_isa28_flip.hex', 'w').write('\n'.join(lines) + '\n')
EOF

echo "== ③⑤⑥ 三仿真并行,MAX_CYCLES=$CYC =="
./build_vl/tb_soc       +IMAGE=image_linux_base.hex       +MAX_CYCLES=$CYC > linux_base.log       2>&1 &
P1=$!
./build_vl_isa28/tb_soc +IMAGE=image_linux_isa28.hex      +MAX_CYCLES=$CYC > linux_isa28.log      2>&1 &
P2=$!
./build_vl_isa28/tb_soc +IMAGE=image_linux_isa28_flip.hex +MAX_CYCLES=$CYC > linux_isa28_flip.log 2>&1 &
P3=$!
wait $P1 $P2 $P3

echo "== 输出对比(基线 vs ISA28,应一致)=="
if diff <(grep -a '^\[' linux_base.log)  <(grep -a '^\[' linux_isa28.log) >/dev/null 2>&1 \
   && diff <(grep -a 'Linux version\|login\|Welcome' linux_base.log) \
           <(grep -a 'Linux version\|login\|Welcome' linux_isa28.log) >/dev/null 2>&1; then
    echo "★ 基线与 ISA28 启动输出一致"
else
    echo "(输出有差异,人工比对 linux_base.log / linux_isa28.log)"
fi
echo "== 注错镜像结果(应与 ISA28 正常启动一致 = 实时纠正)=="
grep -a -m1 'Linux version' linux_isa28_flip.log || echo "(flip 日志里无内核横幅——需人工检查)"
echo "ALL DONE"
