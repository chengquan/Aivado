#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""test_cli_errors.py —— 命令行对坏输入的回归:不许出 Python 异常栈,退出码要对,话里要有该有的关键字。

    python scripts/test_cli_errors.py            全部(约 1 分钟;不碰板子、不跑 Vivado、不往仓库里写)
    python scripts/test_cli_errors.py -k build   只跑名字里带 build 的
    python scripts/test_cli_errors.py -v         失败时把那条命令的输出印出来

覆盖的坏输入:空文件 / 写坏的 JSON / BOM / UTF-16 / 目录当文件 / 不存在的盘 / 不可写的位置 /
CNN 和 transformer 混写的层表 / 写错的类型和键名 / shell -x 失败时的退出码。期望:一两行说明,
不是一屏异常栈,也不能「悄悄做了别的事」。读文件和建输出位置都走 scripts/aivado_io.py,
层表的规则都在 models/check_config.py;这里把每种情形钉住。

每条用例:命令、期望的退出码、输出里必须有 / 不许有的字样。输入文件都建在临时目录里,跑完删掉。
退出码:0 = 全过;1 = 有不过的。
"""
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY = sys.executable
AIV = os.path.join(ROOT, "aivado.py")


def utf8():
    for s in (sys.stdout, sys.stderr):
        try:
            s.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass


def make_inputs(d):
    J = lambda name, obj: io.open(os.path.join(d, name), "w", encoding="utf-8").write(json.dumps(obj))
    conv = {"name": "c", "type": "conv", "cin": 3, "cout": 16, "h": 32, "w": 32, "ky": 3, "kx": 3}
    good = {"name": "TinyCNN", "layers": [conv, dict(conv, name="c2", cin=16, cout=32, h=16, w=16),
                                          {"name": "fc", "type": "fc", "cin": 2048, "cout": 10}]}
    J("good_cnn.json", good)
    io.open(os.path.join(d, "empty.json"), "wb").close()
    io.open(os.path.join(d, "bad_syntax.json"), "w", encoding="utf-8").write('{"name":"t","layers":[{"name":"c","type":"conv","cin":3,,"cout":16}]}')
    io.open(os.path.join(d, "bom_cnn.json"), "w", encoding="utf-8-sig").write(json.dumps(good))
    io.open(os.path.join(d, "utf16.json"), "w", encoding="utf-16").write(json.dumps(good))
    J("list.json", [conv])
    os.mkdir(os.path.join(d, "adir.json"))
    J("mixed.json", {"name": "mix", "layers": [conv, {"name": "p", "type": "proj", "token": 16, "cin": 64, "cout": 64}]})
    J("unk_type.json", {"name": "t", "layers": [dict(conv, type="Conv2d")]})
    J("unk_key.json", {"name": "t", "layers": [{"name": "c", "type": "conv", "cin": 3, "cout": 16, "h": 32, "w": 32, "k": 3}]})
    J("huge.json", {"name": "t", "layers": [dict(conv, cout=10 ** 9, h=10 ** 5, w=10 ** 5)]})
    J("dup.json", {"name": "t", "layers": [conv, conv]})
    J("str_cin.json", {"name": "t", "layers": [dict(conv, cin="3")]})
    io.open(os.path.join(d, "afile.txt"), "w").write("x")
    os.mkdir(os.path.join(d, "outdir"))
    #   坏脚本、两个方向核不同而步长更大的层
    io.open(os.path.join(d, "bad.aiv"), "w", encoding="utf-8").write("read_model nosuch_model\necho MARK_AFTER\n")
    io.open(os.path.join(d, "good.aiv"), "w", encoding="utf-8").write("read_model resnet20\nrun_dse\n")
    J("w3.json", {"name": "t", "layers": [dict(conv, h=64, w=64, ky=5, kx=3, stride=7), dict(conv, name="c2", cin=16, h=10, w=10, ky=5, kx=3, stride=4)]})
    #   一份清单两项装载,一项标了 skippable、一项没标。deploy --skip-weights 要说出没标的那项照样灌
    for n, k in (("fw.bin", 4), ("big.bin", 200), ("small.bin", 100)):
        io.open(os.path.join(d, n), "wb").write(b"\0" * (k * 1024))
    J("skipmix.json", {"name": "skipmix", "bit": os.path.join(d, "no.bit"), "prog": os.path.join(d, "fw.bin"),
                       "go": "0x80000000", "until": "END", "port": "COM999", "baud": 1000000,
                       "loads": [{"tag": "bigblob", "file": os.path.join(d, "big.bin"), "addr": "0x81000000", "skippable": False},
                                 {"tag": "smallblob", "file": os.path.join(d, "small.bin"), "addr": "0x83000000", "skippable": True}]})


def cases(d):
    """(名字, 参数, 期望退出码, 必须有的字样, 不许有的字样[, 事后检查])。参数以 aivado.py 的子命令开头;以 @ 开头的是别的脚本。"""
    f = lambda n: os.path.join(d, n)
    no_z = not os.path.exists("Z:\\") and os.name == "nt"
    C = [
        # ---- dse:读层表 ----
        ("dse-empty", ["dse", f("empty.json")], 1, ["空文件"], []),
        ("dse-syntax", ["dse", f("bad_syntax.json")], 1, ["不是合法的 JSON", "第 1 行"], []),
        ("dse-bom", ["dse", f("bom_cnn.json"), "--brief"], 0, ["DSE 报告"], []),
        ("dse-utf16", ["dse", f("utf16.json")], 1, ["UTF-16"], []),
        ("dse-list", ["dse", f("list.json")], 1, ["S1"], []),
        ("dse-dir", ["dse", f("adir.json")], 1, ["是目录"], []),
        ("dse-missing", ["dse", f("nosuch.json")], 1, ["找不到"], []),
        ("dse-noargs", ["dse"], 2, ["用法"], []),
        ("dse-barename", ["dse", "resnet20", "--brief"], 0, ["ResNet20"], []),
        ("dse-barename-json", ["dse", "resnet20.json", "--brief"], 0, ["ResNet20"], []),
        ("dse-fixed-bad", ["dse", "resnet20", "--fixed-hw", "Tout=7"], 2, ["只能取"], []),
        # ---- 层表的规则 ----
        ("net-mixed", ["dse", f("mixed.json")], 1, ["S8", "transformer"], ["DSE 报告"]),
        ("net-unknown-type", ["dse", f("unk_type.json")], 1, ["S7", "最像的是 conv"], ["DSE 报告"]),
        ("net-unknown-key", ["dse", f("unk_key.json"), "--brief"], 0, ["W1", "ky"], []),
        ("net-huge", ["dse", f("huge.json")], 1, ["L2"], ["DSE 报告"]),
        ("net-dup-names", ["dse", f("dup.json"), "--brief"], 0, ["W2"], []),
        ("net-str-cin", ["dse", f("str_cin.json")], 1, ["S5"], []),
        # ---- generate ----
        ("gen-mixed", ["generate", f("mixed.json"), f("g_mixed")], 1, ["S8"], [], lambda: not os.path.exists(f("g_mixed"))),
        ("gen-dest-is-file", ["generate", "resnet20", f("afile.txt")], 1, ["是个文件"], []),
        ("gen-bad-option", ["generate", "resnet20", f("g1"), "--board", "genesys2"], 2, ["不认识的选项"], []),
        ("gen-one-arg", ["generate", "resnet20"], 2, ["用法"], []),
        ("gen-fixed-no-tier", ["generate", "resnet20", f("g64"), "--fixed-hw", "Tout=64"], 1, ["导不出来"], [],
         lambda: not os.path.exists(f("g64"))),
        ("gen-fixed-t16", ["generate", "--fixed-hw", "Tout=16,Tin=16", "resnet20", f("g16")], 0, ["--fixed-hw 钉的", "16x16"], [],
         lambda: "TOUT_T16" in io.open(os.path.join(f("g16"), "fpga", "zcu102", "scripts", "build_stage2.tcl"),
                                       encoding="utf-8", errors="replace").read()),
        # ---- build(只 --dry-run)----
        ("build-empty", ["build", f("empty.json"), "--dry-run"], 1, ["空文件"], []),
        ("build-syntax", ["build", f("bad_syntax.json"), "--dry-run"], 1, ["不是合法的 JSON"], []),
        #   导出 / 构建用 DSE 选的权重缓存:这张小层表几档缓存一样快,DSE 取 BRAM 少的那档(装得下 fc 的一组权重的最小一档,
        #     128 KB),仓库里没有这一档的入口脚本,build 照规矩停下(走到这一步说明 BOM 那份层表读进来了、DSE 也跑了)
        ("build-bom", ["build", f("bom_cnn.json"), "--dry-run"], 1, ["没有建这一档的脚本", "WT_BUF_LOG2_OVR="], ["Traceback"]),
        ("build-str-cin", ["build", f("str_cin.json"), "--dry-run"], 1, ["S5"], []),
        ("build-table-as-manifest", ["build", f("good_cnn.json"), "--dry-run", "--for-deploy"], 1, ["不是部署清单"], []),
        ("build-missing", ["build", "nosuch_model", "--dry-run"], 1, ["找不到"], []),
        #   用 vgg16:DSE 选的 64×32 + 1 MB 有现成的入口脚本(resnet20 的 DSE 选 64 KB,没有脚本,见上一条)
        ("build-cmd-copyable", ["build", "vgg16", "--dry-run"], 0, ['cd "', "-mode batch -source"], [" ... "]),
        # ---- import-hf ----
        ("hf-out-is-dir", ["import-hf", "qwen2_0p5b", "-o", f("outdir")], 1, ["已经存在的目录"], []),
        ("hf-ok", ["import-hf", "qwen2_0p5b", "-o", f("q.json")], 0, ["下一步"], []),
        ("hf-no-overwrite", ["import-hf", "qwen2_0p5b", "-o", f("q.json")], 1, ["已经存在", "--force"], []),
        ("hf-force", ["import-hf", "qwen2_0p5b", "-o", f("q.json"), "--force"], 0, ["下一步"], []),
        ("hf-token-range", ["import-hf", "qwen2_0p5b", "--token", "0"], 2, ["--token"], []),
        ("hf-empty", ["import-hf", f("empty.json"), "-o", f("x.json")], 1, ["空文件"], []),
        ("hf-given-layer-table", ["import-hf", f("good_cnn.json"), "-o", f("x.json")], 1, ["已经是一张层表"], []),
        # ---- new ----
        ("new-spec-empty", ["new", "cnn", f("empty.json"), "--weights", f("w.npz"), "--name", "x1", "--dry-run"], 1, ["空文件"], []),
        ("new-spec-syntax", ["new", "cnn", f("bad_syntax.json"), "--weights", f("w.npz"), "--name", "x1", "--dry-run"], 1, ["不是合法的 JSON"], []),
        ("new-spec-is-table", ["new", "cnn", f("good_cnn.json"), "--weights", f("w.npz"), "--name", "x1", "--dry-run"], 1, ["是一张层表"], []),
        ("new-help-after-family", ["new", "cnn", "--help"], 0, ["用法"], []),
        # ---- deploy(只到读清单为止,不开串口)----
        #   清单本身有问题 = 退出码 2(prepare_model.load_manifest;0 = 文件都在,1 = 还差东西)
        ("deploy-empty", ["deploy", f("empty.json"), "--check"], 2, ["清单有问题", "空文件"], []),
        ("deploy-syntax", ["deploy", f("bad_syntax.json"), "--check"], 2, ["清单有问题", "不是合法的 JSON"], []),
        ("deploy-list", ["deploy", f("list.json"), "--check"], 2, ["清单有问题", "最外层"], []),
        ("deploy-table", ["deploy", f("good_cnn.json"), "--check"], 2, ["是一张层表"], []),
        ("deploy-option-first", ["deploy", "--check", f("empty.json")], 2, ["空文件"], []),
        ("deploy-noargs", ["deploy"], 1, ["用法", "退出码"], []),
        #   --skip-weights 只跳过标了 skippable 的项;没标的要明说「照样灌」(不能一声不吭地灌几分钟)。
        #   清单的口是不存在的 COM999,所以停在「没有这个串口」、退出码 1,不碰板子。
        ("deploy-skip-unskippable", ["deploy", f("skipmix.json"), "--skip-weights"], 1,
         ["对 bigblob 不起作用", "skippable", "COM999"], ["对 smallblob 不起作用"]),
        ("deploy-noskip-silent", ["deploy", f("skipmix.json")], 1, ["COM999"], ["不起作用"]),
        ("prepare-empty", ["prepare", f("empty.json")], 2, ["清单有问题", "空文件"], []),
        ("dse-example-transformer", ["dse", "--example", "transformer"], 0, ['"softmax"', '"proj"'], []),
        # ---- shell 的非交互用法 ----
        ("shell-fail-rc", ["shell", "-x", "read_model nosuch_model"], 1, ["找不到"], []),
        ("shell-exit-n", ["shell", "-x", "exit 3"], 3, [], []),
        ("shell-stop-on-error", ["shell", "-x", "read_model resnet20; set_fixed_hw Tout=7; echo MARK_AFTER"], 1, ["只能取"], ["MARK_AFTER"]),
        ("shell-keep-going", ["shell", "-k", "-x", "read_model resnet20; set_fixed_hw Tout=7; echo MARK_AFTER"], 1, ["MARK_AFTER"], []),
        ("shell-ok-rc", ["shell", "-x", "read_model resnet20; run_dse; report_hw"], 0, ["Tin×Tout"], []),
        ("shell-f-missing", ["shell", "-f", f("nosuch.aiv")], 2, ["找不到脚本"], []),
        ("shell-x-noarg", ["shell", "-x"], 2, ["-x 后面要跟"], []),
        ("shell-extra-arg", ["shell", "-x", "list_models extra"], 1, ["不认识的参数"], []),
        ("shell-fixed-hw-msg", ["shell", "-x", "read_model resnet20; set_fixed_hw Tout=7"], 1, ["8 / 16 / 32 / 64"], ["{'Tout'"]),
        ("shell-cd-missing", ["shell", "-x", "cd " + f("nosuchdir").replace("\\", "/")], 1, ["没有"], ["WinError", "Errno"]),
        ("shell-redirect-to-dir", ["shell", "-x", "list_models > " + f("outdir").replace("\\", "/")], 1, ["已经存在的目录"], ["Errno"]),
        ("shell-help", ["shell", "--help"], 0, ["用法", "退出码"], ["实现上的两点"]),
        # ---- 前门 ----
        ("top-unknown-cmd", ["bogus_cmd"], 2, ["没有 'bogus_cmd' 这个命令"], ["import-hf    "]),
        ("top-version", ["--version"], 0, ["aivado"], []),
        ("top-help-word", ["help"], 0, ["命令"], []),
        ("gui-bad-option", ["gui", "--bogus"], 2, ["没有命令行选项"], []),
        # ---- 英文抽查 ----
        ("en-mixed", ["--lang", "en", "dse", f("mixed.json")], 1, ["S8", "mixes"], []),
        ("en-shell-help", ["--lang", "en", "shell", "--help"], 0, ["usage:", "exit code"], []),
        ("en-build-syntax", ["--lang", "en", "build", f("bad_syntax.json"), "--dry-run"], 1, ["not valid JSON"], []),
        # ---- shell -f / 无终端 / 其余边角 ----
        #   没有终端的 -f:这里标准输入是 DEVNULL,Windows 上 isatty() 对它也是 True,不专门判断就会被当成交互会话、退出码 0
        ("shell-f-bad-no-tty", ["shell", "-f", f("bad.aiv")], 1, ["停在第 1 行"], ["MARK_AFTER"]),
        ("shell-f-good-no-tty", ["shell", "-f", f("good.aiv")], 0, ["一次推理"], []),
        ("shell-x-empty", ["shell", "-x", ""], 2, ["-x 后面没有命令"], ["aivado> "]),
        ("shell-x-only-semicolons", ["shell", "-x", " ; ; "], 2, ["-x 后面没有命令"], ["aivado> "]),
        #   prepare --all 是列清单:读得出来就是 0;末尾那句和 doctor 第 ⑤ 项是同一个函数出的
        ("prepare-all-rc", ["prepare", "--all"], 0, ["份清单:固件和权重(数据)都在盘上的", "连 bit 文件也在盘上的"], []),
        ("doctor-same-sentence", ["doctor"], 0, ["份清单:固件和权重(数据)都在盘上的", "连 bit 文件也在盘上的"], []),
        #   用法行不许是内部脚本名
        ("usage-quickstart", ["quickstart", "--help"], 0, ["python aivado.py quickstart"], ["quickstart.py"]),
        ("usage-doctor", ["doctor", "--help"], 0, ["python aivado.py doctor"], ["doctor.py"]),
        ("usage-check", ["check", "--help"], 0, ["python aivado.py check"], ["check_all.py"]),
        ("usage-import-torch", ["import-torch", "--help"], 0, ["python aivado.py import-torch"], ["usage: torch2net.py"]),
        ("usage-prepare", ["prepare", "--help"], 0, ["python aivado.py prepare", "--all 是列清单"], ["prepare_model.py —"]),
        #   quickstart --no-sim 不带 --keep:不许让人 cd 进刚删掉的临时目录
        ("quickstart-nosim-hint", ["quickstart", "--no-sim"], 0, ["--keep --no-sim", "已删"], ["&& bash run_sim.sh"]),
        #   W3 两个方向分别判断
        ("net-w3-both-directions", ["dse", f("w3.json"), "--brief"], 0, ["竖直方向核 5、水平方向核 3", "步长 4 比核还大(水平方向核 3)"], []),
        #   命令行印的板上实测和表里记的一样(GUI 的卡片用同一个 dse.fmt_measured)
        ("measured-vgg16", ["dse", "vgg16", "--brief"], 0, ["板上实测  3.9 ms/img"], []),
        ("measured-resnet20", ["dse", "resnet20", "--brief"], 0, ["板上实测  0.98 ms/img"], []),
        #   英文输出指到只有中文的文档时要注明
        ("en-doc-language-note", ["--lang", "en", "dse", "resnet20", "--brief"], 0, ["DSE-逐算子标定.md (Chinese, English summary at the top)"], []),
        # ---- 帮助被管道接走时不许因为编码崩 ----
        ("pack-help-piped", ["@models/pack_cnn_classifier.py", "--help"], 0, ["pack_cnn_classifier"], []),
    ]
    if no_z:
        C += [("gen-no-drive", ["generate", "resnet20", "Z:/nodrive/x"], 1, ["不存在"], []),
              ("hf-no-drive", ["import-hf", "qwen2_0p5b", "-o", "Z:/nodrive/x.json"], 1, ["不存在"], [])]
    try:
        import numpy  # noqa: F401
        C.append(("new-weights-not-npz", ["new", "cnn", os.path.join(ROOT, "models", "fw_specs", "resnet20.json"), "--weights", f("empty.json"),
                                          "--name", "x1", "--dry-run"], 1, ["不是能读的 .npz"], []))
    except ImportError:
        pass
    return C


def main(argv):
    utf8()
    verbose = "-v" in argv
    only = argv[argv.index("-k") + 1] if "-k" in argv and argv.index("-k") + 1 < len(argv) else None
    if "-h" in argv or "--help" in argv:
        print(__doc__)
        return 0
    d = tempfile.mkdtemp(prefix="aivado_clierr_")
    env = dict(os.environ, PYTHONIOENCODING="utf-8", PYTHONUTF8="1", AIVADO_LANG="zh")
    env.pop("AIVADO_SHELL_HISTORY", None)
    bad = 0
    try:
        make_inputs(d)
        cs = [c for c in cases(d) if not only or only in c[0]]
        for c in cs:
            name, args, want_rc, must, mustnt = c[:5]
            post = c[5] if len(c) > 5 else None
            cmd = [PY, os.path.join(ROOT, *args[0][1:].split("/"))] + args[1:] if args[0].startswith("@") else [PY, AIV] + args
            try:
                r = subprocess.run(cmd, cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
                rc, out = r.returncode, r.stdout.decode("utf-8", "replace")
            except subprocess.TimeoutExpired:
                rc, out = -999, "(timeout)"
            why = []
            if "Traceback (most recent call last)" in out:
                why.append("有异常栈")
            if rc != want_rc:
                why.append("退出码 %d,应当是 %d" % (rc, want_rc))
            why += ["缺字样 %r" % m for m in must if m not in out]
            why += ["不该有字样 %r" % m for m in mustnt if m in out]
            if post is not None and not why:
                try:
                    if not post():
                        why.append("事后检查不过")
                except Exception as e:
                    why.append("事后检查出错 %s: %s" % (type(e).__name__, e))
            bad += bool(why)
            print("%s %-26s %s" % ("PASS" if not why else "FAIL", name, ";".join(why)))
            if why and verbose:
                print("     $ " + " ".join(args))
                print("     | " + "\n     | ".join(out.strip().splitlines()[-12:]))
        print("CLI-ERRORS-TEST: %s(%d 条,%d 条不过)" % ("PASS" if not bad else "FAIL", len(cs), bad))
    finally:
        shutil.rmtree(d, ignore_errors=True)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
