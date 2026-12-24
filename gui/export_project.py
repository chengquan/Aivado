#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""export_project.py —— QSoC007_AXI 工程「全量导出 + 按功能分类」。

GUI 选好算子 → 「导出工程」→ 调本模块:
  1) 用 gen_acc_top.py 按算子 key 生成参数化双 crossbar 顶层。
  2) 全量拷贝所有 RTL(280 文件)+ CPU/SoC + MCU 裸机 + 仿真环境,
     但**按功能重新分类摆放**到清晰的文件夹(每个算子一个、MCU 一个、仿真一个…)。
  3) 生成一份 build/run 脚本(指向新分类路径)+ README + 文件清单。

设计要点:
  - 算子目录间有跨依赖(如 ops/softmax 用 ops/conv 的 Argmax),
    全量导出天然满足依赖;分类只是物理摆放,不影响编译。
  - 导出版用一个 filelist(rtl.f)收齐所有 .v/.sv,避免分类后路径混乱。

可独立调用:
  python3 export_project.py --keys conv,elem,matrix --dest /path/to/out
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys

# Windows 兼容:强制 UTF-8 IO,否则含中文注释的生成/打印在 cp1252 控制台/管道下崩(export 断)。
#   os.environ 覆盖子进程(gen_acc_top 等)的 stdout 编码;reconfigure 修当前进程。
os.environ.setdefault("PYTHONIOENCODING", "utf-8")
os.environ.setdefault("PYTHONUTF8", "1")
try:
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
except Exception:
    pass

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
SRC = os.path.join(ROOT, "src")
ACC = os.path.join(SRC, "operator")
GEN = os.path.join(ACC, "top", "gen_acc_top.py")

#   导出日志(say)的中英两套:两参数的 T(中文, English),默认中文,AIVADO_LANG=en 出英文。
#   GUI 导出时 acc_win_export 会按 GUI 当前语言临时设 aivado_i18n.LANG(T 每次调用时读它)。
#   和 gui/i18n.py 那个单参数查表的 T() 不是一回事;scripts/check_gui_i18n.py 只查单参数的。
try:
    from aivado_i18n import T  # noqa: E402
except ImportError:
    sys.path.append(os.path.join(ROOT, "scripts"))
    from aivado_i18n import T  # noqa: E402


def _cur_lang():
    """现在的输出语言("zh" / "en")。每次现取:GUI 导出时 acc_win_export 会临时改 aivado_i18n.LANG。"""
    import aivado_i18n
    return aivado_i18n.LANG

# 控制窗口分配器与生成器共用同一个实现(gen_acc_top.assign_ctrl_windows),
# 保证 GUI 展示 / 生成顶层 / acc_addr_map.h(固件的窗口号来源)三方永远同配。
sys.path.insert(0, os.path.dirname(GEN))
from gen_acc_top import assign_ctrl_windows, MAX_CTRL_WIN  # noqa: E402
from acc_common import window_gaps, window_table  # noqa: E402  窗口表按算子组成员展开(GUI 预览 / 地址映射同一份)
import gen_acc_top as _GEN  # noqa: E402  算子注册表(ops_builtin.json)的读取入口:
#   _OP_INST 与 DISABLE_* 清单都从它派生,避免在本文件里手抄一份而漂移。

# ---- 算子 key → (源 RTL 目录, 导出文件夹名, AXI 壳顶层文件)。与 gen_acc_top.OP_LIBRARY 对齐。----
#   shell = 该算子的 AXI 顶层壳(模块 <mod>,例化算子核 + 接 S_AXI/M_AXI),作为算子文件夹的顶层。
# ---- 内置算子归档信息:从 gui/ops_builtin.json(唯一真相源)加载----
#   每算子 export 段:src_dir(源RTL目录)/mcif_hint/tbs/drvs;out/mod/shell 可省略走缺省推导
#   (out=op_<key>;mod=gen.mod;shell=<src_dir>/<mod>.v,即文件名 = 壳模块名 <op>_shell),写显式值则优先。
#   src_dir 可以是一个目录,也可以是目录列表:算子组(matrix、elem)= group/<组> + 各成员的 ops/<算子>,
#   壳在第一项里(group/matrix/matrix_group.v);导出时每项进 core/<目录名>/。
def _load_builtin_export():
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "ops_builtin.json"),
              encoding="utf-8") as f:
        return {k: v for k, v in json.load(f).items() if not k.startswith("__")}


def _src_dirs(src_dir):
    """export.src_dir 统一成列表(一个目录写字符串,算子组写列表)。"""
    return [src_dir] if isinstance(src_dir, str) else list(src_dir)


def _default_shell(src_dir, mod, key):
    """没写 export.shell 时的壳文件:先找 <src_dir>/<mod>.v(文件名 = 模块名;src_dir 是列表时取第一项),
    没有再退回旧命名 <src_dir>/Yokatta_acc_<key>.v(早期注册的自定义算子还这样叫,只认不新写)。"""
    acc = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src", "operator")
    src_dir = _src_dirs(src_dir)[0]
    new = src_dir + "/" + mod + ".v"
    old = src_dir + "/Yokatta_acc_" + key + ".v"
    if not os.path.isfile(os.path.join(acc, new)) and os.path.isfile(os.path.join(acc, old)):
        return old
    return new


_BUILTIN = _load_builtin_export()
OP_DIRS = {k: {"src_dir": _src_dirs(e["export"]["src_dir"]),
               "out": e["export"].get("out", "op_" + k),
               "mod": e["export"].get("mod", e["gen"]["mod"]),
               # 壳文件名 = 壳模块名(<op>_shell.v);旧命名只作兜底(见 _default_shell)
               "shell": e["export"].get("shell", _default_shell(e["export"]["src_dir"],
                                                               e["export"].get("mod", e["gen"]["mod"]), k)),
               # 内置算子也读 common(src_dir 之外的额外依赖):融合算子 convdw 的壳派生自 convint8,
               #   依赖整棵 ops/conv + ops/dw,不读这个字段导出的工程编译时找不到模块。
               "common": list(e["export"].get("common", []) or []),
               # headers:算子 RTL include 的、src_dir 之外的头文件;别的算子没把同名文件带进来时才单拷(_copy_operator_dirs 最后一步)
               "headers": list(e["export"].get("headers", []) or [])}
           for k, e in _BUILTIN.items()}

# src/operator 下各目录 → 导出归类(算子专属的 ops/<算子>、group/<组> 在 OP_DIRS 里单列,其余归共享/互联)
#   top/          → interconnect(sysmemctrl 等;平铺顶层 aivado_acc_flat*.v 不拷,本工程的顶层由生成器写)
#   common/axi    → interconnect(通用 AXI 互联 IP:位宽转换器 resizer、N→1/1→N crossbar、
#                   common_axi_interconnect。与 GUI 的 AXI IP 节点一一对应)
#   common/mcif   → 拆:算子专用 MCIF 跟算子走;公共 MCIF 件归 shared_misc
#   common/misc、common/core、common/dma → shared_misc
#   common/fp     → shared_fp
SHARED_FP_DIR  = "common/fp"
INTERCONNECT_D = "top"
AXI_IP_D       = "common/axi"
MISC_DIRS      = ["common/misc", "common/core", "common/dma"]  # core:INT8 MAC 核(common_core_mac_int8);dma:各算子共用的读写 DMA

# mcif 里算子专用文件(按命名归到对应算子;其余=公共,归 shared_misc)
#   conv / convint8 自包含:专用 MCIF(conv_mcif)在 ops/conv/ 里,随 src_dir
#     一起导出,不从 mcif 认领 → hint 设成不匹配任何 mcif 文件的关键字。
#   pool:用公共的 mcif_rd_1r / mcif_wr_1w,它们和其余公共 MCIF 一起归 shared_misc。
MCIF_OP_HINT = {k: e["export"]["mcif_hint"] for k, e in _BUILTIN.items()}

# 算子 key → 私有 mem idx(内置;自定义算子从 custom_ops 合并)。用于 wrapper 删未用 mem 行。
#   pool 无外部 SRAM 口 → 空集(像 elem)。
MEM_OF_OP = {k: {mm["idx"] for mm in e["gen"].get("mems", [])} for k, e in _BUILTIN.items()}

# 算子 key → 它的 tb 目录集合。导出时只拷本次算子的 tb,没集成的算子 tb 不导出。
TB_OF_OP = {k: set(e["export"]["tbs"]) for k, e in _BUILTIN.items()}
# 公共 tb(不属任何算子,基础 SoC 验证),无论选什么算子都保留。
TB_COMMON = {"tb_soc"}

# 算子 key → 它的裸机驱动/示例文件名前缀集合。导出 examples/ 时只留本次算子的驱动。
DRV_OF_OP = {k: set(e["export"]["drvs"]) for k, e in _BUILTIN.items()}
# convint8 + pool 同在 → MNIST 全硬件驱动(跨这两算子)。
DRV_MNIST = {"acc_mnist_int8"}
# 公共示例(与具体算子无关:基础驱动 / 外设 / XIP / 通用自测),无论选什么都保留。
DRV_COMMON = {"gpio", "spi", "hello", "helloworld",
              "xip_hello", "xip_helloworld", "xip_instr"}

# 自定义算子的 verify 流程(key → "selfcontained"/"soc")+ tb 目录名,run_sim 用。
CUSTOM_VERIFY = {}


def _merge_custom_ops():
    """把 gui/custom_ops.json 的自定义算子合并进 OP_DIRS/MCIF_OP_HINT/MEM_OF_OP/CUSTOM_VERIFY。
    内置算子不被覆盖。导出时调用一次,使 --keys 里的自定义算子也能正确分类打包。"""
    try:
        sys_dir = os.path.dirname(os.path.abspath(__file__))
        import sys as _sys
        if sys_dir not in _sys.path:
            _sys.path.insert(0, sys_dir)
        import custom_ops
        specs = custom_ops.loaded_specs()
    except Exception:
        return
    for k, spec in specs.items():
        if k in OP_DIRS:        # 不覆盖内置
            continue
        if not spec.get("src_dir") or not spec.get("shell"):
            continue            # 缺导出必需字段的跳过(GUI 注册时会要求填)
        OP_DIRS[k] = {"src_dir": _src_dirs(spec["src_dir"]), "out": spec.get("out", f"op_{k}"),
                      "mod": spec.get("mod", ""), "shell": spec["shell"],
                      # src_dir / shell / common 的根(spec 的 rtl_root;没写 = operator,同内置算子)
                      "root": custom_ops.rtl_root_abs(spec),
                      # common:算子依赖的、在 src_dir 之外又不是内建共享目录(common/ 下
                      #   fp/mcif/misc/axi/core/dma)的额外 RTL 目录/文件(rtl_root 下相对路径)。
                      #   os.walk(src_dir) 扫不到这些 → 不拷会漏 → 编译 can't find module。
                      #   extra_dirs 是旧别名(向后兼容);两者合并。
                      "common": list(spec.get("common", []) or []) + list(spec.get("extra_dirs", []) or [])}
        MCIF_OP_HINT[k] = spec.get("mcif_hint", k)
        MEM_OF_OP[k] = {m["idx"] for m in spec.get("mems", [])}
        CUSTOM_VERIFY[k] = {"verify": spec.get("verify", "selfcontained"),
                            "tb_name": spec.get("tb_name", f"tb_{k}")}


def _copy_tree_flat(src_dir, dst_dir, exts=(".v", ".sv", ".vh"), skip=None, seen=None):
    """把 src_dir 下所有匹配文件拷到 dst_dir(保留相对子结构)。返回拷贝的文件数。
    skip:要跳过的文件【basename】集合 —— 用于算子 shell 与 src_dir 同目录时(如 pool:
    shell 和 core 都在 ops/pool),避免 shell 被 core 又拷一份造成 MODDUP 重复模块。
    seen:跨算子共用的「已导出 basename」集合(可选)。在里面的跳过,拷了的加进去 —— 几个算子单元
    共用同一棵 RTL 时(conv 的 FP 档 / INT8 档、融合壳 convdw 都用 ops/conv)只导出一份,否则全量编译报 MODDUP。"""
    skip = set(skip or ()) | set(seen or ())
    n = 0
    for root, _, files in os.walk(src_dir):
        # 排除 tb/:那里放的是仿真专用件,不属于导出工程的 RTL。例如 ops/conv/tb/fp16_stubs_for_int8_sim.v
        #   是给纯 INT8 仿真用的零值 FP16 桩,模块名与 common/fp/ 里的真模块相同,拷进去会重复定义。
        if os.sep + "tb" + os.sep in root + os.sep or root.endswith(os.sep + "tb"):
            continue
        for f in files:
            if f.endswith(exts) and f not in skip:
                if seen is not None:
                    seen.add(f)
                rel = os.path.relpath(os.path.join(root, f), src_dir)
                out = os.path.join(dst_dir, rel)
                os.makedirs(os.path.dirname(out), exist_ok=True)
                shutil.copy2(os.path.join(root, f), out)
                n += 1
    return n


def _copy_files(file_list, dst_dir):
    os.makedirs(dst_dir, exist_ok=True)
    n = 0
    for f in file_list:
        if os.path.exists(f):
            shutil.copy2(f, os.path.join(dst_dir, os.path.basename(f)))
            n += 1
    return n


def _widen_path_regs(v_file):
    """把 tb 里 $readmemh 用的路径 reg 从 [1023:0](128字符)扩到 [8191:0](1024字符),
    防止导出工程落在深目录时路径被截断、hex 读不进 DRAM(CPU 卡 pc=0)。
    只替换声明为路径用途的 reg(image_path/disk_path/flashimg_path/input_path/vcd_path 等),
    用保守规则:行里同时有 `reg [1023:0]` 和 `_path`。"""
    try:
        with open(v_file, encoding="utf-8", errors="ignore") as f:
            lines = f.readlines()
    except Exception:
        return
    changed = False
    out = []
    for ln in lines:
        if "[1023:0]" in ln and "_path" in ln:
            out.append(ln.replace("[1023:0]", "[8191:0]"))
            changed = True
        else:
            out.append(ln)
    if changed:
        with open(v_file, "w", encoding="utf-8") as f:
            f.writelines(out)


# 算子 key → 顶层例化实例名。从 gen_acc_top.OP_LIBRARY【派生】,不手抄 ——
#   手抄的表在新增算子时会跟不上,tb 白盒探针就定位不到新算子。
_OP_INST = {k: v["inst"] for k, v in _GEN.OP_LIBRARY.items() if v.get("inst")}

def _neutralize_tb_probes(v_file, keys):
    """tb 里的【白盒探针】常写死引用某算子内部层级(如 u_dut...u_conv.u_csb_lite.cmd_vld)。
    导出子集算子时,引用【未导出】算子(无对应 u_<op> 实例)的探针 wire → verilator can't-find 层级
    → 编译失败。这里把这类 wire 声明的右值换成宽度匹配的常量 0(探针只是调试观测,功能无关)。
    判定:wire 声明行的右值含 `.u_<未导出算子>.`(带前后点,避免误伤 u_convint8 命中 u_conv 等子串)。"""
    present = {_OP_INST[k] for k in keys if k in _OP_INST}
    absent  = set(_OP_INST.values()) - present
    if not absent:
        return
    try:
        with open(v_file, encoding="utf-8", errors="ignore") as f:
            lines = f.readlines()
    except Exception:
        return
    # wire 声明:  wire [W:0] name = <RHS>;   或  wire name = <RHS>;
    decl_re = re.compile(r"^(\s*wire\b\s*(\[[^\]]*\])?\s*[A-Za-z_]\w*\s*=\s*)(.+?)(;\s*)$")
    changed = False
    out = []
    for ln in lines:
        m = decl_re.match(ln)
        if m and any((".%s." % a) in m.group(3) for a in absent):
            # 右值换成宽度匹配常量:有位宽 [W:0] → '0(SV 全 0,自适应宽度);无位宽 → 1'b0。
            const = "'0" if m.group(2) else "1'b0"
            out.append("%s%s%s" % (m.group(1), const, m.group(4)))
            changed = True
        else:
            out.append(ln)
    if changed:
        with open(v_file, "w", encoding="utf-8") as f:
            f.writelines(out)


#   整目录拷贝(scripts/、sdk/、fpga/)不带 Python 缓存:否则导出树随「这台机器上跑没跑过检查」而变,
#     同一个模型两次导出不逐字节相同。
_IGNORE_CACHES = shutil.ignore_patterns("__pycache__", "*.pyc")


def _emit_gui_hier(dest, keys, periph_cut, defines, say, acc_file=None):
    """生成【与 GUI 画布层次绝对一致】的次顶层 RTL 到 dest/gui_hier/(biriscv_soc + RiscvSoc)。
    每个次顶层实例 ↔ 每个 GUI 节点,1:1;DRAM 是端口不是实例;RiscvSoc=CPU+外设+boot 一个子模块。
    纯 Python 结构内联/反抽(★不用 yosys),Vivado 综合与嵌套层次版逐颗对上(CNN 档 DSP=1165 一致)。
    ★acc_file=本工程【生成的】aivado_acc_flat(dest/rtl/interconnect/,含本次选中算子:CNN=convint8/pool、
      transformer=matrix/elem),从而 gui_hier 与工程自身完全自洽(而非用固定 CNN pc 变体)。
    ★放 dest/gui_hier/(不在 rtl/ 下),避免默认 build 的 rtl 文件表撞上重复 biriscv_soc 模块。非致命。"""
    try:
        sys.path.insert(0, os.path.join(HERE, "flatten"))
        import gen_gui_hier as _gh
        # 结构相关 define:显式 --defines 优先(dse_to_build 传的确切构建 defines);否则按 keys/periph 尽力重建。
        defs = set(defines or [])
        if not defs:
            if "convint8" in keys: defs.add("CI8_NARROW_ACC")
            # 守卫清单扫 RTL 得出,不手写(手写的表在加新算子时会漏补,与 dse_to_build 同一个道理)。
            for k in _GEN.guardable_keys(os.path.join(ACC, "aivado_acc_flat_pc.v")):
                if k not in keys: defs.add("DISABLE_%s" % k.upper())
            if "convint8" not in keys: defs.add("DISABLE_CONVINT8")   # flat.v(LLM 线)才有这个守卫
            for p, mac in (("spi", "DISABLE_SPI"), ("gpio", "DISABLE_GPIO")):
                if periph_cut and p in periph_cut: defs.add(mac)
        outdir = os.path.join(dest, "gui_hier")
        # 用本工程生成的 acc(绝对路径;os.path.join 遇绝对路径自动取绝对),存在才用,否则回退默认 pc。
        acc = acc_file if (acc_file and os.path.isfile(acc_file)) else "src/operator/top/aivado_acc_flat_pc.v"
        b, r, st = _gh.gen(ROOT, defs, outdir, acc_file=acc)
        _write_gui_hier_build_tcl(outdir)
        say(T(f"[gui_hier] GUI 层次一致次顶层已生成 → gui_hier/{os.path.basename(b)} + {os.path.basename(r)}"
              f"(纯Python内联,无yosys;RiscvSoc 端口 {st.get('riscv_ports','?')})",
              f"[gui_hier] sub-top matching the GUI hierarchy generated → gui_hier/{os.path.basename(b)} + {os.path.basename(r)}"
              f" (pure-Python inlining, no yosys; RiscvSoc ports {st.get('riscv_ports','?')})"))
        say(T("[gui_hier] 顶替原嵌套 biriscv_soc.v+soc.v+aivado_acc_flat*.v 三件;见 gui_hier/README.md + build_gui_hier.tcl",
              "[gui_hier] replaces the nested biriscv_soc.v+soc.v+aivado_acc_flat*.v trio; see gui_hier/README.md + build_gui_hier.tcl"))
    except Exception as e:
        # ⚠ 这条不是"无所谓":跳过 = 本工程【没有与 GUI 画布层次一致的次顶层】,
        #   等于 GUI↔RTL 的对应关系在这个工程上不成立。最常见的原因是 -m 改了加速器顶层名
        #   (soc.v 例化的是字面名 aivado_acc_flat,改名后按名取模块会取到 None)。
        say(T(f"[gui_hier] ⚠ 未生成(GUI↔RTL 层次对应在本工程上不成立;主嵌套层次仍可综合):{e}"
              f"{'  ← 多半是 -m 改了加速器顶层名,去掉 -m 再导一次' if 'NoneType' in str(e) else ''}",
              f"[gui_hier] ⚠ not generated (the GUI↔RTL hierarchy mapping does not hold for this project; the main nested "
              f"hierarchy still synthesizes): {e}"
              f"{'  ← most likely -m renamed the accelerator top; export again without -m' if 'NoneType' in str(e) else ''}"))


def _write_gui_hier_build_tcl(outdir):
    """在 gui_hier/ 写一个综合校验 tcl 模板(把两级层次代进 build:排原3嵌套件+收本2件)。
    与已实测 DSP=1165 的 build_cnn_2lvl.tcl 同法。用户按自己工程的顶层/IP 名微调 3 处占位。"""
    tcl = r"""# build_gui_hier.tcl —— 用【GUI 层次一致】的两级层次(biriscv_soc + RiscvSoc)综合校验。
# 纯 Python 内联/反抽产物(无 yosys),已实测逐颗对上原嵌套版(CNN 档 DSP=1165 一致)。
# 用法:vivado -mode batch -source build_gui_hier.tcl。按你的工程改下面 3 个占位(TOP/IP/RTL 根)。
set GUIHIER  [file dirname [info script]]
set PROJ     [file normalize $GUIHIER/..]          ;# 导出工程根
set TOP      zcu102_top_psonly                      ;# 占位:板级顶层模块名(ZCU102 纯 PS 平台的板级顶层)
# 收集工程 RTL,但【排除】原嵌套三件(用两级层次顶替):
proc collect_rtl {root excl} {
  set out {}
  foreach f [glob -nocomplain -directory $root -types f *] {
    if {[file extension $f] in {.v .sv}} {
      set bn [file tail $f]
      if {$bn ni $excl} { lappend out $f }
    }
  }
  foreach d [glob -nocomplain -directory $root -types d *] {
    if {[file tail $d] ne "gui_hier"} { set out [concat $out [collect_rtl $d $excl]] }
  }
  return $out
}
set EXCL {biriscv_soc.v soc.v aivado_acc_flat.v aivado_acc_flat_pc.v}   ;# 原嵌套三件(按你的文件名核对)
read_verilog [collect_rtl $PROJ/rtl $EXCL]         ;# 占位:工程 RTL 根(此处假设 rtl/)
read_verilog $GUIHIER/biriscv_soc.v                ;# GUI 层次:次顶层
read_verilog $GUIHIER/RiscvSoc.v                   ;# GUI 层次:RiscvSoc 子模块
# 占位:如需板级顶层/IP(axi_cdc / axi_cdc256 等),在此 read_verilog / read_ip,再:
# synth_design -top $TOP -part xczu9eg-ffvb1156-2-e +define+...
# report_utilization -file post_synth_util_gui_hier.rpt   ;# 对照原嵌套版 DSP 应完全一致
puts "=== gui_hier: 读入两级层次完成,按注释补 -top/IP/defines 后 synth_design ==="
"""
    open(os.path.join(outdir, "build_gui_hier.tcl"), "w", encoding="utf-8", newline="").write(tcl)


def _stage_mx_selftest_data(dest, mx_fmt, say, rd_dw=256):
    """mx 的自测固件(examples/acc_mx_selftest.c)要一份数据头 mx_selftest_data.h:输入、打包好的权重流、逐位参考模型算的期望输出。
    仓库里它由 build_mx_selftest.sh 现生成(models/mx/mx_fw_gen.py,不进仓库);导出工程没有 models/,所以导出时生成好放进 examples/。
    掩码编进 NVFP4(WT_FMT_SET 含 13 号位)时连 NVFP4 的用例一起生成,和这颗 RTL 能跑的格式一致。
    rd_dw:本工程 MX 读口的位宽(mx_rd_dw_of)。权重流的排法跟着读口走(mx_fw_gen.py 读环境变量 MX_DW,同 build_mx_selftest.sh):
      512 位读口的硬件喂 256 位排法的权重,每一组用例都对不上(i8_896 FAIL mism=62 …)。"""
    mask = int(str(mx_fmt.get("WT_FMT_SET", "16'h1080")).split("'h")[-1], 16)
    nv = bool(mask & (1 << 13))
    out = os.path.join(dest, "mcu_sw", "sdk", "baremetal", "examples", "mx_selftest_data.h")
    cmd = [sys.executable or "python3", os.path.join(ROOT, "models", "mx", "mx_fw_gen.py"), out] + (["nv"] if nv else [])
    p = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace",
                       env=dict(os.environ, MX_DW=str(int(rd_dw))))
    if p.returncode != 0:
        raise RuntimeError(T("生成 mx 自测数据失败:\n", "generating the mx self-test data failed:\n") + p.stdout + p.stderr)
    say(T(f"[软件] mx 自测数据 → examples/mx_selftest_data.h({'含 NVFP4 用例' if nv else 'MXINT8 / MXFP4 用例'};权重按 {int(rd_dw)} 位读口排)",
          f"[sw] mx self-test data → examples/mx_selftest_data.h ({'with the NVFP4 cases' if nv else 'MXINT8 / MXFP4 cases'}; "
          f"weights laid out for the {int(rd_dw)}-bit read port)"))


def mx_rd_dw_of(defines, op_buf=None):
    """本工程 MX 读口的位宽:ACC_MX_RD512 → 512(生成的顶层在这个宏下把 u_mx 的 RD_DW 定成 512,见生成器 --rd512);
    否则照 MX_RD_DW 宏 / 画布上选的 mx_rd_dw,都没有 = 256(壳的缺省)。"""
    vals = {d.split("=", 1)[0]: (d.split("=", 1) + [""])[1] for d in (defines or []) if d}
    if "ACC_MX_RD512" in vals:
        return 512
    v = vals.get("MX_RD_DW") or ((op_buf or {}).get("mx") or {}).get("mx_rd_dw")
    try:
        return int(str(v), 0) if v else 256
    except ValueError:
        return 256


def _stage_software(dest, keys, counts, say):
    """软件:sdk(裸机 + Linux 用户态驱动)+ 工具脚本。

    不按窗口分配改写驱动源文件:固件的窗口号
    全取自本工程的 acc_addr_map.h(_write_addr_map 先写好,这里放进 sdk/baremetal/examples/),
    这里只裁掉没集成算子的驱动(连同它们 include 的头一起算),再复查拷进来的固件没有写死窗口。
    """
    # ---- 5) 软件:sdk(裸机 + Linux 用户态驱动)+ 工具脚本 ----
    mcud = os.path.join(dest, "mcu_sw")
    def _skip_build_dirs(d, names):
        # 跳过编译产物目录(baremetal/build 的 .elf/.hex),导出后由 run_sim 现编;Python 缓存同理
        return [n for n in names if n == "build"] + sorted(_IGNORE_CACHES(d, names))
    if os.path.exists(os.path.join(ROOT, "sdk")):
        shutil.copytree(os.path.join(ROOT, "sdk"), os.path.join(mcud, "sdk"),
                        dirs_exist_ok=True, ignore=_skip_build_dirs)
        # 裁掉【没集成算子】的裸机驱动/示例:examples/ 里只留本次算子的驱动 + 公共示例。
        #   sdk 是整目录拷的 → 拷完后删掉不属于本次 keys 的算子驱动(否则一堆别的算子驱动跑不了)。
        want_drv = set(DRV_COMMON)
        for k in keys:
            want_drv |= DRV_OF_OP.get(k, set())
        if "convint8" in keys and "pool" in keys:
            want_drv |= DRV_MNIST           # MNIST 全硬件(跨 convint8+pool)
        bmdir  = os.path.join(mcud, "sdk", "baremetal")
        exdir0 = os.path.join(bmdir, "examples")
        kept_drv = []
        if os.path.isdir(exdir0):
            # 保留:匹配任一 want_drv 前缀的(算子驱动/公共示例)
            ex_files = sorted(fn for fn in os.listdir(exdir0) if fn.endswith((".c", ".h")))
            keep = {fn for fn in ex_files if any(fn.rsplit(".", 1)[0].startswith(p) for p in want_drv)}
            # 用到本工程没有的寄存器表的程序也去掉(裸机 examples/ 和 Linux examples/ 都查):
            #   <表>_csr.h 的访问宏展开成 ACC_WIN_<表>,本工程的 acc_addr_map.h 只定义在场算子的窗口,
            #   留着就编不过 —— Linux 的 build_install.sh 一次编 examples/ 下全部 .c,一个编不过整批停。
            #   例:conv+convint8+elem+matrix 的工程没有 pool,acc_mnist_int8.c 用 POOL_WR。
            have = set()
            try:
                with open(os.path.join(dest, "acc_addr_map.h"), encoding="utf-8") as rf:
                    have = set(re.findall(r"#define\s+ACC_WIN_(\w+)\s", rf.read()))
            except OSError:
                pass   # 没写出窗口表(不该发生):不按寄存器表裁
            regfiles = {fn[:-len("_csr.h")].upper() for fn in ex_files if fn.endswith("_csr.h")} - {"ACC"}
            use_re = re.compile(r"\b(%s)_(?:WR|RD|START|DONE)\s*\(|\bACC_WIN_(%s)\b"
                                % ("|".join(sorted(regfiles)), "|".join(sorted(regfiles))))
            #   只看「不带任何 -D 编译时」真会编进去的行:有的程序把别的算子的用法放在调试开关后面
            #     (acc_mnist_int8.c 的 GEMM / LN / Softmax 都在 #ifdef DSE_BENCH 里),整份文本一起搜会把它误判成用了本工程没有的算子,
            #     结果 convint8 + pool 的工程里 run_mnist.sh 还在、它要编的 acc_mnist_int8.c 却被拿掉了。
            #   取舍偏保守:只有「examples/ 下哪个文件都没 #define 过」的宏(纯命令行开关)才当成没定义;
            #     别处定义过的宏、#if / #elif 的表达式一律不求值,两个分支都算用到。
            known_defs = set()
            for fn in ex_files:
                try:
                    with open(os.path.join(exdir0, fn), encoding="utf-8", errors="ignore") as rf:
                        known_defs |= set(re.findall(r"^[ \t]*#[ \t]*define[ \t]+(\w+)", rf.read(), re.M))
                except OSError:
                    pass
            cond_re = re.compile(r"^[ \t]*#[ \t]*(ifdef|ifndef|if|elif|else|endif)\b[ \t]*(\w*)")
            def _default_build_text(src):
                out, stack = [], []          # stack 的每层:[这一支算不算, 能不能确定(False = 两支都算)]
                for ln in src.splitlines():
                    m = cond_re.match(ln)
                    if not m:
                        if all(lv[0] for lv in stack):
                            out.append(ln)
                        continue
                    kind, name = m.group(1), m.group(2)
                    if kind in ("ifdef", "ifndef"):
                        if name in known_defs:
                            stack.append([True, False])
                        else:
                            stack.append([kind == "ifndef", True])
                    elif kind == "if":
                        stack.append([True, False])
                    elif kind == "elif" and stack:
                        stack[-1] = [True, False]
                    elif kind == "else" and stack:
                        if stack[-1][1]:
                            stack[-1][0] = not stack[-1][0]
                    elif kind == "endif" and stack:
                        stack.pop()
                return "\n".join(out)
            def _missing(path):
                try:
                    with open(path, encoding="utf-8", errors="ignore") as rf:
                        used = {a or b for a, b in use_re.findall(_default_build_text(rf.read()))}
                except OSError:
                    return set()
                return used - have
            dropped = []
            if have and regfiles:
                for fn in sorted(keep):
                    miss = fn.endswith(".c") and _missing(os.path.join(exdir0, fn))
                    if miss:
                        keep.discard(fn)
                        dropped.append("baremetal/examples/%s(%s)" % (fn, "/".join(sorted(miss))))
                lexd = os.path.join(mcud, "sdk", "linux", "examples")
                for fn in sorted(os.listdir(lexd)) if os.path.isdir(lexd) else []:
                    miss = fn.endswith(".c") and _missing(os.path.join(lexd, fn))
                    if miss:
                        os.remove(os.path.join(lexd, fn))
                        dropped.append("linux/examples/%s(%s)" % (fn, "/".join(sorted(miss))))
            if dropped:
                say(T("[driver] 下面这些程序用到本工程没有的算子,没放进导出工程:",
                      "[driver] these programs use operators this project does not have and were left out: ")
                    + "  ".join(dropped))
            # 再补上它们 include 的同目录头文件(传递闭包):acc_csr.h → acc_csr_ops.h → <算子>_csr.h、
            #   acc_ops_*.h 之类。它们的名字不带算子前缀,只按前缀裁会把驱动的头裁掉,导出工程里编不过。
            #   Linux 用户态头(sdk/linux/*.h)经 ../baremetal/examples/ 引用的也算(acc_operator.h → acc_csr.h)。
            inc_re = re.compile(r'#\s*include\s+"(?:\.\./baremetal/examples/)?([A-Za-z0-9_]+\.h)"')
            def _incs(path):
                try:
                    with open(path, encoding="utf-8", errors="ignore") as rf:
                        return inc_re.findall(rf.read())
                except OSError:
                    return []
            lindir = os.path.join(mcud, "sdk", "linux")
            todo = [os.path.join(exdir0, fn) for fn in keep]
            for d in (lindir, os.path.join(lindir, "examples")):
                if os.path.isdir(d):
                    todo += [os.path.join(d, fn) for fn in os.listdir(d) if fn.endswith((".c", ".h"))]
            while todo:
                for h in _incs(todo.pop()):
                    if h in ex_files and h not in keep:
                        keep.add(h)
                        todo.append(os.path.join(exdir0, h))
            for fn in ex_files:
                if fn in keep:
                    kept_drv.append(fn)
                else:   # 没集成算子的驱动 / 示例
                    try: os.remove(os.path.join(exdir0, fn))
                    except Exception: pass
            # 裸机和 Linux 固件的窗口号一律取自 acc_addr_map.h(scripts/check_fw_windows.py 守着不许再写死);
            #   导出工程的窗口按本工程分配,所以这里放的是**本工程**的那份(_write_addr_map 已写到 dest),
            #   不是主仓库交付 SoC 的那份。
            _own_map = os.path.join(dest, "acc_addr_map.h")
            if os.path.exists(_own_map):
                shutil.copyfile(_own_map, os.path.join(exdir0, "acc_addr_map.h"))
        # baremetal/ 根的 mnist_*.h 数据头是孤儿(对应驱动若被裁则它没人 include)→ 只留被保留驱动
        #   实际 include 的那份(扫保留下来的 .c 的 #include),其余删掉,保持工程干净。
        if os.path.isdir(bmdir):
            inc_hdrs = set()
            for fn in kept_drv:
                if not fn.endswith(".c"):
                    continue
                try:
                    with open(os.path.join(exdir0, fn), encoding="utf-8", errors="ignore") as rf:
                        for m in re.finditer(r'#include\s+"\.\./([A-Za-z0-9_]+\.h)"', rf.read()):
                            inc_hdrs.add(m.group(1))
                except Exception:
                    pass
            for hf in os.listdir(bmdir):
                if hf.startswith("mnist_") and hf.endswith(".h") and hf not in inc_hdrs:
                    try: os.remove(os.path.join(bmdir, hf))
                    except Exception: pass
        # 窗口号不改写源文件:裸机和 Linux 固件的窗口都取自上面放进去的本工程 acc_addr_map.h
        #   (ACC_WIN_<寄存器表>),寄存器偏移取自 <算子>_csr.h。这里只复查拷进来的固件里没有写死窗口的
        #   (判据同 scripts/check_fw_windows.py:`N<<18`、按窗口对齐的 0x96xxxxxx、钉死的 ACC_WIN_xxx);
        #   有就告警 —— 那份固件在本工程的窗口分配下会把 CSR 写进别的算子。
        try:
            if os.path.join(ROOT, "scripts") not in sys.path:
                sys.path.insert(0, os.path.join(ROOT, "scripts"))
            from check_fw_windows import scan as _fw_scan
        except Exception:
            _fw_scan = None
        if _fw_scan is not None:
            hard = []
            for sub in (os.path.join("sdk", "baremetal"), os.path.join("sdk", "linux")):
                top = os.path.join(mcud, sub)
                for d, dirs, files in os.walk(top):
                    dirs[:] = [x for x in dirs if x != "build"]
                    for fn in files:
                        if fn.endswith((".c", ".h")) and fn != "acc_addr_map.h":
                            for ln, why in _fw_scan(os.path.join(d, fn)):
                                hard.append("%s:%d %s" % (os.path.relpath(os.path.join(d, fn), mcud), ln, why))
            if hard:
                say(T("[driver] ⚠ 下面这些固件写死了 CSR 窗口,本工程的窗口分配下会写错算子(改成 acc_addr_map.h 的 ACC_WIN_*):",
                      "[driver] ⚠ these firmware files hard-code a CSR window and will hit the wrong operator under this "
                      "project's window assignment (use ACC_WIN_* from acc_addr_map.h): ") + "  ".join(hard[:20])
                    + (" ..." if len(hard) > 20 else ""))
    # scripts/make_hex.py(ELF→hex,裸机驱动编译要用)
    if os.path.exists(os.path.join(ROOT, "scripts")):
        shutil.copytree(os.path.join(ROOT, "scripts"), os.path.join(mcud, "scripts"),
                        dirs_exist_ok=True, ignore=_IGNORE_CACHES)
    counts["mcu_sw"] = sum(len(fs) for _, _, fs in os.walk(mcud))


def _stage_sim_env(dest, keys, counts):
    """仿真环境(tb):按本次选中的算子裁剪,拷自包含测试台。

    接口窄:3 个入参、零返回值。导出结果由 scripts/export_diff.py 逐字节对比。
    """
    # ---- 6) 仿真环境(tb)----
    # 导出版常落在很深的目录(路径长)。tb 里 $readmemh 的路径 reg 原是 [1023:0]
    # (=128 字符),路径一长就被截断 → DRAM 读不进 hex → CPU 卡 pc=0。
    # 拷贝时把路径 reg 位宽扩到 [8191:0](=1024 字符),根治路径截断。
    simd = os.path.join(dest, "sim")
    n_sim = 0
    tbroot = os.path.join(ROOT, "tb")
    # tb/common 里的公共件(如 axi4_ram_wide.v —— DRAM 位宽可配的宽 DRAM 模型)要拷进【每个】
    #   tb 的 sim 目录,这样 run_sim 的 `find "$SIMDIR"` 能收到它(否则宽档 DRAM 模型缺失)。
    common_dir = os.path.join(tbroot, "common")
    common_files = []
    if os.path.isdir(common_dir):
        # .cpp 也要带(jtag_rbb.cpp 已收敛到 tb/common,导出的 run 脚本按 find *.cpp 收)
        common_files = [os.path.join(common_dir, f) for f in os.listdir(common_dir)
                        if f.endswith((".v", ".sv", ".vh", ".cpp"))]
    # 只导出【本次算子】的 tb + 公共 tb;没集成的算子 tb 不导出(否则 sim/ 里全是别的算子的 tb)。
    want_tb = set(TB_COMMON)
    for k in keys:
        want_tb |= TB_OF_OP.get(k, set())
        # 自定义算子(verify=selfcontained)的 tb 目录也保留
        if k in CUSTOM_VERIFY and CUSTOM_VERIFY[k].get("tb_name"):
            want_tb.add(CUSTOM_VERIFY[k]["tb_name"])
    if os.path.isdir(tbroot):
        for tb in os.listdir(tbroot):
            tbp = os.path.join(tbroot, tb)
            if not os.path.isdir(tbp) or tb == "common":
                continue
            if tb not in want_tb:
                continue            # 没集成的算子的 tb → 不导出
            # 只拷 tb 源(.v/.cpp/.sh/.vh),不拷 build 产物
            #   跳过 `*_iv.v`:那是同名模块的 iverilog 版(`tb/tb_soc_mvmtrp/tb_soc_iv.v` 也叫 tb_soc_mvmtrp,却没有自测块)。
            #     源码树的 build.sh 用显式文件列表编不到它们;导出树用 `find *.v` 全收时 Verilator 只给一条被 -Wno-fatal
            #     淹掉的 MODDUP 警告、保留先出现的 iverilog 版,`run_sim.sh mvmtrp` 就挂住不出结论。
            for f in os.listdir(tbp):
                if f.endswith("_iv.v"):
                    continue
                if f.endswith((".v", ".sv", ".cpp", ".sh", ".vh")):
                    od = os.path.join(simd, tb)
                    os.makedirs(od, exist_ok=True)
                    dst = os.path.join(od, f)
                    shutil.copy2(os.path.join(tbp, f), dst)
                    if f.endswith((".v", ".sv")):
                        _widen_path_regs(dst)
                        # 把引用【未导出】算子内部层级的白盒探针接常量(否则 can't-find 层级 → 编译失败)。
                        _neutralize_tb_probes(dst, keys)
                    n_sim += 1
            # 把 tb/common 的公共件也拷进这个 tb 的 sim 目录
            for cf in common_files:
                dst = os.path.join(simd, tb, os.path.basename(cf))
                if not os.path.exists(dst):
                    shutil.copy2(cf, dst)
                    # 公共件(如 axi4_ram_wide.v)里也有 $readmemh 路径 reg(image_path/disk_path),
                    #   导出落深目录时同样会被 [1023:0](128字符)截断 → DRAM 读不进 hex → CPU 卡 pc=0。
                    #   必须同样扩宽,否则导出到深目录时 MNIST 仿真卡死。
                    if cf.endswith((".v", ".sv")):
                        _widen_path_regs(dst)
                    n_sim += 1
    # 把 Verilator 定位器也带进导出工程:Verilator 不一定在 PATH 上(例如装在 nix store 里)。
    _venv_src = os.path.join(SRC, "operator", "tb_common", "verilator_env.sh")
    if os.path.exists(_venv_src):
        os.makedirs(simd, exist_ok=True)
        shutil.copy2(_venv_src, os.path.join(simd, "verilator_env.sh"))
        n_sim += 1
    counts["sim"] = n_sim


def _stage_fpga_board(dest, counts, eff_tout, defines, say, acc_macros=None):
    """FPGA(Genesys2)上板文件:整套拷进导出目录 + 生成自适应路径的 run_stage2.sh。

    接口窄:5 个入参、零返回值。导出结果由 scripts/export_diff.py 逐字节对比。
    """
    # ---- 7b) FPGA(Genesys2)上板文件:整套拷进导出目录,并生成自适应路径的 run_stage2.sh ----
    #   目标:导出工程能独立 ./fpga/genesys2/run_stage2.sh 出 bit(不依赖主仓库)。
    #   源目录 fpga/genesys2/ 本身完整(顶层/XDC/build tcl/loader/MIG-IP/board_files 全齐),
    #   只需拷进来 + 把 staging 脚本的外部路径($S1/$ROOT/$FPGA)重指向导出工程内位置。
    fpga_src = os.path.join(ROOT, "fpga", "genesys2")
    n_fpga = 0
    if os.path.isdir(fpga_src):
        fpga_dst = os.path.join(dest, "fpga", "genesys2")
        # 拷全套,但排除主仓库版 run_stage2.sh(下面生成导出专用版覆盖)
        shutil.copytree(fpga_src, fpga_dst, dirs_exist_ok=True, ignore=_IGNORE_CACHES)
        # ZCU102 移植:同样整套拷入。它【引用】genesys2 的共用件(axi4_bram/
        #   loader.c/link_*.ld/send_image.py),所以两个目录必须一起进导出工程 —— 上面
        #   刚拷完 genesys2,依赖天然满足。导出专用 run_stage2.sh 在下方一并生成。
        zcu_src = os.path.join(ROOT, "fpga", "zcu102")
        if os.path.isdir(zcu_src):
            shutil.copytree(zcu_src, os.path.join(dest, "fpga", "zcu102"), dirs_exist_ok=True,
                            ignore=_IGNORE_CACHES)
            say(T("[FPGA] ZCU102 移植(fpga/zcu102/)已拷入,可在导出工程内直接出 ZCU102 bit",
                  "[FPGA] ZCU102 port (fpga/zcu102/) copied in; the ZCU102 bitstream can be built inside the exported project"))
            #   ZCU102 的板级顶层是纯 PS 平台(主仓库交付的全部 ZCU102 bit 用的就是这一套,板验过;PL DDR4 平台 2026-12-09 删了):
            #     顶层 + 地址路由取 fpga/zcu102_psddr/fpga_rtl_psonly/,约束取 fpga/zcu102_psddr/zcu102_psonly.xdc —— 只此一份,不在 fpga/zcu102 里另存副本。
            _pso = os.path.join(ROOT, "fpga", "zcu102_psddr")
            os.makedirs(os.path.join(dest, "fpga", "zcu102", "psonly"), exist_ok=True)
            for _f in ("zcu102_top_psonly.v", "axi_router_psonly.v"):
                shutil.copyfile(os.path.join(_pso, "fpga_rtl_psonly", _f), os.path.join(dest, "fpga", "zcu102", "psonly", _f))
            shutil.copyfile(os.path.join(_pso, "zcu102_psonly.xdc"), os.path.join(dest, "fpga", "zcu102", "constrs", "zcu102_psonly.xdc"))
        # OpenOCD 调试 / 烧录配置(tools/openocd/aivado*.cfg)整套拷进导出工程 tools/openocd/,
        #   命令行 OpenOCD(halt / gdb / flash 烧录)要用。
        ocd_src = os.path.join(ROOT, "tools", "openocd")
        if os.path.isdir(ocd_src):
            shutil.copytree(ocd_src, os.path.join(dest, "tools", "openocd"), dirs_exist_ok=True)
            say(T("[FPGA] OpenOCD 调试/烧录配置(tools/openocd/aivado*.cfg)已拷入",
                  "[FPGA] OpenOCD debug/programming configs (tools/openocd/aivado*.cfg) copied in"))
        gen_sh = os.path.join(fpga_dst, "scripts", "run_stage2.sh")
        if os.path.exists(gen_sh):
            os.remove(gen_sh)          # 删主仓库版,换导出自适应版
        # sw/*.c 里 include 的是主仓库相对路径 ../../../sdk/baremetal/bm.h;
        #   导出后 sdk 落在 mcu_sw/sdk/,改写这些导出副本的 include(不动主仓库源)。
        for cf in ("loader.c", "flashboot.c", "flash_writer.c"):
            cp = os.path.join(fpga_dst, "sw", cf)
            if os.path.exists(cp):
                with open(cp, encoding="utf-8") as fh:
                    t = fh.read()
                t = t.replace("../../../sdk/baremetal/bm.h",
                              "../../../mcu_sw/sdk/baremetal/bm.h")
                with open(cp, "w", encoding="utf-8") as fh:
                    fh.write(t)
        _write_run_stage2(dest)        # 生成导出专用 run_stage2.sh(相对路径 + Vivado TODO)
        if os.path.isdir(os.path.join(dest, "fpga", "zcu102")):
            _write_run_stage2_zcu102(dest)        # ZCU102 版(同结构,纯 PS 平台 / hex32wide)
        # 有 DSE 结果时:把本工程自己的 DSE 宏写进两块板的 build_stage2.tcl(_patch_stage2_defines 的头注)。
        _n_s2, _s2_defs = _patch_stage2_defines(dest, defines, say)
        # 没有 DSE defines(GUI 手工导出)时:把 run_sim.sh 用的同一套加速器宏(_acc_macros)
        #   写进两块板的 build_stage2.tcl,让"仿的"和"烧的"是同一套档位。
        #   (阵列档、子功能裁剪、外设裁剪都要进去,不然仿的和烧的不是同一套;_patch_stage2_acc_macros。)
        #   ⚠ 有 DSE 结果时上面已经按模型写好,这里不再动(否则会把 DSE 档改回画布节点那个档)。
        if not _s2_defs and acc_macros is not None:
            _patch_stage2_acc_macros(dest, acc_macros, say)
        # ZCU102(纯 PS 平台):按打好的宏集在 build_stage2.tcl 里开读通路要的 HP 口,写 program_ps.tcl、拷 FSBL。
        if os.path.isdir(os.path.join(dest, "fpga", "zcu102")):
            _finish_stage2_ps_zcu102(dest, say)
        n_fpga = sum(len(fs) for _, _, fs in os.walk(os.path.join(dest, "fpga")))
    counts["fpga"] = n_fpga


def _check_op_rtl(keys):
    """导出第 0 步:写任何文件之前确认每个算子登记的 RTL 都在(不在就抛 FileNotFoundError,什么都不写)。"""
    for _k in keys:
        _inf = OP_DIRS.get(_k)
        if not _inf:
            continue
        _root = _inf.get("root") or ACC
        _miss = [p for p in (os.path.join(_root, _inf["shell"]),) if not os.path.isfile(p)] + \
                [p for p in (os.path.join(_root, d) for d in _inf["src_dir"]) if not os.path.isdir(p)]
        if _miss:
            raise FileNotFoundError(T(
                f"算子 {_k} 的 RTL 不在登记的位置:{'; '.join(_miss)}"
                f"(自定义算子请检查 gui/custom_ops.json 里它的 rtl_root / src_dir / shell)。什么都没写。",
                f"the RTL of operator {_k} is not where it is registered: {'; '.join(_miss)}"
                f" (for a custom operator check its rtl_root / src_dir / shell in gui/custom_ops.json). Nothing was written."))


def _write_addr_map(dest, win_of_op, csr_base, win_span):
    """导出第 0 步:本工程自己的地址表 dest/addr_map.json + dest/acc_addr_map.h(只写进 dest,不碰仓库里的那份)。"""
    # ---- SoC address map for this exported project (self-contained; does NOT touch the main repo) ----
    #   The accelerator CSR base + this canvas's per-op control windows -> dest/addr_map.json +
    #   dest/acc_addr_map.h, so the exported project's firmware can derive CW*/CR* from ITS own windows.
    #   must write into `dest` only: the main repo's sdk/baremetal/examples/acc_addr_map.h is the
    #    DELIVERED-bit map (fixed windows convint8:1/elem:2/matrix:3/pool:4); a fresh export assigns
    #    windows by canvas order, so writing it back would clobber the delivered default.
    try:
        _mroot = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "models")
        _cfg = {"csr_base": int(csr_base), "win_span": int(win_span),
                "windows": {k: int(win_of_op[k]) for k in win_of_op}}
        os.makedirs(dest, exist_ok=True)
        json.dump(_cfg, open(os.path.join(dest, "addr_map.json"), "w", encoding="utf-8"),
                  ensure_ascii=False, indent=2)
        sys.path.insert(0, _mroot)
        import gen_addr_map   # noqa: E402
        open(os.path.join(dest, "acc_addr_map.h"), "w", encoding="utf-8", newline="\n").write(
            gen_addr_map.emit_header(_cfg))
    except Exception as _e:   # export of the SoC must not fail if the codegen module is absent
        pass


def fmt_sets_from_defines(keys, defines):
    """构建宏里的格式掩码 → 生成器的 --fmt:{算子 key: {例化参数名: "16'hXXXX"}}。
    对应关系查 ops_builtin.json 的 fmt_params(宏名 macro → 壳参数 param);只看 keys 里的算子。"""
    vals = dict(d.split("=", 1) for d in (defines or []) if "=" in d)
    out = {}
    for k in keys:
        for roles in _BUILTIN.get(k, {}).get("fmt_params", {}).values():
            for r in roles.values():
                if r["macro"] in vals:
                    out.setdefault(k, {})[r["param"]] = vals[r["macro"]]
    return out


def bufs_from_defines(keys, defines, op_buf=None):
    """构建宏里的片上参数(例 dse_to_build 给 MX 的 MX_ROWS=8)→ 生成器的 --buf:{算子 key: {GUI 键: 值}}。
    对应关系查 ops_builtin.json 的 gen.cache_macros(GUI 键 → 宏名);op_buf 里已经有的键(画布上显式选的)优先,不被宏覆盖。"""
    vals = dict(d.split("=", 1) for d in (defines or []) if "=" in d)
    out = {k: dict(v) for k, v in (op_buf or {}).items()}
    for k in keys:
        for gui_key, macro in (_BUILTIN.get(k, {}).get("gen", {}).get("cache_macros") or {}).items():
            if macro in vals and gui_key not in out.get(k, {}):
                out.setdefault(k, {})[gui_key] = int(vals[macro], 0)
    return out


_PLATFORM_RD_MACROS = ("ACC_RD512", "ACC_MX_RD512", "ACC_WT_HP3", "ACC_GEMM_WT_RD512", "ACC_CONV_WT_RD512")


def rd_canvas_macros(keys, op_buf, rd_bits, defines, op_tout=None, tout_tier=16):
    """画布上手选的读通路 → 还缺的宏(名字和 models/dse_to_build.rd_defines 同一套,登记在 models/platform_rd.json)。
    各算子「一拍几位」(ops_builtin.json 里 gen.cache_macros 键以 rd_dw 结尾的那几个)超过原生(GEMM 16·Tout,其余 256)时写
    <宏>=<位数>;平台 rd_bits = 512 时再写平台宏:只有 MX 读口 512 → ACC_MX_RD512,有矩阵组、装载都原生 → ACC_WT_HP3,
    其余 → ACC_RD512。defines 里已经有的(DSE 那套)不重复写。返回 (要加的宏, 给人看的提示)。"""
    op_tout = op_tout or {}
    have = {d.split("=", 1)[0] for d in (defines or []) if d}
    add, notes, wide = [], [], []
    for k in keys:
        for gk, macro in ((_BUILTIN.get(k, {}).get("gen", {}).get("cache_macros")) or {}).items():
            if not gk.endswith("rd_dw") or gk not in ((op_buf or {}).get(k) or {}):
                continue
            v = int(op_buf[k][gk])
            native = 16 * int(op_tout.get(k, tout_tier)) if gk == "gemm_wt_rd_dw" else 256
            if v > native:
                wide.append(gk)
                if macro not in have:
                    add.append("%s=%d" % (macro, v))
    try:
        reg = json.load(open(os.path.join(ROOT, "models", "platform_rd.json"), encoding="utf-8"))
    except (OSError, ValueError):
        reg = None
    if "gemm_wt_rd_dw" in wide and reg:
        #   GEMM 加宽装载在 RTL 里是一个宏 ACC_GEMM_WT_RD512(推出平台 ACC_RD512 和两行的 GEMM_WT_RD_DW),不写 GEMM_WT_RD_DW=…
        add = [m for m in add if m.split("=", 1)[0] != "GEMM_WT_RD_DW"]
        if int(rd_bits or 256) > 256 and not (have & set(_PLATFORM_RD_MACROS)):
            if "mx_rd_dw" in wide:
                add += reg["platform"]["mx_alias"]["macros_512"]
            add += reg["intake"]["gemm_wt"]["macros_512"]
    elif int(rd_bits or 256) > 256 and reg and not (have & set(_PLATFORM_RD_MACROS)):
        if wide == ["mx_rd_dw"]:
            add += reg["platform"]["mx_alias"]["macros_512"]
        elif not wide and "matrix" in keys:
            add += reg["platform"]["hp3_alias"]["macros_512"]
        else:
            add += reg["platform"]["macros_512"]
    if wide and int(rd_bits or 256) <= 256 and not (have & set(_PLATFORM_RD_MACROS)):
        notes.append(T("算子装载选了 512 位(%s),平台读通路仍是 256 位:有效带宽 = min(平台, 装载) = 256,白加面积;"
                       "要快就在 DRAM 端口的对话框里把平台读通路也选 512。",
                       "an operator intake is 512 bits (%s) but the platform read path is 256: effective = min = 256, area for "
                       "nothing; select a 512-bit platform read path in the DRAM port dialog.") % ", ".join(wide))
    missing = sorted({e.get("branch") or "?" for e in (reg or {}).get("intake", {}).values() if not e.get("in_tree")})
    if reg and missing and any(m.split("=", 1)[0] == "CONV_WT_RD_DW" or m == "ACC_RD512" for m in add):
        notes.append(T("卷积的 512 位装载和卷积用的平台通用宏 ACC_RD512 的 RTL 在分支 %s,本树里这些宏还不起作用。",
                       "the RTL for the 512-bit conv intake and the generic ACC_RD512 for conv is on branch(es) %s; "
                       "these macros have no effect in this tree yet.") % ", ".join(missing))
    if reg and "gemm_wt_rd_dw" in wide and int(rd_bits or 256) > 256:
        gt = reg["intake"]["gemm_wt"].get("in_tree_tout") or []
        bad = sorted({int(op_tout.get(k, tout_tier)) for k in keys if k == "matrix"} - set(gt)) if gt else []
        if bad:
            notes.append(T("GEMM 一拍两行(ACC_GEMM_WT_RD512)的 RTL 只在 Tout %s 成立,矩阵组是 Tout %s:综合会故意报错。",
                           "the GEMM two-rows intake (ACC_GEMM_WT_RD512) exists only at Tout %s; the matrix group is Tout %s: "
                           "synthesis stops on purpose.") % ("/".join(map(str, gt)), "/".join(map(str, bad))))
    return add, notes


#   逐算子档位的规则(改进清单第 33 项;约束的来历见 docs/rtl-cleanup/2026-12-09-per-operator-tiers.md):
#     · pool 没有 Tout 例化参数,走私有宏 POOL_T*(_acc_macros 按它的有效档发);depthwise 跟全局 `Tout,不能单独定档。
#     · INT8 那一族(convint8 / convdw / pool / depthwise)在一张网里互相递特征图,DRAM 里的版式是 [C/T][H][W][T]:
#       T 不同读出来就错(固件 acc_vgg_family.h:POOL_TOUT 必须 = C8_TOUT)。全局档取这一族的档,它们就都对上了。
#     · matrix 组和 elem 组的档不同时,elem 的逐元素调用要按「一维」发(固件今天没有这么做) —— 只提示,不拦。
_I8_FAMILY = ("convint8", "convdw", "pool", "depthwise")
_TIN_KNOB = ("conv", "convint8", "convdw")


def _default_tin(tout):
    """某个 Tout 档下核默认的 base_Tin(RTL 的全局宏:Tout 8 / 16 → 16,32 → 32)。"""
    return max(16, int(tout))


def resolve_tiers(keys, op_tout, op_tin, lang=None):
    """画布上各算子选的档 → 导出用的 (全局档 tout_tier, 传生成器的 per-op Tout, per-op Tin, errors, notes)。
    errors = [(标题, 正文)](非空就别导出);notes = [一句话](提示,不拦)。GUI 的导出、算子对话框和测试共用这一份。
    lang = "zh" / "en":提示用哪种语言(GUI 传它自己的当前语言;不传 = aivado_i18n 现在的)。"""
    import aivado_i18n
    lang0 = aivado_i18n.LANG
    if lang:
        aivado_i18n.LANG = lang
    try:
        return _resolve_tiers(keys, op_tout, op_tin)
    finally:
        aivado_i18n.LANG = lang0


def _resolve_tiers(keys, op_tout, op_tin):
    t = {k: int(v) for k, v in (op_tout or {}).items() if k in keys}
    tin = {k: int(v) for k, v in (op_tin or {}).items() if k in keys}
    errors, notes = [], []
    vals = set(t.values())
    #   全局档:全都一样就是它;不一样时取 INT8 那一族的档(pool / depthwise 跟着全局走),没有就取第一个能定档的算子的
    anchor = next((k for k in ("convint8", "convdw", "pool", "depthwise", "conv", "matrix", "elem") if k in t), None)
    tier = vals.pop() if len(vals) == 1 else (t[anchor] if anchor else 8)
    if tier not in (8, 16, 32):
        errors.append((T("Tout 档位非法", "illegal Tout tier"),
                       T("全局档只能是 8 / 16 / 32(当前 %d)。", "the global tier must be 8 / 16 / 32 (now %d).") % tier))
    mixed = len(set(t.values())) > 1
    #   Tin:每个有这个旋钮的算子 Tout ≤ Tin ≤ 2·Tout(按它自己的档)
    for k, v in sorted(tin.items()):
        tk = t.get(k, tier)
        if not (tk <= v <= 2 * tk):
            errors.append((T("base_Tin 档位非法", "illegal base_Tin"),
                           T("算子「%s」:base_Tin=%s 不满足约束 Tout ≤ base_Tin ≤ 2×Tout(当前 Tout=%s,合法 base_Tin ∈ [%s, %s])。"
                             "请在该算子配置对话框里调整「输入并行度 base_Tin」。",
                             "operator '%s': base_Tin=%s breaks Tout <= base_Tin <= 2*Tout (Tout=%s, legal base_Tin in [%s, %s]). "
                             "Change 'input parallelism base_Tin' in the operator's dialog.") % (k, v, tk, tk, 2 * tk)))
    if mixed:
        #   混合档时每个有 Tin 旋钮的算子都显式传 Tin(全局 base_Tin 跟全局档走,不一定合它自己的档)
        for k in _TIN_KNOB:
            if k in keys and k not in tin:
                tin[k] = _default_tin(t.get(k, tier))
        if "depthwise" in t and t["depthwise"] != tier:
            errors.append((T("depthwise 不能单独定档", "depthwise cannot have its own tier"),
                           T("depthwise 没有 Tout 例化参数,跟全局档(%d)走;画布上选的是 %d。请把它改成 %d。",
                             "depthwise has no Tout instance parameter and follows the global tier (%d); the canvas has %d. "
                             "Set it to %d.") % (tier, t["depthwise"], tier)))
        fam = sorted({t[k] for k in _I8_FAMILY if k in t})
        if len(fam) > 1:
            notes.append(T("INT8 那一族(%s)的档不一样:它们在网里互相递特征图,DRAM 版式 [C/T][H][W][T] 的 T 要相同,"
                           "否则固件得在中间重排(硬件照样建得出来)。",
                           "the INT8 family (%s) has different tiers: they hand feature maps to each other and the DRAM layout "
                           "[C/T][H][W][T] needs the same T, otherwise the firmware must re-lay the data in between (the hardware "
                           "still builds).")
                         % ", ".join("%s=%d" % (k, t[k]) for k in _I8_FAMILY if k in t))
        if "matrix" in t and "elem" in t and t["matrix"] != t["elem"]:
            notes.append(T("matrix(%d)和 elem(%d)不同档:elem 的逐元素调用要按一维发(固件今天按 matrix 的像素宽发)。",
                           "matrix (%d) and elem (%d) have different tiers: elem's element-wise calls must be issued as flat "
                           "1-D calls (today's firmware issues them with matrix's pixel width).")
                         % (t["matrix"], t["elem"]))
        notes.append(T("混合档:公共总线取最宽算子的位宽,窄的算子升宽接入;导出工程里的算子自测台只认「全局 8、某算子 16」这一种混合,"
                       "别的组合以 formal/cosim 的对拍为准。",
                       "mixed tiers: the shared bus takes the widest operator's width and narrower operators are up-sized; the "
                       "operator self-tests in the exported project only know the 'global 8, one operator 16' mix -- for other "
                       "mixes rely on the formal/cosim runs."))
    if not mixed:
        #   全都一样:走纯全局档(构建宏 TOUT_T* / TIN_T*),不传 per-op Tout;Tin 只传和这一档默认不同的
        pass_tout = {}
        if tier == 32:
            tin = {k: v for k, v in tin.items() if v != 32}
    else:
        pass_tout = {k: v for k, v in t.items() if v != tier}
    return tier, pass_tout, tin, errors, notes


#   平台 512 位读口(dmax_*)在生成的顶层里要生成器另发一段的那两个宏:矩阵组 GEMM 的宽装载、MX 的 512 位读口。
#     soc.v 在 ACC_RD512(src/operator/common/acc_rd512.vh 从这两个宏推出)下把加速器的 dmax_* 接出去;生成器缺省只在
#     含 convint8 时发这组口(卷积的 512 位装载)。transformer 的工程(matrix / elem / mx)不带 --rd512 的话顶层没有
#     dmax_*,整颗 SoC 编不过(Pin not found: 'dmax_arid_o'),MX 的 512 位读口还会被接到 256 位的数据口上。
_TOP_RD512_MACROS = ("ACC_GEMM_WT_RD512", "ACC_MX_RD512")


def top_needs_rd512(defines):
    """宏集里有没有要生成器 --rd512 的宏(见 _TOP_RD512_MACROS)。"""
    return bool({d.split("=", 1)[0] for d in (defines or []) if d} & set(_TOP_RD512_MACROS))


def _generate_top(keys, dest, rtl, gen_module, op_tout, op_tin, op_buf, bus_dw, tout_tier, win_of_op, win_is_identity,
                  fmt_of_op, say, rd512=False):
    """导出第 1 步:调生成器出平铺顶层 rtl/interconnect/<gen_module>.v。
    rd512:宏集要平台 512 位读口给矩阵组 / MX 用(top_needs_rd512)→ 生成器 --rd512。
    返回 (interconnect 目录, 顶层文件路径, 归一之后的全局 Tout 档, 各算子的有效 Tout)。"""
    # ---- 1) 生成顶层(参数化双 crossbar)到 interconnect/ ----
    icd = os.path.join(rtl, "interconnect")
    os.makedirs(icd, exist_ok=True)
    # ---- per-op Tout 与全局档的协调 ----
    #   以前这里「只要有任一 per-op 覆盖 != 8 就把全局档压到 8」:那时内部总线 = 全局档的宽(128),
    #     比总线宽的算子要在自己的 resizer 里降宽(带宽被卡在 128 位),ZCU102 上 elem 还因此死锁过
    #     (fpga/zcu102/scripts/tinystories/README.md「elem 死锁全史」)。
    #   改进清单第 33 项起,生成器在有 per-op 显式档时把总线取成所有算子里最宽的那个(gen_acc_top._emit_rst_and_acc_dw),
    #     窄的算子升宽接上来,所以全局档不必再压到 8:用调用方给的(GUI 由 resolve_tiers 定)。
    eff_tout = {k: int(v) for k, v in op_tout.items() if k in keys}
    # 传给生成器的 --tout:和全局档不同的算子。
    pass_tout = {k: v for k, v in eff_tout.items() if v != int(tout_tier)}
    top_v = os.path.join(icd, f"{gen_module}.v")
    gen_cmd = [sys.executable or "python3", GEN, "--keys", ",".join(keys), "-m", gen_module, "-o", top_v]
    # SoC 统一总线宽 BUS_DW:128 时不传(--bus-dw 默认 128,生成器逐字节零回归);非 128 才传。
    if int(bus_dw) != 128:
        gen_cmd += ["--bus-dw", str(int(bus_dw))]
        #   平铺版生成器 gen() 的 bus_dw 只为签名兼容保留,不进生成的 RTL(内部总线恒 = ACC_DW,见 gen_acc_top.gen 头注),
        #     只出现在生成文件头注的「重生成命令」里。
        say(T(f"[顶层] BUS_DW={bus_dw}:平铺顶层不受它影响(内部数据总线 = ACC_DW,由 Tout 档决定;"
              f"出加速器经 u_rsz_out→128、u_dma_wide→DRAM_DW)。--bus-dw 只记在生成命令里",
              f"[top] BUS_DW={bus_dw}: the flat top is not affected (the internal data bus = ACC_DW, set by the Tout tier; "
              f"leaving the accelerator via u_rsz_out→128, u_dma_wide→DRAM_DW). --bus-dw is only recorded in the generator command"))
    if pass_tout:
        gen_cmd += ["--tout", json.dumps(pass_tout)]
        say(T(f"[顶层] per-op Tout:{pass_tout}(全局档={tout_tier},未列出的算子=全局档)",
              f"[top] per-op Tout: {pass_tout} (global tier={tout_tier}; operators not listed use the global tier)"))
    # per-op base_Tin:只把 keys 里、有 tin 旋钮(conv/convint8)的算子传 --tin。
    #   生成器对未列出的算子不传 <OP>_TIN → 核默认全局 `base_Tin = 零回归。
    pass_tin = {k: int(v) for k, v in op_tin.items() if k in keys}
    if pass_tin:
        gen_cmd += ["--tin", json.dumps(pass_tin)]
        say(T(f"[顶层] per-op base_Tin:{pass_tin}(未列出的算子=全局 `base_Tin)",
              f"[top] per-op base_Tin: {pass_tin} (operators not listed use the global `base_Tin)"))
    # per-op 数据缓存容量覆盖:只把 keys 里、且确有非默认值的算子传 --buf。
    pass_buf = {k: v for k, v in op_buf.items() if k in keys and v}
    if pass_buf:
        gen_cmd += ["--buf", json.dumps(pass_buf)]
        say(T(f"[顶层] per-op 数据缓存:{pass_buf}", f"[top] per-op data buffer: {pass_buf}"))
    # per-op 控制窗口:恒等分配(默认)不传 --win(生成器默认就是恒等分配);
    #   非恒等才传【完整分配结果】(不是只传显式项),生成器/导出两侧结果必然一致。
    if not win_is_identity:
        gen_cmd += ["--win", json.dumps(win_of_op)]
        say(T("[顶层] per-op CSR 窗口:", "[top] per-op CSR windows: ") + "  ".join(
            T(f"{k}→窗口{win_of_op[k]}(0x{0x96000000 + win_of_op[k]*0x40000:08x})",
              f"{k}→window {win_of_op[k]} (0x{0x96000000 + win_of_op[k]*0x40000:08x})")
            for k in sorted(keys, key=lambda x: win_of_op[x])))
    # 格式掩码:构建宏里有 <macro>=16'hXXXX(dse_to_build.fmt_defines,选的格式超出交付的选择时才有)→ 写成例化参数
    if fmt_of_op:
        gen_cmd += ["--fmt", json.dumps(fmt_of_op, sort_keys=True)]
        say(T("[顶层] 格式掩码(例化参数):", "[top] format masks (instance parameters): ") + "  ".join(
            "%s.%s=%s" % (k, p, v) for k in sorted(fmt_of_op) for p, v in sorted(fmt_of_op[k].items())))
    # 平台 512 位读口给矩阵组 GEMM 的宽装载 / MX 的读口用:生成器另发 dmax_* 和接线(不带时生成的顶层和以前逐字节相同)
    if rd512:
        gen_cmd += ["--rd512"]
        say(T("[顶层] 平台 512 位读口 dmax_*(ACC_RD512):接矩阵组 GEMM 的宽装载 / MX 的读口(生成器 --rd512,接法同手写 aivado_acc_flat.v)",
              "[top] platform 512-bit read port dmax_* (ACC_RD512): wired to the matrix group's GEMM wide intake / the MX read "
              "port (generator --rd512, same wiring as the hand-written aivado_acc_flat.v)"))
    # 空窗口(算子组成员占的窗口不算空):生成器在那里补 common_axi_lite_stub
    gaps = window_gaps(win_of_op)
    if gaps:
        say(T(f"[顶层] 空窗口 {gaps}:生成器已补 AXI-Lite stub(写丢弃 / 读 0,防误访挂死)",
              f"[top] empty windows {gaps}: the generator added AXI-Lite stubs (writes dropped / reads return 0, "
              f"so a stray access cannot hang the bus)"))
    import aivado_i18n as _i18n        # 生成器那一行输出跟着当前语言(GUI 导出时 LANG 由 GUI 临时设,不在环境变量里)
    p = subprocess.run(gen_cmd, capture_output=True, text=True,
                       encoding="utf-8", errors="replace",
                       cwd=os.path.join(ACC, "top"), env=dict(os.environ, AIVADO_LANG=_i18n.LANG))
    say(T("[顶层] ", "[top] ") + (p.stdout or '').strip())
    if p.returncode != 0:
        raise RuntimeError(T("生成顶层失败:\n", "generating the top level failed:\n") + p.stdout + p.stderr)
    #   生成器把自己的命令行回显进头注(「精确重生成命令」),其中 -o 是导出目录里的绝对路径。
    #     于是同一份设计导到两个目录,这一行就不同(「GUI 导出」和 `aivado generate` 逐文件比对时差的正是它),
    #     还把导出人机器上的目录带进了产物。这里把那个绝对路径换成相对导出根的路径(只动头注这一处)。
    #     不在生成器里改:仓库里入库的镜像顶层靠「按头注命令重生成、逐字节相同」自检,生成器的输出格式不能动。
    try:
        with open(top_v, encoding="utf-8", newline="") as _f:
            _t = _f.read()
        _rel = os.path.relpath(top_v, dest).replace(os.sep, "/")
        if top_v in _t:
            with open(top_v, "w", encoding="utf-8", newline="") as _f:
                _f.write(_t.replace(top_v, _rel))
    except OSError:
        pass          # 读不了就留原样:这一步只是让头注不带绝对路径,不影响功能
    return icd, top_v, tout_tier, eff_tout


def _copy_interconnect(keys, icd, counts):
    """导出第 1 步(续):top/ 和 common/axi/ 里的公共互联件拷进 interconnect/。"""
    # 算子 AXI 壳 <op>_shell.v 不归 interconnect —— 它们是各算子的顶层,跟算子走(见步骤 2)。
    op_shells = {os.path.basename(OP_DIRS[k]["shell"]) for k in keys if k in OP_DIRS}
    # top/ 里其余的 RTL(sysmemctrl 等)拷进 interconnect
    import re as _re
    _gen_top_re   = _re.compile(r"^acc_\d+op_top.*\.v$")        # 任何 acc_<N>op_top*.v(生成版顶层)
    # 所有算子母版壳 <op>_shell.v(conv/convint8/elem/matrix/pool…)都不进 interconnect。
    #   选中的归各自算子目录(步骤2);【未选中】的更不能拷 —— 它们引用本次没导出的算子核
    #   (如未选 conv 时 conv_shell.v 引用 conv_top)→ verilator can't-resolve。
    #   壳文件名:<op>_shell.v;也认旧命名 Yokatta_acc_*.v(早期注册的自定义算子目录里可能还有)
    _op_shell_re  = _re.compile(r"^(?:Yokatta_acc_[A-Za-z0-9_]+|[a-z0-9]+_shell)\.v$")
    for f in os.listdir(os.path.join(ACC, INTERCONNECT_D)):
        if not f.endswith((".v", ".sv", ".vh")):
            continue
        # 所有 acc_<N>op_top*.v 都跳过拷贝:本次配置好的顶层已由生成器写到 top_v;
        #   源树里已无 acc_Nop_top.v(平铺后生成器直接产出 aivado_acc_flat);此正则历史保留,防旧档残留覆盖。
        if _gen_top_re.match(f):
            continue
        if f.endswith(".handwritten") or f.endswith(".orig"):
            continue            # 手写归档
        # 算子母版壳:一律不进 interconnect(选中的步骤2归算子目录;未选中的是死文件且引用未导出核)。
        if _op_shell_re.match(f):
            continue
        # 仓库里的平铺顶层 aivado_acc_flat*.v(transformer 的手写五算子版、CNN 的 _pc / _fuse)一律不拷:
        #   本次配置好的平铺顶层已由生成器写到 interconnect/aivado_acc_flat.v,同一个模块名,拷进去就 MODDUP,
        #   而且是固定算子集的那一版。按前缀匹配,不列表(加新变体时表会漏,导出的工程就有两个同名模块)。
        if f.startswith("aivado_acc_flat"):
            continue
        shutil.copy2(os.path.join(ACC, INTERCONNECT_D, f), os.path.join(icd, f))
    # axi 通用 AXI 互联 IP(axi_width_resizer、axi_xbar_Nto1、common_axi_lite_xbar_1ton、
    #   common_axi_interconnect)归 interconnect —— 原本散在加速器根目录和顶层目录里,现集中到此目录,
    #   导出逻辑随源路径变(分类不变:仍是 interconnect 公共件)。一律原样拷贝(通用积木,无需改写)。
    axi_ip_dir = os.path.join(ACC, AXI_IP_D)
    if os.path.isdir(axi_ip_dir):
        for f in os.listdir(axi_ip_dir):
            if f.endswith((".v", ".sv", ".vh")):
                shutil.copy2(os.path.join(axi_ip_dir, f), os.path.join(icd, f))
    counts["interconnect"] = len([x for x in os.listdir(icd)])


def _copy_operator_dirs(keys, rtl, counts, say):
    """导出第 2 步:每个算子一个文件夹(AXI 壳顶层 + 算子核 RTL + 专用 MCIF)。
    返回 (MCIF 源目录, 全部 MCIF 文件名, 被算子认领的 MCIF 文件名),第 3 步要用。"""
    # ---- 2) 每个算子一个文件夹(AXI 壳顶层 + 算子核 RTL + 其专用 MCIF)----
    mcif_src = os.path.join(ACC, "common", "mcif")
    mcif_all = [f for f in os.listdir(mcif_src) if f.endswith((".v", ".sv"))]
    used_mcif = set()
    seen = set()          # 已导出的算子 RTL 文件名(见 _copy_tree_flat 的 seen)
    #   本次选中的各算子的壳:只放在自己的文件夹根上,不进别的算子的 core/。
    #     mx 的壳在 ops/mx/ 下,matrix 先导出整棵 group/matrix 时不排除它,它就落到 op_matrix/core/ 里、op_mx/ 是空的。
    sel_shells = {os.path.basename(OP_DIRS[k]["shell"]) for k in keys if k in OP_DIRS}
    for k in keys:
        if k not in OP_DIRS:
            say(T(f"[警告] 未知算子 key={k},跳过其专属目录", f"[warning] unknown operator key={k}, its own directory is skipped"))
            continue
        info = OP_DIRS[k]
        odir = os.path.join(rtl, info["out"])
        root = info.get("root") or ACC          # 自定义算子可带 rtl_root;内置算子都在 operator
        # 2a 该算子的 AXI 壳 <op>_shell.v 作为文件夹顶层(放算子目录根)
        shell_src = os.path.join(root, info["shell"])
        shell_bn  = os.path.basename(shell_src)
        os.makedirs(odir, exist_ok=True)
        if shell_bn not in seen:          # 两个单元共用一个壳(conv / convint8 都是 conv_shell)时只拷一份
            shutil.copy2(shell_src, os.path.join(odir, shell_bn))
            seen.add(shell_bn)
        # 2b 算子核 RTL 放 core/:一个目录(ops/conv、ops/pool …)就是 core/ 本身;
        #   算子组(matrix = group/matrix + ops/gemm、ops/softmax …)每个目录进 core/<目录名>/。
        #   若 shell 与 src_dir 同目录(如 pool:两者都在 ops/pool),core 拷贝要排除 shell
        #     文件名,否则 shell 被拷两份(根 + core)→ MODDUP 重复模块 pool_shell。
        dirs = info["src_dir"]
        c = 0
        for d in dirs:
            dst = os.path.join(odir, "core") if len(dirs) == 1 else os.path.join(odir, "core", os.path.basename(d))
            c += _copy_tree_flat(os.path.join(root, d), dst, skip=sel_shells, seen=seen)
        # 2b' 算子 src_dir 之外的额外依赖(common):目录→整拷、文件→单拷,都进 core/common/。
        #   os.walk(src_dir) 扫不到这些,不拷会漏 → 编译 can't find module。
        ce = 0
        for rel in info.get("common", []) or []:
            ap = os.path.join(root, rel)
            if os.path.isdir(ap):
                ce += _copy_tree_flat(ap, os.path.join(odir, "core", "common"), seen=seen)
            elif os.path.isfile(ap):
                ce += _copy_files([ap], os.path.join(odir, "core", "common"))
            else:
                say(T(f"[算子] ⚠ {k} 的 common 依赖「{rel}」在 {root} 下不存在,跳过",
                      f"[op] ⚠ common dependency \"{rel}\" of {k} does not exist under {root}, skipped"))
        if ce:
            say(T(f"[算子] {k}:common 依赖 {ce} 文件 → {info['out']}/core/common/",
                  f"[op] {k}: {ce} common dependency files → {info['out']}/core/common/"))
        c += ce
        # 2c 该算子专用 MCIF
        mc = [f for f in mcif_all if MCIF_OP_HINT.get(k, "###") in f]
        cm = _copy_files([os.path.join(mcif_src, f) for f in mc], os.path.join(odir, "mcif"))
        used_mcif.update(mc)
        counts[info["out"]] = 1 + c + cm
        say(T(f"[算子] {k:8s} → {info['out']}/  (顶层 {os.path.basename(shell_src)} + {c} 核RTL + {cm} 专用MCIF)",
              f"[op] {k:8s} → {info['out']}/  (top {os.path.basename(shell_src)} + {c} core RTL + {cm} dedicated MCIF)"))
    # 2d 登记的外部头文件(export.headers):全部算子拷完以后,还没有同名文件的才拷进 <out>/core/common/。
    #   例:depthwise 的 RTL include ops/conv 的 CONV_defines.vh;有 conv 家族算子时它已经跟着 ops/conv 进来了(不重复,
    #   工程和以前逐字相同),只有 depthwise 时以前没人拷,工程展开失败(2026-12-10 抽取差分 F3)。
    for k in keys:
        info = OP_DIRS.get(k) or {}
        root = info.get("root") or ACC
        for rel in info.get("headers", []) or []:
            ap = os.path.join(root, rel)
            if os.path.basename(ap) in seen:
                continue
            if not os.path.isfile(ap):
                say(T(f"[算子] ⚠ {k} 登记的头文件「{rel}」在 {root} 下不存在,跳过",
                      f"[op] ⚠ header \"{rel}\" registered for {k} does not exist under {root}, skipped"))
                continue
            _copy_files([ap], os.path.join(rtl, info["out"], "core", "common"))
            seen.add(os.path.basename(ap))
            counts[info["out"]] = counts.get(info["out"], 0) + 1
            say(T(f"[算子] {k}:头文件 {os.path.basename(ap)} → {info['out']}/core/common/(别的算子没带进来)",
                  f"[op] {k}: header {os.path.basename(ap)} → {info['out']}/core/common/ (no other operator brought it)"))
    return mcif_src, mcif_all, used_mcif


def _copy_shared(rtl, counts, mcif_src, mcif_all, used_mcif, say):
    """导出第 3 步:共享件(浮点库、没被认领的 MCIF、misc / 04_Perip、顶层 defines)。"""
    # ---- 3) 共享件 ----
    # 3a 浮点 fp → shared_fp
    fpd = os.path.join(rtl, "shared_fp")
    counts["shared_fp"] = _copy_tree_flat(os.path.join(ACC, SHARED_FP_DIR), fpd)
    # 3b 公共 MCIF(没被任何算子认领的)+ misc + 04_Perip → shared_misc
    miscd = os.path.join(rtl, "shared_misc")
    nm = _copy_files(
        [os.path.join(mcif_src, f) for f in mcif_all if f not in used_mcif],
        os.path.join(miscd, "mcif_common"))
    no = 0
    for d in MISC_DIRS:
        no += _copy_tree_flat(os.path.join(ACC, d), os.path.join(miscd, os.path.basename(d)))
    counts["shared_misc"] = nm + no
    # 3c 顶层 defines(*.vh)→ defines/
    #   根目录 .vh 是"权威版",统一覆盖 rtl/ 下同名 .vh(防子目录同名份 include 消歧失效)。
    #   (历史案例 s_CONV_defines.vh 已吸收进 group/matrix/MATRIX_defines.vh 并删除;
    #   现根目录仅剩 TOP_defines.vh——已瘦身到共享件所需的 37 个活宏,
    #   算子核各用自己目录里的私有 defines,不受此覆盖影响。)
    defd = os.path.join(rtl, "defines")
    #   (TOP_defines.vh 在 common/ 下;根目录与 common/ 顶层的 .vh 都算权威版)
    _vh_dirs = [ACC, os.path.join(ACC, "common")]
    _vh_srcs = [os.path.join(dd, f) for dd in _vh_dirs if os.path.isdir(dd)
                for f in os.listdir(dd) if f.endswith(".vh")]
    root_vh = {os.path.basename(f): f for f in _vh_srcs}
    counts["defines"] = _copy_files(_vh_srcs, defd)
    # 统一覆盖:rtl/ 任意子目录里与根目录 .vh 同名的文件,全部换成权威版
    overwritten = 0
    for root, _, files in os.walk(rtl):
        if os.path.abspath(root) == os.path.abspath(defd):
            continue
        for fn in files:
            if fn in root_vh:
                shutil.copy2(root_vh[fn], os.path.join(root, fn))
                overwritten += 1
    if overwritten:
        say(T(f"[defines] 统一覆盖 {overwritten} 个子目录同名 .vh 为根目录权威版(防 include 消歧失效)",
              f"[defines] {overwritten} same-named .vh files in subdirectories overwritten with the authoritative root "
              f"version (so `include cannot pick the wrong one)"))
    # 3d 共享格式库 common/fmt:源码里写 `include "fmt/acc_fmt.vh"`,相对的是放 TOP_defines.vh 的 common/ 那一层,
    #   导出后那一层就是 defines/ → 头文件放 defines/fmt/;模块(fmt_acc_to_fp16、fmt_out_scale …,mx / gemm 用)放 shared_misc/fmt/。
    #   group/matrix 里的 MX 文件 include 它:缺这一目录,transformer 的导出工程 Verilator 编不过。
    fmt_src = os.path.join(ACC, "common", "fmt")
    counts["defines"] += _copy_files([os.path.join(fmt_src, f) for f in sorted(os.listdir(fmt_src)) if f.endswith(".vh")],
                                     os.path.join(defd, "fmt"))
    counts["shared_misc"] += _copy_files([os.path.join(fmt_src, f) for f in sorted(os.listdir(fmt_src)) if f.endswith(".v")],
                                         os.path.join(miscd, "fmt"))


def _copy_cpu_soc(rtl, counts):
    """导出第 4 步:CPU 和 SoC 的 RTL 拷进 rtl/cpu_soc/。"""
    # ---- 4) CPU / SoC(也是 RTL,归 rtl/cpu_soc)----
    cpud = os.path.join(rtl, "cpu_soc")
    nc = 0
    for d in ["top", "core", "icache", "dcache", "soc", "tcm"]:
        nc += _copy_tree_flat(os.path.join(SRC, d), os.path.join(cpud, d))
    counts["cpu_soc"] = nc


def _stage_os_linux(dest, counts):
    """导出第 5b 步:Linux 内核镜像和镜像构建脚本拷进 os_linux/(跑 Linux 验证用,导出时不跑)。"""
    # ---- 5b) Linux OS:内核镜像 + 镜像构建脚本(跑 Linux 验证用,本次不跑)----
    osd = os.path.join(dest, "os_linux")
    n_os = 0
    if os.path.exists(os.path.join(ROOT, "image")):
        shutil.copytree(os.path.join(ROOT, "image"), os.path.join(osd, "image"),
                        dirs_exist_ok=True)
    if os.path.exists(os.path.join(ROOT, "build-os")):
        shutil.copytree(os.path.join(ROOT, "build-os"), os.path.join(osd, "build-os"),
                        dirs_exist_ok=True)
    if os.path.isdir(osd):
        n_os = sum(len(fs) for _, _, fs in os.walk(osd))
    counts["os_linux"] = n_os


def _write_flist(dest, rtl):
    """导出第 7 步:rtl.f 文件清单(收齐 rtl/ 下所有 .v / .sv)。返回清单行数。"""
    # ---- 7) 生成 rtl.f 文件清单(收齐所有 RTL,导出版编译用)----
    flist = os.path.join(dest, "rtl.f")
    # LF + 正斜杠:CRLF 和反斜杠在 WSL / Linux 上喂给 Verilator 会把路径拼坏(Vivado 两种分隔符都认)。
    with open(flist, "w", encoding="utf-8", newline="\n") as f:
        for root, _, files in os.walk(rtl):
            for fn in sorted(files):
                if fn.endswith((".v", ".sv")):
                    f.write(os.path.relpath(os.path.join(root, fn), dest).replace(os.sep, "/") + "\n")
    with open(flist, encoding="utf-8") as f:
        n_flist = sum(1 for _ in f)
    return n_flist


def _report_counts(keys, counts, n_flist, dest, say):
    """导出收尾:按类别报文件数,最后一行报导出到哪里。"""
    say("")
    say(T("==== 分类统计 ====", "==== file counts by category ===="))
    for k in ["interconnect"] + [OP_DIRS[x]["out"] for x in keys if x in OP_DIRS] \
             + ["shared_fp", "shared_misc", "defines", "cpu_soc", "mcu_sw", "os_linux", "sim", "fpga"]:
        if k in counts:
            say(T(f"  {k:14s}: {counts[k]} 文件", f"  {k:14s}: {counts[k]} files"))
    #   scripts/quickstart.py 按「rtl.f 收录 RTL」(英文 "RTL files listed in rtl.f")取这一行
    say(T(f"  rtl.f 收录 RTL : {n_flist} 个", f"  RTL files listed in rtl.f : {n_flist}"))
    say("")
    say(T(f"导出完成 → {dest}", f"export finished → {dest}"))


def _premise_check_module():
    """models/premise_check.py(定理前提的检查器;登记表 models/premises.json 由 Lean 生成)。"""
    _m = os.path.join(ROOT, "models")
    if _m not in sys.path:
        sys.path.insert(0, _m)
    import premise_check
    return premise_check


def _premise_gate(keys, tout_tier, op_tout, op_tin, op_buf, dram_dw, defines, rd_bits):
    """导出之前查定理前提(含自定义算子有没有形式化保证);不满足抛 premise_check.PremiseError。返回检查结果。"""
    return _premise_check_module().require_export(keys, tout_tier=tout_tier, op_tout=op_tout, op_tin=op_tin,
                                                  op_buf=bufs_from_defines(keys, defines, op_buf or {}),
                                                  dram_dw=dram_dw, defines=defines, rd_bits=rd_bits)


def _premise_readme(dest, res, say):
    """README 末尾加「形式化保证」一节(没有形式化保证的自定义算子在这里标出来),报告里印一行;
    再写保证合同 assurance_contract.json / .md(models/assurance_contract.py:哪条证明 + 静态查过、哪条起跑检查拒绝、
    哪条只有测试、哪条只上报、哪条是假设;有模型的生成路径之后按层表重写一遍)。"""
    _premise_check_module().append_readme(dest, res)
    say(res.summary())
    _ev = _premise_check_module().evaluator_line(res)
    if _ev:
        say(_ev)
    import assurance_contract
    assurance_contract.write(dest, res)


def export(keys, dest, gen_module=None, op_opts=None, tout_tier=8, op_tout=None, op_tin=None,
           op_buf=None, bus_dw=128, dram_dw=32, periph_cut=None, op_win=None, defines=None,
           csr_base=0x96000000, win_span=0x40000, rd_bits=256):
    """全量导出 + 分类。keys=算子 key 列表;dest=导出目标目录。
    op_win={op_key:int} per-op 控制窗口(CSR 窗口)显式指定(GUI 节点「CSR 窗口」下拉;
      基址 = 0x96000000 + win*0x40000,合法 0..MAX_CTRL_WIN 不重复;算子组 matrix / elem 和融合壳
      convdw 的窗口固定在 ops_builtin.json gen.ctrl_ports,不能指定)。未列出的算子按 keys 顺序填最小
      空闲窗口。生成顶层 --win 和本工程的 acc_addr_map.h(固件的窗口号来源)共用同一分配结果,
      空窗口由生成器补 AXI-Lite stub。
    op_opts={op_key:{opt:val}} 各算子节点的可勾选属性(如 convint8 的 res=ResAdd)。
    op_tout={op_key:int} per-op 阵列 Tout 覆盖(GUI 节点上各自选的档),只对已参数化核生效;
      未列出的算子继承全局宏 `Tout(由 tout_tier 决定 +define+TOUT_T16)。
    op_tin={op_key:int} per-op 输入并行度 base_Tin 覆盖(仅 conv/convint8 有真旋钮),只对有
      tin_param 的核生效;未列出的算子继承全局宏 `base_Tin。约束 Tout<=Tin<=2*Tout。
    op_buf={op_key:{dat_buf_log2bits?,dat_bram_num?}} per-op 数据缓存容量覆盖。
    bus_dw=SoC 统一总线宽 BUS_DW(数据 crossbar DataXbarNode 的 data_dw,32/64/128/256;默认 128)。
      传给生成器 --bus-dw → 生成的平铺顶层 aivado_acc_flat 的 M_AXI_DATA_WIDTH 默认值直接参数化,
      导出 SoC 按所选总线宽编译(平铺版无 wrapper,不需要额外改写)。128 时不传,生成器输出与默认相同。
    dram_dw=片外 DRAM 数据宽 DRAM_DW(DramNode 的 dram_dw,32/64/128/256;默认 32)。RTL 已全参数化
      (biriscv_soc generate if(DRAM_DW==32) 自动切窄/宽路),只需把 GUI 选的值作为 run_sim.sh 里
      DRAM_DW 的默认值(>32 → +define+DRAM_DW=N +DRAM_WIDE,RTL 自动走方案②宽路)。
    rd_bits=平台读通路位宽(DramNode 的 rd_bits,256 / 512):和各算子的「一拍几位」一起按 rd_canvas_macros 写宏。
    ZCU102 的板级内存只有纯 PS 平台一种(以前的 mem="pl" / 只有 PL DDR4 的顶层 2026-12-09 删了)。返回报告文本。"""
    if not keys:
        raise ValueError(T("没有算子", "no operators"))
    #   定理前提登记表(models/premise_check.py,前提本身由 Lean 生成):在写任何文件之前查,不满足就 PremiseError(ValueError)
    _premises = _premise_gate(keys, tout_tier, op_tout, op_tin, op_buf, dram_dw, defines, rd_bits)
    #   defines 里的档位宏不能和画布冲突(F1,见 _CANVAS_TIER_FAMS 上面那段);同样在写任何文件之前查
    _require_tier_consistent(keys, tout_tier, op_tout, op_tin, defines)
    op_opts = op_opts or {}
    op_tout = op_tout or {}
    op_tin  = op_tin or {}
    op_buf  = op_buf or {}
    op_win  = {k: int(v) for k, v in (op_win or {}).items() if k in keys}
    bus_dw  = int(bus_dw or 128)
    dram_dw = int(dram_dw or 32)
    #   dest 立刻绝对化:生成顶层那一步在 top/ 目录下跑子进程,相对的 dest 会相对 top/ 解析到不存在的目录。
    dest = os.path.abspath(dest)
    _merge_custom_ops()    # 合并 GUI 注册的自定义算子到 OP_DIRS/MCIF_OP_HINT/MEM_OF_OP
    _check_op_rtl(keys)
    # ---- 控制窗口分配(生成顶层 / acc_addr_map.h / README 三处共用这一份)----
    #   非法(重复/越界)在此即抛 ValueError,GUI 侧提前校验过的正常到不了这里。
    win_of_op = assign_ctrl_windows(keys, op_win)
    #   和生成器不带 --win 时自己分的一样 → 不传 --win(算子组的窗口是固定的,不能拿「窗口 == 序号」判)
    win_is_identity = win_of_op == assign_ctrl_windows(keys, {})
    n_op = len(keys)
    _write_addr_map(dest, win_of_op, csr_base, win_span)
    # 平铺版顶层:生成器直接产出单个扁平模块 aivado_acc_flat(soc.v 例化的正是这个字面名)。
    #   没有 wrapper + acc_Nop_top 嵌套。gen_module 必须 = "aivado_acc_flat",否则模块名与
    #   soc.v 例化名不匹配 → 编译报 can't-resolve。允许外部传自定义名,但默认恒为 aivado_acc_flat。
    gen_module = gen_module or "aivado_acc_flat"
    log = []
    def say(s): log.append(s)

    os.makedirs(dest, exist_ok=True)
    rtl = os.path.join(dest, "rtl")
    counts = {}

    # ---- 1) 生成顶层(参数化双 crossbar)到 interconnect/,再拷公共互联件 ----
    op_buf = bufs_from_defines(keys, defines, op_buf)   # 构建宏里的 MX_ROWS 等 → 例化参数(和格式掩码同一条路)
    #   读通路(平台 256 / 512 + 各算子一拍几位):DSE 那套已经带着宏;手工画布选的在这里补成宏
    #     (有 DSE defines 时并进 defines,没有时并进手工导出的那套加速器宏 _acc_macros,进 build_stage2.tcl)
    rd_add, rd_notes = rd_canvas_macros(keys, op_buf, rd_bits, defines, op_tout, tout_tier)
    if not defines and dram_dw >= 256:
        #   手工画布:平台读通路 ≤ 256 就是 DRAM_DW;纯 PS 板级顶层按 TS_WIDE / TS_DW64 定 DW(256 / 64,都不带 = 128),
        #     不写的话仿真按 256、建出来的 bit 却是 128(DSE 那套的宏集里自己带着)
        rd_add = ["TS_WIDE"] + rd_add
    elif not defines and dram_dw == 64:
        rd_add = ["TS_DW64"] + rd_add
    if dram_dw < 64:
        say(T("[读通路] ⚠ DRAM_DW = %d:仿真照这个位宽;ZCU102 纯 PS 板级顶层只有 64 / 128 / 256 三档,建出来的 bit 是 128 位。",
              "[read path] ⚠ DRAM_DW = %d: simulation uses this width; the ZCU102 pure-PS board top has 64 / 128 / 256 only, so the "
              "bit is built at 128.") % dram_dw)
    for _n in rd_notes:
        say(T("[读通路] ", "[read path] ") + _n)
    if rd_add:
        say(T("[读通路] 写宏:", "[read path] macros: ") + " ".join(rd_add))
        if defines:
            defines = list(defines) + rd_add
    if defines:
        #   画布的档位宏并进 defines(F1):build_stage2.tcl / gui_hier 拿到的和 run_sim.sh 是同一档。
        #     已有的不重复(冲突的上面已经拒了,剩下同族的都是同一档);DSE / generate 的 defines 本来就带着,一个都不加。
        _have = {d.split("=", 1)[0] for d in defines}
        _tier_add = [m for m in _canvas_tier_macros(keys, tout_tier, {k: int(v) for k, v in op_tout.items() if k in keys},
                                                    {k: int(v) for k, v in op_tin.items() if k in keys})
                     if m not in _have]
        if _tier_add:
            defines = list(defines) + _tier_add
            say(T("[档位] defines 里没有画布的档位宏,补上(进 build_stage2.tcl,和 run_sim.sh 同一档):",
                  "[tier] the defines lack the canvas tier macros; added (into build_stage2.tcl, same tier as run_sim.sh): ")
                + " ".join(_tier_add))
    icd, top_v, tout_tier, eff_tout = _generate_top(keys, dest, rtl, gen_module, op_tout, op_tin, op_buf, bus_dw,
                                                    tout_tier, win_of_op, win_is_identity,
                                                    fmt_sets_from_defines(keys, defines), say,
                                                    rd512=top_needs_rd512(list(defines or []) + list(rd_add)))
    _copy_interconnect(keys, icd, counts)

    # ---- 2) 每个算子一个文件夹;conv 与 convint8 同在时给 convint8 的 MCIF 改名 ----
    mcif_src, mcif_all, used_mcif = _copy_operator_dirs(keys, rtl, counts, say)
    # ---- 3) 共享件  4) CPU / SoC ----
    _copy_shared(rtl, counts, mcif_src, mcif_all, used_mcif, say)
    _copy_cpu_soc(rtl, counts)

    # ---- 5) 软件  5b) Linux  6) 仿真环境  7) rtl.f ----
    _stage_software(dest, keys, counts, say)
    if "mx" in keys:
        _stage_mx_selftest_data(dest, fmt_sets_from_defines(keys, defines).get("mx", {}), say,
                                rd_dw=mx_rd_dw_of(list(defines or []) + list(rd_add), op_buf))
    _stage_os_linux(dest, counts)
    _stage_sim_env(dest, keys, counts)
    n_flist = _write_flist(dest, rtl)

    # eff_tout = 每算子的有效 Tout(用于给 run_sim 透传 per-op tb/driver 编译宏)。
    #   eff_tin = 每算子的有效 base_Tin(仅 conv/convint8 有真旋钮;用于自包含 tb 的档位宏)。
    eff_tin = {k: int(v) for k, v in op_tin.items() if k in keys}
    _stage_fpga_board(dest, counts, eff_tout, defines, say,
                      acc_macros=_acc_macros(keys, op_opts, tout_tier, eff_tout, eff_tin, periph_cut)
                      + ([] if defines else rd_add))
    # ---- 8) README + run_sim.sh ----
    #   先写 run_sim.sh:它知道本工程到底有哪些功能、各用哪个台,README 的功能表照它出。
    _sim_info = _write_run_sim(dest, keys, gen_module, op_opts, tout_tier, eff_tout, eff_tin, dram_dw, periph_cut, defines)
    _write_readme(dest, keys, gen_module, counts, n_flist, win_of_op, _sim_info)
    _premise_readme(dest, _premises, say)
    # convint8 + pool 都在 → 额外生成 run_mnist.sh(LeNet5 风格全硬件 MNIST 一键跑)。
    if "convint8" in keys and "pool" in keys:
        _write_run_mnist(dest, gen_module, dram_dw, keys)
        say(T("[MNIST] 已生成 run_mnist.sh(convint8+pool 全硬件 MNIST CNN)",
              "[MNIST] generated run_mnist.sh (all-hardware MNIST CNN on convint8+pool)"))

    # ---- 9) GUI 层次一致的次顶层(gui_hier):biriscv_soc + RiscvSoc(纯 Python,无 yosys)----
    #   用本工程刚生成的 acc(top_v=dest/rtl/interconnect/aivado_acc_flat.v)保证 gui_hier 与工程自洽。
    _emit_gui_hier(dest, keys, periph_cut, defines, say, acc_file=top_v)

    _report_counts(keys, counts, n_flist, dest, say)
    return "\n".join(log)


def _readme_sim_tables(sim_info, win_of_op):
    """(中文表, 英文表, 中文要多久, 英文要多久):README「跑仿真」一节里按本工程实际有的功能生成的部分。"""
    if not sim_info:
        return "", "", "", ""
    zh = ["| 功能 | 算子(控制窗口) | 用哪个台 | 仿真本身 |", "|---|---|---|---|"]
    en = ["| function | operator (control window) | testbench | simulation alone |", "|---|---|---|---|"]
    for name, opk, tb, sec in sim_info["funcs"]:
        zh.append("| `%s` | %s(%s) | `sim/%s/`,全 SoC | %s |" % (name, opk, win_of_op.get(opk, "-"), tb, ("约 %d 秒" % sec) if sec else "没量过"))
        en.append("| `%s` | %s (%s) | `sim/%s/`, full SoC | %s |" % (name, opk, win_of_op.get(opk, "-"), tb, ("about %d s" % sec) if sec else "not measured"))
    for k, tb in sim_info["sc"]:
        zh.append("| `%s` | %s(%s) | `sim/%s/`,自包含(只有算子核,`run_%s.sh`) | 不到 1 秒 |" % (k, k, win_of_op.get(k, "-"), tb, k))
        en.append("| `%s` | %s (%s) | `sim/%s/`, self-contained (operator core only, `run_%s.sh`) | under 1 s |" % (k, k, win_of_op.get(k, "-"), tb, k))
    how_zh = ("本工程:不带参数跑的是 `%s`;`bash run_sim.sh all` = %s。`bash run_sim.sh --help` 列出同一张表。"
              % (sim_info["first"], sim_info["all_eta_zh"]))
    how_en = ("This project: with no argument the script runs `%s`; `bash run_sim.sh all` = %s. `bash run_sim.sh --help` prints the same table."
              % (sim_info["first"], sim_info["all_eta_en"]))
    return "\n".join(zh), "\n".join(en), how_zh, how_en


def _readme_windows(win_of_op, row_fmt, gap_fmt):
    """README 的窗口表:每个窗口一行(算子组 matrix / elem、融合壳 convdw 每个成员一行,写成 单元.寄存器表),
    空窗口也列出来(生成器补 stub)。"""
    rows = [row_fmt % (w, k if name == k else "%s.%s" % (k, name), 0x96000000 + w * 0x40000)
            for w, k, name in window_table(win_of_op)]
    rows += [gap_fmt % g for g in window_gaps(win_of_op)]
    rows.sort(key=lambda r: int(r.split(":")[0].split()[-1]))
    return "\n".join(rows)


def _readme_en(keys, gen_module, n_flist, win_of_op, sim_info, tb_gap):
    """导出工程 README 的英文版(--lang en 导出时它是 README.md,中文版另存 README.zh.md;反过来它是 README.en.md)。"""
    wins = _readme_windows(win_of_op, "  window %2d: %-14s CSR base 0x%08x", "  window %2d: (empty)        stub (writes dropped with OKAY / reads return 0)")
    _, tbl, _, how = _readme_sim_tables(sim_info, win_of_op)
    gap = ""
    if tb_gap:
        gap = ("### Operators this project can NOT check -- all green does not mean all checked\n```\n"
               + "".join("  operator %-10s its testbench %-20s is not in this project\n" % (k, t) for k, t in tb_gap)
               + "```\nThose testbenches live outside the repository's `tb/` directory and assume the main-repository layout. "
                 "Check these operators in the main repository: `bash tb/regress_more.sh`.\n\n")
    return f"""# Aivado exported project (operators: {', '.join(keys)})

Generated by the exporter `gui/export_project.py` (the GUI's "Export project" and `aivado generate` both use it). {len(keys)} operator(s) are
connected into a SoC through a parameterised dual crossbar; the accelerator top module is `{gen_module}`. The Chinese version of this file is `README.zh.md`.

## Control windows (software selects an operator by its CSR base)
{wins}

## Layout
```
.
├── README.md / README.zh.md
├── run_sim.sh           build + simulate (Verilator); some projects also have run_<operator>.sh (a self-contained testbench of that operator)
├── addr_map.json        memory map: CSR window base of each operator (acc_addr_map.h is the same for C)
├── rtl.f                list of all RTL files ({n_flist})
├── rtl/                 all hardware RTL, CPU included (interconnect/, op_*/, cpu_soc/, shared_fp/, shared_misc/, defines/)
├── mcu_sw/              software: bare-metal drivers (sdk/baremetal), Linux user-space drivers (sdk/linux), scripts
├── os_linux/            Linux image and its build scripts (not needed for the bare-metal co-simulation)
├── sim/                 testbenches; sim/verdict.sh is the one place that decides PASS / FAIL
├── gui_hier/            a sub-top that mirrors the GUI canvas hierarchy
├── tools/               OpenOCD configurations
├── model/               (only when exported with `aivado generate` / `write_project`) the model this project was exported for: net.json + DSE.txt
└── fpga/                board flows: genesys2/ (XC7K325T) and zcu102/ (XCZU9EG), each with scripts/run_stage2.sh
```

## Simulation
```
bash run_sim.sh            # no argument: the function that reaches a verdict fastest in this project
bash run_sim.sh <function>
bash run_sim.sh all        # every function in turn, then a PASS/FAIL + time table
bash run_sim.sh --help     # the functions of this project and roughly how long each takes
```
{tbl}

**How long.** A full-SoC function first needs Verilator to build the whole SoC: 2 - 3 minutes per build (measured on a 28-core machine; fewer cores take
longer); the simulation itself takes seconds to a minute or two. Testbenches that share the same SoC shell are merged into one at export time
(`sim/tb_soc_all*/`), so the functions under one merged testbench are built once. A self-contained testbench (`run_<operator>.sh`) builds only
the operator core: under a minute. {how}

By default the script prints progress and the verdict only; the full build and simulation output goes to log files whose paths it prints
(`VERBOSE=1` prints everything). After a build only the executable is kept (`KEEP_BUILD=1` keeps the intermediate files, about 230 MB per build
directory). If the RTL or a testbench changed, the next run rebuilds. `SEPARATE_TB=1 bash run_sim.sh <function>` uses the original, unmerged testbench.

{gap}### Reading the verdict
Every run_*.sh ends with a verdict block and reports through **its own exit code**: **0 = PASS / 1 = FAIL / 2 = no verdict** (the log has no
verdict line at all -- treated as a failure, not as a pass).

| you see | meaning |
|---|---|
| `result small error` | **PASS**: every element within 1% relative AND 0.01 absolute |
| many `small error!` lines in the log | **normal**: a passing run prints one line per element |
| `INT8 CONV 端到端 PASS (N/N 全对)` / `PASS (bit-exact)` | PASS, and bit-exact |
| `result mismatch` / `INT8 CONV FAIL` / `large error!` | FAIL |

Do not rely on the exit code of the simulated program itself: a failing testbench also ends with `$finish`, which Verilator treats as a normal
exit. The decision logic is in `sim/verdict.sh` only.

On Windows run the scripts inside WSL (Verilator is a Linux executable): `wsl -d Ubuntu-22.04 -- bash -c 'cd /mnt/c/<this project> && bash run_sim.sh <function>'`.

## Building a bitstream

### This project's `run_stage2.sh` versus `aivado build` in the main repository
| | what it builds | what it has been verified to do | use it when |
|---|---|---|---|
| `fpga/<board>/scripts/run_stage2.sh` **(this project)** | the "stage 2" SoC from **the RTL in this directory** (with this model's DSE tiers on ZCU102). On ZCU102 the board top is the **pure-PS platform** (every DRAM address of the SoC goes to the PS DDR4 through S_AXI_HP0; the PL DDR4 is not used). UART loader, able to boot Linux | ZCU102: an exported VGG-16 project built and ran on the board (feat byte-exact 130/130). Linux on the pure-PS platform has booted in simulation only (2026-12-09), not yet on the board. Genesys2: board-verified with its own tiers | you want a self-contained SoC to modify (RTL, peripherals, your own software or Linux) |
| `python aivado.py build <model>` **(main repository)** | the bitstream of one of the **delivered, dedicated SoCs** in the main repository (`fpga/zcu102_psddr`). It does **not** read this exported directory | all nine models were measured on the board on these bitstreams; `aivado deploy` manifests name them | you want an existing model running on the board with a checked result |

{_BIT_ROUTES_EN}

Time: {_STAGE2_DUR_EN} (the figure of the delivered bitstreams in the main repository; this project's own flow was not timed separately).

### Steps (both boards have the same structure)
```
# Genesys2 / XC7K325T
cd fpga/genesys2/scripts
./run_stage2.sh --stage-only    # 1. staging (loader, RTL, constraints, scripts -> build_fpga/); no Vivado, tens of seconds
( cd ../../../build_fpga && vivado -mode batch -source gen_ips.tcl )   # 2. once: generate the MIG DDR3 + axi_cdc IPs (minutes)
./run_stage2.sh                 # 3. bitstream -> build_fpga/genesys2_linux.bit

# ZCU102 / XCZU9EG
cd fpga/zcu102/scripts
./run_stage2.sh --stage-only    # 1. staging -> build_fpga_zcu102/
( cd ../../../build_fpga_zcu102 && vivado -mode batch -source gen_ips.tcl )   # 2. once: axi_cdc / axi_cdc256 / axi_dwconv IPs (a few minutes)
./run_stage2.sh                 # 3. bitstream -> build_fpga_zcu102/zcu102_ps.bit (+ psu_init.tcl)
xsct fpga/zcu102/scripts/program_ps.tcl   # 4. (from the project root) FSBL brings up the PS DDR, programs the bit, removes the PS/PL isolation
```
- ZCU102 memory: the pure-PS top (`fpga/zcu102/psonly/`, constraints `constrs/zcu102_psonly.xdc`) is the one all of the main repository's delivered ZCU102 bits (CNN and transformer) use (`fpga/zcu102_psddr/build_ps_common.tcl`, board-verified). An exported project on this top has been built and run on the board (`aivado generate` for VGG-16 → `run_stage2.sh` → `program_ps.tcl` → VGG-16 feat byte-exact 130/130, WNS +0.076 ns). Firmware must use this project's window numbers: they are packed by the operators actually instantiated (see `acc_addr_map.h` here), unlike the delivered SoCs' fixed slots; a delivered firmware that hard-codes its windows has to be rebuilt with `-DACC_WIN_<OP>=` from this project's `acc_addr_map.h`.
- The two boards are not equivalent: ZCU102's `build_stage2.tcl` carries **this model's DSE tiers**; Genesys2's carries the tiers that board was
  verified with (the DSE targets the ZCU102 part). Do not hand-edit the defines in `build_stage2.tcl`: `run_sim.sh` and `gui_hier/` would keep the old tiers.
- If step 2 was skipped, step 3 stops before Vivado and prints the command.
- Vivado: the script looks for `vivado` on PATH; otherwise set `VIVADO=` at the TODO near the top of the script.
- Board bring-up, flashing and JTAG debugging: `fpga/<board>/上板操作-从零到Linux.md` (Chinese); board differences: `fpga/zcu102/README.md`.

## Notes
- Operator directories depend on each other in places (e.g. Matrix/Softmax uses the Argmax comparator of Conv); all RTL is exported and `rtl.f` lists it all.
- `conv` and `convres` share one driver; `filter` and `elementwise` belong to the same elem operator group, but each has its own CSR window and register file (filter_csr.h / elem_csr.h).
"""


def _write_readme(dest, keys, gen_module, counts, n_flist, win_of_op=None, sim_info=None):
    win_of_op = win_of_op or assign_ctrl_windows(keys, {})
    wins = _readme_windows(win_of_op, "  窗口 %2d: %-14s CSR 基址 0x%08x", "  窗口 %2d: (空)           stub 应答(写丢弃 OKAY / 读 0)")
    #   算出「本次算子登记了台、但这棵导出树里没有」的那些(踩坑总账 §9.66),写进 README:
    #     否则 run_sim.sh all 全绿,而那个算子根本没验。例如 TB_OF_OP 登记的 tb_convdw_fuse / tb_dw_acc
    #     是 src/operator/0{7,6}_*/tb/ 里的单个 .v,不在仓库 tb/ 下。
    _tb_gap = []
    for _k in sorted(keys):
        for _t in sorted(TB_OF_OP.get(_k, ())):
            if not os.path.isdir(os.path.join(dest, "sim", _t)):
                _tb_gap.append((_k, _t))
    #   把 tb 缺口组装成一块;没有缺口就是空串(不留一段空标题)
    if _tb_gap:
        _TB_GAP_BLOCK = (
            "### ⚠ 本工程**验不了**这些算子 —— 全绿不等于全验过\n"
            "```\n"
            + "".join("  算子 %-10s 它的台 %-20s 本工程里没有\n" % (k, t) for k, t in _tb_gap)
            + "```\n"
            "这不是「没有台」,是那些台**不在仓库的 `tb/` 目录下**"
            "(它们是 `src/operator/0{7,6}_*/tb/` 里的单个 `.v`),"
            "而导出只从 `tb/` 挑目录 —— 所以这棵树里拿不到它们。\n"
            "它们的 runner 假设**主仓库布局**(`cd ../../..`、相对路径引 `ops/conv`、写 `/tmp`),"
            "按原样搬过来也跑不起来。\n"
            "⇒ 要验这些算子,请到**主仓库**跑:`bash tb/regress_more.sh`"
            "(covers convdw / convdw_e2e / dw_mac / dw_engine / dw_acc)。\n"
            "★为什么要把这段写出来:`bash run_sim.sh all` 会**全绿**,"
            "而上面列的算子一个都没验 —— 对 MobileNetV2 这种主算力就在 `convdw` 的模型,"
            "那个绿灯几乎什么都没证明。详见主仓库 踩坑总账 §9.66。\n\n")
    else:
        _TB_GAP_BLOCK = ""

    # 只列出本次实际导出的算子文件夹
    _op_desc = {
        "conv":     "FP16 卷积(FP16×INT4 → FP20 累加 → FP16)",
        "convint8": "INT8 卷积(INT8×INT8 → INT32 → 重量化 → INT8)",
        "elem":     "逐元素运算 + Filter(1D 卷积)",
        "matrix":   "Softmax / LayerNorm / 通道池化 / 矩阵乘(MVM)",
        "pool":     "INT8 空间池化",
        "dw":       "depthwise 卷积(行缓存 + 逐通道重量化)",
        "convdw":   "conv 1×1 → depthwise 融合(中间结果不落 DRAM)",
        "mx":       "microscaling 矩阵 × 向量(权重 MXINT8 / MXFP4)",
    }
    op_folder_lines = "\n".join(
        f"│   ├── {OP_DIRS[k]['out']+'/':16s}{_op_desc.get(k, '算子 ' + k)}:{os.path.basename(OP_DIRS[k]['shell'])}(顶层壳)+ core/"
        for k in keys if k in OP_DIRS)
    #   「支持的功能」只列本工程里真有的算子
    _func_of = {"conv": "`conv`(plain) `convres`(+ResAdd)", "elem": "`elementwise`  `filter`",
                "matrix": "`softmax`  `chpool`  `layernorm`  `mvm`(FWtrans)  `mvmtrp`(Trans)"}
    func_lines = "\n".join("- %s 算子(窗口 %s):%s" % (k, win_of_op.get(k, "-"), _func_of[k]) for k in keys if k in _func_of)
    convint8_func_note = (
        "\n- convint8 算子:        `convint8`(自包含 tb,端到端 INT8 卷积 golden 位级比对)"
        if "convint8" in keys else "")
    convint8_extra_note = (
        "\n- convint8 用自包含 tb_convint8 验证(不走裸机驱动 + 全 SoC):tb 自己当 CSR 主 + "
        "backdoor 预载/读回 DRAM。run_sim.sh convint8 会转调 run_convint8.sh。\n"
        "- convint8 与 conv(FP16×INT4)是同一个算子壳 conv_shell 的两档(PREC 参数),RTL 只导出一份;"
        "两档可以同时出现在一个工程里,各占自己的控制窗口和 mem 口(conv 0/1,convint8 6/7)。"
        if "convint8" in keys else "")
    _tbl_zh, _tbl_en, _how_zh, _how_en = _readme_sim_tables(sim_info, win_of_op)
    txt = f"""# Aivado 导出工程(算子:{', '.join(keys)})

由导出器 gui/export_project.py 生成(GUI「导出工程」与 `aivado generate` 都走它)。{len(keys)} 个算子经参数化双 crossbar 串成 SoC,顶层模块 = `{gen_module}`。

## 控制窗口(软件改 CSR 基址选算子)
{wins}

## 目录结构(按功能分类,全部硬件都在 rtl/ 下)
```
.
├── README.md            本文件
├── run_sim.sh           一键编译+仿真(verilator);有些工程还带 run_<算子>.sh(该算子自包含的 testbench)
├── addr_map.json        内存映射:各算子的控制窗口基址(acc_addr_map.h 是给 C 用的同一份)
├── rtl.f                全部 RTL 文件清单({n_flist} 个)
├── rtl/                 ★ 所有硬件 RTL(含 CPU)都在这
│   ├── interconnect/    平铺顶层 {gen_module}(单模块,含双 crossbar + CSR-intercept)+ CSB/AXI_Lite 公共件
{op_folder_lines}
│   ├── cpu_soc/         biRISC-V CPU + cache + SoC 总线/外设(CPU 也是 RTL)
│   ├── shared_fp/       fp 共享浮点（多算子共用）
│   ├── shared_misc/     公共 MCIF + misc + 04_Perip
│   └── defines/         *.vh 宏定义
├── mcu_sw/              软件(非 RTL)
│   ├── sdk/baremetal/   裸机驱动 + crt0/link.ld + soc.h(CSR 基址在这改)
│   ├── sdk/linux/       Linux 用户态加速器驱动(mmap CSR,acc_*.c)
│   └── scripts/         make_hex.py(ELF→hex)
├── os_linux/            Linux OS(跑 Linux 验证用;裸机协同验证不需要)
│   ├── image/           预编译 biriscv-linux-5.4 内核 ELF
│   └── build-os/        内核镜像构建脚本(busybox/kernel54/dts/bootimg)
├── sim/                 各 tb 仿真环境 + build 脚本
├── gui_hier/            与 GUI 画布层次一致的次顶层(给想按画布层次看 RTL 的人;说明见其 README)
├── tools/               OpenOCD 调试 / 烧录配置
├── model/               (用 aivado generate / write_project 导出时才有)这份工程是给哪个模型导出的:层表 net.json + DSE 结论 DSE.txt
└── fpga/                ★上板部署:两块板,各跑自己的 run_stage2.sh 出 bit
    ├── genesys2/        Genesys2/XC7K325T(已板级实测)
    │   ├── rtl/         板级顶层 genesys2_top_ddr.v + axi4_bram + axi_router2(后两个两板共用)
    │   ├── constrs/     XDC 约束(引脚/时序)
    │   ├── scripts/     run_stage2.sh(一键出 bit)+ build_stage2.tcl + 烧写工具
    │   ├── sw/          boot loader(UART装载器+flash自启动二合一,两板共用)
    │   ├── ip/          MIG DDR3 + axi_cdc IP 生成脚本(gen_ips.tcl)
    │   └── board_files/ Genesys2 板卡定义 + MIG 预设
    └── zcu102/          ZCU102/XCZU9EG(纯 PS 平台;上板跑过导出的 VGG-16,130/130)
        ├── psonly/      板级顶层 zcu102_top_psonly.v + axi_router_psonly.v(SoC 全部 DRAM 地址经 HP0 进 PS DDR4)
        ├── rtl/         阶段① 亮机顶层 zcu102_top.v(片上 BRAM)  ├── ps/ fsbl.elf(上板起 PS DDR 用)
        ├── constrs/     XDC 约束  ├── scripts/ run_stage2.sh + build_stage2.tcl + program_ps.tcl
        └── ip/          axi_cdc / axi_cdc256 / axi_dwconv IP 生成脚本
```
每个算子文件夹 = 顶层壳 `<op>_shell.v`(module <op>_shell,被 interconnect 顶层例化)
+ `core/`(算子核 RTL)+ `mcif/`(该算子专用的访存口;空的表示它用 shared_misc 里公共的那套)。

## 跑仿真(各功能都经双 crossbar 实测 PASS,0 大误差)
```
bash run_sim.sh            # 不带参数:跑本工程里最快出结论的一个功能(是哪个写在 run_sim.sh 的头注里)
bash run_sim.sh <功能>
bash run_sim.sh all        # 把本工程所有功能挨个跑完,末尾一张 PASS/FAIL+耗时表
```
**要多久**:全 SoC 的功能要先用 Verilator 把整颗 SoC 编出来,一次 2 ~ 3 分钟(28 核机器上实测;核少更久),仿真本身几秒到一两分钟。
外壳相同的台在导出时合成了一个(`sim/tb_soc_all*/`),同一个台名下的功能只编一次;要编几次、哪些功能共用,`run_sim.sh` 的头注和它开头打印的那几行写着。
自包含的台(`run_<算子>.sh`)只编算子核,不到一分钟。编完只留可执行文件(`KEEP_BUILD=1` 留下中间文件,一个 build 目录约 230 MB);
RTL 或台改过之后再跑会自动重编。`SEPARATE_TB=1 bash run_sim.sh <功能>` 用合并前的原台。
{_how_zh}
默认只印进度和结论,编译和仿真的完整输出写进日志(路径脚本会印出来);`VERBOSE=1` 全部印在屏幕上。
{_TB_GAP_BLOCK}### 怎么看结论(不写出来没人猜得到)
每个 run_*.sh 跑完会印一个「结论」块,并用**自己的退出码**如实反映:
**0=PASS / 1=FAIL / 2=判不了**(日志里一条判据行都没有 —— 当失败,不当通过)。

| 你会看到 | 意思 |
|---|---|
| `result small error` | **通过**。逐元素误差在 1% 相对【且】0.01 绝对以内 |
| 满屏 `small error!` | **正常**。通过的那一轮也会把**每个元素**都打一行,不是出错 |
| `INT8 CONV 端到端 PASS (N/N 全对)` / `PASS (bit-exact)` | 通过,且是**逐位**相同 |
| `result mismatch` / `INT8 CONV FAIL` / `large error!` | 不通过 |

⚠ **别只看被测程序自己的退出码**:这些 tb 判不符时走的也是 `$display(...); $finish`,
而 `$finish` 在 Verilator 里就是正常退出 ⇒ **失败时它也返回 0**。判据逻辑集中在
`sim/verdict.sh`(只有这一份,三个 run_*.sh 都 source 它)。
> ⚠ **Windows 上要在 WSL 里跑**,不能在 Git Bash/MSYS 里:Verilator 是 Linux 可执行,Windows 外壳
> 看不见它(包括 nix 装在 `/nix/store` 下那份,它只存在于 WSL 文件系统内)。路径换成 `/mnt/c/…`:
> `wsl -d Ubuntu-22.04 -- bash -c 'cd /mnt/c/<本工程> && bash run_sim.sh <功能>'`


> run_sim.sh 的 verilator `-I` 自动 `find` 所有含头文件的目录(算子 *.vh + CPU *_defs.v),
> 任何算子的 defines 都能解析,不依赖源仓库。
本工程的功能(由导出器按本工程实际有的算子列出,和 `run_sim.sh` 认的是同一张表;driver 的窗口号取自本工程的 acc_addr_map.h):

{_tbl_zh}

## 上板出 bit
仿真验过后,可直接在本导出工程上综合出 bitstream 部署到真板(不依赖主仓库)。

### 本工程的 `run_stage2.sh` 和主仓库的 `aivado build` 不是一回事
| | 建的是什么 | 验到哪一步 | 什么时候用 |
|---|---|---|---|
| `fpga/<板>/scripts/run_stage2.sh`(**本工程**) | 用**本目录里的 RTL**(ZCU102 上是本模型 DSE 的档位)建一颗「阶段②」SoC。ZCU102 的板级顶层是 **纯 PS 平台**(SoC 的全部 DRAM 地址经 S_AXI_HP0 进 PS DDR4,不用 PL DDR4)。UART 装载器,能起 Linux | ZCU102:导出的 VGG-16 工程出 bit、上板跑过(feat byte-exact 130/130)。纯 PS 平台上的 Linux 只在仿真里起过(2026-12-09),还没上板。Genesys2:用它自己的档位板级验过 | 要一颗自成一体、可以接着改的 SoC(改 RTL、加外设、跑自己的软件或 Linux) |
| `python aivado.py build <模型>`(**主仓库**) | 主仓库里**交付的那几套专用 SoC**(`fpga/zcu102_psddr`)的 bit。它**不读**本导出目录 | 九个模型的板测都在这些 bit 上;`aivado deploy` 的清单认的就是它们 | 要让已有的模型在板上跑出核对过的结果 |

{_BIT_ROUTES_ZH}

时长:{_STAGE2_DUR_ZH}(这是主仓库那几颗交付 bit 的数;本工程这条路在开发机上没有单独量过)。

> ### 两块板**不是等价的两个选项**
> | | 它的 `build_stage2.tcl` 用谁的档位 |
> |---|---|
> | **ZCU102** | ★**本模型 DSE 搜出来的那套**(导出时按本工程的 defines 写进 `synth_design` 行) |
> | Genesys2 | ⚠ **这块板自己验过的那套**,不是本模型的 |
>
> 为什么不一样:DSE 是**对着 ZCU102 搜的**(容量/时序判据都是那片 XCZU9EG)。
> Genesys2 是 XC7K325T,档位表、位宽通路、片子容量三件都不同 ——
> 它上板验过的配置是**五算子 / Tout8 / 25MHz / LUT 71.2%**,而 DSE 常给出 32×32 阵列,
> 那在这片 K7 上装不下。**要在 Genesys2 上跑本模型,得对这块板重跑一次 DSE**,
> 不是把 ZCU102 的档位抄过去(抄了的典型后果:档位宏在那个顶层不存在 → 被静默忽略 →
> 时钟没变而 UART 分频变了 → 串口全乱码)。理由也写在那个脚本头上。
>
> ⚠ 另一条:`build_stage2.tcl` 里的 defines **别手改**。改了只改到 bit,
> `run_sim.sh` 和 `gui_hier/` 还留在旧档,就成了"一棵树里两套真相"。
> 要换档位,回去改模型/DSE 再重新导出。

两块板的流程同构:

```
# —— Genesys2 / XC7K325T(已板级实测)——
cd fpga/genesys2/scripts
./run_stage2.sh --stage-only    # ① 摆 staging(编装载器、拷 RTL / 约束 / 脚本到 build_fpga/;不要 Vivado,几十秒)
( cd ../../../build_fpga && vivado -mode batch -source gen_ips.tcl )   # ② 只需一次:生成 MIG DDR3 + axi_cdc IP(几分钟)
./run_stage2.sh                 # ③ 出 bit(综合 + 布局布线;Genesys2 这颗小一些,仓库早先的记录是 30 ~ 60 分钟,开发机上没有重新量过);产物 build_fpga/genesys2_linux.bit

# —— ZCU102 / XCZU9EG ——
cd fpga/zcu102/scripts
./run_stage2.sh --stage-only    # ① 摆 staging 到 build_fpga_zcu102/
( cd ../../../build_fpga_zcu102 && vivado -mode batch -source gen_ips.tcl )   # ② 只需一次:axi_cdc / axi_cdc256 / axi_dwconv IP(几分钟)
./run_stage2.sh                 # ③ 出 bit(时长见上);产物 build_fpga_zcu102/zcu102_ps.bit(+ psu_init.tcl)
xsct fpga/zcu102/scripts/program_ps.tcl   # ④(在导出工程根目录)FSBL 起 PS DDR → 烧 bit → 解除 PS/PL 隔离
```
- **ZCU102 的内存**:默认的纯 PS 板级顶层(`fpga/zcu102/psonly/`,约束 `constrs/zcu102_psonly.xdc`)和主仓库交付的全部 ZCU102 bit(CNN 和 transformer,`fpga/zcu102_psddr/build_ps_common.tcl`,上过板)是同一套。导出工程在板上走通过一遍:`aivado generate` 出 VGG-16 的工程 → `run_stage2.sh` 出 bit(WNS +0.076 ns)→ `program_ps.tcl` → VGG-16 feat byte-exact 130/130。固件要按**本工程**的窗口号编:导出工程的窗口按实际例化的算子紧排(见本目录的 `acc_addr_map.h`),和交付 SoC 的固定槽位不同;写死窗口号的交付固件要用本工程 `acc_addr_map.h` 里的值加 `-DACC_WIN_<算子>=` 重编。
- **ZCU102 这条路验到哪一步**:导出的 VGG-16 工程在真板上出 bit、跑通(见上);纯 PS 平台上的 Linux 在仿真里起过
  (2026-12-09,tb_soc),还没上板;阶段③的 RISC-V JTAG 调试没验过。主仓库里九个模型的板测用的是交付的专用 SoC
  (`fpga/zcu102_psddr`),不是这条路。
- 第 ② 步没做就跑第 ③ 步,脚本会在进 Vivado 之前停下并把那条命令打出来。
- ★**Vivado 路径**:脚本先在 PATH 找 `vivado`;找不到会停下提示——按提示打开 run_stage2.sh,
  把顶部 TODO 处的 `VIVADO=` 改成你机器上 vivado 的实际路径(Linux 原生或 WSL 调 Windows 均可)。
- staging 全落 `build_fpga/` / `build_fpga_zcu102/`(导出工程内,自包含),删掉重跑即可。
- 上板/烧写/flash 自启动/JTAG 调试完整流程见 `fpga/<板>/上板操作-从零到Linux.md`;
  两块板的完整差异表(内存/位宽/复位极性/引脚)见 `fpga/zcu102/README.md`。
- ZCU102 的板级软件与上位机工具**共用** genesys2 目录里那份(loader.c / send_image.py 等),
  两个板级目录必须都在 —— 导出时已一起拷入。

## 注意
- 算子目录间有跨依赖(如 Matrix/Softmax 用 Conv 的 Argmax 比较器),分类只是物理摆放;
  全部 RTL 已全量导出,编译时由 rtl.f 收齐,依赖天然满足。
- conv 与 convres 共用 driver(acc_convres_driver_hs),plain conv 用 -DCONV_RES_MODE=0 编译;
  filter 与 elementwise 同属 elem 算子组,但各有自己的 CSR 窗口和寄存器表(filter_csr.h / elem_csr.h)。{convint8_extra_note}
"""
    #   两种语言各一份:README.md 用导出时的语言,另一份是 README.zh.md / README.en.md。
    txt_en = _readme_en(keys, gen_module, n_flist, win_of_op, sim_info, _tb_gap)
    _en = _cur_lang() == "en"
    if _en:
        txt = txt.replace("\n\n由导出器 gui/export_project.py 生成", "\n\n(English: `README.md`。)由导出器 gui/export_project.py 生成", 1)
    else:
        txt = txt.replace("\n\n由导出器 gui/export_project.py 生成", "\n\n(English version: `README.en.md`。)由导出器 gui/export_project.py 生成", 1)
        txt_en = txt_en.replace("The Chinese version of this file is `README.zh.md`.", "The Chinese version of this file is `README.md`.")
    for _name, _body in (("README.md", txt_en if _en else txt), ("README.zh.md" if _en else "README.en.md", txt if _en else txt_en)):
        with open(os.path.join(dest, _name), "w", encoding="utf-8") as f:
            f.write(_body)


#   ---- 板级综合脚本(build_stage2.tcl)的 -verilog_define:按本工程自己的 DSE 结果写 ----
#   两块板的 build_stage2.tcl 是从仓库拷来的,里面的档位写死(`DRAM_WIDE POOL_T8`)。不改的话,同一棵导出树里
#     RTL / run_sim.sh / gui_hier 按 DSE 选的来,bit 却按写死的档位建,不是 DSE 为这个模型挑的那套硬件。
#     这里把导出器写 run_sim.sh 和 gui_hier/ 用的同一套宏注入 synth_design 行:一个真相源,三处同配。
#     (交付的模型走仓库里的构建脚本和 `aivado build`,不经过这条路;撞上它的是拿自己模型来跑的人。)
#
#   同一个旋钮的不同档位是**不同的宏名**(POOL_T8 vs POOL_T32),所以「按宏名去重」不够 ——
#   必须按【旋钮族】去重,否则两档会一起活着,谁赢取决于 RTL 里 ifdef 的先后,
#   那就成了「看着改对了、实际看运气」。
_STAGE2_TIER_FAMILIES = (
    r"POOL_T\d+", r"TOUT_T\d+", r"TIN_T\d+", r"CI8_TIN_T\d+",
    r"(?:MATRIX|MX)_TOUT_T\d+", r"EL_TOUT_T\d+", r"SOC_\d+MHZ",   # MX_TOUT_T* = MATRIX_TOUT_T* 的旧名,同一族
)

#   synth_design 那一段(两块板同形;genesys2 的 head 里多一个 -part $PART)
_RE_STAGE2_SYNTH = re.compile(
    r"(?P<head>synth_design[ \t]+-top[ \t]+\S+[^\n\\]*\\\n)"
    r"(?P<defs>(?:[ \t]*-verilog_define[ \t]+\S+[ \t]*\\\n)+)"
    r"(?P<tail>[ \t]*-include_dirs[^\n]*\n)")


def _stage2_family(macro):
    """宏 → 它所属的旋钮族;不属于任何族就用宏名本身(退化成按名去重)。"""
    nm = macro.split("=", 1)[0]
    for fam in _STAGE2_TIER_FAMILIES:
        if re.fullmatch(fam, nm):
            return fam
    return nm


def _probe_soc_clk_tiers(top_v):
    """从板级顶层 RTL **读出**它支持哪些 SoC 时钟档(别手写表)。
    返回 ({宏名: MHz}, 默认档 MHz) ;认不出就 (None, None)。

    为什么必须有这一步:DSE 的 defines 是**给 ZCU102 选的**,里面带 `SOC_100MHZ`。
      而 `genesys2_top_ddr.v` **只认 `SOC_50MHZ`**(÷18),默认 25MHz,**没有 100MHz 这一档**。
      把那套原样灌给 Genesys2 的后果不是"不生效"这么轻:
        · `SOC_100MHZ` 被静默忽略 → 时钟留在 25MHz;
        · 而 `UART_BIT_DIV=99` **是生效的** → 波特率差 4 倍 → **串口全乱码**,
          而装载器(send_image.py --baud 1000000)就是走串口把镜像送上板的。
      ⇒ 等于把一块本来能用的板改成出一颗装不进东西的 bit。所以档位要**按板翻译**,
        并且 UART 分频一律按**真实落地的那个时钟**重算 —— 这样"时钟与波特率对不上"
        这一整类坑就不会出现。
    ☆按 RTL 推、不写死表:照 `guardable_keys()` 的老规矩来 —— 手写表迟早跟不上 RTL。
    """
    try:
        with open(top_v, encoding="utf-8", errors="replace") as fh:
            s = fh.read()
    except OSError:
        return None, None
    m_per = re.search(r"CLKIN1_PERIOD\s*\(\s*([\d.]+)", s)
    m_mul = re.search(r"CLKFBOUT_MULT_F\s*\(\s*([\d.]+)", s)
    if not (m_per and m_mul):
        return None, None
    m_div = re.search(r"DIVCLK_DIVIDE\s*\(\s*(\d+)", s)
    fin = 1000.0 / float(m_per.group(1))
    vco = fin * float(m_mul.group(1)) / float(m_div.group(1) if m_div else 1)
    tiers, dflt = {}, None
    #   ifdef/elsif 链:`ifdef X` 紧跟 `define SOC_CLK_DIV n;最后的 `else 是默认档
    for mac, dv in re.findall(
            r"`(?:ifdef|elsif)\s+(\w+)\s*\n\s*`define\s+SOC_CLK_DIV\s+([\d.]+)", s):
        tiers[mac] = vco / float(dv)
    m_else = re.search(r"`else\s*\n\s*`define\s+SOC_CLK_DIV\s+([\d.]+)", s)
    if m_else:
        dflt = vco / float(m_else.group(1))
    return (tiers or None), dflt


def _dse_target_boards():
    """DSE 是**对着哪块板**搜的 —— 从 models/dse.py 的判据函数名推出来(别手写表)。
    今天 dse.py 里是 `fits_zcu102()` / `weights_fit_zcu102()` → {"zcu102"}。

    为什么要分这一刀:DSE 的 defines 只对它搜的那块板成立。
      拿 Genesys2 当反例,三条都不成立:
        ① 它的顶层**没有 SOC_100MHZ 档**(只有 SOC_50MHZ,默认 25MHz);
        ② `TS_WIDE` 在它这边**一次都不出现**(只在 ZCU102 的板级顶层里),256bit 通路不存在;
        ③ 更要命的是容量:它上板验过的配置是**五算子 / Tout8 / 25MHz / LUT 71.2%**
           (fpga/genesys2/README.md:18),而 DSE 给 resnet20 的是 **32×32 阵列** ——
           XC7K325T 根本装不下。
      ⇒ 往它的脚本里灌 ZCU102 的档位,是**拿一个建不出来的工程换掉一个本来能建的**。
      所以:只给 DSE 真正搜的那块板写 defines,另一块**保持它自己验过的那套**并说明原因。
      判断依据是「什么会受影响」,不是「改了什么」:两块板都灌会把能建的那块也弄坏。
    """
    try:
        with open(os.path.join(ROOT, "models", "dse.py"), encoding="utf-8",
                  errors="replace") as fh:
            s = fh.read()
    except OSError:
        return {"zcu102"}
    return set(re.findall(r"def\s+\w*fits?_(\w+)\s*\(", s)) or {"zcu102"}


def _uart_bit_div(f_mhz, baud_mbps=1.0):
    """1 Mbaud 下的 UART 分频(波特率 = clk/(BIT_DIV+1))。100.04MHz→99 / 50.02→49 / 25→24。"""
    return int(round(f_mhz / baud_mbps)) - 1


def _patch_stage2_defines(dest, defines, say):
    """把本工程的 DSE defines 写进两块板 build_stage2.tcl 的 synth_design 行。
    返回 (改了几块板, 最终 define 列表)。

    合并规则(不是无脑整段替换):
      · DSE 给的全进,顺序照 DSE;
      · 脚本里原有的,**只在 DSE 没碰同一个旋钮族时**才留下 —— 那些是板级的东西,
        DSE 不知道也管不着(例如 genesys2 注释里提到的 FPGA_BSCAN_JTAG 一类);
      · 同族只活一个(POOL_T8 被 POOL_T32 顶掉)。
    ⚠ defines 为空(GUI 手工导出、没走 dse_to_build)时**什么都不做**:板级脚本保持原样。
      那种情况下没有"本工程的档位"这回事,沿用脚本写死的值是唯一可知的选择。
    """
    if not defines:
        return 0, []
    want = [d for d in defines if d]
    fams = {_stage2_family(d) for d in want}
    tgt = _dse_target_boards()
    n_done, final = 0, []
    for brd in ("genesys2", "zcu102"):
        p = os.path.join(dest, "fpga", brd, "scripts", "build_stage2.tcl")
        if not os.path.isfile(p):
            continue
        with open(p, encoding="utf-8") as fh:
            s = fh.read()
        if brd not in tgt:
            #   不是 DSE 搜的那块板:**不动它的 defines**(理由见 _dse_target_boards),
            #     只在脚本头上说清"这块板的档位不是本模型的",别让人以为两块板等价。
            note = (
                "# ---- ⚠ 本脚本的 -verilog_define **不是**本工程 DSE 结果 ----\n"
                "#   DSE 是对着 %s 搜的(models/dse.py 的容量/时序判据都是那片),\n"
                "#   本模型搜出来的档位是:\n#     %s\n"
                "#   **没有**写进下面的 synth_design,因为那套档位在这块板上不成立 ——\n"
                "#   档位表、位宽通路、片子容量三件都不同(详见 gui/export_project.py 的\n"
                "#   _dse_target_boards 头注:Genesys2 上板验过的是五算子/Tout8/25MHz/LUT71.2%%)。\n"
                "#   ⇒ 下面保持**这块板自己验过的那套**。要在这块板上跑本模型,\n"
                "#     得**对这块板重跑一次 DSE**,不是把上面那行抄下来。\n"
                % ("/".join(sorted(tgt)), " ".join(want)))
            if "本脚本的 -verilog_define **不是**本工程 DSE 结果" not in s:
                m0 = _RE_STAGE2_SYNTH.search(s)
                if m0:
                    with open(p, "w", encoding="utf-8", newline="\n") as fh:
                        fh.write(s[:m0.start()] + note + s[m0.start():])
            say(T(f"[FPGA] {brd} **保持它自己的 defines 不动**(DSE 搜的是 "
                  f"{'/'.join(sorted(tgt))};换片子要重搜),已在脚本头写明原因",
                  f"[FPGA] {brd} **keeps its own defines unchanged** (DSE searched for "
                  f"{'/'.join(sorted(tgt))}; another FPGA needs a new search); the reason is written in the script header"))
            continue
        m = _RE_STAGE2_SYNTH.search(s)
        if not m:
            #   ⚠ 不能静悄悄跳过 —— 跳过 = 这块板照旧用写死的档,正是本函数要修的那个 bug。
            #     宁可吵:把该填的东西原样印出来,让人能手工补。
            say(T(f"[FPGA] ⚠ {brd} 的 build_stage2.tcl 没认出 synth_design 段 —— "
                  f"**它的 defines 还是脚本里写死的那套,不是本工程的**。"
                  f"请手工填进它的 synth_design 行:{' '.join(want)}",
                  f"[FPGA] ⚠ the synth_design section of {brd}'s build_stage2.tcl was not recognized -- "
                  f"**its defines are still the hard-coded ones, not this project's**. "
                  f"Add these to its synth_design line by hand: {' '.join(want)}"))
            continue
        #   ---- 时钟档按这块板**真的支持什么**翻译,UART 分频按落地时钟重算 ----
        #        (为什么必须翻译,见 _probe_soc_clk_tiers 的头注:原样灌 = 串口全乱码)
        this = list(want)
        notes = []
        notes_en = []          # 同一批说明的英文版:只给导出日志用;写进 tcl 脚本头的仍是中文(生成文件不随语言变)
        m_top = re.match(r"synth_design[ \t]+-top[ \t]+(\S+)", m.group("head"))
        #   ZCU102 的板级顶层(纯 PS 平台 zcu102_top_psonly.v)导出时拷在 fpga/zcu102/psonly/,genesys2 的在 rtl/
        top_v = os.path.join(dest, "fpga", brd, "rtl", (m_top.group(1) if m_top else "") + ".v")
        if not os.path.exists(top_v):
            top_v = os.path.join(dest, "fpga", brd, "psonly", (m_top.group(1) if m_top else "") + ".v")
        tiers, dflt = _probe_soc_clk_tiers(top_v)
        req = [d for d in this if re.fullmatch(r"SOC_\d+MHZ", d)]
        if tiers is not None:
            f_eff = dflt
            if req and req[0] in tiers:
                f_eff = tiers[req[0]]
            elif req:
                #   这块板没有 DSE 要的那一档 → 摘掉它,落回**本板 RTL 自己的默认档**。
                #   ☆不取"本板最高档":Genesys2 的 50MHz 档旁边就写着「含 convint8 的工程
                #     别开(会塌时序)」—— 板作者的默认值是有判断的,比我"挑最高"可信。
                this = [d for d in this if d != req[0]]
                notes.append("本板【没有 %s 这一档】(它只认 %s),已摘掉 → 落回本板默认 %.2fMHz"
                             % (req[0], "/".join(sorted(tiers)) or "无", dflt or 0))
                notes_en.append("this board has **no %s tier** (it only knows %s); removed → falls back to the board "
                                "default %.2fMHz" % (req[0], "/".join(sorted(tiers)) or "none", dflt or 0))
            if f_eff:
                bd = _uart_bit_div(f_eff)
                this = [d for d in this if not d.startswith("UART_BIT_DIV")]
                this.append("UART_BIT_DIV=%d" % bd)
                notes.append("UART_BIT_DIV=%d 按**落地时钟 %.2fMHz** 算出(1Mbaud),不是照抄 DSE 的"
                             % (bd, f_eff))
                notes_en.append("UART_BIT_DIV=%d computed from the **actual clock %.2fMHz** (1 Mbaud), not copied from DSE"
                                % (bd, f_eff))
        else:
            notes.append("⚠ 没认出本板顶层的 SoC 时钟档表(%s)—— 时钟/波特率这两条**未经翻译**,"
                         "上板前请自己核对" % os.path.basename(top_v))
            notes_en.append("⚠ the SoC clock-tier table in this board's top level (%s) was not recognized -- clock and "
                            "baud rate were **not translated**, check them yourself before running on the board"
                            % os.path.basename(top_v))
        fams_t = {_stage2_family(d) for d in this}
        had = re.findall(r"-verilog_define[ \t]+(\S+)", m.group("defs"))
        dropped = [d for d in had if _stage2_family(d) in fams_t and d not in this]
        keep = [d for d in had if _stage2_family(d) not in fams_t]
        new = this + keep
        ind = re.match(r"[ \t]*", m.group("defs")).group(0) or "    "
        banner = (
            "# ---- -verilog_define:由导出器【按本工程的 DSE 结果】自动写入 ----\n"
            "#   同一套 DSE 结果落到三处(单一真相源,各取所需):\n"
            "#     · 本脚本        —— 全套,含板级的时钟档与 UART 分频;\n"
            "#     · run_sim.sh    —— 加速器/SoC 侧那部分(板级专属宏如 TS_WIDE、以及\n"
            "#                        时钟档/UART 分频**有意不传**:tb 自己产时钟,不接 DDR4 IP);\n"
            "#     · gui_hier/     —— 全套(GUI↔RTL 层次要和工程自身一致)。\n"
            "#   ★要换档位,请回去改模型/DSE 再重新导出,**别在这里手改** —— 手改只改了 bit,\n"
            "#     仿真和 gui_hier 还留在旧档,就又回到「一棵树里两套真相」那个坑。\n")
        if dropped:
            banner += ("#   被本工程档位顶掉的原写死值:%s\n" % " ".join(dropped))
        for nt in notes:
            banner += "#   ★%s\n" % nt
        body = "".join(f"{ind}-verilog_define {d} \\\n" for d in new)
        s2 = s[:m.start()] + banner + m.group("head") + body + m.group("tail") + s[m.end():]
        with open(p, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(s2)
        n_done, final = n_done + 1, new
        say(T(f"[FPGA] {brd} 的 build_stage2.tcl defines 已按本工程 DSE 结果写入"
              f"({len(new)} 个" + (f",顶掉写死的 {' '.join(dropped)}" if dropped else "") + ")",
              f"[FPGA] defines in {brd}'s build_stage2.tcl written from this project's DSE result"
              f" ({len(new)}" + (f", replacing the hard-coded {' '.join(dropped)}" if dropped else "") + ")"))
        for nt in T(notes, notes_en):
            say(f"[FPGA]   ★{brd}: {nt}")
    return n_done, final


def _patch_stage2_acc_macros(dest, macros, say):
    """GUI 手工导出(没有 DSE defines)时:把 run_sim.sh 用的那套加速器宏写进两块板的 build_stage2.tcl。

    为什么有这个:同一棵导出树里,run_sim.sh 按画布的档位编(_acc_macros:阵列档 TOUT_T*/TIN_T*、
      pool 私有档 POOL_T*、子功能裁剪 / 没导出算子 / 外设裁剪的 DISABLE_*),而 build_stage2.tcl 是原样拷的,
      写死 `DRAM_WIDE POOL_T8`(+ 时钟档 / UART 分频)。只改 pool 档的话 ——
      Tout=32 的画布会仿 32×32、烧默认档;勾掉的子功能在 bit 里照样在(导出树自相矛盾)。
    合并规则与 _patch_stage2_defines 相同(按旋钮族去重:POOL_T8 被 POOL_T32 顶掉),但:
      · 只放加速器 / SoC 侧的宏 —— 板级的时钟档、UART 分频、DRAM_WIDE **一个都不碰**,保持每块板自己验过的;
      · 两块板都写(画布不针对某块板;DSE 才有「对着哪块板搜」这回事)。
    """
    want = [m for m in dict.fromkeys(sorted(set(macros or []))) if m]
    if not want:
        return 0
    fams = {_stage2_family(d) for d in want}
    n_done = 0
    for brd in ("genesys2", "zcu102"):
        p = os.path.join(dest, "fpga", brd, "scripts", "build_stage2.tcl")
        if not os.path.isfile(p):
            continue
        with open(p, encoding="utf-8") as fh:
            s = fh.read()
        m = _RE_STAGE2_SYNTH.search(s)
        if not m:
            say(T(f"[FPGA] ⚠ {brd} 的 build_stage2.tcl 没认出 synth_design 段 —— "
                  f"**它的 defines 还是脚本里写死的那套,和 run_sim.sh 不一致**。"
                  f"请手工填进它的 synth_design 行:{' '.join(want)}",
                  f"[FPGA] ⚠ the synth_design section of {brd}'s build_stage2.tcl was not recognized -- "
                  f"**its defines are still the hard-coded ones and differ from run_sim.sh**. "
                  f"Add these to its synth_design line by hand: {' '.join(want)}"))
            continue
        had = re.findall(r"-verilog_define[ \t]+(\S+)", m.group("defs"))
        dropped = [d for d in had if _stage2_family(d) in fams and d not in want]
        keep = [d for d in had if _stage2_family(d) not in fams]
        new = keep + [d for d in want if d not in keep]
        if new == had:
            continue
        ind = re.match(r"[ \t]*", m.group("defs")).group(0) or "    "
        banner = (
            "# ---- -verilog_define:由导出器【按本工程画布的档位】自动写入 ----\n"
            "#   与 run_sim.sh 用的是同一套加速器宏(export_project._acc_macros):阵列档、pool 档、\n"
            "#   子功能 / 未导出算子 / 外设裁剪。板级的时钟档、UART 分频、DRAM_WIDE 保持本板脚本原值。\n"
            "#   ★要换档位,请回 GUI 改画布再重新导出,**别在这里手改** —— 手改只改了 bit,仿真还在旧档。\n")
        if dropped:
            banner += "#   被本工程档位顶掉的原写死值:%s\n" % " ".join(dropped)
        body = "".join(f"{ind}-verilog_define {d} \\\n" for d in new)
        s2 = s[:m.start()] + banner + m.group("head") + body + m.group("tail") + s[m.end():]
        with open(p, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(s2)
        n_done += 1
        say(T(f"[FPGA] {brd} 的 build_stage2.tcl 已写入本工程画布的加速器宏(与 run_sim.sh 同一套,"
              f"{len(want)} 个" + (f",顶掉写死的 {' '.join(dropped)}" if dropped else "") + ")",
              f"[FPGA] {brd}'s build_stage2.tcl now has this canvas's accelerator macros (the same set as run_sim.sh, "
              f"{len(want)}" + (f", replacing the hard-coded {' '.join(dropped)}" if dropped else "") + ")"))
    return n_done


#   ---- 导出工程里 run_stage2.sh 的提示:两种语言 ----
#   做法:脚本开头定义 L "中文" "English"(默认 = 导出时的语言,运行时 AIVADO_LANG=en / zh 可以改),
#     下面这张表里有的 echo 改成 L。
#     表的键 = 模板里 echo 的那句中文(逐字),值 = 英文。模板改了句子而没改这张表,那一句就只有中文 —— 导出后可以用
#     `grep -nP 'echo .*[\x{4e00}-\x{9fff}]' fpga/*/scripts/run_stage2.sh` 查。
#   出一颗 bit 要多久、出 bit 的两条路各管什么:全仓库只留一种说法,在 scripts/prepare_model.py 的 BIT_TIME / BIT_ROUTES。
#     这里要同时写进中文和英文两份 README(那两个常量 import 时只取当前语言的一半),所以原样抄一份,两种语言都在;
#     改那两句的时候这四行一起改。「4 ~ 8 小时」是早先在别的机器上的记录,不是厂商文档。
_STAGE2_DUR_ZH = "一颗 bit 约 1 ~ 2.5 小时(开发机实测:Vivado 2025.2,28 核);换机器可能到 4 ~ 8 小时"
_STAGE2_DUR_EN = "about 1-2.5 h per bitstream (measured on the developers' machine: Vivado 2025.2, 28 cores); may take 4-8 h elsewhere"
_BIT_ROUTES_ZH = ("出 bit 有两条路:`python aivado.py build <模型>` 用仓库里的构建脚本(fpga/zcu102_*/build_*.tcl)建仓库里某个模型的 bit,"
                  "部署清单认的是这一颗;导出工程里的 `bash fpga/zcu102/scripts/run_stage2.sh` 建的是那个导出工程自己的 bit"
                  "(你裁剪 / 改过的 SoC),它没有现成的部署清单。")
_BIT_ROUTES_EN = ("There are two ways to get a bitstream: `python aivado.py build <model>` uses the repo's build scripts "
                  "(fpga/zcu102_*/build_*.tcl) to build the bit of a model in this repo -- the one the deployment manifests expect; "
                  "`bash fpga/zcu102/scripts/run_stage2.sh` inside an exported project builds that project's own bit "
                  "(the SoC you tailored), which has no ready-made deployment manifest.")
_STAGE2_EN = {
    "缺 $EXPORT/rtl.f(导出工程不完整?)": "$EXPORT/rtl.f is missing (incomplete export?)",
    "  ✗ staging 路径太长($_n 字符,Vivado 的 146 字符上限会在 opt_design 时炸):":
        "  ✗ the staging path is too long ($_n characters; Vivado's 146-character limit would fail in opt_design):",
    "    → 两条出路(任选):": "    -> two ways out (either one):",
    "      ① 把导出工程挪到短路径(如 C:/aivado 或 ~/aivado)再跑;": "      1) move the exported project to a short path (e.g. C:/aivado or ~/aivado) and rerun;",
    "      ② 只搬 staging:S2=/c/avt/s2 ./run_stage2.sh   (本脚本认 S2 环境变量)":
        "      2) move only the staging directory: S2=/c/avt/s2 ./run_stage2.sh   (this script honours the S2 variable)",
    "  ${1:-✗} 还没有 MIG DDR3 / axi_cdc IP($S2/ip_repo/ 下没有 mig_ddr3)。只需生成一次(几分钟):":
        "  ${1:-✗} the MIG DDR3 / axi_cdc IPs do not exist yet (no mig_ddr3 under $S2/ip_repo/). Generate them once (a few minutes):",
    "    (gen_ips.tcl 和 mig_qsoc.prj 已经摆在那个目录里;Windows 的 Vivado 在它自己的命令行里 cd 到同一个目录跑同一条)":
        "    (gen_ips.tcl and mig_qsoc.prj are already in that directory; with a Windows Vivado, cd to the same directory in its own shell and run the same line)",
    "  ${1:-✗} 还没有板级 IP($S2/ip_repo/ 下没有 $NEED_IP)。只需生成一次(约 5 分钟):":
        "  ${1:-✗} the board IPs do not exist yet (no $NEED_IP under $S2/ip_repo/). Generate them once (about 5 minutes):",
    "    (gen_ips.tcl 已经摆在那个目录里;Windows 的 Vivado 在它自己的命令行里 cd 到同一个目录跑同一条)":
        "    (gen_ips.tcl is already in that directory; with a Windows Vivado, cd to the same directory in its own shell and run the same line)",
    "== [1/3] 编装载器 → 256bit ROM hex ==": "== [1/3] building the boot loader -> 256-bit ROM hex ==",
    "== [1/3] 编装载器 → ROM hex(宽度按 TS_WIDE 定,见下)==": "== [1/3] building the boot loader -> ROM hex (width follows TS_WIDE, see below) ==",
    "   启动 ROM 打包宽度 = $BOOTW bit(按 build_stage2.tcl 的 TS_WIDE 判定)": "   boot ROM packing width = $BOOTW bit (decided by TS_WIDE in build_stage2.tcl)",
    "== [2/3] 摆 staging($S2)==": "== [2/3] staging into $S2 ==",
    "  (无 Linux ELF,跳过三段切分;只出 bit + 装载器)": "  (no Linux ELF: skipping the three-region split; bitstream + loader only)",
    "staging 就绪: $S2": "staging ready: $S2",
    "    然后再跑 ./run_stage2.sh 出 bit。": "    then run ./run_stage2.sh to build the bitstream.",
    "== [3/3] Vivado(含 MIG,约 30-60 分钟)==":
        "== [3/3] Vivado, including the MIG (a smaller device: the repository's earlier record is 30-60 minutes, not re-measured on the developers' machine) ==",
    "== [3/3] Vivado(纯 PS 平台,约 40-90 分钟)==": "== [3/3] Vivado, pure-PS platform (" + _STAGE2_DUR_EN + ") ==",
    "  ✗ PATH 里找不到 vivado,且脚本顶部 VIVADO 未填。": "  ✗ vivado is not on PATH and VIVADO at the top of this script is empty.",
    "    → 请打开本脚本,把顶部 TODO 处的 VIVADO 这行改成你机器上 vivado 的实际路径,":
        "    -> open this script and set the VIVADO line at the TODO near the top to the vivado on your machine,",
    "      然后重跑(staging 已就绪,会直接进综合)。": "      then rerun (staging is ready, it goes straight to synthesis).",
    "出 bit: $S2/genesys2_linux.bit": "bitstream: $S2/genesys2_linux.bit",
    "出 bit: $S2/$BIT": "bitstream: $S2/$BIT",
    "   启动 ROM 打包宽度 = $BOOTW bit(按 $BUILD_TCL 的 TS_WIDE 判定)": "   boot ROM packing width = $BOOTW bit (decided by TS_WIDE in $BUILD_TCL)",
    "上板:在导出工程根目录 xsct fpga/zcu102/scripts/program_ps.tcl —— FSBL 起 PS DDR、烧 bit、解除 PS/PL 隔离;":
        "on the board: from the project root run xsct fpga/zcu102/scripts/program_ps.tcl -- FSBL brings up the PS DDR, then the bit is programmed and the PS/PL isolation removed;",
    "   之后照 fpga/zcu102/上板操作-从零到Linux.md 用串口装载器装程序。":
        "   then load the program over the UART loader as in fpga/zcu102/上板操作-从零到Linux.md (Chinese).",
}
_STAGE2_ZH = {      # 中文那一句也要换的(时长统一成一种说法)
    "== [3/3] Vivado(含 MIG,约 30-60 分钟)==": "== [3/3] Vivado(含 MIG;Genesys2 这颗小一些,仓库早先的记录是 30 ~ 60 分钟,开发机上没有重新量过)==",
    "== [3/3] Vivado(纯 PS 平台,约 40-90 分钟)==": "== [3/3] Vivado(纯 PS 平台;" + _STAGE2_DUR_ZH + ")==",
}
_STAGE2_L = '''#   提示按语言出:默认 = 导出这棵工程时的语言(@DEFLANG@);运行时 AIVADO_LANG=en(或 zh)可以改。
_aiv_en() { case "${AIVADO_LANG:-@DEFLANG@}" in en*|EN*|En*) return 0 ;; *) return 1 ;; esac; }
L() { if _aiv_en; then printf '%s\\n' "$2"; else printf '%s\\n' "$1"; fi; }
'''


def _stage2_bilingual(txt):
    """run_stage2.sh 的文本:`set -e` 后面插入 L 的定义,表里有的 echo "中文" 换成 L "中文" "English"。"""
    out, done_def = [], False
    for ln in txt.split("\n"):
        m = re.match(r'^(.*?)echo "(.*)"(.*)$', ln)
        if m and m.group(2) in _STAGE2_EN:
            zh = _STAGE2_ZH.get(m.group(2), m.group(2))
            ln = '%sL "%s" "%s"%s' % (m.group(1), zh, _STAGE2_EN[m.group(2)], m.group(3))
        ln = ln.replace('need_ip "下一步:"', 'need_ip "$(L "下一步:" "next step:")"')
        out.append(ln)
        if not done_def and ln.strip() == "set -e":
            out.extend(_STAGE2_L.replace("@DEFLANG@", _cur_lang()).rstrip("\n").split("\n"))
            done_def = True
    return "\n".join(out)


def _write_run_stage2(dest):
    """生成【导出工程专用】run_stage2.sh(放 fpga/genesys2/scripts/)。
    与主仓库版的区别:全部路径自适应导出工程结构、staging 落导出工程内 ./build_fpga/(相对)、
    Vivado 调用留 TODO——PATH 里搜不到 vivado 就打印醒目提示让用户改脚本那一行。
    导出工程目录映射(脚本在 fpga/genesys2/scripts/ 下跑):
      导出根 EXPORT = 脚本上溯三级(../../../);内含 rtl/ rtl.f mcu_sw/ os_linux/。
      FPGA   = 脚本上溯一级(../)= fpga/genesys2/;内含 rtl/ constrs/ sw/ ip/。
    """
    txt = r'''#!/bin/bash
#-----------------------------------------------------------------
# run_stage2.sh(导出工程专用,由导出器自动生成)——阶段② DDR3+UART装载器一键出 bit。
#   自包含:所有路径相对导出工程,staging 落 ./build_fpga/,不依赖主仓库。
#   前置:①裸机 RISC-V 工具链(riscv64-unknown-elf-* 或 xPack 的 riscv-none-elf-*,两套都认)+ python3
#        ②Vivado(见下方 VIVADO 一行,首次按需改)
#        ③MIG / axi_cdc IP(只需生成一次):先 `./run_stage2.sh --stage-only` 摆好 staging,
#          再 `cd <导出根>/build_fpga && vivado -mode batch -source gen_ips.tcl`;没生成时本脚本会停在 Vivado 那一步前并打出这条命令。
#   用法: ./run_stage2.sh [--stage-only]
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)          # fpga/genesys2/scripts
FPGA=$(cd "$HERE/.." && pwd)                  # fpga/genesys2
EXPORT=$(cd "$FPGA/../.." && pwd)             # 导出工程根(含 rtl/ rtl.f mcu_sw/ os_linux/)
S2="${S2:-$EXPORT/build_fpga}"                # staging 落导出工程内(相对,自包含)
#   工具链:见下面 MCU_SDK 之后的 riscv_env.sh(两套三元组都认);CC=/RV= 均可覆盖。

# ============================================================================
# TODO(首次运行按需修改):Vivado 调用方式。脚本先在 PATH 里找 vivado;找不到则停下
#   报错,请把下面 VIVADO 这行改成你机器上 vivado 的实际路径,例如:
#     Linux 原生:  VIVADO="/opt/Xilinx/Vivado/2025.2/bin/vivado"
#     WSL调Windows: VIVADO="cmd.exe /c C:\\AMDDesignTools\\2025.2\\Vivado\\bin\\vivado.bat"
VIVADO=""     # ← 留空=自动在 PATH 找;找不到会提示你在此填路径
# ============================================================================

MCU_SDK="$EXPORT/mcu_sw/sdk/baremetal"
MCU_SCRIPTS="$EXPORT/mcu_sw/scripts"
#   工具链用导出工程自带的 mcu_sw/sdk/baremetal/riscv_env.sh 定位,不写死 `CC=riscv64-unknown-elf-gcc`:
#     写死的话,只装了 xPack(`riscv-none-elf-*`)的机器上一句「缺工具链」就停。
. "$MCU_SDK/riscv_env.sh" 2>/dev/null && CC="${RV}gcc" || CC="${CC:-riscv64-unknown-elf-gcc}"
LINUX_ELF="$EXPORT/os_linux/image/biriscv-linux-5.4-hvc0.elf"

[ -f "$EXPORT/rtl.f" ] || { echo "缺 $EXPORT/rtl.f(导出工程不完整?)"; exit 1; }

# staging 路径长度预检(实测踩到):Vivado 插 dbg_hub 调试核时,它的临时目录
#   "$S2/.Xil/Vivado-<pid>-<主机名>" 一旦超过 **146 字符** 就报
#     ERROR: [Chipscope 16-302] Could not generate core for dbg_hub ...
#     ERROR: [Chipscope 16-338] Implementing debug Cores failed -> opt_design failed
#   而这发生在**综合已经跑完 7 分钟之后** —— 典型的"前面全成功、最后一步才炸"。
#   .Xil/Vivado-<pid>-<host> 大约占 30~40 字符,所以这里按 100 预警,早停早说。
_n=${#S2}
if [ "$_n" -gt 100 ]; then
    echo ""
    echo "  ✗ staging 路径太长($_n 字符,Vivado 的 146 字符上限会在 opt_design 时炸):"
    echo "    $S2"
    echo "    → 两条出路(任选):"
    echo "      ① 把导出工程挪到短路径(如 C:/aivado 或 ~/aivado)再跑;"
    echo "      ② 只搬 staging:S2=/c/avt/s2 ./run_stage2.sh   (本脚本认 S2 环境变量)"
    exit 1
fi
#   MIG IP 只有第 [3/3] 步(Vivado)才用得到,检查放在那一步前面:放在最前面的话 staging 目录还没建、IP 必然不在,
#     按 README 先跑 `--stage-only` 摆 staging 的人每次都会停在「缺 MIG IP」,提示还指向一个还不存在的目录。
need_ip() {
    [ -d "$S2/ip_repo/mig_ddr3" ] && return 0
    echo ""
    echo "  ${1:-✗} 还没有 MIG DDR3 / axi_cdc IP($S2/ip_repo/ 下没有 mig_ddr3)。只需生成一次(几分钟):"
    echo "      cd \"$S2\" && vivado -mode batch -source gen_ips.tcl"
    echo "    (gen_ips.tcl 和 mig_qsoc.prj 已经摆在那个目录里;Windows 的 Vivado 在它自己的命令行里 cd 到同一个目录跑同一条)"
    return 1
}

mkdir -p "$S2"
echo "== [1/3] 编装载器 → 256bit ROM hex =="
$CC -march=rv32ima_zicsr_zifencei -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -Wall -T "$FPGA/sw/link_rom.ld" "$MCU_SDK/crt0.S" "$FPGA/sw/loader.c" \
    -o "$S2/loader.elf" -lgcc
python3 "$MCU_SCRIPTS/make_hex.py" "$S2/loader.elf" "$S2/loader32.hex" 0x8F000000 >/dev/null
python3 "$HERE/hex32to256.py" "$S2/loader32.hex" "$S2/loader_init.hex"

echo "== [2/3] 摆 staging($S2)=="
rm -rf "$S2/rtl"; cp -r "$EXPORT/rtl" "$S2/rtl"; cp "$EXPORT/rtl.f" "$S2/"
mkdir -p "$S2/fpga_rtl"
cp "$FPGA/rtl/axi4_bram.v" "$FPGA/rtl/axi_router2.v" "$FPGA/rtl/genesys2_top_ddr.v" "$S2/fpga_rtl/"
cp "$FPGA/constrs/genesys2_stage2.xdc" "$FPGA/scripts/build_stage2.tcl" "$S2/"
cp "$FPGA/ip/gen_ips.tcl" "$FPGA/ip/mig_qsoc.prj" "$S2/"      # 生成 IP 要在 staging 目录里跑,两个文件一起摆过去
if [ -f "$LINUX_ELF" ]; then
    python3 "$HERE/elf2regions.py" "$LINUX_ELF" "$S2/linux" | tail -1
else
    echo "  (无 Linux ELF,跳过三段切分;只出 bit + 装载器)"
fi

if [ "$1" = "--stage-only" ]; then
    echo "staging 就绪: $S2"
    need_ip "下一步:" || echo "    然后再跑 ./run_stage2.sh 出 bit。"
    exit 0
fi
need_ip || exit 1

echo "== [3/3] Vivado(含 MIG,约 30-60 分钟)=="
# 决定用哪个 vivado
if [ -z "$VIVADO" ]; then
    if command -v vivado >/dev/null 2>&1; then
        VIVADO="vivado"
    else
        echo ""
        echo "  ✗ PATH 里找不到 vivado,且脚本顶部 VIVADO 未填。"
        echo "    → 请打开本脚本,把顶部 TODO 处的 VIVADO 这行改成你机器上 vivado 的实际路径,"
        echo "      然后重跑(staging 已就绪,会直接进综合)。"
        exit 1
    fi
fi
cd "$S2"
$VIVADO -mode batch -source build_stage2.tcl -log vivado.log -journal vivado.jou
grep -E 'WNS =|bitstream =' vivado.log | tail -2
echo "出 bit: $S2/genesys2_linux.bit"
'''
    txt = _stage2_bilingual(txt)
    out = os.path.join(dest, "fpga", "genesys2", "scripts", "run_stage2.sh")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        f.write(txt)
    os.chmod(out, 0o755)


_PS_PROGRAM_TCL = """# program_ps.tcl —— 导出工程的 ZCU102 纯 PS 版上板:FSBL 起 PS DDR → 烧 bit → psu_init → 解除 PS/PL 隔离。
#   用法(在导出工程根目录):xsct fpga/zcu102/scripts/program_ps.tcl [build_fpga_zcu102/zcu102_ps.bit]
#   之后按 README 用串口装载器装程序、跑。步骤照主仓库 fpga/zcu102_psddr/board/board_env.tcl 的 fsbl_ddr_up / program_pl。
set HERE  [file dirname [file normalize [info script]]]
set ROOT  [file normalize [file join $HERE .. .. ..]]
set S2    [expr {[info exists ::env(S2)] ? $::env(S2) : [file join $ROOT build_fpga_zcu102]}]
set BIT   [expr {[llength $argv] > 0 ? [file normalize [lindex $argv 0]] : [file join $S2 zcu102_ps.bit]}]
set PSU   [file join [file dirname $BIT] psu_init.tcl]
set FSBL  [file join $HERE .. ps fsbl.elf]
foreach {f what} [list $BIT "bit(先跑 scripts/run_stage2.sh)" $PSU "psu_init.tcl(构建时和 bit 一起导出)" $FSBL "FSBL(导出时拷入)"] {
    if {![file exists $f]} { puts "ERROR: 缺 $f -- $what"; exit 1 }
}
connect
catch { rst -system }
after 3000
targets -set -nocase -filter {name =~ "*Cortex-A53*#0*"}
catch { rst -proc }
dow $FSBL
con
after 8000
stop
puts "STEP: FSBL done, PS DDR up"
fpga -file $BIT
source $PSU
if {[llength [info procs ::psu_ps_pl_isolation_removal]]} { psu_ps_pl_isolation_removal }
puts "STEP: programmed [file tail $BIT], PS/PL isolation removed -- 现在可以用串口装载器装程序"
exit
"""


#   读通路宏 → 纯 PS 块设计要另开的 HP 口(和主仓库 fpga/zcu102_psddr/build_ps_common.tcl 认的 MX_HP23 / WT_HP3 同一套设置;
#     板级顶层 zcu102_top_psonly.v 按同一个宏把那几条链接到 ps_sys_wrapper 的 S_AXI_HP2 / HP3_FPD_0 上)
HP_PORTS_OF_MACRO = {"ACC_MX_RD512": (2, 3), "ACC_RD512": (2, 3), "ACC_GEMM_WT_RD512": (2, 3), "ACC_CONV_WT_RD512": (2, 3),
                     "ACC_WT_HP3": (3,)}


def stage2_synth_defines(tcl_text):
    """build_stage2.tcl 里 synth_design 那一段(到第一行不以反斜杠结尾为止)的 -verilog_define 列表。"""
    i = tcl_text.find("synth_design -top")
    if i < 0:
        return []
    seg = []
    for ln in tcl_text[i:].splitlines():
        seg.append(ln)
        if not ln.rstrip().endswith("\\"):
            break
    return re.findall(r"-verilog_define\s+([A-Za-z_][A-Za-z0-9_]*(?:=\S+)?)", "\n".join(seg))


def ps_hp_ports(defines):
    """宏集要的 PS 侧 HP 口(HP0 恒开,不在返回值里):() / (3,) / (2, 3)。两个都要 HP3 的宏同时出现时抛 ValueError
    (板级顶层里也有同样的互斥检查,主仓库 build_ps_common.tcl 同样拒绝)。"""
    names = {d.split("=", 1)[0] for d in (defines or [])}
    hit = [m for m in HP_PORTS_OF_MACRO if m in names]
    if "ACC_WT_HP3" in hit and len(hit) > 1:
        raise ValueError(T("ACC_WT_HP3 和 %s 都要接 HP3,只能开一个", "ACC_WT_HP3 and %s both need HP3; enable only one")
                         % " / ".join(m for m in hit if m != "ACC_WT_HP3"))
    ports = sorted({p for m in hit for p in HP_PORTS_OF_MACRO[m]})
    return tuple(ports)


def _ps_hp_tcl(defines, top_text):
    """块设计里另开 HP 口的那几行 Tcl(没有要开的返回一行注释)。ACC_RD512 要板级顶层认它(那段 RTL 跟着 gemm-rd512 /
    conv-rd512 来);顶层还没有时,生成的脚本在这里停下并说明,不建一颗 HP 口悬空的 bit。"""
    ports = ps_hp_ports(defines)
    if not ports:
        return "# 读通路 256(只用 HP0):不另开 HP 口"
    names = sorted(m for m in HP_PORTS_OF_MACRO if m in {d.split("=", 1)[0] for d in defines})
    gp = {2: 4, 3: 5}                       # HP2 = S_AXI_GP4,HP3 = S_AXI_GP5
    out = ["# 读通路宏 %s:另开 %s(和主仓库 build_ps_common.tcl 的 %s 同一套设置;顶层 zcu102_top_psonly.v 按同一个宏接线)"
           % (" ".join(names), " / ".join("HP%d" % p for p in ports), "MX_HP23" if 2 in ports else "WT_HP3")]
    if "ACC_RD512" in names and "ACC_RD512" not in (top_text or ""):
        out += ['puts "ERROR: 宏集里有 ACC_RD512(平台通用的 512 位读通路),但板级顶层 zcu102_top_psonly.v 还没有这一段接线'
                '(RTL 在分支 gemm-rd512 / conv-rd512);HP2 / HP3 会悬空,不建"', "exit 1"]
    out.append("set_property -dict [list " + " ".join(
        "CONFIG.PSU__USE__S_AXI_GP%d {1} CONFIG.PSU__SAXIGP%d__DATA_WIDTH {128}" % (gp[p], gp[p]) for p in ports)
        + "] [get_bd_cells zynq_ps]")
    for p in ports:
        out.append("make_bd_intf_pins_external [get_bd_intf_pins zynq_ps/S_AXI_HP%d_FPD]" % p)
        out.append("make_bd_pins_external      [get_bd_pins zynq_ps/saxihp%d_fpd_aclk]" % p)
    out.append("assign_bd_address")
    out.append('puts "INFO: block design 开了 %s"' % " / ".join("HP%d" % p for p in ports))
    return "\n".join(out)


HP_PORTS_PLACEHOLDER = "# @HP_PORTS@"      # fpga/zcu102/scripts/build_stage2.tcl 里块设计开 HP 口的占位行(整行换掉)


def _finish_stage2_ps_zcu102(dest, say=print):
    """ZCU102(纯 PS 平台)板级脚本收尾:在(已经打好本工程 DSE / 画布宏的)fpga/zcu102/scripts/build_stage2.tcl 里,
    把「# @HP_PORTS@」那一行换成读通路宏要另开的 HP 口(没有要开的就换成一行注释);写上板用的 program_ps.tcl、拷 FSBL。
    以前这里从 PL DDR4 版脚本派生 build_stage2_ps.tcl;PL DDR4 平台 2026-12-09 删了,build_stage2.tcl 本身就是纯 PS 版。"""
    sd = os.path.join(dest, "fpga", "zcu102", "scripts")
    src = os.path.join(sd, "build_stage2.tcl")
    if not os.path.exists(src):
        return
    with open(src, encoding="utf-8") as fh:
        t = fh.read()
    lines = t.split("\n")
    k = [i for i, ln in enumerate(lines) if ln.startswith(HP_PORTS_PLACEHOLDER)]
    if len(k) != 1 or "synth_design -top zcu102_top_psonly" not in t:
        say(T("⚠ build_stage2.tcl 的结构和预期不同(要正好一行「# @HP_PORTS@」、顶层 zcu102_top_psonly),HP 口没有按宏集打开",
              "⚠ build_stage2.tcl does not have the expected structure (exactly one \"# @HP_PORTS@\" line, top zcu102_top_psonly); "
              "the HP ports were not opened for the macro set"))
        return
    #   读通路宏(ACC_MX_RD512 / ACC_RD512 / ACC_WT_HP3)要的 HP 口从这份脚本自己的宏集取,不另传(烧的就是这一套)
    _defs = stage2_synth_defines(t)
    _top = os.path.join(dest, "fpga", "zcu102", "psonly", "zcu102_top_psonly.v")
    _top_text = open(_top, encoding="utf-8").read() if os.path.exists(_top) else ""
    _hp = _ps_hp_tcl(_defs, _top_text)          # 两个都要 HP3 → ValueError,由调用方报
    if ps_hp_ports(_defs):
        say(T("[FPGA] 读通路宏 → 块设计另开 %s", "[FPGA] read-path macros → the block design also opens %s")
            % " / ".join("HP%d" % p for p in ps_hp_ports(_defs)))
    lines[k[0]:k[0] + 1] = _hp.split("\n")
    with open(src, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(lines))
    with open(os.path.join(sd, "program_ps.tcl"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write(_PS_PROGRAM_TCL)
    fsbl = os.path.join(ROOT, "fpga", "zcu102_psddr", "board", "fsbl.elf")
    if os.path.exists(fsbl):
        os.makedirs(os.path.join(dest, "fpga", "zcu102", "ps"), exist_ok=True)
        shutil.copyfile(fsbl, os.path.join(dest, "fpga", "zcu102", "ps", "fsbl.elf"))


def _write_run_stage2_zcu102(dest):
    """生成【导出工程专用】ZCU102 版 run_stage2.sh(放 fpga/zcu102/scripts/)。
    与 genesys2 版同构,差别只在板级那一层:纯 PS 平台(PS 块 + HP0)/ hex32wide.py / zcu102_* 文件名。
    ★共用件仍从 fpga/genesys2/ 取(loader.c、link_rom.ld、axi4_bram.v、send_image.py)——
      与主仓库同一套引用关系,导出工程里两个板级目录都在,路径成立。
      loader.c 的 bm.h include 已在拷入时改写成导出工程路径,zcu102 这边直接受益。
    """
    txt = r'''#!/bin/bash
#-----------------------------------------------------------------
# run_stage2.sh(导出工程专用,由导出器自动生成)——ZCU102 阶段② SoC(纯 PS 平台板级顶层)+ UART 装载器一键出 bit。
#   自包含:所有路径相对导出工程,staging 落 ./build_fpga_zcu102/,不依赖主仓库。
#   前置:①裸机 RISC-V 工具链(riscv64-unknown-elf-* 或 xPack 的 riscv-none-elf-*,两套都认)+ python3
#        ②Vivado(见下方 VIVADO 一行,首次按需改)
#        ③axi_cdc / axi_cdc256 / axi_dwconv IP(只需生成一次):先 `./run_stage2.sh --stage-only` 摆好 staging,
#          再 `cd <导出根>/build_fpga_zcu102 && vivado -mode batch -source gen_ips.tcl`;没生成时本脚本会停在 Vivado 那一步前并打出这条命令。
#   用法: ./run_stage2.sh [--stage-only]      板级顶层:纯 PS 平台(SoC 的全部 DRAM 地址经 HP0 进 PS DDR4,不用 PL DDR4)
#   板级状态:导出的 VGG-16 工程经这条路出 bit、上板跑通(feat byte-exact 130/130);纯 PS 平台上的 Linux 只在仿真里
#     起过(2026-12-09),还没上板。**没验过的**:阶段③的 RISC-V JTAG 调试。
#   (以前还有 MEM=pl:只有 PL DDR4 的阶段②顶层,2026-12-09 随 PL DDR4 平台删了。)
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)          # fpga/zcu102/scripts
FPGA=$(cd "$HERE/.." && pwd)                  # fpga/zcu102
GEN=$(cd "$FPGA/../genesys2" && pwd)          # 共用:板级通用 RTL + loader 源
EXPORT=$(cd "$FPGA/../.." && pwd)             # 导出工程根(含 rtl/ rtl.f mcu_sw/ os_linux/)
S2="${S2:-$EXPORT/build_fpga_zcu102}"         # staging 落导出工程内(相对,自包含)
TOP_V="$FPGA/psonly/zcu102_top_psonly.v"; ROUTER_V="$FPGA/psonly/axi_router_psonly.v"; XDC=zcu102_psonly.xdc
BUILD_TCL=build_stage2.tcl; BIT=zcu102_ps.bit; NEED_IP=axi_cdc256
#   工具链:见下面 MCU_SDK 之后的 riscv_env.sh(两套三元组都认);CC=/RV= 均可覆盖。

# ============================================================================
# TODO(首次运行按需修改):Vivado 调用方式。脚本先在 PATH 里找 vivado;找不到则停下
#   报错,请把下面 VIVADO 这行改成你机器上 vivado 的实际路径,例如:
#     Linux 原生:  VIVADO="/opt/Xilinx/Vivado/2025.2/bin/vivado"
#     WSL调Windows: VIVADO="cmd.exe /c C:\\AMDDesignTools\\2025.2\\Vivado\\bin\\vivado.bat"
VIVADO=""     # ← 留空=自动在 PATH 找;找不到会提示你在此填路径
# ============================================================================

MCU_SDK="$EXPORT/mcu_sw/sdk/baremetal"
MCU_SCRIPTS="$EXPORT/mcu_sw/scripts"
#   工具链用导出工程自带的 mcu_sw/sdk/baremetal/riscv_env.sh 定位,不写死 `CC=riscv64-unknown-elf-gcc`:
#     写死的话,只装了 xPack(`riscv-none-elf-*`)的机器上一句「缺工具链」就停。
. "$MCU_SDK/riscv_env.sh" 2>/dev/null && CC="${RV}gcc" || CC="${CC:-riscv64-unknown-elf-gcc}"
LINUX_ELF="$EXPORT/os_linux/image/biriscv-linux-5.4-hvc0.elf"

[ -f "$EXPORT/rtl.f" ] || { echo "缺 $EXPORT/rtl.f(导出工程不完整?)"; exit 1; }

# staging 路径长度预检(实测踩到):Vivado 插 dbg_hub 调试核时,它的临时目录
#   "$S2/.Xil/Vivado-<pid>-<主机名>" 一旦超过 **146 字符** 就报
#     ERROR: [Chipscope 16-302] Could not generate core for dbg_hub ...
#     ERROR: [Chipscope 16-338] Implementing debug Cores failed -> opt_design failed
#   而这发生在**综合已经跑完 7 分钟之后** —— 典型的"前面全成功、最后一步才炸"。
#   .Xil/Vivado-<pid>-<host> 大约占 30~40 字符,所以这里按 100 预警,早停早说。
_n=${#S2}
if [ "$_n" -gt 100 ]; then
    echo ""
    echo "  ✗ staging 路径太长($_n 字符,Vivado 的 146 字符上限会在 opt_design 时炸):"
    echo "    $S2"
    echo "    → 两条出路(任选):"
    echo "      ① 把导出工程挪到短路径(如 C:/aivado 或 ~/aivado)再跑;"
    echo "      ② 只搬 staging:S2=/c/avt/s2 ./run_stage2.sh   (本脚本认 S2 环境变量)"
    exit 1
fi
#   板级 IP 只有第 [3/3] 步(Vivado)才用得到,检查放在那一步前面:放在最前面的话 staging 目录还没建、IP 必然不在,
#     按 README 先跑 `--stage-only` 摆 staging 的人每次都会停在「缺 IP」,提示还指向一个还不存在的目录。
need_ip() {
    [ -d "$S2/ip_repo/$NEED_IP" ] && return 0
    echo ""
    echo "  ${1:-✗} 还没有板级 IP($S2/ip_repo/ 下没有 $NEED_IP)。只需生成一次(几分钟):"
    echo "      cd \"$S2\" && vivado -mode batch -source gen_ips.tcl"
    echo "    (gen_ips.tcl 已经摆在那个目录里;Windows 的 Vivado 在它自己的命令行里 cd 到同一个目录跑同一条)"
    return 1
}

mkdir -p "$S2"
echo "== [1/3] 编装载器 → ROM hex(宽度按 TS_WIDE 定,见下)=="
$CC -march=rv32ima_zicsr_zifencei -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \
    -Wall -T "$GEN/sw/link_rom.ld" "$MCU_SDK/crt0.S" "$GEN/sw/loader.c" \
    -o "$S2/loader.elf" -lgcc
python3 "$MCU_SCRIPTS/make_hex.py" "$S2/loader.elf" "$S2/loader32.hex" 0x8F000000 >/dev/null
# 启动 ROM 的打包宽度必须等于设计里的 DW:zcu102_top_psonly.v 里
#   `ifdef TS_WIDE -> DW=256,`elsif TS_DW64 -> 64,否则 128;而 axi4_bram 用 .DATA_WIDTH(DW)。
#   宽度不符的后果**不是报错**:$readmemh 把窄值零扩展进宽条目 ->
#   **每隔 DW/2 字节一片 0** -> CPU 取到 0 -> illegal instruction -> trap 到 mtvec=0。
#   板上的症状:异常码 0x12 @ 0x8F000010(踩坑总账 §9.72)。
#   ⇒ 从 build_stage2.tcl 自己的 define 集读,别在这里再写一份常量。
if grep -q -- "-verilog_define TS_WIDE" "$FPGA/scripts/$BUILD_TCL" 2>/dev/null; then
    BOOTW=256
elif grep -q -- "-verilog_define TS_DW64" "$FPGA/scripts/$BUILD_TCL" 2>/dev/null; then
    BOOTW=64           # 窄平台(tracker 27):板级顶层 DW = 64
else
    BOOTW=128
fi
echo "   启动 ROM 打包宽度 = $BOOTW bit(按 $BUILD_TCL 的 TS_WIDE 判定)"
python3 "$HERE/hex32wide.py" "$S2/loader32.hex" "$S2/loader_init.hex" $BOOTW

echo "== [2/3] 摆 staging($S2)=="
rm -rf "$S2/rtl"; cp -r "$EXPORT/rtl" "$S2/rtl"; cp "$EXPORT/rtl.f" "$S2/"
mkdir -p "$S2/fpga_rtl"
rm -f "$S2"/fpga_rtl/*.v
cp "$GEN/rtl/axi4_bram.v" "$ROUTER_V" "$TOP_V" "$S2/fpga_rtl/"
cp "$FPGA/constrs/$XDC" "$FPGA/scripts/$BUILD_TCL" "$S2/"
cp "$GEN/scripts/send_image.py" "$FPGA/scripts/openocd_pmod.cfg" "$S2/" 2>/dev/null || true
cp "$FPGA/ip/gen_ips.tcl" "$S2/"                              # 生成 IP 要在 staging 目录里跑,脚本一起摆过去
if [ -f "$LINUX_ELF" ]; then
    python3 "$GEN/scripts/elf2regions.py" "$LINUX_ELF" "$S2/linux" | tail -1
else
    echo "  (无 Linux ELF,跳过三段切分;只出 bit + 装载器)"
fi

if [ "$1" = "--stage-only" ]; then
    echo "staging 就绪: $S2"
    need_ip "下一步:" || echo "    然后再跑 ./run_stage2.sh 出 bit。"
    exit 0
fi
need_ip || exit 1

echo "== [3/3] Vivado(纯 PS 平台,约 40-90 分钟)=="
if [ -z "$VIVADO" ]; then
    if command -v vivado >/dev/null 2>&1; then
        VIVADO="vivado"
    else
        echo ""
        echo "  ✗ PATH 里找不到 vivado,且脚本顶部 VIVADO 未填。"
        echo "    → 请打开本脚本,把顶部 TODO 处的 VIVADO 这行改成你机器上 vivado 的实际路径,"
        echo "      然后重跑(staging 已就绪,会直接进综合)。"
        exit 1
    fi
fi
cd "$S2"
$VIVADO -mode batch -source $BUILD_TCL -log vivado.log -journal vivado.jou
grep -E 'WNS =|bitstream =' vivado.log | tail -2
echo "出 bit: $S2/$BIT"
echo "上板:在导出工程根目录 xsct fpga/zcu102/scripts/program_ps.tcl —— FSBL 起 PS DDR、烧 bit、解除 PS/PL 隔离;"
echo "   之后照 fpga/zcu102/上板操作-从零到Linux.md 用串口装载器装程序。"
'''
    txt = _stage2_bilingual(txt)
    out = os.path.join(dest, "fpga", "zcu102", "scripts", "run_stage2.sh")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        f.write(txt)
    os.chmod(out, 0o755)


#   导出树编 tb 时必须把**本次没导出的算子**关掉。
#     不关的话 flat top 仍会例化它们,而 verilator 带 `-Wno-fatal` 把未解析模块变成
#     **黑盒(输出悬空)** —— 编得过、跑起来握手饿死(例如 run_sim.sh mvmtrp 会停在
#     pc 不动,tb 的 MAX_CYCLES 默认 2e9 = 等于永远)。源码树的 build.sh 也传这些宏。
#   ⚠ `--defines`(给工程/综合那串)里有 DISABLE_CONV/DISABLE_CONVINT8,但**不进 tb 的
#     verilator 命令行** —— 两条路,别被它误导。
#   pool 不在表里:它**没有**真的 `DISABLE_POOL`(transformer 那颗是 opt-in `ifdef ACC_TOP_5OP`,
#     CNN 那两颗本来就需要 pool)。见 scripts/check_operator_guards.py 的 OP_MACRO 注释。
#   只有这一份表:run_sim.sh 与 run_mnist.sh 两个写手都调下面这个 helper,别抄第二份。
ABSENT_OP_MACRO = {
    "conv": "DISABLE_CONV", "convint8": "DISABLE_CONVINT8",
    "elem": "DISABLE_ELEM", "matrix": "DISABLE_MATRIX",
    "depthwise": "DISABLE_DEPTHWISE", "convdw": "DISABLE_CONVDW",
}


def absent_op_macros(keys):
    """本次导出**没有**的算子对应的 DISABLE_* 宏(按名字排序,便于逐字节复现)。

    按构造安全:某个功能需要某算子 ⇒ 那个算子必在 keys 里 ⇒ 不会被关掉。
    """
    ks = set(keys)
    return [m for k, m in sorted(ABSENT_OP_MACRO.items()) if k not in ks]


def _write_run_mnist(dest, gen_module, dram_dw=32, keys=()):
    """生成 run_mnist.sh:在导出工程上一键跑 LeNet5 风格全硬件 INT8 MNIST CNN。
    convint8 Conv1 → POOL → convint8 Conv2 → POOL → convint8 FC(1×1) → argmax(CPU)。
    用 tb_soc_pool(默认顶层 gen_module,不带 +define+ACC_TOP_5OP)+ acc_mnist_int8.c 驱动。
    编译 RTL 时排除两类毒文件(已在 export 物理裁掉,这里 find 也兜底排除):未导出的母版壳、重复壳。"""
    txt = '''#!/bin/bash
#-----------------------------------------------------------------
# 在【导出工程】上跑 LeNet5 风格全硬件 INT8 MNIST CNN(由导出器自动生成)。
#   网络:convint8 Conv1 → POOL → convint8 Conv2 → POOL → convint8 FC(1x1) → argmax(CPU)。
#   除 argmax 外全部计算在加速器(convint8 + POOL)。窗口号已按本工程布局自动改好。
# 用法:  ./run_mnist.sh          跑全部图    |   N=4 ./run_mnist.sh   只跑 4 图(快)
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
BM="$HERE/mcu_sw/sdk/baremetal"
SIMDIR="$HERE/sim/tb_soc_pool"
. "$HERE/sim/verilator_env.sh" || exit 1     # 定位 Verilator(>=5.0):不在 PATH 也能找到
. "$BM/riscv_env.sh" || exit 1               # 定位裸机 RISC-V 工具链(两套三元组都认)
CC="${RV}gcc"
[ -d "$SIMDIR" ] || { echo "本工程未导出 tb_soc_pool(需含 pool 算子)"; exit 1; }

# DRAM 数据位宽:DRAM_DW=64/128/256 ./run_mnist.sh 覆盖(默认 = GUI 选的导出档 __DRAMDW__)。
#   加速器恒走宽路,+define+DRAM_WIDE 【恒开】(它关掉的是引用不存在的 u_dma_downsizer 的探针)。
DRAM_DW="${DRAM_DW:-__DRAMDW__}"
DRAM_DEF="+define+DRAM_WIDE"
[ "$DRAM_DW" != "32" ] && DRAM_DEF="+define+DRAM_DW=$DRAM_DW +define+DRAM_WIDE"
BVL="build_vl_dw$DRAM_DW"
BIN="$SIMDIR/$BVL/tb_soc_pool"

# ---- 1) 编 tb_soc_pool(默认顶层,全 SoC)----
if [ ! -x "$BIN" ]; then
  echo "== [1/3] 首次编译 tb_soc_pool(全 SoC,DRAM_DW=$DRAM_DW,几分钟)=="
  RTL="$(find "$HERE/rtl" \\( -name '*.v' -o -name '*.sv' \\))"
  #   跳过 build_vl*:Verilator 生成的 .cpp 就在那里,不跳过的话 `find *.cpp` 会把上一个
  #     build 目录的生成代码也当源码喂进来 —— 换 DRAM_DW 重编出来的二进制还是上一档的配置。
  TBSRC="$(find "$SIMDIR" -path "$SIMDIR/build_vl*" -prune -o \\( -name '*.v' -o -name '*.sv' \\) -print)"
  CPP="$(find "$SIMDIR" -path "$SIMDIR/build_vl*" -prune -o -name '*.cpp' -print)"
  VHINC="$(find "$HERE/rtl" \\( -name '*.vh' -o -name '*_defs.v' -o -name '*_defines.v' \\) \\
            -exec dirname {} \\; | sort -u | sed 's/^/-I/')"
  #   __DISDEF__ = 关掉本次没导出的算子(见 gui/export_project.py 的 absent_op_macros)
  #   补两个 `acc_mnist_int8.c` **明确要求**、而这里一直没传的宏
  #     (源码树 tb/tb_soc_pool/build.sh 一直传 ACC_TOP_5OP):
  #       ACC_TOP_5OP —— `aivado_acc_flat.v` 里的 `pool_shell` 是 **opt-in**,不给就不例化 pool
  #       POOL_T8     —— driver 明写「需 POOL_TOUT=8 的 bit(POOL_T8)」,而 POOL_Tout 默认 16
  #     ⚠ 注意这意味着本脚本编的是 **Tout=8** 的加速器,而同目录 run_sim.sh 编的是本工程档位
  #       (可能是 16/32)—— 因为 MI82 蓝本**冻结在 Tout=8/Tin=16**。见下面的说明。
  ( cd "$SIMDIR" && "$VERILATOR" --binary --timing -j 0 +define+SIM_SELFTEST $DRAM_DEF __DISDEF__ \\
      +define+ACC_TOP_5OP +define+POOL_T8 \\
      -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE \\
      --unroll-count 512 --top-module tb_soc_pool \\
      -I"$SIMDIR" $VHINC --Mdir "$BVL" -o tb_soc_pool $TBSRC $RTL $CPP )
  echo "OK tb_soc_pool 编译完成"
fi

# ---- 2) 编 MNIST driver → hex ----
DEFS=""; [ -n "$N" ] && DEFS="-DMNIST_NTEST=$N"
OUT="$BM/build"; mkdir -p "$OUT"
ELF="$OUT/mnist_int8.elf"; HEX="$OUT/mnist_int8.hex"
echo "== [2/3] 编译 MNIST 全硬件 driver $DEFS =="
$CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \\
    $DEFS -Wall -T "$BM/link.ld" \\
    "$BM/crt0.S" "$BM/examples/acc_mnist_int8.c" -o "$ELF" -lgcc
python3 "$HERE/mcu_sw/scripts/make_hex.py" "$ELF" "$HEX" 0x80000000 >/dev/null

# ---- 2b) 数据蓝本 → 仿真镜像 ----
#   acc_mnist_int8.c 固定从 MNIST_BLOB_BASE=0x81000000 读 MI82 蓝本(权重按 MAC 流序预排、
#     图按 conv1 输入布局)。板上那份是**串口预灌**的;仿真里没有那一步 ——
#     没有它的话只会打「[ERR] 无数据蓝本」然后一直转到 MAX_CYCLES(默认 4e9 = 等于永远)。
#   tb 的 DRAM 模型本来就支持 `+DISK=<hex>`(第二次 $readmemh 叠加,靠 hex 里的 @<字号> 定位),
#   所以把蓝本转成带 @ 的 hex 就位即可。
BLOB="$HERE/data/mnist_data_hw.bin"
BLOBHEX="$OUT/mnist_blob.hex"
if [ -f "$BLOB" ]; then
  python3 "$HERE/mcu_sw/scripts/bin2hex.py" "$BLOB" "$BLOBHEX" 0x81000000 0x80000000 >/dev/null
  DISKARG="+DISK=$BLOBHEX"
  echo "== [2b/3] 数据蓝本 $BLOB -> $BLOBHEX (@0x81000000) =="
else
  echo "★找不到数据蓝本 $BLOB。"
  echo "  acc_mnist_int8.c 固定从 0x81000000 读它;没有的话本台只会打「[ERR] 无数据蓝本」"
  echo "  然后一直转到 MAX_CYCLES(默认 4e9,等于永远)—— 所以这里直接停,不浪费你的时间。"
  echo "  从源仓库取:models/mnist_data_hw.bin(237KB)放到 $BLOB"
  exit 2
fi

# ---- 3) 跑 ----
: > "$OUT/.in.txt"
echo "== [3/3] 跑 MNIST 全硬件(convint8 + POOL)=="
#   如实说清:**这条路在仿真里尚未验证通过**(MNIST 是**板上**验过的)。
#     实测(机器空载):速率约 9.2 万拍/秒;跑到 ~507M 拍仍没出预测,
#     而这个网比 ResNet-20(板上 1.06ms ≈ 10 万拍)小得多,一张图不该超过 ~100 万拍
#     ⇒ 是**卡住**,不是慢。带 +PROBE 与 -DMN_DBG 看到的卡点:
#       到了 [c1.s](conv1 起步)、33 次 CSR 写全被接受、conv1 真的搬了数据
#       (AR成交=29 / R拍数=886 / AW成交=1),**但 pool 从头到尾没启动**
#       (CHpool_start_seen=0),`[c1.s]` 之后再没有下一个阶段标记
#       ⇒ 卡在「conv1 没走到完成」。细节见 踩坑总账 §9.53。
#     ⚠ 顺带:源码树的 run_mnist_int8.sh 也不灌蓝本,一直停在「无数据蓝本」——
#       所以这不是导出退化,是**一条从来没在仿真里跑通过的路**。
#   所以默认上限**给成有界的**(6000 万拍 ≈ 10 分钟),而不是 tb 的 4e9(等于永远):
#     跑不通就在几分钟内停下并说清,别让人白等几小时。要硬跑满:MAX_CYCLES=4000000000 bash run_mnist.sh
echo "   ⚠ 这条路在**仿真里尚未验证通过**(MNIST 是板上验过的);默认上限 6000 万拍(~10 分钟)。"
echo "     跑不出预测属于已知状态,不是你配错了 —— 见导出树 README 的说明。"
echo "=================================================================="
#   别 exec:同 run_sim / run_convint8 —— tb 判不符时也是 $finish(退出码 0)。
#     判据与退出码走共用的 sim/verdict.sh。
LOG="$SIMDIR/run_mnist.log"
cd "$SIMDIR"
set +e
stdbuf -o0 "$BIN" +IMAGE=$HEX $DISKARG +INPUT=$OUT/.in.txt +MAX_CYCLES=${MAX_CYCLES:-60000000} 2>&1 | tee "$LOG"
prog_rc=${PIPESTATUS[0]}
set -e
. "$HERE/sim/verdict.sh"
set +e; aivado_verdict "mnist" "$LOG" "$prog_rc" "MNIST(convint8+POOL)"; vrc=$?; set -e
exit $vrc
'''
    txt = txt.replace("__DRAMDW__", str(int(dram_dw)))   # GUI 选的 DRAM_DW 作 run_mnist 默认档
    txt = txt.replace("__DISDEF__",
                      " ".join("+define+%s" % m for m in absent_op_macros(keys)))
    #   把 MI82 数据蓝本一起带出去 —— 没有它 run_mnist.sh 只会打
    #     「[ERR] 无数据蓝本」然后转到 MAX_CYCLES(4e9,等于永远)。237KB,不算大。
    #     板上那份是串口预灌的;仿真里用 tb 的 +DISK= 叠加加载(见脚本里的说明)。
    _blob_src = os.path.join(ROOT, "models", "mnist_data_hw.bin")
    if os.path.exists(_blob_src):
        _dd = os.path.join(dest, "data")
        os.makedirs(_dd, exist_ok=True)
        shutil.copy2(_blob_src, os.path.join(_dd, "mnist_data_hw.bin"))
    p = os.path.join(dest, "run_mnist.sh")
    with open(p, "w", encoding="utf-8", newline="\n") as f:
        f.write(txt)
    os.chmod(p, 0o755)


def _sh_plusdefs(plusdefs):
    """一串 +define+…(空格分隔的串,或列表)→ 能原样放进 bash 命令行的串:带单引号的那几个(Verilog 字面量,
    例 +define+CONV_WT_FMT_SET=16'h0001)用双引号包起来。不包的话那个单引号在脚本里开了一段没有结尾的引号:
    bash 读到这一行就报 unexpected EOF while looking for matching `'',整颗 SoC 那几个功能都跑不了。"""
    toks = plusdefs.split() if isinstance(plusdefs, str) else list(plusdefs)
    return " ".join(('"%s"' % t) if "'" in t else t for t in toks)


#   导出工程的仿真脚本的退出码:0 PASS、1 FAIL、2 判不了(日志里没有判据行)、3 不适用(这个台验不了本工程的配置,没编没跑)。
#     3 是导出时就定下来的(见 _write_run_selfcontained 的 not_applicable);run_sim.sh all 的表里记 N/A,scripts/quickstart.py 认它。
SIM_RC_NOT_APPLICABLE = 3


def _write_run_selfcontained(dest, key, out_dir, tb_name, tier_defs="", notes=(), not_applicable=None):
    """生成某算子的「自包含 tb」验证脚本 run_<key>.sh(不走裸机驱动 + 全 SoC)。

    tier_defs:按导出档位注入的 +define+ 串(如 "+define+TOUT_T32 +define+TIN_T32")。
      自包含 tb 读全局 `Tout/`base_Tin 宏,不注入则永远默认 Tout=8/base_Tin=16(GUI 档位不生效)。
    notes:[(中文, 英文), ...] 这个台【没有覆盖】本工程配置里的哪些部分;每次跑都印在开头,结论块前面再印一遍(不改 PASS / FAIL)。
    not_applicable:(中文, 英文) 或 None。给了 = 这个台验不了本工程的配置:脚本只印这段说明,退出码 SIM_RC_NOT_APPLICABLE
      (不编不跑;一个注定对不上的 FAIL 或者一个没验到这颗硬件的 PASS 都是误导)。

    适用于像 convint8 那样的算子:tb 直接例化 <Op>_acc + dram128,自己当 CSR 主 + backdoor
    DRAM 做 golden 位级比对。喂全部 op 核 + 共享件 + interconnect 公共件,--top-module <tb>
    只精化 tb 下层级,其余剪掉(共享件 common_misc_vld_shift/common_misc_hs_fifo/common_misc_center_buf/AXI_MCIF_* 自动找到)。

    参数:key=算子 key;out_dir=该算子导出文件夹名(如 op_convint8);tb_name=自包含 tb 目录名。
    要求 sim/<tb_name>/ 下有 <tb_name>.v + dram128.v(原工程 tb/ 里就有,export 已拷到 sim/)。
    """
    if not_applicable:
        if any(c in not_applicable[0] + not_applicable[1] for c in '"$`\\'):
            raise ValueError("_write_run_selfcontained: not_applicable 里不能有 \" $ ` \\")
        txt = f"""#!/bin/bash
#-----------------------------------------------------------------
# {key} 自包含验证:这个导出工程的配置 {tb_name} 验不了(导出时判定的),所以不编不跑。
#   退出码 {SIM_RC_NOT_APPLICABLE} = 不适用(0 PASS / 1 FAIL / 2 判不了 / {SIM_RC_NOT_APPLICABLE} 不适用)。
#-----------------------------------------------------------------
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/sim/verdict.sh"      # L(按语言出提示)
L "=================== 结论({key})===================" "=================== verdict ({key}) ==================="
L "  ★不适用(N/A)—— 没有编译,也没有跑仿真:" "  ★NOT APPLICABLE (N/A) -- nothing was built or simulated:"
L "    {not_applicable[0]}" "    {not_applicable[1]}"
L "    档位: {tier_defs}" "    tiers: {tier_defs}"
L "  这不是 FAIL,也不是 PASS:这一项在本工程上没有位级证据。退出码 {SIM_RC_NOT_APPLICABLE}。" \\
  "  This is neither FAIL nor PASS: there is no bit-level evidence for this item in this project. Exit code {SIM_RC_NOT_APPLICABLE}."
echo "=================================================="
exit {SIM_RC_NOT_APPLICABLE}
"""
        p = os.path.join(dest, f"run_{key}.sh")
        with open(p, "w", encoding="utf-8", newline="\n") as f:
            f.write(txt)
        os.chmod(p, 0o755)
        return
    tier_cmd = _sh_plusdefs(tier_defs)      # 命令行用的那一份(带单引号的宏包了双引号);提示里照原样印 tier_defs
    #   notes 进脚本时是双引号串:里面不能有 " $ ` \(写 notes 的地方自己保证;这里只挡一下)
    for _zh, _en in notes:
        if any(c in _zh + _en for c in '"$`\\'):
            raise ValueError("_write_run_selfcontained: notes 里不能有 \" $ ` \\")
    note_fn = ""
    if notes:
        note_fn = ("#   这个台没有覆盖本工程配置里的哪些部分(导出时按宏集写下来的;只提示,不改 PASS / FAIL)\n"
                   "_uncovered() {\n"
                   '  L "   ⚠ 这个算子级的台没有覆盖本工程配置里的这几项(PASS 不说明它们):" '
                   '"   ⚠ this operator-level testbench does not cover these parts of this project\'s configuration (a PASS says nothing about them):"\n'
                   + "".join('  L "     · %s" "     · %s"\n' % (_zh, _en) for _zh, _en in notes)
                   + "}\n")
    note_call = "_uncovered\n" if notes else ""
    txt = f"""#!/bin/bash
#-----------------------------------------------------------------
# {key} 自包含端到端验证(golden 位级比对)。
# tb {tb_name} 自己当 CSR 主 + backdoor DRAM,不需要裸机驱动 / 全 SoC。
#   bash run_{key}.sh
#
# 编译策略:喂 op 核 + shared_fp + shared_misc(公共件)+ interconnect(CSB/AXI-lite/crossbar),
# --top-module {tb_name} 只精化 tb 下层级,其余模块剪掉。母版算子壳 *_shell.v / 平铺顶层
# aivado_acc_flat.v(及旧 acc_*op_top*.v)会引用本次没导出的别的算子核(如 pool)→ 排除,
# 免得 verilator 报 can't-resolve / 缺 POOL_defines(自包含 tb 直连算子核,不用平铺顶层)。
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/sim/verdict.sh"      # L(按语言出提示)、aivado_run_logged(输出进日志)、aivado_verdict(判据)
if [ "$1" = "--help" ] || [ "$1" = "-h" ]; then
  L "用法: bash run_{key}.sh        {key} 的自包含验证(只编算子核,第一次一分钟以内,之后几秒);VERBOSE=1 印完整输出,KEEP_BUILD=1 留中间文件。" \\
    "usage: bash run_{key}.sh       self-contained check of {key} (operator core only: under a minute the first time, seconds afterwards); VERBOSE=1 prints the full output, KEEP_BUILD=1 keeps intermediate files."
  exit 0
fi
. "$HERE/sim/verilator_env.sh" || exit 1     # 定位 Verilator(>=5.0):不在 PATH 也能找到
{note_fn}
RTL="$HERE/rtl"
SIM="$HERE/sim/{tb_name}"
[ -d "$SIM" ] || {{ L "找不到 sim/{tb_name}" "sim/{tb_name} not found"; exit 1; }}
DEF="$RTL/defines"
CORE="$RTL/{out_dir}/core"

RTLV="$(find "$RTL/{out_dir}" "$RTL/shared_fp" "$RTL/shared_misc" "$RTL/interconnect" \\
          -name '*.v' ! -name 'tb_*' \\
          ! -name 'Yokatta_acc.v' ! -name '*_shell.v' ! -name 'Yokatta_acc_*.v' \\
          ! -name 'acc_*op_top*.v' ! -name 'aivado_acc_flat*.v' 2>/dev/null)"
# 本算子自己的壳要留下(上面的通配把它也排了)。壳名 <op>_shell.v;较早注册的自定义算子叫 Yokatta_acc_<op>.v
SHELL_V="$(find "$RTL/{out_dir}" -maxdepth 1 \\( -name '*_shell.v' -o -name 'Yokatta_acc_*.v' \\) 2>/dev/null)"

#   编过、而且 rtl/ 和这个台目录里没有比可执行文件新的源文件,就直接复用,否则重编。
BIN="$SIM/build_vl/tbc"
if [ -x "$BIN" ]; then
  _newer="$(find "$RTL" "$SIM" -path "$SIM/build_vl" -prune -o -type f \\( -name '*.v' -o -name '*.sv' -o -name '*.vh' \\) -newer "$BIN" -print 2>/dev/null | head -1)"
  [ -n "$_newer" ] && {{ L "== 源文件比上次编出来的新(如 ${{_newer#$HERE/}}),重编 ==" "== a source file is newer than the last build (e.g. ${{_newer#$HERE/}}); rebuilding =="; rm -rf "$SIM/build_vl"; }}
fi
if [ ! -x "$BIN" ]; then
  BLOG="$SIM/build_vl.build.log"
  L "== {key} 自包含验证:{tb_name}(只编算子核和共享件,不编整颗 SoC,一分钟以内;档位 '{tier_defs}';完整输出:$BLOG)==" \\
    "== self-contained check of {key}: {tb_name} (operator core and shared parts only, not the whole SoC; under a minute; tiers '{tier_defs}'; full output: $BLOG) =="
  _tb0=$(date +%s); _brc=0
  #   -j 0:生成的 C++ 并行编(不带时是单线程,约 78 秒)
  ( cd "$SIM" && aivado_run_logged "$BLOG" "$VERILATOR" --binary --timing -j 0 {tier_cmd} \\
    -Wno-fatal -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNOPTFLAT -Wno-CASEINCOMPLETE \\
    -Wno-IMPLICIT -Wno-SELRANGE -Wno-UNUSEDSIGNAL -Wno-PINMISSING -Wno-UNUSEDPARAM \\
    -Wno-VARHIDDEN -Wno-BLKANDNBLK -Wno-MULTIDRIVEN \\
    -I"$DEF" -I"$CORE" -y "$DEF" -y "$CORE" \\
    $RTLV $SHELL_V \\
    "$SIM/dram128.v" "$SIM/{tb_name}.v" \\
    --top-module {tb_name} -o tbc --Mdir build_vl ) || _brc=$?
  if [ "$_brc" != "0" ] || [ ! -x "$BIN" ]; then
    L "   ★编译没过(退出码 $_brc)。报的错(完整输出在 $BLOG):" "   ★the build failed (exit code $_brc). Errors (full output in $BLOG):"
    grep -aE '^%Error|error:' "$BLOG" | head -20 | cut -c1-240
    [ -n "$(grep -aE '^%Error|error:' "$BLOG" | head -1)" ] || tail -15 "$BLOG"
    exit 1
  fi
  L "   编好了,用时 $(( $(date +%s) - _tb0 )) 秒。" "   built in $(( $(date +%s) - _tb0 )) s."
  aivado_warn_line "$BLOG"
  #   编完只留可执行文件和日志(KEEP_BUILD=1 留着中间文件)
  if [ "${{KEEP_BUILD:-0}}" != "1" ]; then
    find "$SIM/build_vl" -maxdepth 1 -type f ! -name tbc ! -name '*.log' -delete
  fi
else
  L "== {key} 自包含验证:{tb_name}(已编,复用 build_vl/tbc)==" "== self-contained check of {key}: {tb_name} (already built, reusing build_vl/tbc) =="
fi

#   别 exec:exec 掉之后没人能再给结论,而这个 tb 判不符时也是
#     `$display("INT8 CONV MISMATCH"); $finish` ⇒ 退出码仍 0(假绿灯)。
#     判据与退出码走共用的 sim/verdict.sh。
LOG="$SIM/build_vl/run_{key}.log"
L "== 跑仿真,对 golden(几秒;完整输出:$LOG)==" "== running the simulation against the golden (seconds; full output: $LOG) =="
{note_call}cd "$SIM"
prog_rc=0
aivado_run_logged "$LOG" stdbuf -o0 ./build_vl/tbc || prog_rc=$?
set +e; aivado_verdict "{key}" "$LOG" "$prog_rc" "{tb_name}"; vrc=$?; set -e
{note_call}exit $vrc
"""
    p = os.path.join(dest, f"run_{key}.sh")
    with open(p, "w", encoding="utf-8", newline="\n") as f:
        f.write(txt)
    os.chmod(p, 0o755)


#   ---- 仿真该不该带上 DSE 的某个宏 ----
#   为什么要有这段:没有它,导出树里**仿真与 bit 用的不是同一套宏**。
#     最要紧的一条:`CI8_NARROW_ACC` 在 `src/soc/soc.v` 里决定传给加速器的
#     **AXI 数据宽度**(带它 = `AXI_DAT_WIDTH/2`,T32 下 256bit;不带 = 全宽 512bit),
#     `run_sim.sh` 不传它就会 ⇒ **仿真跑 512bit 总线、bit 跑 256bit**。
#     soc.v 那一行旁边还记着"宽度配错会让 LN 小/非对齐传输在全 SoC 路径挂死" ——
#     也就是说这正是**最该一致**的那一类参数。
#     ☆而仿真用 `find rtl -name '*.v'` 把 soc.v 一起编进去,所以这个 ifdef 真的生效。
#   不传给仿真的两类(有理由,不是图省事):
#     ① 板级专属 —— 只有 fpga/ 的板级顶层读、src/ 里没人读的宏(如 `TS_WIDE`):
#        tb 不接 DDR4 IP,传了也没人看。**按扫 RTL 判断,不手写表。**
#     ② 时钟/波特率 —— `SOC_*MHZ` 是板级 MMCM 的档位,tb 自己产时钟;
#        `UART_BIT_DIV` 是物理波特率分频,仿真里 tb 与 DUT 另有约定(uart_lite.v 的注释
#        管默认值叫"仿真档")。把板子的频率档塞进 tb 只会改变那个约定。
_SIM_SKIP_FAMILIES = (r"SOC_\d+MHZ", r"UART_BIT_DIV")


def _board_only_macros(names):
    """这些宏里,哪些**只被板级顶层读、src/ 里没人读**(传给仿真无意义)。按 RTL 扫,不写死。"""
    def _hits(root, exts):
        txt = []
        for dp, _dn, fn in os.walk(os.path.join(ROOT, root)):
            for f in fn:
                if f.endswith(exts):
                    try:
                        with open(os.path.join(dp, f), encoding="utf-8", errors="replace") as fh:
                            txt.append(fh.read())
                    except OSError:
                        pass
        return "\n".join(txt)
    try:
        in_src = _hits("src", (".v", ".vh"))
        in_fpga = _hits("fpga", (".v", ".vh"))
    except OSError:
        return set()
    out = set()
    for n in names:
        base = n.split("=", 1)[0]
        if base and (base in in_fpga) and (base not in in_src):
            out.add(n)
    return out


def _sim_defines(defines):
    """DSE 的 defines → 该传给仿真的那部分(加速器/SoC 侧)。"""
    if not defines:
        return []
    skip = _board_only_macros(defines)
    out = []
    for d in defines:
        base = d.split("=", 1)[0]
        if d in skip or any(re.fullmatch(f, base) for f in _SIM_SKIP_FAMILIES):
            continue
        out.append(d)
    return out


def _acc_macros(keys, op_opts, tout_tier, eff_tout, eff_tin, periph_cut):
    """本工程加速器 / SoC 侧的编译宏(不含 DSE 传进来的那套):子功能裁剪、没导出的算子、外设裁剪、
    阵列档位(TOUT_T* / TIN_T*)、pool 私有档。返回列表(有重复无妨,用的地方 sorted(set()))。

    单独成函数是因为 **FPGA 综合脚本也要这一套**:GUI 手工导出(没有 DSE defines)时,
      build_stage2.tcl 若只按 pool 档改一个 POOL_T*,别的全靠脚本写死 ——
      Tout=32 的画布仿真用 TOUT_T32/TIN_T32/POOL_T32,bit 却会按 POOL_T8、无阵列档去建,
      子功能裁剪(DISABLE_*)和外设裁剪(DISABLE_SPI/GPIO)也只进仿真、不进 bit。
      两处从这同一个函数取,不会分家(见 _patch_stage2_acc_macros)。"""
    op_opts = op_opts or {}
    eff_tout = eff_tout or {}
    eff_tin = eff_tin or {}
    # 子功能裁剪:收集各算子取消勾选的 DISABLE_* 宏 → verilator 编译时加 +define+
    disable_macros = []
    for k in keys:
        disable_macros += op_opts.get(k, {}).get("disable", [])
    #   把本次**没导出**的算子整个关掉(理由见 absent_op_macros 上面那段)
    disable_macros += absent_op_macros(keys)
    # 可选外设裁剪:SocNode 取消勾选的 SPI/GPIO → DISABLE_SPI/DISABLE_GPIO(soc.v 不例化+tie-off)。
    #   UART/QSPI/JTAG 必选,不在此列。periph_cut 由 GUI 传(RiscvSocNode.disabled_periph_macros())。
    if periph_cut:
        disable_macros += list(periph_cut)
    # 阵列并行度档位:Tout=16/32 加对应 +define+(默认 8 不加)。与子功能裁剪宏并列。
    #   Tout=32 是【纯全局档】:base_Tin 是全局编译期宏(TIN_T*),无法 per-op 设,
    #   且约束 Tout<=base_Tin<=2*Tout → Tout=32 必须 base_Tin=32(TIN_T32),
    #   而全局 TIN_T32 会让 Tout<32 的算子违反约束 → per-op 混合 32 架构上非法。
    #   ∴ Tout=32 = 所有算子统一 32 + 全局 TOUT_T32 + 全局 TIN_T32。
    #   TIN_T32 对不读 base_Tin 的算子(matrix 系 s_Tin=Tout / elem-filter)是 no-op;
    #   只有 conv/convres/convint8(读全局 base_Tin)真正需要它。统一传,安全。
    if tout_tier == 16:
        disable_macros.append("TOUT_T16")
    elif tout_tier == 32:
        disable_macros.append("TOUT_T32")
        # base_Tin 全局档:默认 32(方阵 32×32)。若某 conv/convint8 选了 Tin=64(64×32 ratio-2 阵列,
        #   约束 base_Tin≤2×Tout=64 合法)→ 发 TIN_T64+CI8_TIN_T64,让全局 base_Tin=64
        #   (读全局 base_Tin 的 RTL 不发这档会按默认 base_Tin 建:只传 CI8_ARR_TIN=64、缺 TIN_T64 时综合 DSP 对、BRAM 956 / 105%)。
        if eff_tin and any(int(v) == 64 for v in eff_tin.values()):   # 有 conv/convint8 选了 Tin=64
            disable_macros.append("TIN_T64")
            disable_macros.append("CI8_TIN_T64")   # → base_Tin=64(64×32)
        else:
            disable_macros.append("TIN_T32")   # Tout=32 → base_Tin=32(见上)
    # pool 用【私有】宏 POOL_T{8,16,32} 切档(独立 POOL_ 命名空间,不读全局 `Tout/TOUT_T*)。
    #   全局 TOUT_T* 对 pool 是 no-op —— pool 必须靠 POOL_T* 才切档,否则停在 POOL_Tout 默认 16。
    #   pool 的有效 Tout = per-op 覆盖优先(eff_tout['pool']),否则随全局档 tout_tier。
    #   POOL_T16 与默认等价(仍发,显式无害);只在 pool 在 keys 里时发。
    #   与 RTL 对齐:POOL_defines.vh `ifdef POOL_T* → POOL_Tout;平铺顶层 aivado_acc_flat pool 端口走 `POOL_AXI_DAT_WIDTH。
    if "pool" in keys:
        pool_tout = int(eff_tout.get("pool", tout_tier))
        disable_macros.append(f"POOL_T{pool_tout}")
    #   有 convint8 / convdw 就开 SPLIT_POW2_SHIFT(reg14 拆分的除法改右移)。
    #     不开时 convint8 那几个运行时除法 113 级逻辑,Tout=32 画布在 100 MHz 下 WNS -9.86 ns(实建)。
    #     DSE 给 CNN 的宏集里一直有它;拆分次数恒为 2 的幂(driver 保证),reg14 = 0 时与除法逐位相同。
    if "convint8" in keys or "convdw" in keys:
        disable_macros.append("SPLIT_POW2_SHIFT")
    return disable_macros


#   ---- 画布的档位宏和 --defines(2026-12-10 抽取差分 F1)----
#   以前给了 defines 时 build_stage2.tcl 只拿到 defines(_patch_stage2_defines),画布的阵列档(TOUT_T16 / 32、Tout 32 补的
#     TIN_T32 / TIN_T64 + CI8_TIN_T64、pool 的 POOL_T*)只进 run_sim.sh:仿的是画布那一档,建出来的 bit 是缺省 Tout 8,
#     而保证合同(premise_check.effective_hw)按画布档算 —— Tout 8 的 bit 配 per-op Tin 32 / 64 时 conv.tin_range 在 bit 上不成立,合同说成立。
#   现在:画布的档位宏总是并进 defines(build_stage2.tcl、gui_hier 都拿到);defines 里和画布同族、不同档的宏直接拒绝,
#     不让它悄悄顶掉画布那一档(顶掉了合同就错了)。DSE / generate 的 defines 本来就和画布同档(export_kwargs 同一份),什么都不变。
_CANVAS_TIER_FAMS = (r"TOUT_T\d+", r"TIN_T\d+", r"CI8_TIN_T\d+", r"POOL_T\d+")
#   defines 里会改阵列档 / 输入并行度的宏族:(宏名, 读它的算子(None = 全局档), 量)。宏名里的数就是档。
#     私有族(MATRIX_ / EL_ / CI8_ / CV_ / POOL_)只在那个算子在 keys 里时比;值和画布给那个算子的档比(per-op Tout 优先,否则全局档)。
#     Tin 只在 Tout 32 时有画布的值(_acc_macros 补 TIN_T32,或有 per-op Tin 64 时 TIN_T64 + CI8_TIN_T64);
#     Tout 8 / 16 时画布不写全局 Tin,defines 给的 TIN_T* 仿真和 bit 都拿到,effective_hw 也按它算,不算冲突。
_TIER_DEFINE_FAMS = (
    (r"TOUT_T(\d+)", None, "tout"),
    (r"(?:MATRIX|MX)_TOUT_T(\d+)", ("matrix",), "tout"),
    (r"EL_TOUT_T(\d+)", ("elem",), "tout"),
    (r"CI8_TOUT_T(\d+)", ("convint8", "convdw"), "tout"),
    (r"CV_TOUT_T(\d+)", ("conv",), "tout"),
    (r"POOL_T(\d+)", ("pool",), "tout"),
    (r"(?:CI8_|CV_)?TIN_T(\d+)", None, "tin"),
)


class TierConflictError(ValueError):
    """--defines 里的档位宏和画布(--tout-tier / --tout / --tin)的档不一致:导出拒绝,一个文件都不写。"""


def _canvas_tier_macros(keys, tout_tier, eff_tout, eff_tin):
    """画布的档位宏:_acc_macros(run_sim.sh 用的那一份)里阵列档 / Tin / pool 档那几个,顺序不变、去重。"""
    acc = _acc_macros(keys, {}, tout_tier, eff_tout, eff_tin, None)
    return [m for m in dict.fromkeys(acc) if any(re.fullmatch(f, m) for f in _CANVAS_TIER_FAMS)]


def stage2_tier_conflicts(keys, tout_tier=8, op_tout=None, op_tin=None, defines=None):
    """defines 里和画布档位冲突的宏 → [(宏名, 画布的档(列表))];没有冲突 → []。"""
    keys = list(keys or [])
    tier = int(tout_tier or 8)
    eff_tout = {k: int(v) for k, v in (op_tout or {}).items() if k in keys}
    eff_tin = {k: int(v) for k, v in (op_tin or {}).items() if k in keys}
    g_tin = (64 if any(v == 64 for v in eff_tin.values()) else 32) if tier == 32 else None
    out = []
    for d in defines or []:
        nm = str(d).split("=", 1)[0].strip()
        for pat, ops, q in _TIER_DEFINE_FAMS:
            m = re.fullmatch(pat, nm)
            if not m:
                continue
            v = int(m.group(1))
            if q == "tin":
                want = [g_tin] if g_tin else []
            elif ops is None:
                want = [tier]
            else:
                want = [eff_tout.get(k, tier) for k in ops if k in keys]
            if any(w != v for w in want):
                out.append((nm, sorted(set(want))))
            break
    return out


def _require_tier_consistent(keys, tout_tier, op_tout, op_tin, defines):
    """导出第 0 步(写任何文件之前):defines 里的档位宏和画布冲突就抛 TierConflictError。"""
    bad = stage2_tier_conflicts(keys, tout_tier, op_tout, op_tin, defines)
    if not bad:
        return
    what = ", ".join("%s(%s)" % (nm, "/".join(str(w) for w in want)) for nm, want in bad)
    raise TierConflictError(T(
        "defines 里的档位宏和画布的档不一致:%s(括号里是画布 --tout-tier %d / --tout / --tin 给那几个算子的档)。"
        "照收的话 bit 按 defines 那一档建,仿真和保证合同按画布那一档算,两边对不上,所以不导出。"
        "改 --tout-tier / --tout / --tin 让画布就是这一档,或者把这几个宏从 defines 里去掉(画布那一档导出器自己会写进 build_stage2.tcl)。"
        "什么都没写。" % (what, int(tout_tier or 8)),
        "tier macros in the defines disagree with the canvas: %s (in parentheses: the tier the canvas --tout-tier %d / --tout / --tin "
        "gives those operators). Accepting them would build the bit at the defines' tier while the simulation and the assurance "
        "contract use the canvas tier, so the export is refused. Change --tout-tier / --tout / --tin so the canvas has that tier, "
        "or drop these macros from the defines (the exporter writes the canvas tier into build_stage2.tcl itself). "
        "Nothing was written." % (what, int(tout_tier or 8))))


#   ---- 全 SoC 协同验证台合并:一次编译,各功能共用 ----
#   为什么有这段:每个功能(softmax / mvm / pool …)各有一个 tb_soc_<功能>,而它们例化的是同一颗 SoC。
#     每个功能各编一遍的话,run_sim.sh 要把整颗 SoC 用 Verilator 重编多次:transformer 的导出工程 7 个功能 ≈ 7 次、每次 2 ~ 3 分钟、
#     每个 build 目录 200 MB 以上(`run_sim.sh all` 实测 17 分钟、1.6 GB),而每个功能真正跑仿真只要几秒到几十秒。
#     这些台是从同一个台分出来的:`include "qspi_test.vh"` 之前是公共的 SoC 外壳,之后是各功能自己的
#     「造输入 + 算 golden + 比对」一段,由各自的 plusarg(+SOFTMAX / +MVM …)在运行时决定跑不跑。
#     所以导出时把外壳相同的台合成一个 tb_soc_all:外壳取第一个功能的,其余功能的那一段各放进一个具名块
#     (`if (1) begin : g_<功能> … end`,各段里同名的辅助函数互不相干)。编一次,换功能只换固件和 plusarg。
#   只合「证明得了相同」的:外壳去掉注释、空白、模块名和那几行 dbg3 期望值之后逐字相同,而且台目录里别的源文件逐字节相同。
#     有一个不同就不合,那个功能照旧用它自己的台。各 tb_soc_<功能> 目录照样导出:`SEPARATE_TB=1 bash run_sim.sh <功能>` 用分开的台。
_TB_TAIL_MARK = '`include "qspi_test.vh"'
#   各功能仿真本身的墙钟秒数(不含编译),用来决定「不带参数时跑哪个」:挑最短的。
#   在导出工程上实测(WSL,Verilator 5.038;transformer 那几个是 Tout 16 / DRAM 256,见 docs/改进清单-2026-12-01.md 第 11 节)。
#   没量过的功能排在后面(当 999 秒)。
_SIM_SECONDS = {"mvm": 5, "convres": 6, "pool": 6, "layernorm": 7, "conv": 7, "elementwise": 7, "chpool": 8, "softmax": 8, "mvmtrp": 14, "filter": 17,
                "mx": 60}


def _strip_v_comments(text):
    """去掉 Verilog 的 // 和 /* */ 注释(字符串里的不动)。只用来比较两个台的外壳,不用来生成文件。"""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            out.append(text[i:j + 1]); i = j + 1
        elif text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
        else:
            out.append(c); i += 1
    return "".join(out)


def _split_soc_tb(path, tb):
    """把 tb_soc_<功能>.v 分成 (外壳, 功能段, 台模块之后的其余模块)。分不出来(结构和预期不同)返回 None。
    第三项:有的台在自己的 endmodule 后面还带一个小模块(elem 的台带 tb_dbg_dummy,给调试探针当替身),原样留着。"""
    with open(path, encoding="utf-8") as f:
        text = f.read()
    k = text.find(_TB_TAIL_MARK)
    if k < 0 or text.find(_TB_TAIL_MARK, k + 1) >= 0:
        return None                       # 没有这一行,或者不止一处:不认识的结构,不合
    k = text.find("\n", k)
    if k < 0:
        return None
    head, rest = text[:k + 1], text[k + 1:]
    if not re.search(r"\bmodule\s+%s\b" % re.escape(tb), head) or re.search(r"(?m)^\s*endmodule\b", head):
        return None                       # 台模块必须是文件里的第一个模块
    m = re.search(r"(?m)^\s*endmodule\b", rest)
    if not m:
        return None
    return head, rest[:m.start()], rest[m.end():]


def _v_modules(text):
    """{模块名: 去掉注释和空白之后的模块文本},给「台后面带的小模块」判重用。"""
    t = _strip_v_comments(text)
    return {m.group(1): re.sub(r"\s+", "", m.group(0)) for m in re.finditer(r"\bmodule\s+([A-Za-z_]\w*)\b.*?\bendmodule\b", t, re.S)}


def _soc_tb_shell_key(head, tb):
    """外壳的比较键:去注释、去空白、模块名归一、去掉 dbg3 的期望值行(那几行只在调试探针里用,各台写的期望值不同)。"""
    t = _strip_v_comments(head)
    t = re.sub(r"\b%s\b" % re.escape(tb), "TB", t)
    lines = [re.sub(r"\s+", "", ln) for ln in t.splitlines()]
    return "\n".join(ln for ln in lines if ln and not ln.startswith("dbg3_dump_one("))


_TB_VERDICT_WORDS = re.compile(r"\$finish|\$fatal|\$stop|\$error|PASS|FAIL|MISMATCH|mismatch|largeerror|smallerror|全对")
_TB_DECL_NAME = re.compile(
    r"^(?:`define(?P<m>[A-Za-z_]\w*)"
    r"|(?:wire|reg|integer|real|bit|logic|int|localparam|parameter|genvar)(?:signed)?(?:\[[^\]]*\])*(?P<v>[A-Za-z_]\w*)"
    r"|(?:task|function)(?:automatic)?(?:\[[^\]]*\])*(?:real|int|integer|bit|logic)?(?P<t>[A-Za-z_]\w*))")


def _soc_tb_can_host(lead, it):
    """功能 it 的那一段能不能挂到 lead 的外壳上(挂上去之后 it 的判据不变)。

    外壳逐字相同(比较键相同、同目录的其余源文件逐字节相同):能。
    外壳不同时,各台之间的差别是各自的调试探针(盯哪个算子的内部信号、打什么调试行)。满足下面三条才合:
      1. 同目录的其余源文件逐字节相同;
      2. 两边各自独有的外壳行里都没有 $finish / $fatal / $stop,也没有判据用词(PASS / FAIL / MISMATCH / error …)——
         也就是差的那些行不参与判通过还是不通过;
      3. 两边独有的行里声明的名字(wire / reg / localparam / task / function / `define),it 的那一段一个都没有用到 ——
         也就是 it 的那一段看不出外壳换了。
    合了之后,it 自己那个台独有的调试探针不在合并台里(要看就 SEPARATE_TB=1 用原台),lead 的探针在 it 运行时也挂着
    (它们盯的是 lead 那个算子的信号,it 运行时那些信号不动)。"""
    if lead[5] != it[5]:
        return False
    if lead[4] == it[4]:
        return True
    import difflib
    a, b = lead[4].splitlines(), it[4].splitlines()
    only_a, only_b = [], []
    for ln in difflib.unified_diff(a, b, lineterm="", n=0):
        if ln.startswith(("---", "+++", "@@")):
            continue
        (only_a if ln[0] == "-" else only_b).append(ln[1:])
    names = set()
    for ln in only_a + only_b:
        if _TB_VERDICT_WORDS.search(ln):
            return False
        m = _TB_DECL_NAME.match(ln)
        if m:
            names.add(m.group("m") or m.group("v") or m.group("t"))
            #   一行里逗号隔开声明多个名字(reg a=0,b=0;):后面的也算
            if not m.group("m"):
                for x in re.findall(r",([A-Za-z_]\w*)", ln):
                    names.add(x)
    tail = _strip_v_comments(it[3])
    for nm in names:
        if re.search(r"(?<![\w$])`?%s\b" % re.escape(nm), tail):
            return False
    return True


def _merge_soc_tbs(dest, funcs, say=None):
    """把外壳相同(或只差调试探针,见 _soc_tb_can_host)的 tb_soc_<功能> 合成 sim/tb_soc_all/。funcs = FUNCS_BY_OP 那种元组的列表。
    返回 {功能名: 合并后的台名};没合的功能不在里面。少于两个能合就什么都不做。"""
    simroot = os.path.join(dest, "sim")
    trig_of = {fn[0]: fn[3].lstrip("+").strip() for fn in funcs if len(fn) > 3 and fn[3]}   # 功能名 → 触发它的 plusarg
    info = []                 # (功能名, 台名, 外壳, 功能段, 外壳键, 其余源文件的指纹, 台后面带的模块)
    for fn in funcs:
        name, tb = fn[0], fn[1]
        d = os.path.join(simroot, tb)
        p = os.path.join(d, tb + ".v")
        if not os.path.isfile(p):
            continue
        sp = _split_soc_tb(p, tb)
        if sp is None:
            continue
        aux = []
        for f in sorted(os.listdir(d)):
            fp = os.path.join(d, f)
            if os.path.isfile(fp) and f != tb + ".v" and os.path.splitext(f)[1] in (".v", ".sv", ".vh", ".svh", ".cpp", ".h"):
                with open(fp, "rb") as fh:
                    aux.append((f, fh.read()))
        info.append((name, tb, sp[0], sp[1], _soc_tb_shell_key(sp[0], tb), tuple(aux), sp[2]))
    #   分组:从还没分的里取第一个当「主」,其余的能挂到它的外壳上就归进这一组(判据见 _soc_tb_can_host)。
    #   台后面带的小模块(第 7 项,如 tb_dbg_dummy):它是给那个台**自己的外壳**用的(调试探针的替身)。合并台用的是主的外壳,
    #     所以别的成员的小模块只有在它那一段自己用到时才要带上,这时同名的必须逐字相同(去注释和空白之后),不然不进同一组。
    big, rest = [], list(info)
    while rest:
        lead, rest = rest[0], rest[1:]
        g, left, mods = [lead], [], dict(_v_modules(lead[6]))
        for it in rest:
            tail = _strip_v_comments(it[3])
            im = {k: v for k, v in _v_modules(it[6]).items() if re.search(r"\b%s\b" % re.escape(k), tail)}
            if _soc_tb_can_host(lead, it) and all(mods.get(k, v) == v for k, v in im.items()):
                g.append(it); mods.update(im)
            else:
                left.append(it)
        rest = left
        if len(g) >= 2:
            big.append(g)
    if not big:
        return {}
    merged = {}
    for gi, g in enumerate(big):
        mtb = "tb_soc_all" if gi == 0 else "tb_soc_all%d" % (gi + 1)
        lead = g[0]
        mdir = os.path.join(simroot, mtb)
        os.makedirs(mdir, exist_ok=True)
        for f, data in lead[5]:
            with open(os.path.join(mdir, f), "wb") as fh:
                fh.write(data)
        #   $test$plusargs 是**前缀**匹配:+MVMTRP 也让 $test$plusargs("MVM") 为真、+CONVRES 也让 "CONV" 为真。
        #     各台分开时每个台里只有一段,无所谓;合在一起之后,跑 mvmtrp 时 mvm 那一段也会动起来,
        #     往同一片 DRAM 里写自己的输入(表现为 mvmtrp 第一行 16 个 large error)。
        #     所以合并台里把「是别的触发词前缀」的那几个改成精确匹配:("MVM") → ("MVM") && !("MVMTRP")。
        trigs = [trig_of[it[0]] for it in g if trig_of.get(it[0])]

        def _ren(text, tb, _mtb=mtb, _trigs=trigs):
            text = re.sub(r"\b%s\b" % re.escape(tb), _mtb, text)
            for t in _trigs:
                longer = [u for u in _trigs if u != t and u.startswith(t)]
                if longer:
                    text = text.replace('$test$plusargs("%s")' % t,
                                        '($test$plusargs("%s")%s)' % (t, "".join(' && !$test$plusargs("%s")' % u for u in longer)))
            return text
        ren = _ren
        parts = [
            "// %s.v —— 由导出器生成(gui/export_project.py 的 _merge_soc_tbs),不要手改。\n" % mtb,
            "//   %d 个功能共用的全 SoC 协同验证台:%s。\n" % (len(g), "、".join(it[0] for it in g)),
            "//   外壳(到 `include \"qspi_test.vh\" 为止)取自 %s.v;其余功能的「造输入 + golden + 比对」一段各在一个具名块里,\n" % lead[1],
            "//   由各自的 plusarg 在运行时决定跑不跑。编一次,换功能只换固件(+IMAGE)和 plusarg。分开的各个台在 sim/tb_soc_<功能>/。\n",
            ren(lead[2], lead[1]),
            "\n// ======== %s(取自 %s.v)========\n" % (lead[0], lead[1]),
            ren(lead[3], lead[1]),
        ]
        for it in g[1:]:
            parts += ["\n// ======== %s(取自 %s.v)========\n" % (it[0], it[1]),
                      "if (1) begin : g_%s\n" % it[0], ren(it[3], it[1]), "\nend\n"]
        parts.append("\nendmodule\n")
        #   各台后面带的小模块:每个名字留一份
        seen = set()
        for it in g:
            for mm in re.finditer(r"\bmodule\s+([A-Za-z_]\w*)\b.*?\bendmodule\b", it[6], re.S):
                if mm.group(1) not in seen and mm.group(1) in _v_modules(it[6]):
                    seen.add(mm.group(1))
                    parts.append("\n// 取自 %s.v\n%s\n" % (it[1], mm.group(0)))
        with open(os.path.join(mdir, mtb + ".v"), "w", encoding="utf-8", newline="\n") as fh:
            fh.write("".join(parts))
        for it in g:
            merged[it[0]] = mtb
        if say:
            say(T(f"[sim] {len(g)} 个功能共用一个全 SoC 台 sim/{mtb}/(编一次):{' '.join(it[0] for it in g)}",
                  f"[sim] {len(g)} functions share one full-SoC testbench sim/{mtb}/ (compiled once): {' '.join(it[0] for it in g)}"))
    return merged


# run_sim.sh 的模板。_write_run_sim 算好各占位(功能清单、档位、帮助行……)后用 str.format 填;
# 模板里 shell 自己的花括号写成 {{ }}。
_RUN_SIM_SH = """#!/bin/bash
#-----------------------------------------------------------------
# 导出工程一键协同验证(编裸机驱动→hex + 编 RTL + 跑 golden 比对)。
# 复刻原工程 build_run_<op>.sh 流程,但用导出版的分类目录路径。
#
#   bash run_sim.sh                默认跑 {first_func}(本工程里最快出结论的一个)
#   bash run_sim.sh <func>         指定功能,见下方支持列表
#   bash run_sim.sh all            把本工程所有功能挨个跑完,末尾给一张表
#                                    (**每个功能限时 ALL_TIMEOUT 秒,默认 1800** —— 挂住的记 TIMEOUT
#                                     继续往下跑,不把整轮拖死)
#   bash run_sim.sh --help         本工程有哪些功能、各自大约多久
#   MAX_CYCLES=N bash run_sim.sh <func>   VERBOSE=1 … 把完整输出印在屏幕上(默认只印进度和结论,其余进日志)
#
# 编译几次:全 SoC 的功能共 {n_soc_funcs} 个,要用 Verilator 把整颗 SoC 编 {n_soc_builds} 次(每次约 {build_min} 分钟,28 核机器上实测;
#   核少更久)。外壳相同的台在导出时合成了一个(sim/tb_soc_all*/),同一个台名下的功能只编一次,换功能只换固件和 plusarg。
#   编完只留可执行文件(build 目录约 5 MB;KEEP_BUILD=1 留下全部中间文件,约 230 MB)。
#   RTL 或台改过之后会自动重编(按文件时间)。SEPARATE_TB=1 bash run_sim.sh <func> 用合并前的原台(sim/tb_soc_<func>/)。
#
# 支持的功能(仅本次导出的算子,都经双 crossbar 实测 PASS、0 大误差):
{supp_lines}
#
# 怎么看结论(不说没人猜得到):
#   · tb 判**通过**时印的是 `result small error` —— "small error" 就是**通过**
#     (逐元素误差在 1% 相对【且】0.01 绝对以内);判**不通过**印 `result mismatch`。
#   · **通过的那一轮也会把每个元素都打一行 `small error!`** ⇒ 满屏 "error" 是正常输出,
#     不是出错。真正要看的只有末尾那一行,以及本脚本自己印的 PASS/FAIL 块。
#   · tb 不符时走的是 `$display(...); $finish` ⇒ **Verilator 自己的退出码仍是 0**。
#     所以本脚本**不看 tb 的退出码**,而是解析它的判据行,再用自己的退出码如实反映
#     (PASS=0 / FAIL=1 / 判据行都没找到=2 —— 「没找到」算失败,不算通过)。
#-----------------------------------------------------------------
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/sim/verdict.sh"      # L(按语言出提示)、aivado_run_logged(输出进日志)、aivado_verdict(判据)
OP="${{1:-{first_func}}}"

ALL_FUNCS="{all_func_space}"

#   --help:本工程有哪些功能、各自大约多久(之前 `--help` 得到的是「未知功能: --help」)。
if [ "$OP" = "--help" ] || [ "$OP" = "-h" ] || [ "$OP" = "help" ]; then
  L "用法: bash run_sim.sh [功能 | all]        不带参数 = {first_func}(本工程里最快出结论的一个)" \\
    "usage: bash run_sim.sh [function | all]    no argument = {first_func} (the fastest one to a verdict in this project)"
  L "本工程的功能(时间是 28 核机器上实测的量级,核少更久):" "functions in this project (times measured on a 28-core machine; fewer cores take longer):"
{help_lines}
  L "  all            全部挨个跑,末尾一张表:{all_eta_zh}" "  all            every function in turn, with a summary table: {all_eta_en}"
  L "环境变量: VERBOSE=1 把编译和仿真的完整输出印在屏幕上(默认只印进度和结论,完整输出在日志里);" \\
    "environment: VERBOSE=1 prints the full build and simulation output (default: progress and verdict only, the rest goes to the logs);"
  L "          KEEP_BUILD=1 留下 Verilator 的中间文件;SEPARATE_TB=1 用合并前的原台;MAX_CYCLES=N;DRAM_DW=64/128/256;ALL_TIMEOUT=秒。" \\
    "             KEEP_BUILD=1 keeps Verilator's intermediate files; SEPARATE_TB=1 uses the original per-function testbench; MAX_CYCLES=N; DRAM_DW=64/128/256; ALL_TIMEOUT=seconds."
  L "结论: 退出码 0 = PASS,1 = FAIL,2 = 判不了(日志里没有判据行,不当成通过),3 = 不适用(这个台验不了本工程的配置,没编没跑,脚本会说原因)。" "verdict: exit code 0 = PASS, 1 = FAIL, 2 = no verdict line in the log (not counted as a pass), 3 = not applicable (the testbench cannot exercise this project's configuration; nothing is built or run and the script says why)."
  exit 0
fi

#   `all`:挨个跑完,末尾给一张表。放在 case 之前,免得掉进「未知功能」。
if [ "$OP" = "all" ]; then
  L "== 跑本工程全部功能:$ALL_FUNCS ==" "== running every function of this project: $ALL_FUNCS =="
  L "   预计:{all_eta_zh}" "   expected: {all_eta_en}"
  #   每个功能单独限时:一个挂住的不该把整轮拖死(实测 transformer 导出树的 mvmtrp
  #     会挂在 pc 不动,而 tb 的 MAX_CYCLES 默认 2e9 = 等于永远)。超时记一笔继续跑。
  #     想放宽/收紧:ALL_TIMEOUT=<秒> bash run_sim.sh all(默认 1800 秒/功能,含首次编译)
  : "${{ALL_TIMEOUT:=1800}}"
  rows=""; rc_all=0; n_na=0; t_all=$(date +%s)
  for f in $ALL_FUNCS; do
    t0=$(date +%s)
    #   用 `|| frc=$?` 而不是 `timeout ... ; frc=$?`:脚本开头有 set -e,后者在任何一个算子
    #     非 0 退出(FAIL / TIMEOUT / NOJUDGE)时整轮当场退出,汇总表印不出来。`|| frc=$?` 不触发 set -e。
    frc=0; timeout "$ALL_TIMEOUT" bash "$0" "$f" || frc=$?
    case "$frc" in
      0)   r=PASS ;;
      124) r=TIMEOUT; rc_all=1 ;;     # timeout(1) 超时就是 124
      2)   r="NOJUDGE"; rc_all=1 ;;   # 日志里一条判据行都没有
      3)   r="N/A"; n_na=$((n_na+1)) ;;   # 不适用:这个台验不了本工程的配置(导出时判定,没编没跑;那个脚本自己印了原因)
      *)   r=FAIL; rc_all=1 ;;
    esac
    rows="$rows$(printf '  %-14s %-8s %5ds' "$f" "$r" "$(( $(date +%s) - t0 ))")\\n"
  done
  echo ""
  L "=================== 全部功能汇总 ===================" "=================== summary of all functions ==================="
  printf "$rows"
  L "  合计 $(( $(date +%s) - t_all )) 秒;各功能的完整输出在 sim/<台>/build_vl*/run_<功能>.log" \\
    "  total $(( $(date +%s) - t_all )) s; the full output of each function is in sim/<testbench>/build_vl*/run_<function>.log"
  echo "=================================================="
  if [ "$rc_all" = "0" ] && [ "$n_na" != "0" ]; then
    L "没有 FAIL,但有 $n_na 个功能是 N/A(不适用:那个台验不了本工程的配置,没编没跑,原因在上面它自己的输出里)—— 这几项没有位级证据。本脚本退出码 3。" \\
      "no FAIL, but $n_na function(s) are N/A (not applicable: that testbench cannot exercise this project's configuration; nothing was built or run, the reason is in its own output above) -- no bit-level evidence for those. This script exits with 3."
    exit 3
  elif [ "$rc_all" = "0" ]; then
    L "全部 PASS(判据=各 tb 自己生成 golden 并逐元素比对)。" "all PASS (criterion: each testbench generates its own golden and compares element by element)."
  else
    L "★有功能没过。PASS=通过 / FAIL=tb 判不符 / NOJUDGE=日志里没有判据行 /" "★some functions did not pass. PASS / FAIL = the testbench reported a mismatch / NOJUDGE = no verdict line in the log /"
    L "  TIMEOUT=超过 ${{ALL_TIMEOUT}}s 还没结束(tb 的 MAX_CYCLES 默认 2e9,挂住就是这个样子;" "  TIMEOUT = not finished after ${{ALL_TIMEOUT}}s (the testbench's MAX_CYCLES defaults to 2e9, so a hang looks like this;"
    L "  想放宽:ALL_TIMEOUT=<秒> bash run_sim.sh all)。本脚本退出码 1。" "  to allow more: ALL_TIMEOUT=<seconds> bash run_sim.sh all). This script exits with 1."
  fi
  exit $rc_all
fi

# 功能 → (tb, 裸机驱动, 触发宏, driver 额外宏, tb 额外编译宏)。仅含本次导出算子的功能。
EXTRA_DEF=""
TBDEF=""        # 编 tb 的额外 +define+(混合档 conv=16 时为 +define+CONV_OP_T16)
TBM=""          # 这个功能所在的合并台(外壳相同的功能共用一个,只编一次);空 = 没合,用它自己的台
TBDEFM=""       # 合并台的额外 +define+(名下各功能的并集)
case "$OP" in
{case_lines}
  *) L "未知功能: $OP(本工程支持 {all_func_names};all = 全部;--help 看各自大约多久)" \\
       "unknown function: $OP (this project has {all_func_names}; all = every one; --help shows how long each takes)"; exit 1 ;;
esac
if [ -n "$TBM" ] && [ "${{SEPARATE_TB:-0}}" != "1" ]; then TB="$TBM"; TBDEF="$TBDEFM"; fi
L "== 导出工程协同验证:功能=$OP  tb=$TB  TBDEF=$TBDEF ==" "== co-simulation of the exported project: function=$OP  tb=$TB  TBDEF=$TBDEF =="
# build 目录按 tb 编译宏区分:混合档 conv(带 CONV_OP_T16)与默认档不能复用同一 build_vl,
# 否则换功能跑时拿到上次的陈旧二进制(宏不同结果就错)。无 TBDEF 时仍用 build_vl(向后兼容)。
BVL="build_vl"; [ -n "$TBDEF" ] && BVL="build_vl_$(echo "$TBDEF" | tr -cd 'A-Za-z0-9_')"

# DRAM 数据位宽四档可配:DRAM_DW=64/128/256 bash run_sim.sh <func> 选宽档(默认 32)。
#   不管 DRAM_DW 多少,加速器都走独立宽路(u_dma_wide)+ axi_arb_wide 2→1 → DRAM
#     (没有 u_dma_downsizer)。故 +define+DRAM_WIDE 【恒开】(它关的是引用
#     u_dma_downsizer 的探针;全 SoC 类 tb 默认 32 档没它会编译报错)。
#   每个 DRAM_DW 档独立 build 目录,避免陈旧二进制。
# Tout=32 硬约束(ARLEN 256-beat):对外 512bit 时 DRAM_DW=32 的两级 4× 降宽会让 AXI burst
#   beat 数(512)超 AXI4 ARLEN 8bit 上限(256)→ 死锁。本工程 TOUT_TIER={tout_tier},
#   档=32 时若未显式给 DRAM_DW,则自动用 128(消掉 128→32 降宽级)。手动 DRAM_DW 仍优先。
#   pool 私有档=32(POOL_T32→pool M_AXI 256bit)同样要 DRAM_DW>=128,故 NEED_WIDE 也含 pool。
#   含 matrix 算子也要:layernorm / mvm / mvmtrp 发 128 拍读突发,128→32 折成 512 拍,超 256 上限。
# GUI 选的 DRAM_DW(DramNode)= 本工程默认档,未在命令行显式覆盖时用它(修复:GUI 选 64/128/256 真生效)。
#   命令行 DRAM_DW=N bash run_sim.sh 仍优先(手调覆盖 GUI 默认)。RTL 已全参数化,>32 自动走方案②宽路。
[ -z "$DRAM_DW" ] && DRAM_DW={dram_dw}
if [ "{need_wide}" = "1" ] && [ "$DRAM_DW" = "32" ]; then
  DRAM_DW=128
  L "== [Tout=32 / pool=32 / 含 matrix] DRAM_DW=32 不满足 → 自动提到 128(ARLEN 256-beat 约束,见脚本里的注释)==" \\
    "== [Tout=32 / pool=32 / matrix present] DRAM_DW=32 is not allowed -> raised to 128 (the 256-beat ARLEN limit, see the comment in this script) =="
fi
# DRAM_WIDE 恒开(统一宽路,见上)。DRAM_DW=32 不必传 +define+DRAM_DW(RTL 默认即 32)。
DRAM_DEF="+define+DRAM_WIDE"
if [ -n "$DRAM_DW" ] && [ "$DRAM_DW" != "32" ]; then
  DRAM_DEF="+define+DRAM_DW=$DRAM_DW +define+DRAM_WIDE"
  BVL="${{BVL}}_dw${{DRAM_DW}}"
elif [ -n "$DRAM_DW" ]; then
  DRAM_DEF="+define+DRAM_DW=$DRAM_DW +define+DRAM_WIDE"
fi

. "$HERE/sim/verilator_env.sh" || exit 1     # 定位 Verilator(>=5.0):不在 PATH 也能找到

BM="$HERE/mcu_sw/sdk/baremetal"
. "$BM/riscv_env.sh" || exit 1               # 定位裸机 RISC-V 工具链(两套三元组都认)
CC="${{RV}}gcc"
MKHEX="$HERE/mcu_sw/scripts/make_hex.py"
SIMDIR="$HERE/sim/$TB"
[ -d "$SIMDIR" ] || {{ L "找不到 sim/$TB" "sim/$TB not found"; exit 1; }}

# 1) 编裸机驱动 → ELF → hex
OUT="$BM/build"; mkdir -p "$OUT"
# 用功能名 $OP 区分 ELF/HEX(plain conv 与 convres 共用 driver 但编译宏不同,不能同名)
ELF="$OUT/${{OP}}.elf"; HEX="$OUT/${{OP}}.hex"
L "== [1/3] 编裸机驱动 examples/$DRV.c  $EXTRA_DEF ==" "== [1/3] compiling the bare-metal driver examples/$DRV.c  $EXTRA_DEF =="
if ! aivado_run_logged "$OUT/${{OP}}.cc.log" $CC -march=rv32ima_zicsr -mabi=ilp32 -mcmodel=medany -O2 -ffreestanding -nostdlib \\
    $EXTRA_DEF -Wall -T "$BM/link.ld" \\
    "$BM/crt0.S" "$BM/examples/$DRV.c" -o "$ELF" -lgcc; then
  L "   ★驱动没编过,编译器的输出:" "   ★the driver did not compile; compiler output:"; tail -20 "$OUT/${{OP}}.cc.log"; exit 1
fi
python3 "$MKHEX" "$ELF" "$HEX" 0x80000000 >/dev/null
echo "   hex: $HEX"

# 2) 编 RTL(没编过,或者编过之后 RTL / 台改过)
#   比文件时间:rtl/ 或这个台目录里有比可执行文件新的源文件,就重编(只看可执行文件在不在的话,
#     改了 RTL 再跑用的还是旧的二进制,输出里一个字都不提)。
if [ -x "$SIMDIR/$BVL/$TB" ]; then
  _newer="$(find "$HERE/rtl" "$SIMDIR" -path "$SIMDIR/build_vl*" -prune -o -type f \\( -name '*.v' -o -name '*.sv' -o -name '*.vh' -o -name '*.cpp' \\) -newer "$SIMDIR/$BVL/$TB" -print 2>/dev/null | head -1)"
  if [ -n "$_newer" ]; then
    L "== [2/3] 源文件比上次编出来的新(如 ${{_newer#$HERE/}}),重编 ==" "== [2/3] a source file is newer than the last build (e.g. ${{_newer#$HERE/}}); rebuilding =="
    rm -rf "$SIMDIR/$BVL"
  fi
fi
if [ ! -x "$SIMDIR/$BVL/$TB" ]; then
  BLOG="$SIMDIR/$BVL.build.log"
  L "== [2/3] Verilator 编译整颗 SoC:这个台第一次用,约 {build_min} 分钟(28 核机器上实测,核少更久)。完整输出:$BLOG ==" \\
    "== [2/3] Verilator builds the whole SoC: first use of this testbench, about {build_min} min (measured on 28 cores; fewer cores take longer). Full output: $BLOG =="
  RTL="$(find "$HERE/rtl" -name '*.v' -o -name '*.sv')"
  #   跳过 build_vl*:Verilator 生成的 .cpp 就在那里,不跳过的话 `find *.cpp` 会把上一个
  #     build 目录(另一档 DRAM_DW)的生成代码也当源码喂进来 → 新 build 目录里的二进制其实还是上一档
  #     (先编 dw128 再 DRAM_DW=64 编,DRAM 模型会打印 DATA_WIDTH=128)。
  TBSRC="$(find "$SIMDIR" -path "$SIMDIR/build_vl*" -prune -o \\( -name '*.v' -o -name '*.sv' \\) -print)"
  CPP="$(find "$SIMDIR" -path "$SIMDIR/build_vl*" -prune -o -name '*.cpp' -print)"
  # 自动收齐所有含被 `include 的头文件的目录做 -I:算子 defines 是 *.vh(如 op_convint8/core 的
  # CONV_defines.vh),CPU 的 defines 是 *_defs.v(biriscv_defs.v 等)。两类都收,任何算子/
  # CPU 组合都能解析 —— 不硬编码单个算子路径(漏一个,如 op_convint8/core,SoC 就编不过)。
  VHINC="$(find "$HERE/rtl" \\( -name '*.vh' -o -name '*_defs.v' -o -name '*_defines.v' \\) \\
            -exec dirname {{}} \\; | sort -u | sed 's/^/-I/' | tr '\\n' ' ')"
  INCS="-I$SIMDIR $VHINC"
  _tb0=$(date +%s)
  _brc=0
  ( cd "$SIMDIR" && aivado_run_logged "$BLOG" "$VERILATOR" --binary --timing -j 0 +define+SIM_SELFTEST {disable_defs} $TBDEF $DRAM_DEF \\
      -Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE --unroll-count 512 \\
      --top-module "$TB" $INCS --Mdir "$BVL" -o "$TB" $TBSRC $RTL $CPP ) || _brc=$?
  if [ "$_brc" != "0" ] || [ ! -x "$SIMDIR/$BVL/$TB" ]; then
    L "   ★编译没过(退出码 $_brc)。Verilator / 编译器报的错(完整输出在 $BLOG):" "   ★the build failed (exit code $_brc). Errors reported by Verilator / the compiler (full output in $BLOG):"
    grep -aE '^%Error|error:' "$BLOG" | head -20 | cut -c1-240
    [ -n "$(grep -aE '^%Error|error:' "$BLOG" | head -1)" ] || tail -15 "$BLOG"
    exit 1
  fi
  L "   编好了,用时 $(( $(date +%s) - _tb0 )) 秒。" "   built in $(( $(date +%s) - _tb0 )) s."
  aivado_warn_line "$BLOG"
  #   编完只留可执行文件和日志:中间文件(预编译头、目标文件、生成的 C++)一个 build 目录约 230 MB,而本脚本从不增量编。
  #   KEEP_BUILD=1 留着(要看 Verilator 生成的代码时用)。
  if [ "${{KEEP_BUILD:-0}}" != "1" ]; then
    find "$SIMDIR/$BVL" -maxdepth 1 -type f ! -name "$TB" ! -name '*.log' -delete
  fi
else
  L "== [2/3] RTL 已编(复用 $BVL/$TB)==" "== [2/3] RTL already built (reusing $BVL/$TB) =="
fi

# 3) 跑协同验证:tb 生成输入+golden+比对,裸机驱动当 IMAGE 启动配加速器
: > "$OUT/.in.txt"
#   elem 的 64K 查表按**进程 cwd** 找($readmemh),而下面是 `cd "$SIMDIR"` 之后跑 ——
#     所以先放到 $SIMDIR 里。没有的话 `elem_silu_shim` 那张表在仿真里是全 X,
#     唯一线索是一条被淹掉的 `%Warning: silu_lut.hex:0: $readmem file not found`。
for _lut in silu_lut.hex gelu_lut.hex; do
  #   (f-string 里 shell 的花括号组要双写,否则被当成替换字段 —— 这个坑今天第二次了)
  [ -f "$SIMDIR/$_lut" ] || {{ [ -f "$HERE/data/$_lut" ] && cp "$HERE/data/$_lut" "$SIMDIR/"; }}
done
ARGS="+IMAGE=$HEX +INPUT=$OUT/.in.txt $TRIG +MAX_CYCLES=${{MAX_CYCLES:-2000000000}}"
LOG="$SIMDIR/$BVL/run_$OP.log"
L "== [3/3] 跑仿真,对 golden(几秒到一两分钟;完整输出:$LOG;VERBOSE=1 印在屏幕上)==" \\
  "== [3/3] running the simulation against the golden (seconds to a minute or two; full output: $LOG; VERBOSE=1 prints it) =="
cd "$SIMDIR"
#   不 exec 被测程序:tb 判不符时也是 `$finish`(退出码 0),exec 掉之后「失败」和「通过」对调用方长得一模一样。
#     输出进日志(VERBOSE=1 时同时印出来)+ 解析判据行 + 用本脚本的退出码如实反映。
_ts0=$(date +%s)
tb_rc=0
aivado_run_logged "$LOG" stdbuf -o0 ./$BVL/$TB $ARGS || tb_rc=$?
L "   仿真结束,用时 $(( $(date +%s) - _ts0 )) 秒,输出 $(wc -l < "$LOG") 行。" "   simulation finished in $(( $(date +%s) - _ts0 )) s, $(wc -l < "$LOG") lines of output."

#   判据与退出码走**共用的那一份**(sim/verdict.sh):三个 run_*.sh 都 source 它,
#   别各留一份会漂移的拷贝(同 §9.29「别在旁边另立一张映射表」)。
set +e; aivado_verdict "$OP" "$LOG" "$tb_rc" "$TB"; vrc=$?; set -e
exit $vrc
"""


def _copy_elem_luts(dest, keys):
    """elem 的 64K 查表(silu_lut.hex / gelu_lut.hex)拷进 dest/data/,run_sim.sh 再拷到仿真目录。"""
    #   elem 的 64K 查表要带上。`elem_silu_shim.v` 用
    #     `$readmemh("silu_lut.hex"/"gelu_lut.hex", lut)`(按 `ifdef ELEM_GELU` 二选一)初始化,
    #     而这两个文件**只存在于 fpga/zcu102_psddr/**(综合时 Vivado 从工程目录取)。
    #     导出树里没有 → 每次仿真都吐 `%Warning: silu_lut.hex:0: $readmem file not found`,
    #     而那张表在仿真里是**全 X**。`$readmemh` 按**进程 cwd** 找文件,run_sim.sh 是
    #     `cd "$SIMDIR"` 之后跑的,所以放进 `sim/<tb>/` 才有效(脚本里会拷)。
    #   ☆目前没造成失败(全仓库没有 tb 提到 silu),属于「靠恰好没人碰活着」——
    #     但导出工程是给用户接着往下做的产物,不该留这种静默 X。
    if "elem" in keys:
        _ld = os.path.join(dest, "data")
        os.makedirs(_ld, exist_ok=True)
        for _lut in ("silu_lut.hex", "gelu_lut.hex"):
            _src = os.path.join(ROOT, "fpga", "zcu102_psddr", _lut)
            if os.path.exists(_src):
                shutil.copy2(_src, os.path.join(_ld, _lut))


def _write_run_sim(dest, keys, gen_module, op_opts=None, tout_tier=8, eff_tout=None, eff_tin=None, dram_dw=32, periph_cut=None, defines=None):
    op_opts = op_opts or {}
    eff_tout = eff_tout or {}    # {op_key:int} 每算子有效 Tout(空=全继承全局档)
    eff_tin  = eff_tin or {}     # {op_key:int} 每算子有效 base_Tin(仅 conv/convint8)
    # ConvInt8 节点勾了 ResAdd:把导出的自包含 tb_convint8.v 的 RES_MODE 打开
    #   (自包含 tb 的 ResAdd 是编译期 localparam,不是 plusarg,故直接改导出的那份)。
    if op_opts.get("convint8", {}).get("res"):
        tb_v = os.path.join(dest, "sim", "tb_convint8", "tb_convint8.v")
        if os.path.exists(tb_v):
            with open(tb_v, encoding="utf-8") as f: t = f.read()
            t = re.sub(r"localparam RES_MODE = \d+;", "localparam RES_MODE = 1;", t)
            with open(tb_v, "w", encoding="utf-8") as f: f.write(t)
    # 每个算子 key → 它能验证的功能列表(func, tb, driver, 触发宏, 额外编译宏)。
    # 只为导出时实际选中的算子生成 case —— 没选的算子(如只导 conv,matrix 则无 elem)不列其功能。
    # 每条 func = (功能名, tb, driver, 触发宏, driver 额外编译宏, tb 额外编译宏)。
    #   第 6 项 tb_def:该功能编译 tb 时额外 +define+(默认空)。用于 per-op 混合档:
    #   conv 配 Tout=16 而全局档=8(总线 128)时,conv 的 tb 要按 16 算 golden/打包 →
    #   tb 加 +define+CONV_OP_T16、driver 加 -DTOUT=16,触发宏用 +CONV(plain 触发)。
    # per-op 混合档:某算子核被生成器单独例化为 TOUT=16、而全局档=8(总线 128)时,
    #   该算子的 tb 要按 16 算 golden/打包 → tb 加 +define+<OP>_OP_T16、driver 加 -DTOUT=16。
    #   每算子一个 tb 宏(CONV_OP_T16/ELEM_OP_T16/MATRIX_OP_T16),互不干扰。
    def _mixed16(opk):
        return int(eff_tout.get(opk, tout_tier)) == 16 and int(tout_tier) == 8
    # 算子有效 Tout(per-op 覆盖优先,否则随全局档)。driver 的 -DTOUT 必须按【有效 Tout】走,
    # 不能只看混合档:纯全局16(tout_tier=16)时 tb 已加 +TOUT_T16 按 16 排布,driver 也必须 -DTOUT=16,
    # 否则 driver 按默认 8 算 stride/分组 → tb16/driver8 不匹配,全局16 自测假错。
    def _eff(opk): return int(eff_tout.get(opk, tout_tier))
    OP_T16_MACRO = {"conv": "CONV_OP_T16", "elem": "ELEM_OP_T16", "matrix": "MATRIX_OP_T16"}
    # tb 宏:仅混合档需 per-op <OP>_OP_T16(纯全局16 走全局 TOUT_T16,不在此加)。
    def _tbdef(opk): return OP_T16_MACRO.get(opk, "") if _mixed16(opk) else ""
    # driver -DTOUT:有效 Tout != 8 就加(覆盖混合档16 + 纯全局16/32)。
    #   Tout=32 额外加 -DTIN=32:base_Tin 系算子(conv/convres/convint8/filter)的 driver 用
    #     TIN 宏算权重 stride/分组,Tout32 必须 base_Tin=32(见 §3.6/§3.3)。对不读 TIN 的
    #     driver(matrix/pool)无害(driver 里 #ifndef TIN 守卫,没用到就是空定义)。
    def _drv_tout(opk):
        t = _eff(opk)
        if t == 16:
            return "-DTOUT=16"
        if t == 32:
            return "-DTOUT=32 -DTIN=32"
        return ""
    cv_tbdef, cv_drv = _tbdef("conv"), _drv_tout("conv")
    el_tbdef, el_drv = _tbdef("elem"), _drv_tout("elem")
    matrix_tbdef, matrix_drv = _tbdef("matrix"), _drv_tout("matrix")
    # pool 的 driver -DTOUT:pool 默认 Tout=16(≠其它算子的 8),所以显式按有效 Tout 传。
    #   pool driver(acc_pool_driver_hs.c)#ifndef TOUT 守卫、CHIN=POOL_TOUT;不读 TIN。
    #   与 RTL 对齐:必须 = POOL_T<N> 宏选的同一 Tout(三方同配:RTL POOL_T* + driver -DTOUT + tb)。
    # 池化方式 max/min/avg → -DPOOL_METHOD(0=min/1=max/2=avg);driver #ifndef POOL_METHOD 默认 1(max)。
    #   三方同配:driver -DPOOL_METHOD=N(配 CSR method)+ tb golden +define+POOL_METHOD=N(POOL_METHOD 跟宏)。
    _POOL_METHOD_CODE = {"min": 0, "max": 1, "avg": 2}
    _pool_method = op_opts.get("pool", {}).get("pool_method")   # 非默认(min/avg)才有
    _pool_method_code = _POOL_METHOD_CODE.get(_pool_method)     # None=默认 max
    def _pool_drv():
        t = _eff("pool")
        s = "-DTOUT=%d" % t   # 8/16/32 都显式传(16 也传,无害)
        if _pool_method_code is not None:
            s += " -DPOOL_METHOD=%d" % _pool_method_code
        return s
    pl_drv = _pool_drv()
    # tb golden 侧:非默认 method 时给 tb 也传 POOL_METHOD=N(模板会自动加 +define+ 前缀,故这里只给宏体)。
    pl_tbdef = ("POOL_METHOD=%d" % _pool_method_code) if _pool_method_code is not None else ""
    cv_trig  = "+CONV"       # plain conv 触发(tb_soc_conv 的协同块认 "CONV")
    FUNCS_BY_OP = {
        "conv": [
            ("conv",        "tb_soc_conv",        "acc_convres_driver_hs",     cv_trig,    ('-DCONV_RES_MODE=0 ' + cv_drv).strip(), cv_tbdef),
            ("convres",     "tb_soc_convres",     "acc_convres_driver_hs",     "+CONVRES", cv_drv,                                   cv_tbdef),
        ],
        "elem": [
            ("elementwise", "tb_soc_elementwise", "acc_elementwise_driver_hs", "+ELEMENTWISE", el_drv, el_tbdef),
            ("filter",      "tb_soc_filter",      "acc_filter_driver_hs",      "+FILTER",      el_drv, el_tbdef),
        ],
        "matrix": [
            ("softmax",     "tb_soc_softmax",     "acc_softmax_driver_hs",     "+SOFTMAX",     matrix_drv, matrix_tbdef),
            ("chpool",      "tb_soc_chpool",      "acc_chpool_driver_hs",      "+CHPOOL",      matrix_drv, matrix_tbdef),
            ("layernorm",   "tb_soc_layernorm",   "acc_layernorm_driver_hs",   "+LAYERNORM",   matrix_drv, matrix_tbdef),
            ("mvm",         "tb_soc_mvm",         "acc_mvm_driver_hs",         "+MVM",         matrix_drv, matrix_tbdef),
            ("mvmtrp",      "tb_soc_mvmtrp",      "acc_mvmtrp_driver_hs",      "+MVMTRP",      matrix_drv, matrix_tbdef),
        ],
        # POOL(空间池化):SoC 协同 tb_soc_pool + acc_pool_driver_hs,+POOL 触发。
        #   driver 的窗口号取自本工程的 acc_addr_map.h,随实际窗口分配。
        "pool": [
            ("pool",        "tb_soc_pool",        "acc_pool_driver_hs",        "+POOL",        pl_drv, pl_tbdef),
        ],
        # MX:自测固件自己比对(逐位参考模型的期望值在 mx_selftest_data.h 里,导出时生成),印 [MXTEST] … PASS / FAIL;
        #   台用公共的 tb_soc(只有 SoC 外壳、没有任何算子的 golden 段)。SIM 下驱动把「配置错误」那组的轮询上限降到 2 万次。
        #   不能借 tb_soc_mvm:合并台里同一个台的 golden 段会出现两次,跑 mvm 时两段一起动、往同一片 DRAM 写输入,mvm 判不符。
        "mx": [
            ("mx",          "tb_soc",             "acc_mx_selftest",           "",             "-DINVAL_FENCE -DSIM", ""),
        ],
    }
    # 自包含 tb 算子(convint8 + GUI 注册的 verify=selfcontained 自定义算子):
    #   tb 直接当 CSR 主 + backdoor DRAM,不走裸机驱动 + 全 SoC。为每个生成 run_<key>.sh,
    #   run_sim.sh 的 <key> 分支转调它。convint8 复用 tb_convint8;自定义算子用其 tb_name。
    sc_keys = []   # (key, tb_name)
    for k in keys:
        if k == "convint8":
            sc_keys.append(("convint8", "tb_convint8"))
        elif k in CUSTOM_VERIFY and CUSTOM_VERIFY[k]["verify"] == "selfcontained":
            sc_keys.append((k, CUSTOM_VERIFY[k]["tb_name"]))
    for k, tbn in sc_keys:
        # 自包含 tb 也要按导出档位编译(否则永远默认 Tout=8/base_Tin=16,GUI 选的档不生效)。
        #   tb 读全局 `Tout/`base_Tin 宏 → 注入 +define+TOUT_T<eff>/+TIN_T<eff>(默认值不注入=零回归)。
        #   convint8:有效 Tout=eff_tout.get(k,tout_tier);有效 base_Tin=eff_tin.get(k, tout_tier 时 32 否则默认)。
        sc_tout = int(eff_tout.get(k, tout_tier))
        # base_Tin:per-op 覆盖优先;否则 Tout=32 必须 base_Tin=32,其余继承默认(16,不注入)。
        sc_tin  = int(eff_tin.get(k, 32 if sc_tout == 32 else 0))
        sc_defs = []
        if sc_tout in (16, 32):
            sc_defs.append(f"+define+TOUT_T{sc_tout}")
        if sc_tin in (8, 32, 64):     # 16=默认不注入;8/32/64 才注入(与 RTL TIN_T* 宏一致)
            #   64(64×32 阵列,DSE 给 VGG-16 / ResNet-50 选的那一档)以前漏了:台只带 TOUT_T32,base_Tin 落回缺省 16,
            #     Tin < Tout 不是合法阵列,输出全 0(tb 报 1124/1152 错)。TIN_T64 在 CONV_defines.vh 里推出 CI8_TIN_T64。
            sc_defs.append(f"+define+TIN_T{sc_tin}")
        if sc_tout == 32:         # 自包含 tb 接 dram128(DW=`I8_AXI_DAT_WIDTH 自适应),无需 DRAM_DW;
            sc_defs.append("+define+DRAM_WIDE")   # 仅关掉 32-bit 末级探针(保险,无害)
        #   与综合用同一套 reg14 拆分实现(见 _acc_macros 的 SPLIT_POW2_SHIFT)。DSE 导出时
        #     run_sim / build_stage2.tcl 都带它,这个自包含 tb 不带的话 —— 仿真的是除法、烧的是移位。
        if k in ("convint8", "convdw"):
            sc_defs.append("+define+SPLIT_POW2_SHIFT")
        sc_notes, sc_na = [], None
        if k == "convint8":
            #   权重格式跟本工程的宏集走:INT4 那一档(CONV_WT_FMT_SET=16'h0001)硬件按半字节收权重,tb_convint8 按同一个宏
            #     打包(tb 里的 WT_INT4)。不带的话这个台验的是缺省的 INT8 硬件,不是本工程建的那一颗。
            _wfmt = fmt_sets_from_defines([k], defines).get(k, {}).get("WT_FMT_SET")
            if _wfmt:
                sc_defs.append(f"+define+CONV_WT_FMT_SET={_wfmt}")
            #   这个台把权重和激活都接在 conv_shell 的同一个主口上,没有单独的 512 位权重读口:宏集里选了 512 位装载时如实说
            _dn = {d.split("=", 1)[0]: (d.split("=", 1) + [""])[1] for d in (defines or [])}
            if "ACC_CONV_WT_RD512" in _dn or ("ACC_RD512" in _dn and _dn.get("CONV_WT_RD_DW") == "512"):
                sc_notes.append((
                    "卷积权重的 512 位装载口(ACC_CONV_WT_RD512:conv_shell 的 M_AXI_WT_* 经顶层 dmax_* 出去):这个台把权重和激活接在同一个 "
                    "256 位主口上。它的对拍在主仓库 src/operator/ops/conv/tb/run_e2e_src.sh(TB_WT_RD512)和板上",
                    "the 512-bit weight intake (ACC_CONV_WT_RD512: conv_shell's M_AXI_WT_* leaving through the top's dmax_*): this "
                    "testbench feeds weights and activations through the same 256-bit port. It is checked by "
                    "src/operator/ops/conv/tb/run_e2e_src.sh (TB_WT_RD512) in the main repository and on the board"))
            #   权重缩放方式(CONV_WT_SCALE_SET,位 1 TENSOR、位 2 CHANNEL)同样跟宏集走。这个台只跑整层右移(pc_mode = 0 = TENSOR):
            #     宏集把 TENSOR 裁掉了(只编 CHANNEL)时它验不了这颗硬件 —— 不编不跑,脚本说明原因、退出码 3(不是 FAIL,也不是 PASS)
            _wsc = fmt_sets_from_defines([k], defines).get(k, {}).get("WT_SCALE_SET")
            if _wsc:
                sc_defs.append(f"+define+CONV_WT_SCALE_SET={_wsc}")
                try:
                    _tensor = bool(int(_wsc.split("'h", 1)[1], 16) & 0x02)
                except (IndexError, ValueError):
                    _tensor = True          # 认不出的写法:照常编,由 RTL / 台自己报
                if not _tensor:
                    sc_na = (
                        "本工程的卷积只编进了逐通道重量化(CONV_WT_SCALE_SET=%s,没有 TENSOR);tb_convint8 只会整层右移(pc_mode = 0),"
                        "验不了这颗硬件。对拍用主仓库 src/operator/ops/conv/tb/run_e2e_src.sh(tb_convint8_pc,TB_PC_MODE=1)" % _wsc,
                        "this project's convolution is built with per-channel requantization only (CONV_WT_SCALE_SET=%s, no TENSOR); "
                        "tb_convint8 only does the whole-layer shift (pc_mode = 0) and cannot exercise this hardware. Use "
                        "src/operator/ops/conv/tb/run_e2e_src.sh (tb_convint8_pc, TB_PC_MODE=1) in the main repository" % _wsc)
        _write_run_selfcontained(dest, k, OP_DIRS[k]["out"], tbn, " ".join(sc_defs), notes=sc_notes, not_applicable=sc_na)

    funcs = [fn for k in keys for fn in FUNCS_BY_OP.get(k, [])]
    if not funcs and not sc_keys:  # 兜底:理论不会发生(keys 非空且都是已知算子)
        funcs = FUNCS_BY_OP["conv"]
    #   外壳相同的全 SoC 台合成一个(见 _merge_soc_tbs 的头注),编一次、各功能共用。
    merged_tb = _merge_soc_tbs(dest, funcs)
    #   合并台要带上它名下所有功能的 tb 编译宏(都是按算子命名的,互不相干),这样这些功能落在同一个 build 目录里。
    _mdefs = {}
    for fn in funcs:
        if fn[0] in merged_tb and len(fn) > 5 and fn[5]:
            _mdefs.setdefault(merged_tb[fn[0]], [])
            if fn[5] not in _mdefs[merged_tb[fn[0]]]:
                _mdefs[merged_tb[fn[0]]].append(fn[5])
    n_soc_builds = len(set(merged_tb.values())) + sum(1 for fn in funcs if fn[0] not in merged_tb)
    n_soc_funcs, n_sc, build_min = len(funcs), len(sc_keys), "2 ~ 3"
    #   不带参数时跑哪个:最快出结论的那个。自包含的台只编算子核(几十秒),有就用它;
    #   否则按实测的仿真时间从短到长挑(transformer 导出工程 Tout 16 / DRAM 256,见 _SIM_SECONDS)。
    _order = sorted((fn[0] for fn in funcs), key=lambda n: (_SIM_SECONDS.get(n, 999), n))
    first_func = (sc_keys[0][0] if sc_keys else (_order[0] if _order else "conv"))
    extra_names = [k for k, _ in sc_keys]
    all_func_names = "/".join([fn[0] for fn in funcs] + extra_names)
    #   `run_sim.sh all` 要按空格分隔遍历(上面那个是给报错信息用的斜杠版)
    all_func_space = " ".join([fn[0] for fn in funcs] + extra_names)
    # 生成 case 分支(每个选中功能一行)。TBDEF=该功能编 tb 的额外 +define+(混合档 conv 用)。
    def _case_line(fn):
        s = f'  {fn[0]})'.ljust(15) + f'TB={fn[1]}; DRV={fn[2]}; TRIG={fn[3]} ;'
        if fn[4]:
            s += f' EXTRA_DEF="{fn[4]}" ;'
        # fn[5] = tb 额外编译宏(如 CONV_OP_T16)
        if len(fn) > 5 and fn[5]:
            s += f' TBDEF="+define+{fn[5]}" ;'
        # 合并台(TBM)和它的编译宏(TBDEFM = 名下所有功能的宏的并集);SEPARATE_TB=1 时不用
        if fn[0] in merged_tb:
            s += f' TBM={merged_tb[fn[0]]} ;'
            _d = " ".join("+define+" + x for x in _mdefs.get(merged_tb[fn[0]], []))
            if _d:
                s += f' TBDEFM="{_d}" ;'
        return s + ';'
    case_lines = "\n".join(_case_line(fn) for fn in funcs)
    # 自包含算子分支:转调各自的 runner
    for k, _ in sc_keys:
        cv = f'  {k})'.ljust(15) + f'exec bash "$HERE/run_{k}.sh" ;;'
        case_lines = (case_lines + "\n" + cv) if case_lines else cv
    disable_macros = _acc_macros(keys, op_opts, tout_tier, eff_tout, eff_tin, periph_cut)
    #   把 DSE 里**加速器/SoC 侧**的宏也带上,让"仿的"和"烧的"是同一套配置。
    #     见 _sim_defines 的头注 —— 最硬的那条是 CI8_NARROW_ACC 决定加速器 AXI 宽度,
    #     不传它 = 仿真 512bit / bit 256bit。板级时钟与波特率按理由排除。
    _sd = _sim_defines(defines)
    if _sd:
        disable_macros += _sd
    #   带单引号的宏(Verilog 字面量,例 CONV_WT_FMT_SET=16'h0001、MX_WT_FMT_SET=16'h3080)要包双引号,见 _sh_plusdefs
    disable_defs = _sh_plusdefs([f"+define+{m}" for m in sorted(set(disable_macros))])
    # 需要宽 DRAM(DRAM_DW>=128)的条件:全局档=32,或 pool 私有档=32(pool M_AXI 256bit)。
    #   两者任一成立都要消掉 128→32 降宽级(ARLEN 256-beat 约束)。run_sim 模板用 {need_wide}。
    #   matrix 算子也算:layernorm / mvm / mvmtrp 发 128 拍突发(ARLEN=127),
    #     DRAM_DW=32 时 u_dma_wide 128→32 折成 512 拍 > 256 → 死锁(RSZ 报 AXI-ARLEN-OVERFLOW;
    #     仓库 Tout8/DRAM32 回归实测三个都卡,softmax / chpool 突发短没事)。
    need_wide = "1" if (int(tout_tier) == 32 or int(eff_tout.get("pool", tout_tier)) == 32
                        or "matrix" in keys) else "0"
    # 注释里按算子分组列出支持功能
    op_label = {"conv": "conv 算子(窗口0)", "convint8": "convint8 算子(自包含tb)",
                "elem": "elem 算子", "matrix": "matrix 算子", "mx": "mx 算子(窗口4)"}
    supp_lines = "\n".join(
        f"#   {op_label.get(k, k):14s}:  " + "  ".join(fn[0] for fn in FUNCS_BY_OP.get(k, []))
        for k in keys if FUNCS_BY_OP.get(k)
    )
    for k, _ in sc_keys:
        supp_lines = (supp_lines + "\n" if supp_lines else "") + \
            f"#   {k} 算子        :  {k}  (自包含 tb,端到端 golden 位级比对)"
    #   --help 和 all 开头打印的「各自大约多久」。仿真秒数取 _SIM_SECONDS(实测),没量过的写「没量过」。
    def _eta(n):
        return _SIM_SECONDS.get(n)
    _tb_of = {fn[0]: merged_tb.get(fn[0], fn[1]) for fn in funcs}
    _hl = []
    for fn in funcs:
        _sec, _tbn = _eta(fn[0]), _tb_of[fn[0]]
        _zh = "  %-14s 仿真%s;台 %s 第一次用要先编整颗 SoC(约 %s 分钟)" % (fn[0], ("约 %d 秒" % _sec) if _sec else "时间没量过", _tbn, build_min)
        _en = "  %-14s simulation %s; testbench %s builds the whole SoC on first use (about %s min)" % (
            fn[0], ("about %d s" % _sec) if _sec else "time not measured", _tbn, build_min)
        _hl.append('  L "%s" "%s"' % (_zh, _en))
    for _k, _tbn in sc_keys:
        _hl.append('  L "  %-14s 自包含的台 %s,只编算子核:第一次一分钟以内,之后几秒" "  %-14s self-contained testbench %s, operator core only: under a minute the first time, seconds afterwards"'
                   % (_k, _tbn, _k, _tbn))
    help_lines = "\n".join(_hl)
    _sim_sum = sum(_eta(fn[0]) or 30 for fn in funcs)
    all_eta_zh = "整颗 SoC 编 %d 次(每次约 %s 分钟,编过的复用)" % (n_soc_builds, build_min) + (
        ",%d 个自包含的台各一分钟以内" % n_sc if n_sc else "") + ",%d 个功能的仿真合计约 %d 秒" % (n_soc_funcs, _sim_sum)
    all_eta_en = "the whole SoC is built %d time(s) (about %s min each, reused once built)" % (n_soc_builds, build_min) + (
        ", %d self-contained testbench(es) under a minute each" % n_sc if n_sc else "") + ", the %d simulations take about %d s in total" % (n_soc_funcs, _sim_sum)
    txt = _RUN_SIM_SH.format(first_func=first_func, n_soc_funcs=n_soc_funcs, n_soc_builds=n_soc_builds,
                             build_min=build_min, supp_lines=supp_lines, all_func_space=all_func_space,
                             help_lines=help_lines, all_eta_zh=all_eta_zh, all_eta_en=all_eta_en,
                             case_lines=case_lines, all_func_names=all_func_names, tout_tier=tout_tier,
                             dram_dw=dram_dw, need_wide=need_wide, disable_defs=disable_defs)
    #   run_sim.sh 每次导出都会写,所以把共用判据挂在这里,三个脚本都能 source 到。
    _copy_elem_luts(dest, keys)
    _write_verdict_sh(dest)
    p = os.path.join(dest, "run_sim.sh")
    with open(p, "w", encoding="utf-8", newline="\n") as f:
        f.write(txt)
    os.chmod(p, 0o755)
    _op_of = {fn[0]: k for k in keys for fn in FUNCS_BY_OP.get(k, [])}
    return {"first": first_func, "funcs": [(fn[0], _op_of.get(fn[0], "?"), _tb_of[fn[0]], _SIM_SECONDS.get(fn[0])) for fn in funcs],
            "sc": list(sc_keys), "n_builds": n_soc_builds, "all_eta_zh": all_eta_zh, "all_eta_en": all_eta_en}


VERDICT_SH = r"""#!/bin/bash
#-----------------------------------------------------------------
# verdict.sh —— 三个 run_*.sh 共用的「判据 + 退出码」。**只有这一份**,别复制。
#
#   用法:  . "<导出根>/sim/verdict.sh"
#           aivado_verdict <标签> <日志文件> <被测程序退出码> <tb 名>
#   返回:  0=PASS   1=FAIL   2=判不了(日志里一条判据行都没有)
#
# 为什么需要它:这些 tb 判**不符**时走的也是 `$display(...); $finish;`,
#   而 `$finish` 在 Verilator 里就是**正常退出** ⇒ **失败也返回 0**。
#   脚本结尾若是 `exec <被测程序>`,「通过」和「失败」对调用方长得一模一样 ——
#   任何按退出码判断的地方(CI、脚本)拿到的都是假绿灯。
#   所以这里**不看被测程序的退出码**,只解析 tb 自己印的判据行。
#
# 判据措辞是**把所有 tb grep 了一遍**列出来的,不是猜的
#   (`grep -rhoE '\$display\("[^"]*(PASS|FAIL|MISMATCH|全对|small error)...' tb/*/*.v`):
#     通过:  "result small error" / "INT8 CONV PASS (bit-exact)" / "POOL INT8 PASS (bit-exact)"
#             "INT8 CONV 端到端 PASS (N/M 全对)" / "tb_isa28 PASS: N 向量全部与 Python 模型逐位一致"
#     不通过:"result mismatch" / "INT8 CONV MISMATCH" / "POOL INT8 MISMATCH"
#             "##### INT8 CONV FAIL: N/M 错 #####" / "tb_isa28 FAIL: ..."
#             以及逐元素的 "MISMATCH! out[...]" / "large error!"
#   不能只认「行首 FAIL」:自包含 conv tb 的失败行是 `##### INT8 CONV FAIL: ...`(前面有 #####),
#     只认行首会把真失败判成「判不了」(2)而不是 FAIL(1)(负对照验过)。
#   ⚠「result small error」= **通过**(逐元素在 1% 相对【且】0.01 绝对以内);
#     而**通过的那一轮也会把每个元素都打一行 `small error!`** ⇒ 满屏 "error" 是正常输出。
#   ⚠ 先判"不通过":日志里可能同时有逐元素的 MISMATCH! 和末尾的汇总行。
#-----------------------------------------------------------------
#   加的三个小工具(三个 run_*.sh 都用):
#     L "中文" "English"        提示按语言出。默认 = 导出这棵工程时的语言;运行时 AIVADO_LANG=en(或 zh)可以改。
#     aivado_run_logged <日志> <命令…>   默认把命令的输出只写进日志(屏幕上只有进度和结论);VERBOSE=1 时原样印出来。
#     aivado_warn_line <日志>   日志里 Verilator 的 %Warning 条数,汇总成一行。
AIVADO_DEFLANG="@DEFLANG@"
_aiv_en() { case "${AIVADO_LANG:-$AIVADO_DEFLANG}" in en*|EN*|En*) return 0 ;; *) return 1 ;; esac; }
L() { if _aiv_en; then printf '%s\n' "$2"; else printf '%s\n' "$1"; fi; }
aivado_run_logged() {
  local log="$1"; shift
  if [ "${VERBOSE:-0}" = "1" ]; then
    "$@" 2>&1 | tee "$log"; return "${PIPESTATUS[0]}"
  fi
  "$@" > "$log" 2>&1
}
aivado_warn_line() {
  local n; n=$(grep -ac '^%Warning' "$1" 2>/dev/null || true)
  [ "${n:-0}" = "0" ] && return 0
  L "   Verilator 警告 $n 条(这套 RTL 平时就有,不影响结论;全文在 $1)" \
    "   $n Verilator warnings (this RTL always has them; they do not affect the verdict; full text in $1)"
}

aivado_verdict() {
  local label="$1" log="$2" prog_rc="$3" tbname="$4"
  local v_pass v_fail n_bad
  v_pass=$(grep -acE "result small error|PASS|全对" "$log" 2>/dev/null || true)
  v_fail=$(grep -acE "result mismatch|MISMATCH|large error!|FAIL" "$log" 2>/dev/null || true)
  #   逐元素的失败行:各 tb 也不统一(conv 自包含 tb 印 `[ERR] out[...]`,最多 20 行;
  #   matrix 类印 `large error!`;SoC 版 conv/pool 印 `MISMATCH!`)。写错会在 FAIL 旁边
  #   印出「不符行 0」——自相矛盾,实测见过一次(1152/1152 全错却显示 0)。
  n_bad=$(grep -acE "large error!|MISMATCH!|\[ERR\]" "$log" 2>/dev/null || true)
  echo ""
  L "=================== 结论($label)===================" "=================== verdict ($label) ==================="
  L "  tb            : $tbname   (它自己生成输入+golden,再逐元素比对)" \
    "  testbench     : $tbname   (it generates the input and the golden itself, then compares element by element)"
  #   tb 自己印的判据行(汇总那一行,不是逐元素的):quickstart 等调用方按这几行判断,所以默认(不 VERBOSE)也印出来。
  grep -aE "result small error|result mismatch|PASS|FAIL|全对" "$log" 2>/dev/null | grep -avE "small error!|large error!|MISMATCH!" | tail -3 | sed 's/^/  tb> /'
  L "  被测程序 rc   : $prog_rc   ★tb 判不符时也是 \$finish → rc 仍为 0,所以 rc 不是判据" \
    "  program rc    : $prog_rc   (a failing testbench also ends with \$finish, so rc is 0 either way and is not the criterion)"
  L "  不符/大误差行 : $n_bad" "  offending lines: $n_bad"
  L "  完整日志      : $log" "  full log      : $log"
  if [ "$v_fail" != "0" ]; then
    L "  ★FAIL —— tb 报了不符/大误差。前几条:" "  ★FAIL -- the testbench reported mismatches / large errors. The first ones:"
    grep -aE "large error!|MISMATCH!|\[ERR\]|result mismatch|FAIL" "$log" 2>/dev/null | head -5 | cut -c1-200 | sed 's/^/      /'
    echo "=================================================="
    return 1
  elif [ "$v_pass" != "0" ]; then
    L "  PASS —— 判据是 tb 自己生成 golden 后的逐元素比对。" "  PASS -- the criterion is the testbench's own element-by-element comparison against its golden."
    #   这段说明只对印 `result small error` 的 tb(浮点算子:允许 1% 相对 / 0.01 绝对的误差)有意义;
    #   INT8 的卷积 / 池化 tb 是逐元素完全相同才 PASS,不印这两行。
    if grep -aq "result small error" "$log" 2>/dev/null; then
    L "         (这个 tb 的「result small error」就是通过:逐元素在 1% 相对且 0.01 绝对以内;" \
      "         (for this testbench \"result small error\" means PASS: every element within 1% relative and 0.01 absolute;"
    L "          日志里满屏的 small error! 是**每个元素都打一行**,不是出错。)" \
      "          the log prints one \"small error!\" line per element -- that is normal output, not an error.)"
    else
    L "         (这个 tb 没有容差:每个输出元素都和 golden 完全相同才算通过。)" \
      "         (this testbench has no tolerance: every output element must equal the golden exactly.)"
    fi
    echo "=================================================="
    return 0
  else
    L "  ★判不了 —— 日志里一条判据行都没有(tb 提前退出?MAX_CYCLES 太小?编译宏不对?)。末尾几行:" \
      "  ★NO VERDICT -- the log has no verdict line at all (testbench exited early? MAX_CYCLES too small? wrong defines?). Last lines:"
    tail -6 "$log" 2>/dev/null | cut -c1-200 | sed 's/^/      /'
    L "         **不当成通过**;返回码 2。" "         **not counted as a pass**; exit code 2."
    echo "=================================================="
    return 2
  fi
}
"""


#   三个 run_*.sh 共用的判据只放**一份**(理由见 VERDICT_SH 开头的说明)。
#     导出时无条件写出来 —— 三个脚本里哪一个存在都 source 它。
def _write_verdict_sh(dest):
    d = os.path.join(dest, "sim")
    os.makedirs(d, exist_ok=True)
    p = os.path.join(d, "verdict.sh")
    with open(p, "w", encoding="utf-8", newline="\n") as f:
        f.write(VERDICT_SH.replace("@DEFLANG@", _cur_lang()))   # 默认语言 = 导出时的语言
    os.chmod(p, 0o755)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keys", required=True, help=T("算子 key 列表(逗号分隔)", "operator keys (comma-separated)"))
    ap.add_argument("--dest", required=True, help=T("导出目标目录", "export destination directory"))
    ap.add_argument("-m", "--module", help=T("加速器顶层模块名。★缺省 aivado_acc_flat,而且"
                                             "基本不该改:src/soc/soc.v 例化的就是这个【字面名】,改了会 can't-resolve,"
                                             "并且 gui_hier(GUI 层次一致次顶层)也生成不出来",
                                             "accelerator top module name. ★Default aivado_acc_flat, and it should almost never "
                                             "change: src/soc/soc.v instantiates this literal name, so renaming it gives "
                                             "can't-resolve and gui_hier (the sub-top matching the GUI hierarchy) cannot be generated"))
    ap.add_argument("--tout-tier", type=int, default=8, choices=[8, 16, 32],
                    help=T("全局阵列 Tout 档(8/16/32);16 有 per-op 覆盖时归一到 8;"
                           "32 = 全局统一(自动加 TOUT_T32+TIN_T32,driver -DTOUT=32 -DTIN=32,"
                           "对外 512bit 需 DRAM_DW>=128 见 run_sim.sh 提示)",
                           "global array Tout tier (8/16/32); 16 with per-op overrides is normalized to 8; "
                           "32 = uniform everywhere (adds TOUT_T32+TIN_T32 and driver -DTOUT=32 -DTIN=32; the 512-bit "
                           "external port needs DRAM_DW>=128, see the run_sim.sh hint)"))
    ap.add_argument("--tout", help=T("per-op Tout 覆盖 JSON,如 '{\"conv\":16}'", "per-op Tout override JSON, e.g. '{\"conv\":16}'"))
    ap.add_argument("--tin", help=T("per-op base_Tin 覆盖 JSON,如 '{\"conv\":32}'(仅 conv/convint8;Tout<=Tin<=2*Tout)",
                                    "per-op base_Tin override JSON, e.g. '{\"conv\":32}' (conv/convint8 only; Tout<=Tin<=2*Tout)"))
    ap.add_argument("--buf", help=T("per-op 数据缓存覆盖 JSON,如 '{\"conv\":{\"dat_buf_log2bits\":21,\"dat_bram_num\":2}}'",
                                    "per-op data-buffer override JSON, e.g. '{\"conv\":{\"dat_buf_log2bits\":21,\"dat_bram_num\":2}}'"))
    ap.add_argument("--bus-dw", type=int, default=128, choices=[32, 64, 128, 256],
                    help=T("SoC 统一总线宽 BUS_DW(数据 crossbar DATA_WIDTH;默认 128=零回归)",
                           "SoC bus width BUS_DW (data crossbar DATA_WIDTH; default 128 = unchanged output)"))
    ap.add_argument("--dram-dw", type=int, default=32, choices=[32, 64, 128, 256],
                    help=T("片外 DRAM 数据宽 DRAM_DW(默认 32;>32 → DRAM_WIDE 宽路,如 TinyStories=256)",
                           "off-chip DRAM data width DRAM_DW (default 32; >32 → the wide DRAM_WIDE path, e.g. TinyStories=256)"))
    ap.add_argument("--win", help=T("per-op 控制窗口(CSR 窗口)显式指定 JSON,如 '{\"convint8\":3}'"
                                    "(合法 0..%d 不重复;未列出按顺序填空闲窗口;缺省=旧行为)",
                                    "explicit per-op control (CSR) windows as JSON, e.g. '{\"convint8\":3}' "
                                    "(valid 0..%d, no duplicates; unlisted operators fill free windows in order; default = old behaviour)")
                    % MAX_CTRL_WIN)
    ap.add_argument("--defines", default="", help=T("构建配方 defines(逗号分隔),用于生成【与 GUI 层次一致】"
                                                    "的次顶层 rtl/gui_hier/(biriscv_soc+RiscvSoc)。缺省=按 keys 尽力重建结构档。"
                                                    "画布的档位宏(--tout-tier / --tout / --tin 推出的 TOUT_T* / TIN_T* / POOL_T*)总会并进去;"
                                                    "和画布冲突的档位宏拒绝导出。",
                                                    "build-recipe defines (comma-separated), used to generate the sub-top matching "
                                                    "the GUI hierarchy, rtl/gui_hier/ (biriscv_soc+RiscvSoc). Default = best-effort "
                                                    "reconstruction from keys. The canvas tier macros (TOUT_T* / TIN_T* / POOL_T* from "
                                                    "--tout-tier / --tout / --tin) are always added; a tier macro that conflicts with the "
                                                    "canvas refuses the export."))
    args = ap.parse_args()
    keys = [k.strip() for k in args.keys.split(",") if k.strip()]
    op_tout = {k: int(v) for k, v in json.loads(args.tout).items()} if args.tout else None
    op_tin  = {k: int(v) for k, v in json.loads(args.tin).items()} if args.tin else None
    op_buf  = json.loads(args.buf) if args.buf else None
    op_win  = {k: int(v) for k, v in json.loads(args.win).items()} if args.win else None
    defines = [d for d in args.defines.replace(" ", "").split(",") if d]
    try:
        print(export(keys, args.dest, args.module, tout_tier=args.tout_tier,
                     op_tout=op_tout, op_tin=op_tin, op_buf=op_buf, bus_dw=args.bus_dw,
                     dram_dw=args.dram_dw, op_win=op_win, defines=defines))
    except (_premise_check_module().PremiseError, TierConflictError) as e:
        #   定理前提不满足 / defines 的档位和画布冲突:说清是哪一条,不印异常栈,一个文件都没写
        sys.stderr.write(str(e) + "\n")
        sys.exit(1)


if __name__ == "__main__":
    main()
