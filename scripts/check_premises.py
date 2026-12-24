#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_premises.py [--write] —— 定理前提登记表:models/premises.json 必须是 Lean 生成的那一份(不许手改)。

    python scripts/check_premises.py           # check_all 用:重新生成、逐字比对,再做一遍结构检查
    python scripts/check_premises.py --write   # 改了 formal/AivadoFormal/Premises.lean 之后:重新生成并写回
                                               #   models/premises.json 和 docs/定理前提登记表.md

生成:`lake build premises && lake exe premises`(formal/PremiseMain.lean,登记表在 formal/AivadoFormal/Premises.lean
  + PremiseCover.lean 的 registryExtra;它引用的定理用 ``name 字面量写,定理改名 / 删掉时 Lean 编不过,这一项就红)。
假设完备性(改进清单 §22 第 44 条):`lake build` 时 PremiseCover.lean 的 `#check_premise_cover` 枚举每个被保护定理的全部 Prop 假设,
  逐条核对它由哪条连接引理(isDefEq 核对类型)/ 哪一项登记 / 哪类环境或结构假设消掉,有一条没归类就编不过;
  `lake exe premises --cover` 印报告,models/premise_cover.json 必须和它逐字相同。
语义(改进清单 §22 第 50 条):PremiseSound.lean 的 `#gen_premise_admissible` 为每条被保护定理生成并交内核检查
  `Admissible.T : ∀ env, RegistryOK S env → ∀ x̄, Residual_T → 结论`(和 `registry_sound`);
  `lake exe premises --sound` 印陈述和剩余假设,models/premise_sound.json 必须和它逐字相同。
结构检查(不需要 Lean,Lean 不在时也做):
  · 每一项的谓词只用 `vars` 里登记过的变量,而且 models/premise_check.py 能给这个作用域的每个变量赋值;
  · 每一项至少一个定理、一个保证人;保证人引用的文件真的在仓库里;
  · 交付的配置(DSE 对 models/nets/*.json 的选择)全部通过,每一项至少有一个反例配置被拒绝(models/test_premise_check.py 里的那套);
  · docs/定理前提登记表.md 是从这份 JSON 生成的(models/premise_check.py --doc)。
Lean 工具链在 WSL 里(和 scripts/check_dse_lean.py 一样);没有时只做结构检查,结果印 SKIP(退出 2)。
"""
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FORMAL = os.path.join(ROOT, "formal")
JSON_PATH = os.path.join(ROOT, "models", "premises.json")
COVER_PATH = os.path.join(ROOT, "models", "premise_cover.json")
SOUND_PATH = os.path.join(ROOT, "models", "premise_sound.json")
SEP = "=====premise-cover====="
SEP2 = "=====premise-sound====="
DOC_PATH = os.path.join(ROOT, "docs", "定理前提登记表.md")
sys.path.insert(0, os.path.join(ROOT, "models"))


def _posix(p):
    """Windows 路径 → WSL 路径(C:\\dir -> /mnt/c/dir)。"""
    if os.name != "nt":
        return p
    p = os.path.abspath(p)
    return "/mnt/" + p[0].lower() + p[2:].replace("\\", "/")


def generate():
    """跑 Lean 生成器。返回 (状态, 文本):状态 'ok' / 'skip' / 'fail'。"""
    if os.name == "nt" and not shutil.which("wsl"):
        return "skip", "没有 WSL(Lean 工具链装在 WSL 里,formal/README.md 第 8 节)"
    if os.name != "nt" and not shutil.which("bash"):
        return "skip", "没有 bash"
    script = ("source ~/.elan/env 2>/dev/null; cd '%s' || exit 1; command -v lake >/dev/null || exit 42; "
              "lake build premises >/tmp/premises_build.$$ 2>&1 || { grep -E '^error' /tmp/premises_build.$$ | head -20; "
              "rm -f /tmp/premises_build.$$; exit 43; }; rm -f /tmp/premises_build.$$; lake exe premises && echo '%s' && "
              "lake exe premises --cover && echo '%s' && lake exe premises --sound" % (_posix(FORMAL), SEP, SEP2))
    run = (["wsl", "-e", "bash", "-lc", script] if os.name == "nt" else ["bash", "-lc", script])
    r = subprocess.run(run, capture_output=True, encoding="utf-8", errors="replace")
    if r.returncode == 42:
        return "skip", "找不到 lake(Lean 4 工具链)"
    if r.returncode != 0:
        return "fail", "Lean 生成器失败(退出码 %d):\n%s%s" % (r.returncode, r.stdout[-3000:], r.stderr[-3000:])
    return "ok", r.stdout


def _norm(s):
    return s.replace("\r\n", "\n").rstrip("\n") + "\n"


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    write = "--write" in sys.argv[1:]
    st, out = generate()
    bad = 0
    if st == "fail":
        print("FAIL: " + out)
        return 1
    if st == "ok":
        if SEP not in out or SEP2 not in out:
            print("FAIL: lake exe premises --cover / --sound 没有输出")
            return 1
        reg_out, rest = out.split(SEP, 1)
        cov_out, snd_out = rest.split(SEP2, 1)
        for path, text, what in ((JSON_PATH, reg_out, "lake exe premises"), (COVER_PATH, cov_out, "lake exe premises --cover"),
                                 (SOUND_PATH, snd_out, "lake exe premises --sound")):
            new = _norm(text.lstrip("\r\n"))
            rel = os.path.relpath(path, ROOT).replace(os.sep, "/")
            if write:
                with open(path, "w", encoding="utf-8", newline="\n") as f:
                    f.write(new)
                print("写回 %s(%d 字节)" % (rel, len(new.encode("utf-8"))))
                continue
            try:
                old = _norm(open(path, encoding="utf-8").read())
            except OSError:
                old = ""
            if old != new:
                print("FAIL: %s 和 Lean 生成的不一样(手改过,或者改了 Premises.lean / PremiseCover.lean / PremiseSound.lean 没重新生成)。"
                      "重新生成:python scripts/check_premises.py --write" % rel)
                bad += 1
            else:
                print("%s == %s 的输出" % (rel, what))
    import premise_check
    if write:
        premise_check.reload_registry()
        doc = premise_check.render_doc()
        with open(DOC_PATH, "w", encoding="utf-8", newline="\n") as f:
            f.write(doc)
        print("写回 %s" % os.path.relpath(DOC_PATH, ROOT))
    probs = premise_check.self_check()
    for p in probs:
        print("  ★" + p)
    bad += len(probs)
    try:
        cur = _norm(open(DOC_PATH, encoding="utf-8").read())
    except OSError:
        cur = ""
    #   公开发行版(有 docs/NOT-IN-RELEASE.txt)不带这份生成的中文登记表文档:不在就不比,说明一句。内部仓库不受影响。
    if not cur and os.path.isfile(os.path.join(ROOT, "docs", "NOT-IN-RELEASE.txt")):
        print("note: the generated registry document is not part of this release; models/premises.json is checked above")
    elif cur != _norm(premise_check.render_doc()):
        print("FAIL: docs/定理前提登记表.md 不是从 models/premises.json 生成的那一份。重新生成:python scripts/check_premises.py --write")
        bad += 1
    r = subprocess.run([sys.executable, os.path.join(ROOT, "models", "test_premise_check.py")],
                       capture_output=True, encoding="utf-8", errors="replace")
    tail = (r.stdout + r.stderr).strip().splitlines()
    print("\n".join(tail[-6:]))
    if r.returncode != 0:
        bad += 1
    if bad:
        print("FAIL (%d)" % bad)
        return 1
    if st == "skip":
        print("SKIP: %s —— 结构检查都过了,但没有重新生成 JSON 比对" % out)
        return 2
    print("PASS")
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
