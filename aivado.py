#!/usr/bin/env python3
# aivado.py -- the single command-line entry point of Aivado: model (layer table) + operator library + budget
#   -> DSE -> generated SoC project -> bitstream -> board. Each subcommand runs one tool of the repository
#   (models/hf2net.py, models/dse.py, models/dse_to_build.py, gui/acc_app.py, scripts/*.py) and forwards the
#   remaining arguments to it, so `python aivado.py <command> --help` shows that tool's own options.
#   Standard library only.
#
#   A new model in three commands:
#     python aivado.py import-hf path/to/hf_checkpoint -o work/mymodel.json
#     python aivado.py dse work/mymodel.json                  # chosen hardware, latency, slowest layers
#     python aivado.py generate work/mymodel.json work/soc    # complete SoC project (RTL + simulation + scripts)
#   The GUI path (python aivado.py gui -> DSE -> Generate -> Canvas -> Export Project) exports the same files
#   as `generate`; the GUI opens .quan canvases, not generated project folders.
#
#   Output language: Chinese by default; `--lang en` (anywhere on the command line) or env AIVADO_LANG=en
#   switches every message to English. `--lang` is removed from argv here and turned into AIVADO_LANG, so every
#   script started from here (in-process or as a subprocess) follows it. See scripts/aivado_i18n.py.
import io, json, os, subprocess, sys

ROOT = os.path.dirname(os.path.abspath(__file__))


#   `--lang en|zh` 是全局选项,放在子命令前后都行。必须在 import aivado_i18n 之前从 argv 里拿掉并写进环境变量:
#     aivado_i18n 在 import 时定语言,子进程(dse.py、quickstart.py ……)从环境变量继承。
def _take_lang(argv):
    out, i = [], 0
    while i < len(argv):
        a = argv[i]
        if a == "--lang" or a.startswith("--lang="):
            v = a.split("=", 1)[1] if "=" in a else (argv[i + 1] if i + 1 < len(argv) else "")
            i += 1 if "=" in a else 2
            if v.lower() not in ("en", "zh"):
                sys.stderr.write("aivado: --lang takes en or zh (got %r)\n" % v)
                sys.exit(2)
            os.environ["AIVADO_LANG"] = v.lower()
            continue
        out.append(a)
        i += 1
    return out


sys.argv[1:] = _take_lang(sys.argv[1:])
sys.path.insert(0, os.path.join(ROOT, "scripts"))
from aivado_i18n import T  # noqa: E402
#   出一颗 bit 要多久、出 bit 的两条路各管什么:全仓库只留 scripts/prepare_model.py 里那一种说法,这里引它
from prepare_model import BIT_TIME, BIT_ROUTES  # noqa: E402

# Windows 默认控制台代码页(cp1252 / 936)装不下报告里的中文,会抛 UnicodeEncodeError。
#   所有子命令都是本仓库的 Python 脚本,统一给它们 UTF-8 输出。
os.environ.setdefault("PYTHONIOENCODING", "utf-8")
os.environ.setdefault("PYTHONUTF8", "1")
#   上面两行只管子进程;aivado.py 自己的 print(例如 generate 成功之后印的「下一步」)也要 UTF-8,
#     否则成功之后跟一屏 UnicodeEncodeError,看起来像失败。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):     # 被重定向成非 TextIO 时忽略
        pass
M = lambda *p: os.path.join(ROOT, *p)
VERSION = "0.9"     # 没有打过 tag;--version 印这个数加当前的提交号


def version_text():
    try:
        h = subprocess.run(["git", "-C", ROOT, "describe", "--tags", "--always", "--dirty"], stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=10).stdout.decode("utf-8", "replace").strip()
    except Exception:
        h = ""
    return "aivado %s%s" % (VERSION, (" (%s)" % h) if h else "")

CMDS = {
    "import-hf": (M("models", "hf2net.py"),
                  T("HuggingFace 的 config.json -> 层表   (import-hf <HF 目录|config.json> -o work/x.json)",
                    "HuggingFace config.json -> layer table   (import-hf <hf_dir|config.json> -o work/x.json)")),
    #   CNN 的导入器:torch2net 用 torch.fx 读 PyTorch 网络的结构(只读结构,不读权重)。要 torch;
    #   当前的 Python 里没有时,它会说到 WSL 里怎么跑。
    "import-torch": (M("models", "torch2net.py"),
                  T("PyTorch 的 CNN -> 层表(要 torch;只读结构)   (import-torch --tv resnet50 --input 3,224,224 -o work/x.json)",
                    "PyTorch CNN -> layer table (needs torch; structure only)   (import-torch --tv resnet50 --input 3,224,224 -o work/x.json)")),
    "dse":       (M("models", "dse.py"),
                  T("DSE 报告:选哪套硬件、一次推理多久、慢在哪几层   (dse <层表|名字> [--brief | --full] [--board B] [--fixed-hw …])",
                    "DSE report: which hardware, how long one inference takes, which layers are slow   (dse <net.json|name> [--brief | --full] [--board B] [--fixed-hw ...])")),
    "generate":  (M("models", "dse_to_build.py"),
                  T("DSE 选硬件 -> 导出完整的 SoC 工程(RTL / 仿真 / 驱动 / 脚本)   (generate <层表|名字> <目标目录> [--fixed-hw …] [--force])",
                    "DSE picks the hardware -> exports a complete SoC project (RTL / simulation / drivers / scripts)   (generate <net.json|name> <dest_dir> [--fixed-hw ...] [--force])")),
    "gui":       (M("gui", "acc_app.py"),
                  T("算子画布 GUI(要原生 Windows 的 Python + PySide6)   (gui)",
                    "operator-canvas GUI (native Windows Python + PySide6)   (gui)")),
    #   交互式命令行,用法照 dc_shell:提示符里敲 read_model / run_dse / report_* / write_project;
    #   start_gui 在同一个进程里打开图形界面,界面开着时提示符照样能用。
    "shell":     (M("scripts", "aivado_shell.py"),
                  T("交互式命令行:read_model / run_dse / report_* / write_project,start_gui 打开图形界面   (shell [-f 脚本] [-x \"命令; 命令\"] [-gui])",
                    "interactive shell: read_model / run_dse / report_* / write_project, start_gui opens the GUI   (shell [-f script] [-x \"cmd; cmd\"] [-gui])")),
    #   build:按 DSE 的选择找到仓库里对应的构建脚本(recipe),核对它的宏集够不够、自动带上它要的环境变量
    #     (漏了会静默建出另一颗没验证过的 bit)、找到 Vivado,跑完按验收标准报结论。
    #     ⚠ 它只驱动已有的构建脚本,不生成新的 build tcl。
    "build":     (M("scripts", "build_bit.py"),
                  T("DSE 选的架构 -> 一颗 bitstream(自动带齐 recipe 要的环境变量;要 Vivado,%s)   (build <模型> [--for-deploy] [--dry-run] [--synth-only])",
                    "DSE-chosen architecture -> one bitstream (sets the env vars the recipe needs; needs Vivado, %s)   (build <model> [--for-deploy] [--dry-run] [--synth-only])") % BIT_TIME),
    #   new:对两族(Qwen2 checkpoint、cnn_classifier 规格 + INT8 权重)一条命令生成权重包、固件和部署清单。
    #   prepare:列出一个模型上板前还缺什么(bit、固件、权重),以及各用哪条命令生成;deploy 开串口之前做同样的核对。
    "new":       (M("scripts", "new_model.py"),
                  T("自己的模型 -> 权重包 + 固件 + 部署清单(qwen2 <HF 目录> | cnn <规格.json> --weights x.npz)   (new <族> <来源> --name N [--dry-run])",
                    "your own model -> weight blob + firmware + deploy manifest (qwen2 <HF dir> | cnn <spec.json> --weights x.npz)   (new <family> <source> --name N [--dry-run])")),
    "prepare":   (M("scripts", "prepare_model.py"),
                  T("上板前这个模型还差什么:bit / 固件 / 权重在不在,缺的用哪条命令生成   (prepare <model> | prepare --all)",
                    "what a model still lacks before running on the board: bit / firmware / weights, and the command for each missing one   (prepare <model> | prepare --all)")),
    "deploy":    (None,
                  T("在 FPGA 板上跑一个模型(灌权重、烧固件、抓串口、对 golden)   (deploy <模型|清单.json> [--check] [--skip-weights] [--prog p.bin] [--port COMx] [--cap N])",
                    "run a model on the FPGA board (load weights, load firmware, capture the UART, compare with golden)   (deploy <model|manifest.json> [--check] [--skip-weights] [--prog p.bin] [--port COMx] [--cap N])")),
    #   quickstart:DSE → 生成工程 → RTL 仿真对 golden 一条命令走完,每步打耗时,
    #     末尾写明这次证明了什么、不证明什么(一次冒烟不等于全都验过)。
    #   check:仓库的离线自检;`check --list` 列出它跑什么、不跑什么。
    "quickstart": (M("scripts", "quickstart.py"),
                  T("一条命令走完 模型->DSE->工程->仿真,并打印证明了什么   (quickstart [--model x.json] [--keep] [--no-sim])",
                    "one command: model -> DSE -> project -> simulation, then prints what it proved   (quickstart [--model x.json] [--keep] [--no-sim])")),
    #   doctor:一次说清这台机器现在能做哪几件事、做不了的缺什么(Verilator、RISC-V 工具链、Vivado、串口、权重、GUI)。
    #     只探测,不装不改。
    "doctor":    (M("scripts", "doctor.py"),
                  T("探测这台机器能做哪几件事(Verilator/裸机工具链/Vivado/xsct/串口/权重/GUI)   (doctor [-v])",
                    "probe what this machine can do (Verilator / bare-metal toolchain / Vivado / xsct / serial / weights / GUI)   (doctor [-v])")),
    "check":     (M("scripts", "check_all.py"),
                  T("离线自检,__NCHK__ 项分 __NGRP__ 组:repro(clone 能否复现)/ nums(数字可不可信)/ rtl(改 RTL 会不会踩坑)/ alive(工具还活着)   (check [--list] [-g repro|nums|rtl|alive] [-k word])",
                    "offline self-checks, __NCHK__ checks in __NGRP__ groups: repro (can a clone reproduce) / nums (are the numbers trustworthy) / rtl (will an RTL change hit a known pitfall) / alive (do the tools still run)   (check [--list] [-g repro|nums|rtl|alive] [-k word])")),
}
#   check 那一行的项数 / 组数占位符(usage() 里换成从 check_all 数出来的数)
_NCHK_PH = T("__NCHK__ 项分 __NGRP__ 组", "__NCHK__ checks in __NGRP__ groups")


def deploy(rest):
    # aivado deploy <model|manifest.json> [--skip-weights] [--prog x] [--port COMx] [--cap N]
    #   ONE manifest-driven runner (fpga/board/runcap.ps1) replaces the per-model runcap_* copies.
    #   Manifests live in models/deploy/<model>.json; big weights persist in DDR (--skip-weights).
    #   选项写在模型名前面也认(`deploy --check resnet20`):把第一个位置参数挪到最前面。
    _i, _valued = 0, ("--prog", "--port", "--cap")
    while _i < len(rest):
        if rest[_i] in _valued:
            _i += 2
        elif rest[_i].startswith("-"):
            _i += 1
        else:
            rest = [rest[_i]] + rest[:_i] + rest[_i + 1:]
            break
    if not rest or rest[0].startswith("-"):
        avail = sorted(f[:-5] for f in os.listdir(M("models", "deploy")) if f.endswith(".json"))
        print(T("用法:python aivado.py deploy <模型|清单.json> [--check] [--skip-weights] [--prog p.bin] [--port COMx] [--cap N]",
                "usage: python aivado.py deploy <model|manifest.json> [--check] [--skip-weights] [--prog p.bin] [--port COMx] [--cap N]"))
        print(T("  --check          只核对 bit / 固件 / 权重在不在、md5 对不对,不碰板子",
                "  --check          only verify that bit / firmware / weights exist and the md5 matches; does not touch the board"))
        print(T("  --skip-weights   不重灌权重(大权重留在板上的 DDR 里,换固件时用)",
                "  --skip-weights   do not reload the weights (large weights stay in the board's DDR; use when only the firmware changed)"))
        print(T("  --prog p.bin     跑这份固件,而不是清单里的交付版", "  --prog p.bin     run this firmware instead of the manifest's shipped build"))
        print(T("  --port COMx      串口(默认用清单里写的)", "  --port COMx      serial port (default: the one in the manifest)"))
        print(T("  --cap N          串口最多抓 N 秒", "  --cap N          capture the UART for at most N seconds"))
        print(T("  退出码(--check 和 prepare 相同):0 = 文件都在;1 = 还差东西;2 = 清单本身有问题(读不了 / 不是清单 / 缺必需字段)",
                "  exit code (--check, same as prepare): 0 = everything is there; 1 = something is missing; 2 = the manifest itself "
                "is broken (unreadable / not a manifest / required fields missing)"))
        print(T("  退出码(上板跑):0 = 跑完,清单 expect 里的行全出现了(没有 expect 的清单不自动判;MX 的 LLM 清单按 golden_check 做 "
                "teacher-force 判);5 = 结果与 golden 不符;6 = 没跑完;7 = 跑完了但没判(teacher-force 要的 MX 参考这台机器跑不了)",
                "  exit code (board run): 0 = finished and every line of the manifest's expect list appeared (manifests without "
                "expect are not judged; MX LLM manifests are judged by the teacher-forced golden_check); 5 = the result does not "
                "match the golden; 6 = the run did not finish; 7 = finished but not judged (the MX reference for the "
                "teacher-forced check cannot run on this machine)"))
        print(T("现成的清单:", "available manifests: ") + " ".join(avail))
        print(T("上板前还差什么(bit / 固件 / 权重):python aivado.py prepare <model>   |   python aivado.py prepare --all",
                "what is still missing before the board run (bit / firmware / weights): python aivado.py prepare <model>   |   python aivado.py prepare --all"))
        sys.exit(0 if rest and rest[0] in ("-h", "--help") else 1)
    #   选项先查一遍:写错的选项在碰串口之前就报出来。
    _it0 = iter(rest[1:])
    for _a in _it0:
        if _a in ("--prog", "--port", "--cap"):
            if next(_it0, None) is None:
                sys.exit(T("deploy: %s 后面要跟一个值", "deploy: %s needs a value") % _a)
        elif _a not in ("--skip-weights", "--check"):
            sys.exit(T("deploy: 不认识的选项 %r(可用:--check --skip-weights --prog --port --cap)",
                       "deploy: unknown option %r (available: --check --skip-weights --prog --port --cap)") % _a)
    man = rest[0]
    if not os.path.isfile(man):
        man = M("models", "deploy", rest[0] + ".json")
        if not os.path.isfile(man):
            avail = sorted(f[:-5] for f in os.listdir(M("models", "deploy")) if f.endswith(".json"))
            print(T(f"deploy: 没有这份清单 {rest[0]!r}(找过 models/deploy/{rest[0]}.json)",
                    f"deploy: no such manifest {rest[0]!r} (looked for models/deploy/{rest[0]}.json)"), file=sys.stderr)
            print(T("   现成的清单:", "   available manifests: ") + " ".join(avail), file=sys.stderr)
            print(T("   自己的模型还没有清单:Qwen2 checkpoint 或 cnn_classifier 规格用 python aivado.py new 一条命令生成;"
                    "别的照 models/deploy/ 里任何一份写(bit、固件、权重各放哪个地址、结束标记)。",
                    "   your own model has no manifest yet: for a Qwen2 checkpoint or a cnn_classifier spec, python aivado.py new "
                    "makes one; otherwise copy the fields of any manifest in models/deploy/ "
                    "(bit, firmware, the load address of each weight file, the end marker)."),
                  file=sys.stderr)
            sys.exit(1)
    #   开串口之前先核对:清单本身读不了(空文件、JSON 写坏了、最外层不是对象、其实是一张层表)时一两行说明、退出码 2;
    #     然后核对固件、权重在不在,缺什么就不开串口。`--check` 只做这些核对(含串口在不在),不碰板子。
    sys.path.insert(0, M("scripts"))
    import prepare_model as _pm
    _pm.load_manifest(man)          # 清单本身有问题(空文件 / 写坏的 JSON / 其实是层表 / 缺必需字段):一两行说明,退出码 2
    _name = os.path.splitext(os.path.basename(man))[0]
    _po, _port, _cap = None, None, None
    _it0 = iter(rest[1:])
    for _a in _it0:
        if _a == "--prog":
            _po = next(_it0, None)
        elif _a == "--port":
            _port = next(_it0, None)
        elif _a == "--cap":
            _cap = next(_it0, None)
    #   --skip-weights 只跳过清单里标了 "skippable": true 的装载项;没标的照样经串口灌,
    #     所以逐项说出来:否则 VGG-16 那种 28 MB 的 blob 加了 --skip-weights 还要灌 5 分多钟,看上去像选项没生效。
    if "--skip-weights" in rest[1:]:
        for _ld in _pm.unskippable_loads(man):
            print(T("[deploy] --skip-weights 对 %s 不起作用:清单没有把它标成 \"skippable\": true,照样经串口灌 %s(约 %d 秒)",
                    "[deploy] --skip-weights does not apply to %s: the manifest does not mark it \"skippable\": true, "
                    "so it is loaded over the serial port anyway: %s (about %d s)")
                  % (_ld["tag"], _ld["size"], _ld["secs"]), flush=True)
    if "--check" in rest[1:]:
        rc = _pm.report(_name, man, _po, _cap)
        import doctor as _dr
        _ok, _what, _ = _dr.probe_serial()
        _want = _port or json.load(io.open(man, encoding="utf-8-sig")).get("port", "?")
        _plist = _what.replace(T("串口:", "serial ports: "), "")
        print(T("串口:清单要的是 %s;这台机器上%s", "serial: the manifest wants %s; this machine has %s")
              % (_want, (T("有 ", "") + _plist) if _ok else T("没有任何串口(板子没插 / 没上电,或驱动没装)",
                                                               "no serial port at all (board not plugged in / not powered, or no driver)")))
        if _ok and _want not in _what.split():
            print(T("   %s 不在其中 —— 换口:python aivado.py deploy %s --port <上面的某一个>(固件那一路是四个口里编号最大的)",
                    "   %s is not among them -- pick another: python aivado.py deploy %s --port <one of the above> "
                    "(the firmware UART is the highest-numbered of the four ports)") % (_want, _name))
            rc = rc or 1
        if not _ok:
            rc = rc or 1
        print(T("(--check 只核对,没有打开串口,没有碰板子。)",
                "(--check only checks: no serial port was opened, the board was not touched.)"))
        sys.exit(rc)
    _m0, _items = _pm.check(man, _po)
    _hard = _pm.blockers(_items, "--skip-weights" in rest[1:])
    if _hard:
        for _itm in _hard:
            print(T("[deploy] 缺 %s", "[deploy] missing %s") % _itm["path"], file=sys.stderr)
            print(T("[deploy]   生成:%s", "[deploy]   generate with: %s") % (_itm["how"] or T("(清单里没有记)", "(not recorded in the manifest)")),
                  file=sys.stderr)
        print(T("[deploy] 没有打开串口。逐项核对:python aivado.py prepare %s",
                "[deploy] serial port not opened. Item-by-item check: python aivado.py prepare %s") % _name, file=sys.stderr)
        sys.exit(1)
    #   开跑前先说清两件事:
    #     (1) deploy 不烧 bit。PS-DDR 模型由 load_sd_any.tcl 顺带烧,CNN 模型要自己先烧;忘了的话板上跑的是
    #         上一个模型的 bit,现象只是 `[ci8 TIMEOUT]` 或 "loader dead",看不出是 bit 不对。
    #     (2) build/ 里很容易有临时编的 -DPROF 固件;清单记了 firmware_md5 就核对这次真正要跑的那一份
    #         (有 --prog 时核对它)。
    #   这些提示都带 flush:子进程 runcap.ps1 直连控制台,输出被重定向时不 flush 就会印在捕获结束之后。
    _prog_override = None
    _it = iter(rest)
    for _a in _it:
        if _a == "--prog":
            _prog_override = next(_it, None)
    try:
        import hashlib
        _m = json.load(io.open(man, encoding="utf-8-sig"))
        _bp = _m.get("bit_program")
        if _bp:
            print(T("[deploy] 先确认板上是这颗 bit:%s", "[deploy] first make sure the board runs this bit: %s") % _m.get("bit", "?"), flush=True)
            print(T("[deploy]   烧它的命令:%s", "[deploy]   command to program it: %s") % _bp, flush=True)
        _md5 = _m.get("firmware_md5")
        _prog = _prog_override or _m.get("prog")
        _pp = _prog if (_prog and os.path.isabs(_prog)) else (M(*_prog.split("/")) if _prog else None)
        if _md5 and _pp and os.path.exists(_pp):
            _got = hashlib.md5(io.open(_pp, "rb").read()).hexdigest()
            if _got != _md5 and _prog_override:
                #   显式 --prog 就是要跑别的东西(常见:带 -DPROF 的诊断版)—— 说一声,不当错报
                print(T("[deploy] 注意:--prog 指定的是 %s,md5=%s ≠ 清单的交付版 %s",
                        "[deploy] note: --prog points to %s, md5=%s != the manifest's shipped build %s")
                      % (_prog, _got[:8], _md5[:8]), flush=True)
                print(T("[deploy]   (这是你自己指定的,不是错;板上 golden 要照交付版才算)",
                        "[deploy]   (you chose it, so this is not an error; the on-board golden check only counts for the shipped build)"),
                      flush=True)
            elif _got != _md5:
                print(T("[deploy] ⚠ 固件 md5 与清单不符:盘上=%s 清单=%s",
                        "[deploy] ⚠ firmware md5 does not match the manifest: on disk=%s manifest=%s") % (_got[:8], _md5[:8]),
                      flush=True)
                print(T("[deploy]   build/ 里多半躺着临时编的版本;要交付版就重跑 firmware_build:",
                        "[deploy]   build/ probably holds a temporary build; for the shipped one re-run firmware_build:"),
                      flush=True)
                print("[deploy]   %s" % str(_m.get("firmware_build", "?")).split("   ")[0],
                      flush=True)
    except Exception as _e:                      # 提示失败绝不能挡住部署
        print(T("[deploy] (提示信息读取失败:%s)", "[deploy] (could not read the hints: %s)") % _e, flush=True)
    #   开串口之前先在 Python 这边试开一下,打不开就按当前语言说清是不存在还是被占用(runcap.ps1 只能打 ASCII 英文,
    #     出错时是 .NET 的原始异常)。打得开就立刻关掉,照旧交给 runcap.ps1;没装 pyserial 就跳过这一步。
    _port = None
    _it2 = iter(rest[1:])
    for _a in _it2:
        if _a == "--port":
            _port = next(_it2, None)
    try:
        _port = _port or json.load(io.open(man, encoding="utf-8-sig")).get("port")
        import serial
        import serial.tools.list_ports
        try:
            serial.Serial(_port, timeout=0).close()
        except serial.SerialException as _e:
            _have = sorted(p.device for p in serial.tools.list_ports.comports())
            if _port in _have:
                print(T("[deploy] 串口 %s 在这台电脑上,但被别的程序占着(串口终端、另一个 deploy、demo 服务等)。",
                        "[deploy] serial port %s exists on this PC but is IN USE by another program "
                        "(a serial terminal, another deploy, a demo server, ...).") % _port, file=sys.stderr)
                print(T("[deploy] 关掉占着它的程序再重试。没有向板子发送任何东西。",
                        "[deploy] close whatever holds it, then retry. Nothing was sent to the board."), file=sys.stderr)
            else:
                print(T("[deploy] 这台电脑上没有串口 %s。现有的口:%s",
                        "[deploy] there is no serial port %s on this PC. Ports present: %s")
                      % (_port, " ".join(_have) or T("(一个都没有:板子没插 / 没上电,或 CP2108 驱动没装)",
                                                      "(none: board not plugged in / not powered, or the CP2108 driver is missing)")),
                      file=sys.stderr)
                print(T("[deploy] 换口重试:python aivado.py deploy %s --port <上面列的口>",
                        "[deploy] retry with: python aivado.py deploy %s --port <one of the ports above>") % _name, file=sys.stderr)
            sys.exit(1)
    except ImportError:
        pass
    sys.stdout.flush()                           # 子进程直连控制台,这里不 flush 就会晚于它
    args = ["powershell.exe", "-ExecutionPolicy", "Bypass", "-File", M("fpga", "board", "runcap.ps1"), "-Manifest", man]
    #   MX 的 LLM 清单(2026-12-15 owner 定)不逐个比 token,改用 teacher-force 判据(清单 golden_check 段,
    #     models/mx/mx_teacher_force.py):runcap.ps1 只判跑没跑完,把串口文本写进 _tf_log,跑完再由它判。
    _tf_log = None
    try:
        if json.load(io.open(man, encoding="utf-8-sig")).get("golden_check"):
            _tf_log = M("sdk", "baremetal", "build", "deploy_%s.txt" % _name)
            os.makedirs(os.path.dirname(_tf_log), exist_ok=True)
            args += ["-LogOut", _tf_log]
    except (OSError, ValueError):
        pass
    it = iter(rest[1:])
    for a in it:
        if a == "--skip-weights":
            args.append("-SkipWeights")
        elif a == "--check":
            pass                                 # 上面已经处理并退出了;留着只为不被当成未知选项
        elif a == "--prog":
            args += ["-Prog", next(it)]
        elif a == "--port":
            args += ["-Port", next(it)]
        elif a == "--cap":
            args += ["-CapSec", next(it)]
        else:
            sys.exit(f"deploy: unknown option {a!r}")
    rc = subprocess.run(args).returncode
    #   teacher-force 判据:0 过,5 不过,7 没判(板上的串不在清单 accepted 表里、这台机器又跑不了参考)
    if rc == 0 and _tf_log:
        sys.stdout.flush()
        rc = subprocess.run([sys.executable, M("models", "mx", "mx_teacher_force.py"), man, _tf_log]).returncode
        if rc == 7:
            print(T("[deploy] 跑完了,但 token 没判:要 MX 参考(torch + transformers + HF 目录),见上一行。",
                    "[deploy] the run finished but the tokens were not judged: the MX reference is needed "
                    "(torch + transformers + the HF directory), see the line above."), file=sys.stderr)
            sys.exit(7)
    #   runcap.ps1 的判定(起):5 = 清单 "expect" 里有行没出现(结果不对),6 = "until" 那行没等到(没跑完)。
    #     这两种不是缺工具,不指 doctor;最常见的原因是板上烧的不是清单那颗 bit。
    if rc in (5, 6):
        _bp = ""
        try:
            _bp = str(json.load(io.open(man, encoding="utf-8-sig")).get("bit_program", "")).split("   ")[0]
        except Exception:
            pass
        print(T("[deploy] ★板上结果与清单的 golden 不符(上面 [verdict] 那几行)。" if rc == 5 else
                "[deploy] ★程序没有跑完(没等到清单 until 那一行)。",
                "[deploy] ★the result on the board does not match the manifest's golden (see the [verdict] lines above)." if rc == 5 else
                "[deploy] ★the program did not finish (the manifest's until line never came)."), file=sys.stderr)
        print(T("[deploy]   最常见的原因:板上烧的不是这份清单的 bit(别人换过 bit,或上一次烧的是另一个模型的)。先烧一次再跑:",
                "[deploy]   most common cause: the board runs a different bit than this manifest's (someone swapped it, or the last "
                "program was for another model). Program it, then run again:"), file=sys.stderr)
        if _bp:
            print("[deploy]     %s" % _bp, file=sys.stderr)
        sys.exit(rc)
    sys.exit(hint_on_fail("deploy", rc))


#   总帮助里 check 那一行的项数 / 组数从 check_all 自己的清单数出来,不写死;
#     数不出来时(比如 scripts/ 被裁过)就不印数。`-h/--help` 退出码 0,用错了才是非 0。
def _check_counts():
    try:
        sys.path.insert(0, M("scripts"))
        import check_all as _ca
        return str(len(_ca.CHECKS)), str(len({v for v in _ca.GROUP_OF.values()}))
    except Exception:
        return None, None


def usage(rc=1):
    print(T("用法:python aivado.py <命令> [参数…]\n\n命令:", "usage: python aivado.py <command> [args...]\n\ncommands:"))
    _n, _g = _check_counts()
    for c, (_, desc) in CMDS.items():
        if "__NCHK__" in desc:
            desc = (desc.replace(_NCHK_PH, T("%s 项分 %s 组", "%s checks in %s groups") % (_n, _g))
                    if _n else desc.replace(_NCHK_PH, T("分", "grouped")))
        print(f"  {c:12s} {desc}")
    print(T("\n三条路(现在各自独立,不是一条管道):探索和生成 import-hf | import-torch -> dse -> generate(quickstart 一条命令走完,gui 是画布);"
            "\n  出 bit:build <仓库里有 recipe 的模型>(它不读 generate 的导出目录);上板:new(自己的权重)-> prepare -> deploy",
            "\nthree paths (separate today, not one pipe): explore and generate: import-hf | import-torch -> dse -> generate "
            "(quickstart does it in one command; gui is the canvas);"
            "\n  bitstream: build <a model that has a recipe in this repo> (it does not read a generate output); "
            "board: new (your own weights) -> prepare -> deploy"))
    print(T("每条命令自己的选项:python aivado.py <命令> --help;版本:python aivado.py --version",
            "options of a command: python aivado.py <command> --help; version: python aivado.py --version"))
    print(T("层表和固件规格两种 JSON 的格式:docs/层表与固件规格-格式.md", "format of the two JSON files (layer table, firmware spec): docs/层表与固件规格-格式.md"))
    print(T("自己的权重上现成的 bit:new -> prepare -> deploy", "your own weights on a shipped bit: new -> prepare -> deploy"))
    print(T("第一次用?先跑:python aivado.py doctor       (这台机器能做哪几件事,几秒)",
            "first time?  run: python aivado.py doctor       (what this machine can do, a few seconds)"))
    print(T("              再跑:python aivado.py quickstart   (一条命令走完 DSE → 生成工程 → RTL 仿真,1 ~ 2 分钟)",
            "        then run: python aivado.py quickstart   (one command: DSE → generate project → RTL simulation, 1-2 min)"))
    print(T("              上板:python aivado.py prepare --all (每个模型的 bit / 固件 / 权重还差什么)",
            "    for the board: python aivado.py prepare --all (what each model still lacks: bit / firmware / weights)"))
    print(T("语言:默认中文;英文输出加 --lang en(放在命令前后都行)或设环境变量 AIVADO_LANG=en",
            "language: Chinese by default; English with --lang en (before or after the command) or env AIVADO_LANG=en"))
    sys.exit(rc)


#   import-hf / dse / generate 的输入路径不存在时:说清哪个路径不存在,并列出现成可用的规格,退出码 1。
def _list_specs(which=("nets", "hf_configs")):
    out = []
    for d, tag in (("nets", "models/nets"), ("hf_configs", "models/hf_configs")):
        if d not in which:
            continue
        p = M("models", d)
        if os.path.isdir(p):
            names = sorted(f for f in os.listdir(p) if f.endswith(".json"))
            if names:
                out.append("  %s/  %s" % (tag, "  ".join(names)))
    return out


def check_spec_arg(cmd, rest):
    """import-hf / dse / generate 的第一个位置参数是模型规格 —— 先确认它在。"""
    #   位置参数里的第一个是规格。带值的选项后面那个词不算(`dse --example transformer`、`--board genesys2`、`-o x.json`)。
    valued = {"dse": ("--top", "--fixed-hw", "--board", "--lut"), "import-hf": ("-o", "--out", "--token")}.get(cmd, ())
    pos, i = [], 0
    while i < len(rest):
        a = rest[i]
        if a in valued:
            i += 2
            continue
        if a == "--example" and i + 1 < len(rest) and rest[i + 1] in ("cnn", "transformer"):
            i += 2
            continue
        if not a.startswith("-"):
            pos.append(a)
        i += 1
    if not pos:
        return rest                             # 没给参数:交给下游的 argparse 打 usage
    p = pos[0]
    if os.path.exists(p):
        return rest
    #   收层表的命令都既认路径,也认 models/nets/ 里的裸名(带不带 .json 都行)。
    import aivado_io
    sub = "hf_configs" if cmd == "import-hf" else "nets"
    hit, _tried = aivado_io.resolve_named(p, sub)
    if hit:
        i = rest.index(p)
        return rest[:i] + [hit] + rest[i + 1:]
    print(T("aivado %s: 找不到 %r", "aivado %s: not found: %r") % (cmd, p), file=sys.stderr)
    if os.path.isabs(p) or os.sep in p or "/" in p:
        print(T("   (按当前目录 %s 解析)", "   (resolved against the current directory %s)") % os.getcwd(), file=sys.stderr)
    specs = _list_specs(("hf_configs",) if cmd == "import-hf" else ("nets",))
    if specs:
        print(T("   现成的 HF config(可以只写名字):", "   ready-made HF configs (the bare name is enough):") if cmd == "import-hf"
              else T("   现成的层表(可以只写名字):", "   ready-made layer tables (the bare name is enough):"), file=sys.stderr)
        for ln in specs:
            print(ln, file=sys.stderr)
    if cmd == "import-hf":
        print(T("   import-hf 收的是 HF 的 **checkpoint 目录**或 **config.json 路径**;"
                "不需要权重文件,只读 config.json。",
                "   import-hf takes an HF **checkpoint directory** or a **config.json path**; "
                "no weight files needed, it only reads config.json."), file=sys.stderr)
    sys.exit(1)


def _take_generate_args(rest):
    """generate 的参数:两个位置参数(层表、目标目录)+ --force / --fixed-hw K=V,…;选项放在位置参数前后都行。
    返回 (位置参数, 选项列表);写得不对时印一行说明并退出 2。"""
    pos, opts, i = [], [], 0
    while i < len(rest):
        a = rest[i]
        if a in ("--force", "--strict-assurance"):
            opts.append(a)
        elif a.startswith("--strict-assurance="):
            if a.split("=", 1)[1] not in ("cost-checked", "trusted-cost"):
                print(T("generate: --strict-assurance=%s 不认识;LEVEL 是 cost-checked(A 级,缺省)或 trusted-cost(B 级)",
                        "generate: --strict-assurance=%s: LEVEL is cost-checked (Level A, default) or trusted-cost (Level B)")
                      % a.split("=", 1)[1], file=sys.stderr)
                sys.exit(2)
            opts.append(a)
        elif a == "--fixed-hw" or a.startswith("--fixed-hw="):
            v = a.split("=", 1)[1] if "=" in a else (rest[i + 1] if i + 1 < len(rest) else None)
            if v is None or v.startswith("--"):
                print(T("generate: --fixed-hw 后面要跟 键=值,例:--fixed-hw Tout=16,Tin=16", "generate: --fixed-hw needs key=value, "
                        "e.g. --fixed-hw Tout=16,Tin=16"), file=sys.stderr)
                sys.exit(2)
            opts += ["--fixed-hw", v]
            i += 0 if "=" in a else 1
        elif a.startswith("-") and len(a) > 1:
            print(T("generate: 不认识的选项 %r(可用:--fixed-hw K=V,…、--force、--strict-assurance[=LEVEL];别的板子的预算只能在 dse --board 里看估计)",
                    "generate: unknown option %r (available: --fixed-hw K=V,..., --force, --strict-assurance[=LEVEL]; other boards' budgets are estimate-only, "
                    "see dse --board)") % a, file=sys.stderr)
            sys.exit(2)
        else:
            pos.append(a)
        i += 1
    return pos, opts


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "help":        # `aivado.py help [命令]` 等同 --help
        sys.argv[1:] = ([sys.argv[2], "--help"] + sys.argv[3:]) if len(sys.argv) > 2 else ["--help"]
    if len(sys.argv) > 1 and sys.argv[1] in ("--version", "-V", "version"):
        print(version_text())
        sys.exit(0)
    if len(sys.argv) > 1 and sys.argv[1] not in ("-h", "--help") and sys.argv[1] not in CMDS:
        #   输错命令:一行说清哪个词不认识、最像哪个、去哪看全部(不印整页帮助,免得把这一行顶出屏幕)
        import difflib
        near = difflib.get_close_matches(sys.argv[1], list(CMDS), n=1)
        print(T("aivado: 没有 %r 这个命令%s。全部命令:python aivado.py --help",
                "aivado: there is no command %r%s. All commands: python aivado.py --help")
              % (sys.argv[1], (T(";是不是 %s?", "; did you mean %s?") % near[0]) if near else ""), file=sys.stderr)
        sys.exit(2)
    if len(sys.argv) < 2 or sys.argv[1] in ("-h", "--help"):
        #   问帮助 = 成功(0);没给命令 = 用错了(1)
        usage(0 if len(sys.argv) > 1 else 1)
    cmd, rest = sys.argv[1], sys.argv[2:]
    want_help = any(a in ("-h", "--help") for a in rest)
    if cmd == "deploy":
        deploy(rest)
    if cmd in ("import-hf", "dse") and rest and not want_help:
        rest = check_spec_arg(cmd, rest)
    if cmd == "gui":
        if rest and not want_help:
            print(T("aivado gui: 没有命令行选项(收到 %s)。直接跑 python aivado.py gui;画布文件在界面里用「打开」。",
                    "aivado gui: takes no command-line options (got %s). Run python aivado.py gui; open canvas files from inside the GUI.")
                  % " ".join(rest), file=sys.stderr)
            sys.exit(2)
        if want_help:                                      # `gui --help` 只印说明,不开窗口
            print(T("用法:python aivado.py gui", "usage: python aivado.py gui"))
            print(T("  打开算子画布 GUI(没有命令行选项)。要原生 Windows 的 Python + PySide6 + NodeGraphQt;说明见 gui/README_node_editor.md。",
                    "  opens the operator-canvas GUI (no command-line options). Needs a native Windows Python with PySide6 + "
                    "NodeGraphQt; see gui/README_node_editor.md."))
            sys.exit(0)
        check_gui_deps()
    script = CMDS[cmd][0]
    if cmd == "generate":                                  # dse_to_build's CLI shape: <net> --generate <dest> [opts]
        pos, opts = ([], []) if want_help else _take_generate_args(rest)
        if want_help or len(pos) != 2:
            if not want_help and len(pos) > 2:
                print(T("generate: 只要两个位置参数(层表、目标目录),多出来的:%s", "generate: takes two positional arguments "
                        "(layer table, destination); unexpected: %s") % " ".join(pos[2:]), file=sys.stderr)
            print(T("用法:python aivado.py generate <层表.json|名字> <目标目录> [--fixed-hw K=V,…] [--force] [--strict-assurance[=LEVEL]]",
                    "usage: python aivado.py generate <net.json|name> <dest_dir> [--fixed-hw K=V,...] [--force] [--strict-assurance[=LEVEL]]"))
            print(T("  <层表>       层表文件,或 models/nets/ 里的名字(resnet20、vgg16 …;格式见 docs/层表与固件规格-格式.md;自己的 HF 模型先用 import-hf 转)\n"
                    "  <目标目录>   导出到哪个目录(必须给;不存在会新建。相对路径按当前目录算 —— 建议放在仓库外面)\n"
                    "  --fixed-hw   硬件由你定,不由 DSE 选:Tout=16,Tin=16 这种写法(和 dse --fixed-hw 相同)。导出的是你钉的阵列;\n"
                    "               超出 ZCU102 预算时会提醒,但照样导出\n"
                    "  --force      目标目录已经有东西时仍然导出(同名文件被覆盖,别的文件留着);不加就拒绝\n"
                    "  --strict-assurance[=LEVEL]  先把 DSE 的候选表交给 Lean 检查器(lake exe dsecert:自己枚举定义域、查合法性、重做选择);\n"
                    "               LEVEL = cost-checked(缺省,A 级:Lean 还重算每一项代价和预算)或 trusted-cost(B 级:代价表是信任的,\n"
                    "               合同里逐项列出信任了哪些代价项 / 表和它们的 sha256);检查不过、级别不够、或没有 Lean(WSL)就不生成;\n"
                    "               结论写进 selection_certificate.json 和保证合同\n"
                    "  不给 --fixed-hw 时硬件按 ZCU102 的预算由 DSE 选;想先看选了什么,用 python aivado.py dse <层表> --brief",
                    "  <net.json>   a layer-table file, or a name from models/nets/ (resnet20, vgg16 ...; format in "
                    "docs/层表与固件规格-格式.md (bilingual); convert your own HF model with import-hf first)\n"
                    "  <dest_dir>   where to export (required; created if missing. A relative path is resolved against the "
                    "current directory -- keeping it outside the repository is recommended)\n"
                    "  --fixed-hw   you choose the hardware instead of the DSE: Tout=16,Tin=16 (same syntax as dse --fixed-hw). "
                    "The array you pin is what gets exported;\n"
                    "               a warning is printed if it exceeds the ZCU102 budget, but it is exported anyway\n"
                    "  --force      export even if the destination already has content (files of the same name are replaced, "
                    "others kept); refused without it\n"
                    "  --strict-assurance[=LEVEL]  first hand the DSE candidate table to the Lean checker (lake exe dsecert: it "
                    "enumerates the domain, checks legality and redoes the selection);\n"
                    "               LEVEL = cost-checked (default, Level A: Lean also recomputes every cost term and the budget) "
                    "or trusted-cost (Level B: the cost table is trusted;\n"
                    "               the contract lists exactly which cost terms / tables are trusted, with their sha256);\n"
                    "               refuses to generate if the check fails, the level is below LEVEL, or Lean (WSL) is missing; "
                    "the verdict goes into selection_certificate.json and the assurance contract\n"
                    "  without --fixed-hw the DSE picks the hardware for the ZCU102 budget; to see the choice first run "
                    "python aivado.py dse <net> --brief"))
            sys.exit(0 if want_help else 2)
        pos = check_spec_arg(cmd, pos)
        rest = [pos[0], "--generate", pos[1]] + opts
    r = subprocess.run([sys.executable, script] + rest)
    #   generate 成功后印「下一步」:导出目录里实际有的 run_*.sh(去目录里找,不写死)和出 bit 的两条路。
    if cmd == "generate" and r.returncode == 0:
        next_steps(rest)
    sys.exit(hint_on_fail(cmd, r.returncode))


#   GUI 的依赖先在这里查一遍:gui/acc_app.py 直接 import PySide6,没装时只会看到 ModuleNotFoundError,
#     而正确的装法并不显然(必须是原生 Windows 的 Python;WSL / WSLg 跑不起来)。缺什么就把装法印出来。
def check_gui_deps():
    import importlib.util
    missing = [m for m in ("PySide6", "NodeGraphQt") if importlib.util.find_spec(m) is None]
    if not missing:
        return
    print(T("aivado gui: 缺依赖 %s(用的是 %s)", "aivado gui: missing dependencies %s (interpreter: %s)")
          % (", ".join(missing), sys.executable),
          file=sys.stderr)
    print(T("   装法(必须是**原生 Windows** 的 Python;WSL / WSLg 跑不起来,别在那条路上花时间):",
            "   install (must be a **native Windows** Python; WSL / WSLg does not work, don't spend time there):"),
          file=sys.stderr)
    print('     winget install Python.Python.3.12', file=sys.stderr)
    print('     py -3.12 -m pip install PySide6-Essentials NodeGraphQt "setuptools<81"',
          file=sys.stderr)
    print(T("   然后用同一个解释器跑:py -3.12 aivado.py gui", "   then run it with the same interpreter: py -3.12 aivado.py gui"),
          file=sys.stderr)
    print(T("   不想装 GUI 也能用全部其余能力:python aivado.py quickstart / dse / generate / deploy",
            "   everything else works without the GUI: python aivado.py quickstart / dse / generate / deploy"),
          file=sys.stderr)
    sys.exit(1)


#   依赖外部工具的命令失败时,补一行指向 doctor。import-hf / dse / generate 是纯 Python,失败多半是参数或规格的问题;
#   check 失败是仓库自身的问题 —— 这几个不指 doctor,免得把人带偏。
_TOOL_CMDS = ("quickstart", "deploy", "gui")


def hint_on_fail(cmd, rc):
    #   rc == 2 是 argparse 的用法错误(`--bogus-flag` 之类),不是缺工具,不指 doctor。
    if rc and rc != 2 and cmd in _TOOL_CMDS:
        print(T("\n(这台机器缺哪件工具?`python aivado.py doctor` —— 几秒,只探测,不装不改)",
                "\n(which tool is this machine missing? `python aivado.py doctor` -- a few seconds, only probes, installs/changes nothing)"),
              file=sys.stderr)
    return rc


def next_steps(rest):
    dest = rest[2] if len(rest) > 2 and rest[1] == "--generate" else None
    if not dest or not os.path.isdir(dest):
        return
    #   run_sim.sh 排第一(它是主入口);run_mnist.sh 不列:它在仿真里跑不出结论(实测 28 分钟后「判不了」),
    #   不该和能出 PASS / FAIL 的并排当「下一步」推荐。脚本还在导出目录里,README 里有说明。
    runs = sorted((f for f in os.listdir(dest) if f.startswith("run_") and f.endswith(".sh") and f != "run_mnist.sh"),
                  key=lambda f: (f != "run_sim.sh", f))
    rows = []
    for f in runs:
        rows.append(("bash " + f,
                     {"run_sim.sh": T("一键编译 RTL + 编裸机驱动 + 跑 golden 逐元素比对,"
                                      "末尾给 PASS/FAIL 结论(要 Verilator ≥5.0;Windows 上在 WSL 里跑);"
                                      "不带参数跑最快出结论的一个(有自包含的台就不到一分钟;否则先编整颗 SoC,约 2 ~ 3 分钟);"
                                      "`bash run_sim.sh all` 把所有功能跑完给一张表,`--help` 列出各功能大约多久",
                                      "one step: compile the RTL + build the bare-metal driver + compare every element "
                                      "with the golden reference, PASS/FAIL at the end (needs Verilator ≥5.0; on Windows run it in WSL); "
                                      "with no argument it runs the function that reaches a verdict fastest (under a minute if the project "
                                      "has a self-contained testbench; otherwise the whole SoC is built first, about 2-3 min); "
                                      "`bash run_sim.sh all` runs every function and prints a table, `--help` lists how long each takes")}.get(
                          f, T("该算子的自包含 tb(端到端 golden 位级比对)",
                               "self-contained testbench for this operator (end-to-end bit-exact golden comparison)"))))
    if os.path.exists(os.path.join(dest, "README.md")):
        rows.append(("cat README.md", T("目录结构 / 控制窗口 CSR 基址 / 两块板的上板步骤",
                                        "directory layout / control-window CSR base addresses / board bring-up steps for both boards")))
    #   两块板不是等价的两个选项:ZCU102 那份 build_stage2.tcl 的宏是导出器按本模型的 DSE 结果写的;
    #     Genesys2 那份保持它自己上板验过的档位(五算子 / Tout 8 / 25 MHz),因为 DSE 是对着 ZCU102 的预算搜的。
    #     两块板第一次都要先生成板级 IP(Genesys2:MIG + axi_cdc;ZCU102:axi_cdc 三件);`--stage-only` 只摆好 staging 目录,不跑 Vivado。
    for b, hint in (("fpga/zcu102/scripts/run_stage2.sh",
                     T("用这个导出目录里的 RTL 出 ZCU102 的 bit(本模型选定的那套档位;板级顶层是纯 PS 平台)—— 首次须先生成 axi_cdc / axi_cdc256 / axi_dwconv IP;%s",
                       "build the ZCU102 bitstream from the RTL in this export directory (the tier chosen for this model; the board top is the pure-PS platform) -- the first time, "
                       "generate the axi_cdc / axi_cdc256 / axi_dwconv IP first; %s") % BIT_TIME),
                    ("fpga/genesys2/scripts/run_stage2.sh",
                     T("出 Genesys2 的 bit —— ⚠用的是这块板自己验过的档位,不是本模型 DSE 的"
                       "(换片子要重跑 DSE,理由写在那个脚本头上);首次须先生成 DDR3/axi_cdc IP",
                       "build the Genesys2 bitstream -- ⚠uses the tier verified on that board, not this model's DSE choice "
                       "(another FPGA needs a new DSE run; the reason is in that script's header); the first time, generate the DDR3/axi_cdc IP first"))):
        if os.path.exists(os.path.join(dest, *b.split("/"))):
            rows.append(("bash " + b, hint))
    w = max(len(c) for c, _ in rows) if rows else 0
    print("\n" + "=" * 70)
    print(T("下一步(都在导出目录里跑):", "next steps (all run inside the export directory):"))
    print("  cd %s" % dest)
    for c, hint in rows:
        print("  %-*s  # %s" % (w, c, hint))
    if any("run_stage2.sh" in c for c, _ in rows):
        print(BIT_ROUTES)                                    # 两条出 bit 的路各管什么(和 prepare / doctor / README 同一句)
    print("=" * 70)


if __name__ == "__main__":
    main()
