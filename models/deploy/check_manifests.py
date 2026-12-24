#!/usr/bin/env python3
# check_manifests.py -- validate every deploy manifest's file references resolve in this repo.
#   Catches the class of bug that hid in the old per-model runcap scripts for months: a default
#   -Weights path (deit_tiny_hw.bin) that no longer existed, silently relying on every caller to
#   override it. Run from anywhere:  python models/deploy/check_manifests.py
#   Exit 0 = all good; 1 = something missing. Weight blobs are large/gitignored -> reported as
#   "(untracked blob, expected locally)" rather than a hard failure when the manifest marks them
#   skippable (they live in DDR across runs anyway).
#   另有两条:
#     (1) 清单记了 firmware_md5 的,build/ 里那个 .bin 必须就是它:取逐算子计数时编的
#         -DPROF 版固件会覆盖 build/ 里的交付件,「按清单 deploy」就会把带 PROF 的固件烧上板。
#         md5 不符只告警不判失败(build/ 是产物目录,重编一下就好),但必须**说出来**,不能静默。
#     (2) bit_program(烧 bit 的命令)里引用的脚本必须存在 —— CNN 的 prog_*.tcl 里
#         有的是 xsct 脚本、有的是 Vivado 脚本,所以清单写死确切命令。
import hashlib, json, os, re, subprocess, sys
try:   # Windows 控制台默认 cp1252 / 936,打印中文或 ★ 会抛 UnicodeEncodeError
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
#   git 跟踪的文件集(判定"该有却不见了" vs "本来就是产物")
try:
    TRACKED = set(subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True,
                                 text=True).stdout.split("\n"))
except Exception:
    TRACKED = set()
bad = warn = 0
MANIFESTS = sorted(f for f in os.listdir(HERE) if f.endswith(".json"))
NETS = set()          # m["name"] 去重 = 不同模型数(vgg16 与 vgg16_t32 是同一模型的两档)
SELFTESTS = []        # kind=op-selftest 的清单(算子自测,不是模型)
NOT_ON_BOARD = set()  # verified 以「还没上板 / not yet on board」开头的模型(只有仿真),不算进「上板模型数」
OWN = []              # git 没跟踪的清单 = 用户自己加的(python aivado.py new 写在这个目录里):照样检查,但不算进仓库的两个数,
                      #   不然用户加一个模型,scripts/check_claimed_numbers.py 就说文档里的「N 个模型 / N 个部署清单」不对
for fn in MANIFESTS:
    # utf-8-sig, not utf-8: a BOM (PowerShell's `Set-Content -Encoding utf8` adds one) used to abort
    # the whole run mid-way, so the manifests sorted after it were never checked at all.
    m = json.load(open(os.path.join(HERE, fn), encoding="utf-8-sig"))
    problems, notes = [], []
    #   判定看「git 有没有跟踪这个路径」。理由:.bit / 权重 blob / 固件 .bin
    #     按仓库政策就【不入库】(REPRODUCE.md 写着"No .bit, firmware .bin or weight blob is
    #     committed"),若把 bit 当成必须存在 -> 一个干净 clone 必然 FAIL,
    #     等于训练所有人忽略这个检查。所以:仓库里该有的(被 git 跟踪)缺了 = 真问题;
    #     产物缺了 = 提示,并把【生成它的命令】一起打出来。
    for key, recipe_key in (("bit", "bit_build"), ("prog", "firmware_build")):
        p = m.get(key)
        if p and not os.path.exists(os.path.join(ROOT, p)):
            if p in TRACKED:
                problems.append(f"{key}={p}(仓库里应该有它,却不见了)")
            else:
                r = str(m.get(recipe_key, "")).split("   ")[0].strip()
                notes.append(f"{key}={p}" + (f"  -> 生成:{r}" if r else ""))
    #   固件 md5:清单记了就必须对得上(只告警,不判 FAIL)
    fmd5 = m.get("firmware_md5")
    prog = m.get("prog")
    if fmd5 and prog:
        fp = os.path.join(ROOT, prog)
        if os.path.exists(fp):
            got = hashlib.md5(open(fp, "rb").read()).hexdigest()
            if got != fmd5:
                notes.append(f"firmware_md5 对不上:清单={fmd5[:8]} 盘上={got[:8]}"
                             f"(重编:见 firmware_build)")
    #   bit md5:清单记了(纯 PS 平台的 CNN 那几份)就必须对得上 —— 同一个文件名的 bit 重建一次就换了,
    #     烧的不是板验过的那颗时要说出来。和固件一样只告警:bit 是本地产物,重建 / 换回即可。
    bmd5, bit = m.get("bit_md5"), m.get("bit")
    if bmd5 and bit and os.path.exists(os.path.join(ROOT, bit)):
        got = hashlib.md5(open(os.path.join(ROOT, bit), "rb").read()).hexdigest()
        if got != bmd5:
            notes.append(f"bit_md5 对不上:清单={bmd5[:8]} 盘上={got[:8]}(盘上这颗不是板验过的那颗;重建见 bit_build)")
    #   bit_program 里引用的仓库内脚本必须存在
    bp = m.get("bit_program") or ""
    for ref in re.findall(r"(?:fpga|models|sdk|scripts)/[^\s'\")]+\.(?:tcl|sh|py)", bp):
        if not os.path.exists(os.path.join(ROOT, ref)):
            problems.append(f"bit_program 引用不存在的脚本: {ref}")
    for L in m.get("loads", []):
        if not os.path.exists(os.path.join(ROOT, L["file"])):
            if L["file"] in TRACKED:
                problems.append(f"{L['tag']}={L['file']}(仓库里应该有它,却不见了)")
            else:
                r = str(m.get("blob_build", "")).split("   ")[0].strip()
                notes.append(f"{L['tag']}={L['file']}" + (f"  -> 生成:{r}" if r else ""))
    status = "FAIL" if problems else ("ok  " if not notes else "ok* ")
    bad += bool(problems); warn += bool(notes and not problems)
    #   算子自测清单(kind=op-selftest,如 mx_selftest)不是模型,不进「部署清单 / 不同模型」两个数
    #     —— 文档里「8 个模型上板」「9 个部署清单」说的都是模型。它照样做上面全部文件检查。
    if m.get("kind") == "op-selftest":
        SELFTESTS.append(fn[:-5])
    elif TRACKED and ("models/deploy/" + fn) not in TRACKED:
        OWN.append(fn[:-5])
    elif str(m.get("verified", "")).lstrip().lower().startswith(("还没上板", "not yet on board")):
        #   2026-12-09 加:TinyStories 搬到纯 PS 后只有仿真证据。文档里「N 个模型上板」说的是上过板的,
        #     只有仿真的模型单独列出来,等它真上板、清单的 verified 改掉以后自动算进去。
        NOT_ON_BOARD.add(str(m["name"]).split("-")[0])
    else:
        NETS.add(str(m["name"]).split("-")[0])
    print(f"[{status}] {fn[:-5]:14s} {m['name']}")
    for p in problems:
        print(f"         MISSING (required): {p}")
    for n in notes:
        print(f"         absent locally (build artifact / gitignored blob): {n}")
#   不用 `len(os.listdir(HERE))-1`:目录里一旦多出 `__pycache__`
#     之类的东西,那个数就错;而它是文档里「9 个部署清单」的真相源。只数 .json。
#   多打一个「不同模型」数:文档里「8 个模型」说的是这个(vgg16 与 vgg16_t32 是
#     同一个模型的两档),两个数都被 scripts/check_claimed_numbers.py 盯着。
print(f"\n{len(MANIFESTS) - len(SELFTESTS) - len(OWN)} manifests / {len(NETS)} distinct models: {bad} broken, {warn} with only local-artifact gaps"
      + (f"  (+{len(SELFTESTS)} operator self-test: {', '.join(SELFTESTS)})" if SELFTESTS else "")
      + (f"  (+{len(NOT_ON_BOARD - NETS)} model(s) not yet on board: {', '.join(sorted(NOT_ON_BOARD - NETS))})"
         if NOT_ON_BOARD - NETS else "")
      + (f"  (+{len(OWN)} of your own, not tracked by git: {', '.join(OWN)})" if OWN else ""))
sys.exit(1 if bad else 0)
