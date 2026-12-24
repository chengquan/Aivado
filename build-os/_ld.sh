#!/bin/bash
# Patch binutils ld (toolchain-patches/binutils-ld-relocatable-just-syms.patch: the
# cmdline_check_object_only_section abort() on `ld -r -R <executable>`, which the Linux 5.4
# vDSO build does) and rebuild + install only ld in an already-built toolchain.
#   build_gcc_linux applies the same patch before configure, so a fresh toolchain does not need this.
set -e
#   ★2026-09-25:工作区改为真正认 RVROOT(默认还是 ~/rvlinux,行为不变)。
#     此前本脚本把 `~/rvlinux` 写死,而 Makefile 却把 RVROOT 当成可覆盖的 ——
#     `make RVROOT=X` 会克隆到 X、脚本仍去 ~/rvlinux 找,一半听一半不听。
RVROOT="${RVROOT:-$HOME/rvlinux}"
HERE=$(cd "$(dirname "$0")" && pwd)
PATCH=$HERE/toolchain-patches/binutils-ld-relocatable-just-syms.patch
SRC=$RVROOT/riscv-gnu-toolchain/binutils
BD=$RVROOT/build/build-riscv32ima-linux/build-binutils-linux
LOG=$RVROOT/ld_rebuild.log
command -v makeinfo >/dev/null || { chmod +x "$HERE/makeinfo-stub/makeinfo"; PATH="$HERE/makeinfo-stub:$PATH"; }
echo "== patch ld $(date) ==" | tee "$LOG"
if git -C "$SRC" apply --reverse --check "$PATCH" 2>/dev/null; then
  echo "   already applied" | tee -a "$LOG"
else
  git -C "$SRC" apply "$PATCH"
  echo "   applied $(basename "$PATCH")" | tee -a "$LOG"
fi
echo "== rebuild ld ==" | tee -a "$LOG"
cd "$BD/ld"
make -j${KJOBS:-4} >> "$LOG" 2>&1
echo "== install ld ==" | tee -a "$LOG"
make install >> "$LOG" 2>&1
P=$RVROOT/toolchain/riscv32ima-linux/bin/riscv32-unknown-linux-gnu-
NEWLD=${P}ld
ls -la "$NEWLD"
# smoke test = what the kernel vDSO build does: -r -R on an executable must not abort
T=$(mktemp -d)
echo 'int x;' > "$T/a.c"
echo 'void _start(void){}' > "$T/e.c"
${P}gcc -march=rv32ima -mabi=ilp32 -c "$T/a.c" -o "$T/a.o"
${P}gcc -march=rv32ima -mabi=ilp32 -nostdlib -no-pie "$T/e.c" -o "$T/e.elf"
if "$NEWLD" -r "$T/a.o" -o "$T/a-r.o" 2>"$T/err" && \
   "$NEWLD" -melf32lriscv -r -R "$T/e.elf" -o "$T/e-r.o" 2>>"$T/err"; then
  echo "LD -r / -r -R OK"
else
  echo "LD -r STILL FAILS:"; cat "$T/err"
  rm -rf "$T"; exit 1
fi
rm -rf "$T"
