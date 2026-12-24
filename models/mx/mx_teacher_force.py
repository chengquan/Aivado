#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""mx_teacher_force.py —— MX 交付版 LLM 的板上判据:teacher-force(2026-12-15 owner 定,改进清单第 89 条)。

判据(清单的 golden_check 段,rule = "teacher_force"):
  板上第 k 步生成的 token 记作 b_k。把「提示 + 板上自己生成的 b_0 .. b_(k-1)」喂给 MX 参考
  (models/mx/mx_golden.py:MX 投影和硬件逐位相同,其余 FP32,参数先舍入到 FP16),
  参考这一步的 logits 里 top-1 的值减去 b_k 的值,每一步都要 ≤ δ(golden_check.delta,0.5 logit)。
  b_k 就是参考的 top-1 时差为 0。token 个数也要对(生成满 ngen 个,或者停在 EOS 上)。

为什么不再逐个比 token(2026-12-15 的证据,formal/board/data-2026-12-15/gpt2_mx_dump/summary.txt):
  MX 参考只有 MX 投影是逐位的,FP16 加法(偏置、残差、部分和)、LayerNorm、GELU 查表、lm_head 的输出舍入都不舍入。
  板上 FP16 加法器截断(round-toward-zero 对上 87.5%,round-to-nearest-even 只有 73%;和 formal 里 FpSum.lean
  的 trunc14 一致)。导出固件量到:GPT-2 第一步板上 logits 和 MX 参考最大差 0.35、平均 0.057;
  参考 top-1 与 top-2 只差 0.129 的那一步(第 1 步,284 / 262),板上两个 logit 正好相等,argmax 取了小的下标 262。
  不是功能错误,但逐个比 token 就判不过。δ = 0.5 比量到的 0.35 留了余量;板上 20 步的最大差是 0.129。

用法(仓库根目录;Windows 或 WSL 都行):
  python models/mx/mx_teacher_force.py <清单名或路径> <板上日志>            # aivado deploy 跑完自动调它
  python models/mx/mx_teacher_force.py <清单名或路径> --tokens 407,262,...  # 直接给 token(单提示的模型)
  选项:--ref           不查表,一定跑参考(查表见下)
        --model <目录>  参考用的 HF 目录(缺省:$AIVADO_MODELS/<子目录>,再找仓库的 models/<子目录>)
        --no-wsl        这台机器缺 transformers 时不转去 WSL 跑
        --emit          把每个提示的结果按清单 accepted 的格式打出来(记新的已判 token 串用)
查表:清单 golden_check.accepted 记着已经用参考判过的 token 串和每步的差(MX 参考自己的 greedy 串差全是 0,
  板上跑出来过的串是这个脚本 --ref 算的)。板上的串在表里就直接用表里的差,不用 torch;
  不在表里才跑参考 —— 本机没有 transformers 时转去 WSL(仓库文档里 mx_golden.py 一直在 WSL 跑)。
退出码:0 过;5 不过(某一步差 > δ,或 token 个数不对);7 没判(要跑参考,但这台机器跑不了:缺 torch / transformers / 模型目录)。
"""
import io
import json
import os
import re
import shutil
import subprocess
import sys

for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
SPEC = {"gpt2": "acc_gpt2.json", "gemma": "acc_gemma.json", "qwen_base": "acc_qwen.json"}
SUBDIR = {"gpt2": "gpt2", "gemma": "gemma", "qwen_base": "Qwen2.5-0.5B"}


def load_manifest(arg):
    p = arg if os.path.exists(arg) else os.path.join(ROOT, "models", "deploy", arg + ".json")
    m = json.load(io.open(p, encoding="utf-8-sig"))
    gc = m.get("golden_check")
    if not gc or gc.get("rule") != "teacher_force":
        sys.exit("%s 没有 rule = teacher_force 的 golden_check 段" % p)
    if gc.get("ref") not in SPEC:
        sys.exit("golden_check.ref = %r,只认 %s" % (gc.get("ref"), "/".join(SPEC)))
    return m, gc


def prompts(gc):
    """[(提示的标签, 提示的 token)]。Gemma 固件跑规格里的三个提示,其余单提示(标签 main)。"""
    sp = json.load(io.open(os.path.join(ROOT, "models", "fw_specs", "llm", SPEC[gc["ref"]]), encoding="utf-8"))
    if gc["ref"] == "gemma":
        return [(q["tag"], q["ids"]) for q in sp["prompts"]]
    return [("main", sp[gc.get("prompt", "prompt_ids")])]


def parse_log(text, ref):
    """板上日志 -> {标签: [token]}。GPT-2 / Qwen 一行一个 `gen id=N`;Gemma 一个提示一行 `[标签] greedy: (TTFT=..) id id ..`。"""
    text = text.replace("\r", "")
    if ref == "gemma":
        out = {}
        for m in re.finditer(r"(?m)^\[(\w+)\] greedy:\s*(?:\(TTFT=\d+ms\)\s*)?([0-9 ]*)", text):
            out[m.group(1)] = [int(t) for t in m.group(2).split()]
        return out
    return {"main": [int(t) for t in re.findall(r"(?m)^gen id=(\d+)", text)]}


def count_ok(toks, gc):
    eos = gc.get("eos", [])
    return len(toks) == gc["ngen"] or (0 < len(toks) < gc["ngen"] and toks[-1] in eos)


def model_dir(gc, opt):
    if opt:
        return opt
    for base in (os.environ.get("AIVADO_MODELS"), os.path.join(ROOT, "models")):
        if base and os.path.isdir(os.path.join(base, SUBDIR[gc["ref"]])):
            return os.path.join(base, SUBDIR[gc["ref"]])
    return None


def ref_rows(gc, plist, board, mdir):
    """在本进程里跑参考:{标签: [(参考 top-1, 板上 token, 差)]}。缺 torch / transformers 时抛 ImportError。"""
    import torch                                    # noqa: F401
    import transformers                             # noqa: F401
    sys.path.insert(0, HERE)
    import mx_golden as G
    os.chdir(ROOT)                                  # mx_golden 按仓库根目录找 models/nets/*.json
    load = {"gpt2": G.load_gpt2, "gemma": G.load_gemma, "qwen_base": G.load_qwen_base}[gc["ref"]]
    m = load(mdir, False)
    out = {}
    for tag, ids in plist:
        ctx, rows = list(ids), []
        for t in board.get(tag, []):
            lg = m(torch.tensor([ctx])).logits[0, -1].float()
            top = int(torch.argmax(lg))
            rows.append((top, t, float(lg[top] - lg[t])))
            ctx.append(t)
        out[tag] = rows
    return out


def wsl_path(p):
    p = os.path.abspath(p)
    return "/mnt/%s%s" % (p[0].lower(), p[2:].replace("\\", "/"))


def ref_rows_wsl(manifest_arg, board, mdir):
    """本机缺 transformers(Windows 上常见)时转去 WSL 跑同一个脚本,结果从 TF_ROWS= 那一行带回来。"""
    tok = json.dumps(board, separators=(",", ":"))
    cmd = "cd '%s' && python3 models/mx/mx_teacher_force.py '%s' --tokens-json '%s' --ref --no-wsl --rows" % (
        wsl_path(ROOT), wsl_path(manifest_arg) if os.path.exists(manifest_arg) else manifest_arg, tok)
    if mdir:
        cmd += " --model '%s'" % (wsl_path(mdir) if re.match(r"^[A-Za-z]:", mdir) else mdir)
    elif os.environ.get("AIVADO_MODELS"):
        cmd = "AIVADO_MODELS='%s' " % wsl_path(os.environ["AIVADO_MODELS"]) + cmd
    r = subprocess.run(["wsl", "-e", "bash", "-c", cmd], capture_output=True, text=True, encoding="utf-8", errors="replace")
    m = re.search(r"(?m)^TF_ROWS=(.*)$", r.stdout)
    if not m:
        tail = (r.stdout + r.stderr).strip().splitlines()[-3:]
        return None, " / ".join(tail)
    return {k: [tuple(x) for x in v] for k, v in json.loads(m.group(1)).items()}, ""


def main():
    a = sys.argv[1:]
    flag = lambda f: f in a                                         # noqa: E731
    def val(f):
        return a[a.index(f) + 1] if f in a and a.index(f) + 1 < len(a) else None
    pos = [x for i, x in enumerate(a) if not x.startswith("--") and (i == 0 or a[i - 1] not in ("--tokens", "--tokens-json", "--model"))]
    if not pos:
        print(__doc__)
        return 2
    man, gc = load_manifest(pos[0])
    plist = prompts(gc)
    if val("--tokens-json"):
        board = {k: [int(t) for t in v] for k, v in json.loads(val("--tokens-json")).items()}
    elif val("--tokens"):
        board = {plist[0][0]: [int(t) for t in val("--tokens").split(",") if t.strip()]}
    elif len(pos) > 1:
        board = parse_log(io.open(pos[1], encoding="utf-8", errors="replace").read(), gc["ref"])
    else:
        print("要给板上日志或 --tokens")
        return 2
    delta = float(gc["delta"])
    mdir = model_dir(gc, val("--model"))

    if flag("--rows"):                                              # WSL 子进程:只算参考,结果打一行 JSON
        print("TF_ROWS=" + json.dumps(ref_rows(gc, plist, board, mdir)))
        return 0

    print("[teacher-force] %s:参考 mx_golden.py %s,δ = %s logit,每个提示 %d 个 token"
          % (man.get("name", pos[0]), gc["ref"], gc["delta"], gc["ngen"]))
    bad = []
    for tag, _ in plist:
        toks = board.get(tag)
        if toks is None or not count_ok(toks, gc):
            bad.append("%s:板上 %s 个 token(要 %d 个,或停在 EOS %s 上)"
                       % (tag, "没有" if toks is None else len(toks), gc["ngen"], gc.get("eos", [])))
    if bad:
        for b in bad:
            print("[verdict] FAIL " + b)
        return 5

    rows, where = {}, {}
    if not flag("--ref"):
        for tag, _ in plist:
            for e in gc.get("accepted", []):
                if e.get("prompt", "main") == tag and e["tokens"] == board[tag]:
                    rows[tag] = [(None, t, g) for t, g in zip(e["tokens"], e["gaps"])]
                    where[tag] = "表(%s)" % e.get("source", "")
                    break
    todo = [tag for tag, _ in plist if tag not in rows]
    if todo:
        if mdir is None or not os.path.isdir(mdir):
            print("[verdict] NOT JUDGED:板上的串不在 golden_check.accepted 里,要跑参考,但找不到 HF 目录"
                  "(--model <目录>,或设 AIVADO_MODELS,下面要有 %s/)" % SUBDIR[gc["ref"]])
            return 7
        try:
            got = ref_rows(gc, plist, board, mdir)
        except ImportError as e:
            if flag("--no-wsl") or os.name != "nt" or not shutil.which("wsl"):
                print("[verdict] NOT JUDGED:跑参考要 torch + transformers(%s)" % e)
                return 7
            print("[teacher-force] 本机没有 %s,转去 WSL 跑参考 ..." % getattr(e, "name", e), flush=True)
            got, why = ref_rows_wsl(pos[0], board, mdir)
            if got is None:
                print("[verdict] NOT JUDGED:WSL 里跑参考失败:%s" % why)
                return 7
        for tag in todo:
            rows[tag], where[tag] = got[tag], "参考(本次现算)"

    worst = 0.0
    for tag, _ in plist:
        r = rows[tag]
        gaps = [g for _, _, g in r]
        worst = max([worst] + gaps)
        over = [i for i, g in enumerate(gaps) if g > delta]
        print("  [%s] 来源 %s;板上 %s" % (tag, where[tag], ",".join(str(t) for _, t, _ in r)))
        print("  [%s] 每步差 %s" % (tag, " ".join("%.3f" % g for g in gaps)))
        print("  [%s] 不是参考 top-1 的步:%s;差 > δ 的步:%s"
              % (tag, [i for i, g in enumerate(gaps) if g > 0] or "无", over or "无"))
        if over:
            bad.append(tag)
        if flag("--emit"):
            print("  accepted: " + json.dumps({"prompt": tag, "tokens": [t for _, t, _ in r],
                                               "gaps": [round(g, 4) for g in gaps]}, ensure_ascii=False))
    if bad:
        print("[verdict] FAIL teacher-force:%s 有一步差 > δ = %s(最大 %.3f)" % ("、".join(bad), gc["delta"], worst))
        return 5
    print("[verdict] PASS teacher-force:每步差 ≤ δ = %s(最大 %.3f)" % (gc["delta"], worst))
    return 0


if __name__ == "__main__":
    sys.exit(main())
