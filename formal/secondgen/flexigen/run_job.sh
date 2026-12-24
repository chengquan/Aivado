#!/bin/bash
# 第 73 条的作业层测试:在 FlexiGen 自己的 sbt 工程(chisel_acc 的一份拷贝,不改 snax_cluster 克隆)里跑 SgJobTest.scala。
#   会话:python formal/secondgen/flexigen_job.py jobs > jobs.txt(定向反例 4 个 + 展开 5 例 + 三个空间 × 10 种子 × 20 作业)
#   用法:CHISEL_ACC=<snax_cluster 的 hw/chisel_acc 拷贝> PIXI_ENV=<snax_cluster/.pixi/envs/default> \
#         bash run_job.sh <jobs.txt> <log> [verilator]
#   结果:python formal/secondgen/flexigen_job.py analyze <treadle 日志> [<verilator 日志>] > formal/secondgen/flexigen_job.json
# JDK 17 + sbt 1.11 在 PATH 里(这台机器:~/sg_survey/jvm);一个 sbt 进程约 3 GB,别并行开多个。
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
: "${CHISEL_ACC:=$HOME/sg_survey/fg/chisel_acc}"
: "${PIXI_ENV:=$HOME/sg_survey/fg/snax_cluster/.pixi/envs/default}"
if [ -d "$HOME/sg_survey/jvm/jdk-17.0.21.1+2" ]; then
  export JAVA_HOME=$HOME/sg_survey/jvm/jdk-17.0.21.1+2
  export PATH=$JAVA_HOME/bin:$HOME/sg_survey/jvm/sbt/bin:$PATH
fi
export SBT_OPTS="-Xmx3g"
JOBS=$(readlink -f "$1"); LOG=$(readlink -f "$2")
cd "$CHISEL_ACC"
mkdir -p src/test/scala/sg && cp "$HERE"/SgJobTest.scala src/test/scala/sg/
export SG_JOBS=$JOBS
if [ "$3" = verilator ]; then
  export PATH=$PIXI_ENV/bin:$PATH
  export SG_VERILATOR=1
fi
sbt -batch "testOnly sg.SgJobTest" > "$LOG" 2>&1
