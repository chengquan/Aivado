# riscv_env.sh —— 裸机 RISC-V 工具链定位。被各 tb runner / build 脚本 `source` 进去。
#
# 为什么要这个文件:仓库里【两套三元组惯例并存】,而一台机器通常只装一套 ——
#   riscv64-unknown-elf-*   35 个脚本用它(主流惯例,一般来自发行版/nix)
#   riscv-none-elf-*         6 个脚本用它(xPack,装在 ~/opt/xpack-riscv-none-elf-gcc-*)
#   只认一套的脚本在只装了另一套的机器上会报「缺裸机工具链」退出;本文件两套都找。
#
# 用法:
#   . "$(git rev-parse --show-toplevel)/sdk/baremetal/riscv_env.sh" || exit 1
#   "${RV}gcc" ... ; "${RV}objcopy" ... ; "${RV}size" ...
#   ($RV 是带路径的前缀,例如 /home/u/opt/xpack-.../bin/riscv-none-elf-)
#
# 覆盖:RV=/path/to/riscv-none-elf- bash <脚本>

if [ -z "${RV:-}" ]; then
    # 1) PATH 上的常见三元组(主流惯例优先)
    for _t in riscv64-unknown-elf riscv-none-elf riscv64-elf riscv32-unknown-elf; do
        if command -v "${_t}-gcc" >/dev/null 2>&1; then RV="${_t}-"; break; fi
    done
fi
if [ -z "${RV:-}" ]; then
    # 2) xPack 的常见安装位置(build_qwen.sh 用的就是这套)
    for _d in "$HOME"/opt/xpack-riscv-none-elf-gcc-*/bin /opt/xpack-riscv-none-elf-gcc-*/bin; do
        if [ -x "$_d/riscv-none-elf-gcc" ]; then RV="$_d/riscv-none-elf-"; break; fi
    done
fi
if [ -z "${RV:-}" ] || ! command -v "${RV}gcc" >/dev/null 2>&1; then
    echo "✗ 找不到裸机 RISC-V 工具链(试过 PATH 上的 riscv64-unknown-elf-/riscv-none-elf-," >&2
    echo "  以及 ~/opt/xpack-riscv-none-elf-gcc-*/bin)。" >&2
    echo "  装法二选一:" >&2
    echo "    apt: sudo apt install gcc-riscv64-unknown-elf" >&2
    echo "    xPack(build_qwen.sh 用的那套,版本更新):" >&2
    echo "      wget https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases/download/v14.2.0-3/xpack-riscv-none-elf-gcc-14.2.0-3-linux-x64.tar.gz" >&2
    echo "      tar -xzf xpack-*.tar.gz -C ~/opt/" >&2
    echo "  已装但不在上述位置:RV=/path/to/<triple>- bash \$0" >&2
    return 1 2>/dev/null || exit 1
fi
export RV
