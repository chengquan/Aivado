#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_firmware_md5.py —— 守卫:每个部署清单记的 firmware_md5,都要能用清单**自己记的那条
构建命令**重新编出来。

为什么有这个:「clone → 上板复现」这条链上的固件一环。清单里既有 `firmware_build`(怎么编)
  又有 `firmware_md5`(编出来该是什么),本脚本把两者对上 —— 换工具链、改链接脚本、动共享驱动头,
  都可能让交付固件对不上,而板级 golden 要真板子、跑不了 CI。例:改一个链接脚本时,只有用到它的
  固件 md5 该变,其余必须一个字节不动(踩坑总账 §9.28/§9.32)。

判据:解析清单里 `firmware_build` 那条命令里的 `build_qwen.sh <名字> '<defs>'`,
  **照它跑**,再 md5 比对 `sdk/baremetal/build/<名字>.bin`。
  也认 `bash sdk/baremetal/<脚本>.sh <单词参数...>`(算子自测固件,如 mx_selftest.json),
  比对清单 `prog` 指的 .bin。负对照:把 mx_selftest 的 md5 改一位 -> FAIL 并排打出两个值;改回 -> PASS。
  - 命令**从清单里解析**,不在本脚本里抄第二份 —— 抄一份就会与清单分家
    (check_load_addrs.py 解析 build_qwen.sh 自己的 `case` 是同一条道理)。
  - 「编得出来」不是判据,「md5 相等」才是。编译通过但 md5 不同,恰恰是最危险的情形。

rc=2 = SKIP:这台机器上没有 RISC-V 裸机工具链(build_qwen.sh 自己会说),或者 shell 里
  看不见它。**SKIP 不等于 PASS**,check_all.py 会把它从计数里剔出去。
  真跑(不是 SKIP)的方式:在 WSL 里 `python3 scripts/check_firmware_md5.py`,应 **9/9 全部重现**(0 个跳过)。
    在 Windows shell 里这一项总是 SKIP,所以 check_all 的通过数**不包含它** —— 换过工具链/链接脚本/共享驱动头之后,要自己去 WSL 里跑一遍(下面 SKIP 的输出会把命令直接给你)。
  ⚠ 用户硬性规定:固件**必须在 WSL 里**用 build_qwen.sh 编(原生 Windows gcc 会 miscompile)。
    所以在 Windows 上从 Git Bash 跑本检查会如实 SKIP;要真跑,在 WSL 里跑。
    本脚本**不**自作聪明地跨 WSL 调用:那样会把"在哪编的"这件事藏起来,而它正是 md5 的前提。

负对照:
  ① 把 `models/deploy/resnet20.json` 的 defs 去掉 `-DGAP_HW_POOL` -> 重编出 `6dd8f3dd…`
     ≠ 清单记的 `2b65b369…` -> FAIL 并把两个值并排打出来;改回 -> PASS。
  ② 把 `gpt2_small.json` 散文里那个旧 md5(`e48dd474`)放回去 ->
     判据② FAIL 并指名该字段(**这条不需要工具链**,所以在 Windows 上也能跑)。
  ⚠ 判据② 要求"前面紧跟 `md5` 这个词",不能只认"8~32 位十六进制":`vgg16_t32.json` 里的
    `80FFFFF0` 是**栈顶地址**、`vit_small.json` 里的 `294e9828` 是权重 blob 的 **sum32**,
    都不是 md5 却长得一样。**"长得像"不是判据,"说了是"才是。**

  ③ 把某个清单的 `firmware_md5` 整个删掉 -> FAIL 并指名「有 firmware_build 却没有 firmware_md5 —— 本检查查不到它」。
     缺字段的清单若被静默跳过,它照 deploy 照样能烧上板,却没有任何东西验过那个固件对不对。

实测:工作树与干净 clone 上都 **9/9 逐字节重现**(含用 link_lowstack.ld 的 vgg16 两个)。

usage:
  python scripts/check_firmware_md5.py           # 全查(在 WSL 里跑才有意义)
  python scripts/check_firmware_md5.py --list    # 只列出解析出来的构建命令
  python scripts/check_firmware_md5.py -k vgg    # 只查名字里含关键字的清单
"""
import glob
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys

#   Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.join(ROOT, "sdk", "baremetal", "build")
#   重编到这个临时目录里去比 md5,**不动** build/ 里 deploy 要读的那些 .bin:一条自检命令不该改写别人要用的产物
#   (比如 build/ 里一份带 -DPROF 的临时固件)。目录在 build/ 下面(被 .gitignore 管着),用相对路径传给构建脚本,
#   Git Bash 和 WSL 的 bash 都认;build_qwen.sh 的第 4 个参数 / build_mx_selftest.sh 的第 2 个参数就是产物目录。
SCRATCH_REL = "sdk/baremetal/build/.md5check"
SCRATCH = os.path.join(ROOT, *SCRATCH_REL.split("/"))

#   从 firmware_build 里抠出 `build_qwen.sh <名字> ['<defs>']`。
#   清单里那串后面常跟着散文说明(「(MUST build in WSL)」之类),所以只认这一段,不整行照跑。
#   defs 之后可以再跟一个产物名(build_qwen.sh 的第三个参数,`aivado new` 写的清单用它:
#     同一份 acc_qwen.c 编成 build/acc_qwen_<名字>.bin)。
CMD = re.compile(r"build_qwen\.sh\s+([A-Za-z0-9_]+)\s*(?:'([^']*)')?(?:[ \t]+([A-Za-z0-9_]+)(?!\S))?")
#   算子自测固件(如 mx_selftest.json)不走 build_qwen.sh,而是 sdk/baremetal/ 下自己的构建脚本,
#     参数都是简单单词(`bash sdk/baremetal/build_mx_selftest.sh BOARD`)。认这种写法,照跑,
#     比对清单 `prog` 指的那个 .bin。命令一律从清单解析,不在这里抄第二份。
CMD_SH = re.compile(r"bash\s+(sdk/baremetal/[A-Za-z0-9_]+\.sh)((?:\s+[A-Za-z0-9_]+)*)")
#   transformer 固件的命令前面先跑生成器(`python3 models/gen_llm_firmware.py <规格> && bash … build_qwen.sh …`):
#     交付的 acc_qwen / acc_gpt2 / acc_gemma / acc_deit.c 是它从「模型描述 + DSE 映射」生成的。见判据③。
GEN = re.compile(r"(models/gen_llm_firmware\.py)\s+(models/fw_specs/llm/[A-Za-z0-9_]+\.json)")

#   判据②(静态,不需要工具链):清单的散文里凡是顺手写了 md5,都必须与权威字段
#   `firmware_md5` 一致。同一个事实在同一个文件里写两遍,迟早会分家:散文里的旧 md5 会让照着核对的人
#   误判「固件坏了」(实例见踩坑总账 §9.28、§9.31)。
#   ⚠ 只查清单;`docs/firmware-codegen.md` 里的旧 md5 是**历史记录**,写下时是对的,
#     按仓库政策不得用现值覆盖历史。
#   ⚠ 判据必须**认 md5 字样**,不能只认"一串十六进制":清单里的栈顶地址(如 `80FFFFF0`)和
#     权重 blob 的 sum32 校验和长得一模一样,却都不是 md5。所以要求前面紧跟着 `md5` 这个词。
MD5_MENTION = re.compile(r"(?i)md5[^0-9a-f\n]{0,4}([0-9a-f]{8,32})(?![0-9a-f])")
#   这些字段是给人读的散文,可能夹带 md5;逐个扫。
PROSE_FIELDS = ("firmware_build", "firmware_md5_note", "notes", "note", "verified")


UNCHECKED = []   # 有 firmware_build 但没 firmware_md5 的清单 —— 会被跳过,所以必须说出来


def manifests(keyword=None):
    out = []
    for p in sorted(glob.glob(os.path.join(ROOT, "models", "deploy", "*.json"))):
        d = json.load(io.open(p, encoding="utf-8-sig"))   # utf-8-sig:与 check_manifests.py 一样容忍 BOM
        #   只有两样都齐才查。但"齐不齐"这件事本身要报出来 ——
        #     一个清单写了怎么编、却没记该编出什么,是**静默无人看管**:
        #     它照 deploy 能烧上板,而没有任何东西验过那个固件是不是对的。
        if d.get("firmware_build") and not d.get("firmware_md5"):
            UNCHECKED.append(os.path.relpath(p, ROOT).replace(os.sep, "/"))
        if not (d.get("firmware_build") and d.get("firmware_md5")):
            continue
        rel = os.path.relpath(p, ROOT).replace(os.sep, "/")
        if keyword and keyword not in rel:
            continue
        m = CMD.search(d["firmware_build"])
        if m:
            name, defs = m.group(1), m.group(2) or ""
            outn = m.group(3) if m.group(2) is not None else None    # 产物名只认跟在带引号的 defs 后面的
            #   四个参数都显式给:源文件名、defs(空串 = 脚本自己的默认)、产物名、产物目录(临时目录)
            cmd = ["bash", "sdk/baremetal/build_qwen.sh", name, defs, outn or name, SCRATCH_REL]
            name = outn or name
            blob = os.path.join(SCRATCH, name + ".bin")
        else:
            s = CMD_SH.search(d["firmware_build"])
            if s and d.get("prog"):
                name, defs = os.path.basename(d["prog"])[:-4], s.group(2).strip()
                #   这类脚本的约定:第 1 个参数是模式(BOARD / SIM),第 2 个是产物目录的上一级;产物在 <目录>/<prog 相对 build/ 的路径>
                cmd = ["bash", s.group(1)] + (defs.split() or ["BOARD"])[:1] + [SCRATCH_REL]
                blob = os.path.join(SCRATCH, os.path.relpath(os.path.join(ROOT, d["prog"]), BUILD))
            else:
                name = defs = cmd = blob = None
        out.append((rel, name, defs or "", d["firmware_md5"], cmd, blob))
    return out


def stale_md5_mentions(d):
    """判据②:散文字段里凡是写着「md5 <十六进制>」,那串都必须是 firmware_md5 的前缀。"""
    want = (d.get("firmware_md5") or "").lower()
    out = []
    for f in PROSE_FIELDS:
        v = d.get(f)
        if not isinstance(v, str):
            continue
        for h in MD5_MENTION.findall(v):
            hl = h.lower()
            if not want.startswith(hl):
                out.append((f, h))
    return out


def md5(path):
    h = hashlib.md5()
    with open(path, "rb") as f:
        for blk in iter(lambda: f.read(1 << 20), b""):
            h.update(blk)
    return h.hexdigest()


def main():
    kw = None
    if "-k" in sys.argv:
        kw = sys.argv[sys.argv.index("-k") + 1]
    rows = manifests(kw)
    print("deploy manifests with a firmware build recipe: %d" % len(rows))
    for u in UNCHECKED:
        print("  ★%s 有 firmware_build 却没有 firmware_md5 —— 本检查查不到它" % u)
        print("     (它照 deploy 能烧上板,而没有任何东西验过那个固件对不对。补上 md5。)")

    if "--list" in sys.argv:
        for rel, name, defs, want, cmd, blob in rows:
            print("  . %-24s %-28s md5=%s  cmd=%s"
                  % (rel, name or "★解析不出名字", want, " ".join(cmd) if cmd else "-"))
        return 0

    bad, done = 0, 0
    print("  (重编到 %s/ 里比 md5,不动 sdk/baremetal/build/ 里 deploy 要读的固件)" % SCRATCH_REL)

    #   ---- 判据②:静态,先跑(不依赖工具链)----
    for rel, name, defs, want, cmd, blob in rows:
        d = json.load(io.open(os.path.join(ROOT, rel), encoding="utf-8-sig"))
        for field, h in stale_md5_mentions(d):
            bad += 1
            print("  ★FAIL %-24s %s 里写着 md5 %s,与 firmware_md5 %s 矛盾"
                  % (rel, field, h, want))
            print("        → 同一个事实别在一个文件里写两遍;散文里指向权威字段就行。")

    #   ---- 判据③:命令里的生成那一步(静态,不需要工具链)----
    #   照清单命令跑 = 先生成再编。这里用生成器的 --check(只比对、不写)代替原地生成:入库的 .c 与
    #     生成器此刻的输出逐字节相同,就等价于「先生成」;而自检不该改写被测的文件。
    #   不同就 FAIL:有人手改了生成的 .c(下次重新生成时改动会无声消失),或改了模板 / 规格 / DSE 映射没重新生成
    #     (板上跑的固件和生成器说的不是同一份)。
    #   负对照:往 sdk/baremetal/examples/acc_gemma.c 末尾加一行注释 -> gemma3_270m 两份清单 FAIL;撤销 -> 通过。
    gen_rc = {}
    for rel, name, defs, want, cmd, blob in rows:
        d = json.load(io.open(os.path.join(ROOT, rel), encoding="utf-8-sig"))
        g = GEN.search(d["firmware_build"])
        if not g:
            continue
        if g.group(2) not in gen_rc:
            gen_rc[g.group(2)] = subprocess.run([sys.executable, g.group(1), g.group(2), "--check"], cwd=ROOT,
                                                capture_output=True, text=True, encoding="utf-8", errors="replace")
        r = gen_rc[g.group(2)]
        if r.returncode != 0:
            bad += 1
            msg = [l for l in ((r.stdout or "") + (r.stderr or "")).splitlines() if l.strip()]
            print("  ★FAIL %-24s 生成那一步:%s" % (rel, (msg[-1] if msg else "(无输出)")[:140]))

    #   ---- 判据①:真重编,比 md5 ----
    for rel, name, defs, want, cmd, blob in rows:
        if not cmd:
            print("  ★FAIL %-24s firmware_build 里找不到 build_qwen.sh <名字> 或 bash sdk/baremetal/<脚本>.sh(+ prog)"
                  % rel)
            bad += 1
            continue
        r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True,
                           encoding="utf-8", errors="replace")
        if r.returncode != 0 or not os.path.exists(blob):
            out = (r.stdout or "") + (r.stderr or "")
            if "缺 RISC-V 工具链" in out or "riscv" in out.lower() and "not found" in out.lower():
                print("  SKIP  %-24s **这个 shell** 里没有裸机工具链" % rel)
                continue
            tail = [l for l in out.strip().splitlines() if l.strip()]
            print("  ★FAIL %-24s 编不过:%s" % (rel, (tail[-1] if tail else "(无输出)")[:110]))
            bad += 1
            continue
        got = md5(blob)
        done += 1
        if got == want:
            print("  OK    %-24s %-28s md5 %s" % (rel, name, got))
        else:
            bad += 1
            print("  ★FAIL %-24s %s\n        清单记 %s\n        重编出 %s"
                  % (rel, name, want, got))
            print("        → 工具链/链接脚本/共享驱动头动过了。交付固件对不上就别上板;"
                  "确认新值是对的再更新清单(并说明为什么变)。")

    shutil.rmtree(SCRATCH, ignore_errors=True)      # 临时产物用完就删
    bad += len(UNCHECKED)
    if bad:
        print("FAIL: %d finding(s)" % bad)
        return 1
    if done == 0:
        print("SKIP: 一个固件都没编出来,什么也没查到 —— 判据②(静态)之外**什么都没验**。")
        #   在 Windows 上工具链通常在 WSL 里(`aivado doctor` 报的就是那一边),所以说清是**哪个 shell**,
        #     并把能真跑的命令直接给出来:不给命令的话,这一项就是个永远 SKIP 的死条目(踩坑总账 §9.40)。
        print("      工具链通常**在 WSL 那边**(`python aivado.py doctor` 查的就是那一边)。")
        print("      要真跑,在 WSL 里执行:")
        #   仓库路径 -> WSL 路径:复用 doctor 的那一份,别再抄一遍
        #     (它注释里记着「别用 `wsl wslpath`,它会吃掉反斜杠」)。
        try:
            sys.path.insert(0, os.path.join(ROOT, "scripts"))
            from doctor import _wsl_root as _wr
            _p = _wr()
        except Exception:
            _p = ROOT
        print('        wsl -e bash -c "cd %s && python3 scripts/check_firmware_md5.py"' % _p)
        print("      ☆本脚本刻意**不**跨 WSL 自动调用:那会把「在哪编的」藏起来,"
              "而它正是 md5 的前提。")
        return 2
    print("PASS(%d 个重现,%d 个跳过)" % (done, len(rows) - done))
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
