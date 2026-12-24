#!/usr/bin/env python3
# check_ifdef_port.py -- guard for macro-gated RTL variants in src/.
#
# Why this exists (paid for in board time): when a board-proven implementation is brought
# into `src/` behind an `ifdef`, two things must hold, and BOTH were violated in a first attempt that
# then killed the board's loader (CPU read path lost every output assignment):
#   (A) ZERO REGRESSION — with the macro OFF, the file's code must be byte-identical to the baseline,
#       so every other recipe (notably CNN, which must stay single-outstanding, see commit aef444b)
#       is provably unaffected.
#   (B) FAITHFUL PORT — with the macro ON, every code line of the reference implementation must be
#       present. A splice that silently truncates (e.g. stops at a declaration and drops the output
#       assigns) still elaborates cleanly and still passes a golden run on OTHER models — it only
#       shows up as a dead board.
#
# usage:
#   python scripts/check_ifdef_port.py --file src/soc/axi_arb_wide.v --macro ARB_MULTI_OUTSTANDING \
#          [--baseline HEAD] [--reference <file>] [--ref-from <regex> --ref-to <regex>] [--ignore <regex>]...
# exit 0 = both checks pass.
import argparse, re, subprocess, sys


def resolve(text, macro, defined):
    """Resolve only `ifdef/`ifndef blocks of `macro`; leave every other directive untouched."""
    out, stack = [], []
    for line in text.replace("\r", "").split("\n"):
        s = line.strip()
        m = re.match(r"^`(ifdef|ifndef|else|endif)\b\s*(\w+)?", s)
        if m:
            d, name = m.group(1), m.group(2)
            if d in ("ifdef", "ifndef"):
                if name == macro:
                    stack.append((True, defined if d == "ifdef" else not defined))
                    continue
                stack.append((False, True))
            elif d == "else":
                if stack and stack[-1][0]:
                    stack[-1] = (True, not stack[-1][1])
                    continue
            elif d == "endif":
                if stack and stack[-1][0]:
                    stack.pop()
                    continue
                if stack:
                    stack.pop()
        if all(e for o, e in stack if o):
            out.append(line)
    return out


def norm(lines, keep_directives=False):
    out = []
    for l in lines:
        l = re.sub(r"//.*$", "", l)
        l = re.sub(r"\s+", " ", l).strip()
        if not l:
            continue
        if not keep_directives and l.startswith("`"):
            continue
        out.append(l)
    return out


def main():
    try:   # Windows 控制台默认 cp1252 / 936,打印中文或 ★ 会抛 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="verify a macro-gated RTL port: zero-regression + faithful")
    ap.add_argument("--file", required=True)
    ap.add_argument("--macro", required=True)
    ap.add_argument("--baseline", default="HEAD", help="git rev holding the pre-port file (default HEAD)")
    ap.add_argument("--reference", help="file holding the reference implementation the ON branch must contain")
    ap.add_argument("--ref-from", default=None, help="regex: first line of the reference section")
    ap.add_argument("--ref-to", default=r"^endmodule", help="regex: line AFTER the reference section")
    ap.add_argument("--ignore", action="append", default=[],
                    help="regex for reference lines legitimately living outside the branch (repeatable)")
    a = ap.parse_args()
    rc = 0

    new = open(a.file, encoding="utf-8", errors="replace").read()

    # (A) zero regression with the macro OFF
    old = subprocess.run(["git", "show", f"{a.baseline}:{a.file}"], capture_output=True, text=True).stdout
    if old:
        off_old = norm(resolve(old, a.macro, False), keep_directives=True)
        off_new = norm(resolve(new, a.macro, False), keep_directives=True)
        if off_old == off_new:
            print(f"[OK] macro-OFF branch identical to {a.baseline} ({len(off_new)} code lines) -> zero regression")
        else:
            rc = 1
            print(f"[FAIL] macro-OFF branch DIFFERS from {a.baseline}:")
            import difflib
            for l in list(difflib.unified_diff(off_old, off_new, a.baseline, "new", lineterm=""))[:20]:
                print("   " + l[:120])
    else:
        print(f"[skip] no {a.baseline} version of {a.file} (new file?)")

    # (B) faithful port with the macro ON
    if a.reference:
        ref = open(a.reference, encoding="utf-8", errors="replace").read().replace("\r", "").split("\n")
        b = next((i for i, l in enumerate(ref) if re.search(a.ref_from, l)), 0) if a.ref_from else 0
        e = next((i for i, l in enumerate(ref) if re.search(a.ref_to, l)), len(ref))
        want = norm(ref[b:e])
        have = set(norm(resolve(new, a.macro, True)))
        missing = [l for l in want if l not in have
                   and not any(re.search(p, l) for p in a.ignore)]
        if not missing:
            print(f"[OK] macro-ON branch contains all {len(want)} reference code lines -> faithful port")
        else:
            rc = 1
            print(f"[FAIL] macro-ON branch is MISSING {len(missing)}/{len(want)} reference lines:")
            for l in missing[:12]:
                print("   " + l[:120])
    sys.exit(rc)


if __name__ == "__main__":
    main()
