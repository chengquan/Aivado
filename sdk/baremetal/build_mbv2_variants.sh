#!/bin/bash
# build_mbv2_variants.sh -- MobileNetV2 融合相关的【全部固件变体】一次编出来,并打 md5。
#   用法(WSL): bash sdk/baremetal/build_mbv2_variants.sh
#   期望 md5 **从文档矩阵里解析**(docs/archive/交接-融合算子ConvDW-2026-09-13.md 的
#     「构建矩阵」,tag 列就是下面 run 的变体名),本脚本里不另存一份 ——
#     两份会各自漂移,两边对同一个变体名的理解也可能不同(文档用 `…` 续写旗标)。
#   第一行 default 必须是 33cd33e46e21e1158e64a116c92f5e3e —— 那是交付基线,
#     它一变就说明模板改动漏了宏守卫(融合的一切都必须在 -DUSE_FUSE_OP 后面)。
#   ⚠ md5 会随工具链 / link.ld / 共享驱动头而变,这不等于坏;对不上时先想清楚是哪一类,
#     再决定"更新文档"还是"查代码"。
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
BASE='-DPROF -DCYC_PER_MS=100000 -DUART_BIT_DIV=99 -DUSE_DW_OP -DDW_VPAD'
DOC=docs/archive/交接-融合算子ConvDW-2026-09-13.md
nfail=0

# python3 在 Windows 的 Git Bash 里常常是应用商店的占位符;先试 python3,不行用 python。
PY=python3; "$PY" -c "import sys" >/dev/null 2>&1 || PY=python
#   从文档矩阵里取某个 tag 的期望 md5(取不到就回空 = 不对账,但会说出来)
want_md5() {
    "$PY" - "$DOC" "$1" <<'PY'
import io, re, sys
doc, tag = sys.argv[1], sys.argv[2]
for line in io.open(doc, encoding="utf-8", errors="replace"):
    if not line.startswith("|"):
        continue
    cells = [c.strip().strip("`") for c in line.strip().strip("|").split("|")]
    if cells and cells[0] == tag:
        for c in cells:
            if re.fullmatch(r"[0-9a-f]{32}", c):
                print(c)
                sys.exit(0)
PY
}
run() {
  local tag="$1"; shift
  local defs="$*"
  bash sdk/baremetal/build_qwen.sh acc_gen_mobilenetv2_im2col "$BASE $defs" > /tmp/bv.log 2>&1
  local e m
  e=$(grep -cE ': error|: 错误' /tmp/bv.log)
  m=$(md5sum sdk/baremetal/build/acc_gen_mobilenetv2_im2col.bin 2>/dev/null | cut -d' ' -f1)
  local w note
  w=$(want_md5 "$tag")
  if [ -z "$w" ]; then note="  (文档矩阵里没有这个 tag —— 补一行,或改这里的 tag)"; nfail=$((nfail+1))
  elif [ "$m" = "$w" ]; then note="  == 文档矩阵 ✓"
  else note="  ★与文档矩阵不符(表里记 $w)"; nfail=$((nfail+1)); fi
  printf '%-22s errors=%-3s md5=%s%s\n' "$tag" "$e" "$m" "$note"
  if [ "$e" != "0" ]; then grep -E ': error' /tmp/bv.log | head -4; nfail=$((nfail+1)); fi
  if [ -n "$2" ] || true; then cp sdk/baremetal/build/acc_gen_mobilenetv2_im2col.bin "sdk/baremetal/build/mbv2_$tag.bin" 2>/dev/null; fi
}
run default
run fuse            -DUSE_FUSE_OP
#   trim:`docs/archive/交接-融合算子ConvDW-2026-09-13.md` 构建矩阵里的
#     **最优配置(10.30ms,41/41)**。
#     FUSE_MIN_HOUT=14 = 只融 Hout>=14 的那 11 对(15 对全融反而慢)。
run trim            -DUSE_FUSE_OP -DFUSE_MIN_HOUT=14
run dryrun          -DUSE_FUSE_OP -DFUSE_DRYRUN
run multistrip      -DUSE_FUSE_OP -DFUSE_MULTISTRIP
run multistrip_stem -DUSE_FUSE_OP -DFUSE_MULTISTRIP -DFUSE_STEM
run fuse_dump       -DUSE_FUSE_OP -DTRACE_LAYER -DDUMP_LAYER -DDUMP_SUM
run multistrip_dump -DUSE_FUSE_OP -DFUSE_MULTISTRIP -DTRACE_LAYER -DDUMP_LAYER -DDUMP_SUM

echo "-------------------------------------------------------------"
echo "期望 md5 来自 $DOC 的「构建矩阵」(tag 列)"
if [ "$nfail" -eq 0 ]; then echo "八个变体全部与文档矩阵对上"; else
  echo "★有 $nfail 处对不上 —— 先分清是「工具链/链接脚本变了」还是「代码真变了」,再改文档或查代码。"
fi
exit $([ "$nfail" -eq 0 ] && echo 0 || echo 1)
