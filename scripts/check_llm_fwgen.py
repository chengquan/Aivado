#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_llm_fwgen.py —— 守卫:交付的 transformer 固件真是「模型描述 + DSE 映射」生成的,而且三处说法一致。

三处:固件规格(models/fw_specs/llm/*.json)、生成出来的 .c(sdk/baremetal/examples/acc_*.c)、
  部署清单(models/deploy/*.json 的 firmware_build / until / expect)。生成器是 models/gen_llm_firmware.py。

判据(都是静态的,不需要工具链,Windows 上也真跑;二进制的 md5 归 fw-md5 那一项):
  ① 入库的 .c == 生成器输出,逐字节。
  ② 确定性:两个独立进程(不同的 PYTHONHASHSEED)各生成一次,逐字节相同。
  ③ 覆盖:编这几份源文件的部署清单,每一份都是某个规格里的变体;规格里的每个变体都有清单(没有死条目)。
  ④ 清单的 firmware_build 以生成器给的那条命令开头(先生成,再用生成器按 DSE 映射推出来的宏编),逐字相同。
  ⑤ 描述与清单一致:串口结束行 == 清单 until;规格里的 golden == 清单 expect
     (Qwen / GPT-2:逐个 `gen id=N`,变体有自己的 golden 时用变体的;Gemma:判据那个提示的 token 串;
     DeiT / ViT:top-k 的 cls 顺序)。
     清单有 golden_check 段(MX 的 LLM,2026-12-15 起按 teacher-force 判,models/mx/mx_teacher_force.py)时改查:
     参考对得上家族、没有 expect(留着 runcap 就会逐个比 token)、规格 golden(MX 参考自己的 greedy 串)在 accepted 表里且每步差 0、
     token 个数 == ngen、表里每一条每步差都 ≤ δ(表里记的都该是判过的串)。
  ⑥ 变体的精度选择(weight_format)== scripts/check_recipe_vs_deploy.py 的 SPEC_EXTRA:同一个清单,
     固件这边和 bit 那边用同一份 DSE 输入,不然两边各按各的映射,板上烧的 bit 和固件对不上。
     钉住的硬件同理:清单登记在 check_recipe_vs_deploy 的 SPEC_FIXED 里时,变体的 fixed_hw 要和它相同;
     变体钉了硬件、清单又在 SPEC_ALIAS 里(bit 那边要比)时,SPEC_FIXED 里必须有它(2026-12-10 排序实验加)。

负对照(2026-12-09 实测):
  a. 往 sdk/baremetal/examples/acc_deit.c 加一行注释 -> ① FAIL(指名 acc_deit.c);撤销 -> PASS。
  b. 把 models/deploy/qwen05b_mx.json firmware_build 里的 -DMX512 改成 -DMXNV4 -> ④ FAIL 并把两条命令并排打出来。
  c. 把 models/fw_specs/llm/acc_gpt2.json 的 golden 第一个 id 407 改成 408 -> ⑤ FAIL(gpt2_small 两份清单)。
  d. 把 acc_qwen.json 里 qwen05b_mx_nv4 的 weight_format 改成 "mxint8" -> ⑥ FAIL;生成器给的宏变成 -DMX512,④ 也 FAIL;
     文件头列着各清单的宏,① 也 FAIL。
  e. 往 acc_qwen.json 的 variants 加一个没有清单的 "qwen05b_x" -> ③ FAIL(死条目),① 也 FAIL(文件头多一行)。
  ⚠ 做负对照时别用 `git checkout` 去恢复**还没提交**的清单:那会连带撤掉清单里没提交的改动(实际踩过一次)。

usage: python scripts/check_llm_fwgen.py
"""
import io
import json
import os
import re
import subprocess
import sys
import tempfile

for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "models"))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import gen_llm_firmware as G  # noqa: E402

BUILD = re.compile(r"build_qwen\.sh\s+([A-Za-z0-9_]+)")


def gen_to(spec_path, out, seed):
    env = dict(os.environ, PYTHONHASHSEED=str(seed), PYTHONIOENCODING="utf-8")
    r = subprocess.run([sys.executable, os.path.join(ROOT, "models", "gen_llm_firmware.py"), spec_path, "-o", out],
                       cwd=ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace", env=env)
    return r.returncode == 0 and os.path.exists(out), (r.stderr or r.stdout or "").strip()


TF_REF = {"gpt2_decoder": "gpt2", "gemma3_decoder": "gemma", "qwen2_decoder": "qwen_base"}


def teacher_force_findings(spec, var, man, gc):
    fam = spec["template"]
    f = []
    if gc.get("rule") != "teacher_force" or gc.get("ref") != TF_REF.get(fam):
        f.append("golden_check 的 rule / ref = %s / %s,这个家族要 teacher_force / %s" % (gc.get("rule"), gc.get("ref"), TF_REF.get(fam)))
    if "expect" in man:
        f.append("有 golden_check 还留着 expect:runcap.ps1 会照 expect 逐个比 token,teacher-force 就白加了")
    if fam == "gemma3_decoder":
        g = [q for q in spec["prompts"] if q.get("golden")][0]
        tag, ids = g["tag"], g["golden"]
    else:
        tag, ids = "main", (var.get("golden") or spec["golden"])["ids"]
    if len(ids) != gc.get("ngen"):
        f.append("规格 golden 有 %d 个 token,golden_check.ngen = %s" % (len(ids), gc.get("ngen")))
    acc = gc.get("accepted", [])
    if not any(e.get("prompt", "main") == tag and e["tokens"] == ids and not any(e["gaps"]) for e in acc):
        f.append("golden_check.accepted 里没有规格 golden 那一串(MX 参考自己的 greedy 串,每步差 0):[%s] %s" % (tag, ids))
    for e in acc:
        if len(e["tokens"]) != len(e["gaps"]) or max(e["gaps"] or [0]) > float(gc.get("delta", 0)):
            f.append("accepted 里 [%s] %s 的差 %s 和 δ = %s 不符(表里只该记判过的串)"
                     % (e.get("prompt", "main"), e["tokens"][:4], e["gaps"], gc.get("delta")))
    return f


def golden_findings(spec, name, var, man):
    fam = spec["template"]
    if man.get("golden_check"):
        return teacher_force_findings(spec, var, man, man["golden_check"])
    exp = [str(x).strip() for x in man.get("expect", [])]
    if fam in ("qwen2_decoder", "gpt2_decoder"):
        #   变体可以有自己的 golden(混合精度那几个:MX 的算术不同,golden 由 models/mx/mx_golden.py 算),没有就用规格的
        want = ["gen id=%d" % x for x in (var.get("golden") or spec["golden"])["ids"]]
        if exp != want:
            return ["expect %s ≠ 规格 golden %s" % (exp, want)]
    elif fam == "gemma3_decoder":
        g = [q for q in spec["prompts"] if q.get("golden")][0]
        s = " ".join(map(str, g["golden"]))
        if s not in exp:
            return ["expect 里没有判据提示「%s」的 golden 串 %s" % (g["tag"], s)]
    elif fam == "vit_encoder":
        got = [int(m.group(1)) for m in (re.match(r"cls=(\d+)\b", e) for e in exp) if m]
        if got[:len(var["golden_top"])] != var["golden_top"]:
            return ["expect 的 top 顺序 %s ≠ 规格 golden_top %s" % (got, var["golden_top"])]
    return []


def main():
    import check_recipe_vs_deploy as R
    bad = 0
    specs = [G.load_spec(p) for p in G.all_specs()]
    if not specs:
        print("★FAIL models/fw_specs/llm/ 里一份规格都没有")
        return 1
    manifests = {}
    for p in sorted(os.listdir(os.path.join(ROOT, "models", "deploy"))):
        if p.endswith(".json"):
            manifests[p[:-5]] = json.load(io.open(os.path.join(ROOT, "models", "deploy", p), encoding="utf-8-sig"))
    sources = {s["source"]: s for s in specs}
    tmp = tempfile.mkdtemp(prefix="llmfwgen_")
    n_var = 0
    for spec in specs:
        sp = os.path.join(ROOT, spec["_path"])
        src_rel = "sdk/baremetal/examples/%s.c" % spec["source"]
        # ①②
        a, b = os.path.join(tmp, "a.c"), os.path.join(tmp, "b.c")
        ok_a, msg_a = gen_to(sp, a, 1)
        ok_b, msg_b = gen_to(sp, b, 2)
        if not (ok_a and ok_b):
            bad += 1
            print("★FAIL %s 生成器报错:%s" % (spec["_path"], (msg_a or msg_b).splitlines()[-1][:160]))
            continue
        A, B = open(a, "rb").read(), open(b, "rb").read()
        if A != B:
            bad += 1
            print("★FAIL ② %s 两次生成不同(%d / %d 字节)—— 生成器里有不确定的迭代顺序" % (spec["_path"], len(A), len(B)))
        cur = open(os.path.join(ROOT, src_rel), "rb").read() if os.path.exists(os.path.join(ROOT, src_rel)) else None
        if cur != A:
            bad += 1
            print("★FAIL ① %s ≠ 生成器输出 —— 手改了生成的 .c 就把改动挪进 models/templates/llm/%s.c.tmpl;"
                  "改了模板 / 规格 / DSE 映射就重新生成:python models/gen_llm_firmware.py %s"
                  % (src_rel, spec["template"], spec["_path"]))
        else:
            print("OK    ① ② %s == 生成器输出(两次独立生成逐字节相同,%s 字节)" % (src_rel, format(len(A), ",")))
        # ③..⑥
        res = G.resolve(spec)
        for name, var, mp, defs in res:
            n_var += 1
            man = manifests.get(name)
            if man is None:
                bad += 1
                print("★FAIL ③ %s 的变体 %s 没有部署清单 models/deploy/%s.json(死条目)" % (spec["_path"], name, name))
                continue
            fb = man.get("firmware_build", "")
            want = G.build_cmd(spec, name, var, defs)
            f = []
            if not (fb == want or fb.startswith(want + " ")):
                f.append("④ firmware_build 不是生成器给的那条命令\n        清单  : %s\n        生成器: %s" % (fb[:len(want) + 20], want))
            if man.get("until") != "%s done" % spec["done_tag"]:
                f.append("⑤ until=%r,固件的结束行是 '==== %s done ===='" % (man.get("until"), spec["done_tag"]))
            f += ["⑤ " + x for x in golden_findings(spec, name, var, man)]
            wf_r = R.SPEC_EXTRA.get(name, {}).get("weight_format")
            if wf_r != var.get("weight_format"):
                f.append("⑥ weight_format:规格 %r / check_recipe_vs_deploy.SPEC_EXTRA %r" % (var.get("weight_format"), wf_r))
            fx_r = R.SPEC_FIXED.get(name)
            if (name in R.SPEC_FIXED or (var.get("fixed_hw") and name in R.SPEC_ALIAS)) and fx_r != var.get("fixed_hw"):
                f.append("⑥ fixed_hw:规格 %r / check_recipe_vs_deploy.SPEC_FIXED %r" % (var.get("fixed_hw"), fx_r))
            if f:
                bad += len(f)
                for x in f:
                    print("★FAIL %s (%s): %s" % (name, spec["_path"], x))
            else:
                print("OK    ③-⑥ %-18s -> build/%s.bin  %s" % (name, var.get("bin", spec["source"]), " ".join(defs)))
    # ③ 反向:编这几份源文件的清单都得在规格里
    covered = {n for s in specs for n in s["variants"]}
    for name, man in manifests.items():
        m = BUILD.search(man.get("firmware_build") or "")
        if m and m.group(1) in sources and name not in covered:
            bad += 1
            print("★FAIL ③ models/deploy/%s.json 编 %s.c,却不是 %s 里的变体 —— 它的宏没经过 DSE 映射"
                  % (name, m.group(1), sources[m.group(1)]["_path"]))
    for f in os.listdir(tmp):
        os.remove(os.path.join(tmp, f))
    os.rmdir(tmp)
    if bad:
        print("FAIL: %d finding(s)" % bad)
        return 1
    print("PASS(%d 份规格 / %d 个清单变体)" % (len(specs), n_var))
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
