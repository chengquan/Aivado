# board_env.sh -- 本目录(fpga/zcu102_psddr/board/mbv2,MobileNetV2 / 融合 bit 的逐层对拍工具)Git Bash 板上脚本(dumpcmp.sh / fusecmp.sh / bringup_fuse.sh /
#   regress_fuse_cnn.sh)共用的路径定位。被它们 source,不单独跑:
#     . "$(dirname "${BASH_SOURCE[0]}")/board_env.sh"
#
#   一切按本文件自己的位置算,仓库 clone 到哪都能跑(不写死开发机的仓库路径和 Vivado 安装路径)。
#
#   A     仓库根(POSIX 形式)      AW  同一路径的 Windows 形式,传给 powershell / xsct 用
#   M     本目录                   MW  同上的 Windows 形式
#   OUTD  抓到的串口输出、层 trace、烧 bit 日志放哪($OUT 可覆盖;缺省 本目录/out,不进 git)
#   PSD   纯 PS 平台的 bit 所在目录(fpga/zcu102_psddr,交付 bit 都在这里)
#   XSCT  优先 $XSCT,其次 PATH,再其次常见安装目录;要用它之前先调 need_xsct
M="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MW="$(cygpath -m "$M" 2>/dev/null || echo "$M")"
A="$(cd "$M/../../../.." && pwd)"
AW="$(cygpath -m "$A" 2>/dev/null || echo "$A")"
PSD="$A/fpga/zcu102_psddr"
OUTD="${OUT:-$M/out}"; mkdir -p "$OUTD"
if [ -z "${XSCT:-}" ]; then
  XSCT="$(command -v xsct.bat || command -v xsct || ls -d /c/AMDDesignTools/*/Vitis/bin/xsct.bat /c/Xilinx/Vitis/*/bin/xsct.bat 2>/dev/null | tail -1)"
fi

# 不在 source 时就报错:fusecmp.sh 的 DRYPARSE=1 不碰板子,没装 xsct 的机器上也要能跑。
need_xsct() {
  [ -n "$XSCT" ] || { echo "找不到 xsct:把 Vitis 的 bin 加进 PATH,或 XSCT=/path/to/xsct.bat" >&2; exit 1; }
}

# 起 PS(FSBL 拉起 PS-DDR)、烧纯 PS 平台的 bit、psu_init、解除 PS/PL 隔离(board/boot_ps_program.tcl),并确认真的走完了。
# xsct.bat 会吞掉脚本的退出码(脚本里 exit 1,外面拿到的仍是 0),所以不能靠 $? 判断,只认输出里的 "STEP: ready"。
#   用法:prog_bit <bit> <日志文件>
#   (以前在 PL DDR4 平台上调 fpga/zcu102_cnn/prog_*.tcl、认 "programmed";那套 2026-12-09 随 PL 平台删了)
prog_bit() {
  need_xsct
  [ -f "$1" ] || { echo "没有 bit $1 —— 先建:powershell -File fpga/zcu102_psddr/run_cnn_ps.ps1 -Cfg <pdw|fuse>" >&2; exit 1; }
  "$XSCT" "$MW/../boot_ps_program.tcl" "$(cygpath -m "$1" 2>/dev/null || echo "$1")" > "$2" 2>&1
  grep -q "STEP: ready" "$2" || { echo "起 PS / 烧 bit 失败($1),见 $2:" >&2; grep -a "ERROR" "$2" >&2; exit 1; }
}
