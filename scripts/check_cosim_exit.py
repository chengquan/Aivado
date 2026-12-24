#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_cosim_exit.py —— 守卫:仿真对拍脚本失败时必须非零退出(check_all 里叫 cosim-exit)。

    python scripts/check_cosim_exit.py

为什么有这个(B3,台账第 2 节):
  对拍脚本有几种写法会让失败也退出 0:最后一句是 `if [ $NRUN -gt 1 ]; then … fi`;
  `i8ref … | tee log || exit 1` 拿到的是 tee 的退出码;最后一句是 `仿真 | grep`,FAIL 行也算「匹配到了」;
  runner 最后是 `… | grep | head`。表现是:仿真读不到输入文件、一行结果都没有,rc 仍是 0。
  规矩写在 formal/cosim/cosim_verdict.sh 的文件头:构建失败、仿真失败、PASS 行缺、计数为 0,都要非零退出。

判据(不需要 Verilator / Lean,秒级):
  ① 反向对照(真跑 bash):cosim_verdict.sh 的三个函数喂坏输入必须返回非零 —— 生成器失败、没有 ops 行、0 个 op、
     0 个输出、一组都没跑、ALLOK=0;喂好输入必须返回 0。
  ② 静态:formal/cosim/run_*.sh、tb/ 和 src/**/tb/ 下的 run_*.sh(以及 tb_isa28 的 build_run)——
     · 最后一条命令不能是 `fi`、不能是 `… | grep …` / `… | head …` 管道(它们的退出码不是判据);
     · 不能有 `… | tee … || exit` / `|| rc=1`(退出码是 tee 的);
     · 用 NRUN / ALLOK 的脚本必须以 `cosim_finish` 结尾;以 `[ $nbad = 0 ]` 判的必须同时要求 `$n -gt 0`;
       以 `exit $rc` 结尾、有计数 n 的必须有 `[ "$n" -gt 0 ] || rc=1`。
  例外登记在 EXEMPT(写明理由)。

它不管的:tb/tb_soc*/ 下的 build_run_*.sh 用 `exec` 把仿真交出去,判定(含「小误差算过」的容差)在 tb/regress_all.sh 里,
  regress_all 自己按判据行非零退出。真跑一遍仿真的反向对照记在 docs/rtl-cleanup/2026-12-05-B3.md §7。
"""
import glob
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VERDICT = os.path.join(ROOT, "formal", "cosim", "cosim_verdict.sh")

# 不按本守卫判的脚本 -> 理由
EXEMPT = {
    "formal/cosim/run_convfp_tiers.sh": "末句 `[ \"$n\" -gt 0 ] && [ \"$bad\" = 0 ]`,本来就对",
    "tb/tb_soc/run.sh": "交互式 SoC 仿真(串口控制台,Ctrl-C 退出),没有 PASS 判据",
    "tb/tb_soc/run_linux_isa28.sh": "Linux 启动演示,人看串口输出,没有 PASS 判据",
    "tb/tb_soc/resume_linux_isa28.sh": "同上",
    "tb/tb_soc/run_qspi_all.sh": "末句 exit $([ \"$fail\" -eq 0 ] …),本来就对",
    "tb/tb_soc_mvmtrp/run_repro.sh": "复现脚本,人看最后几行,没有判据",
    "tb/tb_soc_pool/run_mnist_int8.sh": "exec 交出仿真;判定在 tb 里打印,regress_all 不跑它",
    "tb/tb_soc_pool/run_reg14_fix_test.sh": "同上",
    "tb/tb_soc_pool/run_reg14_test.sh": "同上",
}


def rel(p):
    return os.path.relpath(p, ROOT).replace("\\", "/")


def last_cmd(text):
    lines = [l.rstrip() for l in text.splitlines()]
    lines = [l for l in lines if l.strip() and not l.strip().startswith("#")]
    return lines[-1].strip() if lines else ""


def static_checks():
    bad = []
    files = sorted(set(glob.glob(os.path.join(ROOT, "formal", "cosim", "run_*.sh"))
                       + glob.glob(os.path.join(ROOT, "tb", "**", "run*.sh"), recursive=True)
                       + glob.glob(os.path.join(ROOT, "src", "**", "tb", "run_*.sh"), recursive=True)
                       + [os.path.join(ROOT, "tb", "tb_isa28", "build_run_isa28.sh")]))
    n = 0
    for f in files:
        r = rel(f)
        if "/build" in r or r in EXEMPT:
            continue
        n += 1
        t = open(f, encoding="utf-8").read()
        lc = last_cmd(t)
        if lc in ("fi", "done"):
            bad.append("%s: 最后一条是 `%s`,退出码不是判据" % (r, lc))
        elif re.search(r"\|\s*(grep -[a-zA-Z]*E|grep -i|head)\b", lc) and "grep -q" not in lc:
            bad.append("%s: 最后一条是管道 `%s`,退出码是 grep / head 的" % (r, lc[:90]))
        if re.search(r"\|\s*tee\s+[^|\n]*\|\|\s*(exit|rc=)", t):
            bad.append("%s: 有 `… | tee … ||`,拿到的是 tee 的退出码(用 cosim_gen)" % r)
        if "ALLOK=1" in t and "NRUN" in t and not lc.startswith("cosim_finish"):
            bad.append("%s: 用 NRUN / ALLOK 但没有以 cosim_finish 结尾" % r)
        if re.search(r"\[ \$nbad = 0 \]\s*$", lc) and "-gt 0" not in lc:
            bad.append("%s: 末句只判 nbad,一组都没跑也算过" % r)
        if lc == "exit $rc" and re.search(r"\bn=0\b", t) and not re.search(r'\[ "?\$n"? -gt 0 \] \|\| rc=1', t):
            bad.append("%s: 以 exit $rc 结尾、有计数 n,但没有 `[ \"$n\" -gt 0 ] || rc=1`" % r)
    return n, bad


# (名字, bash 片段, 期望退出码是否为 0)
CASES = [
    ("cosim_gen 生成器失败", 'cosim_gen "$T/g.log" false', False),
    ("cosim_gen 生成器成功", 'cosim_gen "$T/g.log" true', True),
    ("cosim_ops_ok 没有 ops 行", 'cosim_ops_ok "LEAN-COSIM pool: PASS"', False),
    ("cosim_ops_ok 0 个 op", 'cosim_ops_ok "lean_pool: 0 ops, 0 outputs, 0 mismatches"', False),
    ("cosim_ops_ok 0 个输出", 'cosim_ops_ok "lean_mvm: 3 ops, 0 outputs, 0 mismatches"', False),
    ("cosim_ops_ok 正常", 'cosim_ops_ok "lean_mvm: 10 ops, 9984 outputs, 0 mismatches, 0 timeouts"', True),
    ("cosim_finish 一组都没跑", '(NRUN=0; ALLOK=1; cosim_finish x)', False),
    ("cosim_finish ALLOK=0", '(NRUN=3; ALLOK=0; cosim_finish x)', False),
    ("cosim_finish 正常", '(NRUN=1; ALLOK=1; cosim_finish x)', True),
]


def dynamic_checks():
    bash = shutil.which("bash")
    if not bash:
        return None, ["找不到 bash,反向对照没跑"]
    lib = open(VERDICT, encoding="utf-8").read()
    bad = []
    for name, snippet, want_ok in CASES:
        # 脚本走 stdin(Git Bash 和 WSL 的 bash 都认),不传 Windows 路径
        script = lib + '\nT=$(mktemp -d)\n' + snippet + '\nrc=$?\nrm -rf "$T"\nexit $rc\n'
        r = subprocess.run([bash, "-s"], input=script.encode("utf-8"), capture_output=True)
        ok = (r.returncode == 0)
        if ok != want_ok:
            bad.append("反向对照「%s」:退出码 %d,期望%s" % (name, r.returncode, "0" if want_ok else "非零"))
    return len(CASES), bad


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    n, bad = static_checks()
    m, bad2 = dynamic_checks()
    for b in bad + bad2:
        print("  ★", b)
    print("静态:扫了 %d 个脚本,%d 处问题;反向对照:%s 例,%d 例不符" % (n, len(bad), m, len(bad2)))
    if bad or bad2:
        print("FAIL")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
