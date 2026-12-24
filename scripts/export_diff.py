#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""export_diff.py —— 重构用的验收工具:证明「改了代码,导出的工程一个字节没变」。

    python scripts/export_diff.py snapshot base.json            # 改之前:存一份基线
    <改代码>
    python scripts/export_diff.py compare  base.json            # 改之后:逐字节比对
    python scripts/export_diff.py compare  base.json -v         # 连相同的文件也列出来

为什么要有它
  `gui/export_project.py` 的 `export()` 是 628 行 / 166 个分支,`_write_run_sim()` 378 行,
  `gen_acc_top.py` 的 `gen()` 748 行 —— 都该拆,但拆的前提是**有办法证明没拆坏**。
  优化 `inline_soc.get_module` 的正则时,确实做过「585 个文件逐字节相同」的比对,
  但那是**手工做的一次性动作**,没留成工具。于是下一个想重构的人要么重新发明它,
  要么不敢动 —— 这正是那三个函数长到今天的原因之一。

判据怎么立的(两个决定)
  1) 基线存的是 **相对路径 → sha256 的清单**,不是整棵树。
     理由:导出目录名会出现在生成文件内部(README、run_*.sh 的回显),两棵树放在不同路径下
     比对会有一堆**假差异**。存清单 + 每次都导出到**同一个**临时路径,这个问题就不存在了,
     而且基线只有几十 KB、可以入库、可以跟着 commit 走。
  2) 覆盖**多个模型**:导出内容随 DSE 选的算子子集变(CNN 走 convint8+pool,transformer 走
     matrix+elem),只测一个模型会让另一条分支的改动静默通过。默认跑 3 个,覆盖两条家族。

基线会过期
  导出会把仓库的 `scripts/` 整个拷进 `mcu_sw/scripts/`。所以**往仓库里加一个脚本**,
  旧基线立刻报「多 3 个文件」—— 看着像重构改坏了,其实跟重构无关。
  判法:看它报的是「改」还是「多/少」,以及路径落在哪个子树。
  重构前后必须用**同一个仓库状态**取基线:存基线 -> 改 -> 比,中间别提交别的东西;
  要是中间真加了文件,就把改动暂存起来、用改动前的代码重取一次基线,再比。

它不证明什么
  只证明**产物没变**。产物本来就错的地方,它一个都发现不了 —— 那是 check_flow_smoke /
  仿真台 / 板级 golden 的事。所以它只配当重构的安全网,不配当正确性判据。
"""
import argparse
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

#   默认覆盖两条家族:CNN(convint8+pool)与 transformer(matrix+elem),外加一个带融合算子的。
#   只测一个模型 = 另一条分支的改动静默通过。
DEFAULT_MODELS = ["resnet20", "qwen05b", "mobilenetv2"]


def _hash_tree(root):
    """相对路径 -> sha256。路径一律用 / ,免得 Windows 与 WSL 的清单对不上。"""
    out = {}
    for dp, dns, fns in os.walk(root):
        dns[:] = [d for d in dns if d not in (".git", "__pycache__")]
        for fn in sorted(fns):
            p = os.path.join(dp, fn)
            rel = os.path.relpath(p, root).replace(os.sep, "/")
            h = hashlib.sha256()
            with io.open(p, "rb") as f:
                for blk in iter(lambda: f.read(1 << 20), b""):
                    h.update(blk)
            out[rel] = h.hexdigest()
    return out


def _generate(model_name, dest):
    """跑一次 aivado generate。失败就把 stderr 原样抛出来 —— 别让它变成「0 个文件」那种假通过。"""
    spec = os.path.join(ROOT, "models", "nets", model_name + ".json")
    if not os.path.exists(spec):
        raise SystemExit("★没有这个模型规格:%s" % spec)
    r = subprocess.run([sys.executable, os.path.join(ROOT, "aivado.py"), "generate", spec, dest],
                       cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if r.returncode != 0:
        print(r.stdout.decode("utf-8", "replace")[-3000:])
        raise SystemExit("★generate %s 失败(rc=%d)" % (model_name, r.returncode))
    return r.stdout.decode("utf-8", "replace")


#   固定路径,不能用 mkdtemp —— snapshot 与 compare 是两个进程,mkdtemp 每次给的目录名不同,
#     而 `gen_acc_top.py` 会把 `-o <绝对路径>` 原样回显进 aivado_acc_flat.v 的头部注释。
#     目录名不同,每个模型都会多报「改 1 个文件」,差的只有那一行路径。
#     ⚠ 代价:同一台机器上两份 export_diff 不能并行跑(它们会抢同一个目录)。
WORKDIR = os.path.join(tempfile.gettempdir(), "aivado_expdiff")


def _rmtree(path):
    """删整棵树,连只读的一起删。

    Windows 上 `os.rmdir`/`os.remove` 删不掉带只读属性的目录/文件(WinError 5),而导出用的
    copytree 会把源目录的属性原样带过来。仓库放在 OneDrive 下时,**每个目录**都带只读位,
    于是第一个模型导出完、清场准备导第二个时就炸在这里。去掉只读位再删一次即可。
    """
    import stat

    def _retry(func, p, _exc):
        os.chmod(p, stat.S_IWRITE | stat.S_IREAD)
        func(p)

    if not os.path.lexists(path):
        return
    if sys.version_info >= (3, 12):
        shutil.rmtree(path, onexc=_retry)
    else:
        shutil.rmtree(path, onerror=_retry)


def _snapshot(models):
    """每个模型导出到**同一个固定**路径下的同名子目录,算清单。
       同一路径是关键:导出目录名会被写进生成文件里,换路径就会有假差异。"""
    snap = {}
    tmp = WORKDIR
    _rmtree(tmp)
    os.makedirs(tmp, exist_ok=True)
    try:
        for m in models:
            dest = os.path.join(tmp, "proj")       # 固定名字,所有模型共用
            if os.path.isdir(dest):
                _rmtree(dest)
            t0 = time.time()
            _generate(m, dest)
            tree = _hash_tree(dest)
            snap[m] = tree
            print("  %-14s %4d 个文件  (%.1fs)" % (m, len(tree), time.time() - t0))
            if not tree:
                raise SystemExit("★%s 导出了 0 个文件 —— 判据会变成空转,先查这里。" % m)
    finally:
        try:
            _rmtree(tmp)
        except OSError:
            pass                     # 清场失败不该盖掉 try 块里真正的错误
    return snap


def cmd_snapshot(a):
    print("存基线(%s)…" % ", ".join(a.models))
    snap = _snapshot(a.models)
    io.open(a.out, "w", encoding="utf-8", newline="\n").write(
        json.dumps({"models": a.models, "trees": snap}, indent=1, sort_keys=True) + "\n")
    n = sum(len(v) for v in snap.values())
    print("基线写到 %s(%d 个模型 / %d 个文件)" % (a.out, len(snap), n))
    return 0


def cmd_compare(a):
    base = json.load(io.open(a.out, encoding="utf-8"))
    models = base["models"]
    print("重新导出并比对(%s)…" % ", ".join(models))
    now = _snapshot(models)

    bad = 0
    for m in models:
        want, got = base["trees"].get(m, {}), now.get(m, {})
        added = sorted(set(got) - set(want))
        gone = sorted(set(want) - set(got))
        changed = sorted(p for p in set(want) & set(got) if want[p] != got[p])
        same = len(set(want) & set(got)) - len(changed)
        if not (added or gone or changed):
            print("  OK   %-14s %4d 个文件逐字节相同" % (m, same))
            continue
        bad += 1
        print("  ★变了 %-14s 相同 %d / 改 %d / 多 %d / 少 %d"
              % (m, same, len(changed), len(added), len(gone)))
        for tag, lst in (("改", changed), ("多", added), ("少", gone)):
            for p in lst[:12]:
                print("        %s %s" % (tag, p))
            if len(lst) > 12:
                print("        %s …还有 %d 个" % (tag, len(lst) - 12))
        if a.verbose:
            print("        (-v:相同的 %d 个不逐一列出,数目见上)" % same)

    print()
    if bad:
        print("%d / %d 个模型的导出产物变了。" % (bad, len(models)))
        print("  重构本不该改变任何产物 —— 要么是改坏了,要么是你**有意**改了输出,")
        print("  有意的话重新 snapshot 一份基线、并在 commit 里说清为什么。")
        print("FAIL")
        return 1
    print("全部逐字节相同。")
    print("★注意:它只证明【产物没变】,不证明产物是对的 —— 正确性归 check_flow_smoke / 仿真台 / 板级 golden。")
    print("PASS")
    return 0


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="导出工程逐字节比对(重构安全网)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name, fn in (("snapshot", cmd_snapshot), ("compare", cmd_compare)):
        p = sub.add_parser(name)
        p.add_argument("out", help="基线 json 路径")
        p.add_argument("-m", "--models", default=",".join(DEFAULT_MODELS),
                       help="逗号分隔的模型名(默认 %s)" % ",".join(DEFAULT_MODELS))
        p.add_argument("-v", "--verbose", action="store_true")
        p.set_defaults(func=fn)
    a = ap.parse_args()
    a.models = [x.strip() for x in a.models.split(",") if x.strip()]
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    return a.func(a)


if __name__ == "__main__":
    sys.exit(main())
