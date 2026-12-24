#!/bin/bash
# FlexiGen 一侧的复现(改进清单第 57 条)。在 FlexiGen 自己的 sbt 工程里跑两个测试文件:
#   SgElabTest   —— 在参数网格上展开 VersaCore(生成器顶层),记下 FlexiGen 的 require 接受 / 拒绝;
#                   另外用 SpatialArrayParamParser 读一份 C 16 位、D 32 位的 hjson,展开并过 firtool
#   SgArrayTest  —— 用 chiseltest 驱动 FlexiGen 的 SpatialArray(VersaCore 的数据通路),和有符号 GEMM 参考比;
#                   SG_VERILATOR=1 时换 Verilator 后端
# 前提(都是公开的东西,不需要 sudo):
#   SNAX=<snax_cluster 克隆,检出 b999090b9bb819d22ccf757f63f0383040392205,子模块已初始化>
#   JDK 17 + sbt 1.11 在 PATH 里;Verilator 用 snax_cluster 的 pixi 环境(pixi install)
# 用法:SNAX=~/snax_cluster bash formal/secondgen/flexigen/run_flexigen_tests.sh > log.txt
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
cd "$SNAX/hw/chisel_acc"
mkdir -p src/test/scala/sg && cp "$HERE"/Sg*.scala src/test/scala/sg/
sbt -batch "testOnly sg.SgElabTest sg.SgArrayTest"
PATH=$(dirname "$(cd "$SNAX" && pixi run which verilator | tail -1)"):$PATH SG_VERILATOR=1 sbt -batch "testOnly sg.SgArrayTest"
