#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""custom_ops.py —— 自定义算子注册表(单一事实源)。

GUI「注册新算子」对话框写一份 gui/custom_ops.json,本模块负责加载/校验/写入。
所有需要算子清单的地方(gen_acc_top.py 的 OP_LIBRARY、acc_nodes 的节点、export_project
的 OP_DIRS/MCIF_OP_HINT/MEM_OF_OP)启动时都 merge 这份 JSON —— 这样新算子只登记一次,
不用手改 3~4 个源文件,且命令行/GUI 看到的算子库一致。

每条目字段(key = op_key):
  【接线,必填/导出必需】
  mod          算子 AXI 壳模块名(如 YourOp_acc)            [必填]
  inst         例化实例名(如 u_yourop)                     [必填]
  mems         私有片上 SRAM 口列表 [{idx, aw, dw}, ...]      [必填, 可空]
  conflict_keys 与之互斥(抢同片 mem)的算子 key 列表          [可选, 默认 []]
  node_name    GUI 节点显示名                                [可选, 默认 "<key> 核 (独立 AXI)"]
  rtl_root     下面 src_dir / shell / common 的根目录         [可选, 默认 src/operator]
               「从 JSON 导入」时,相对路径按**那份 JSON 所在目录**解析,存进注册表时换成
               仓库内相对路径(仓库外的就存绝对路径)。RTL 不想放进 src/operator 时用它
               (gui/examples/dummy_op.json 就是这样:"rtl_root": "dummy_rtl")。
  src_dir      算子核 RTL 源目录(rtl_root 下相对路径)       [导出需要]
  out          导出文件夹名(如 op_yourop)                   [可选, 默认 "op_<key>"]
  shell        AXI 壳文件(rtl_root 下相对路径)             [导出需要]
  common       算子依赖的、在 src_dir 之外又不是内建共享目录(common/ 下 fp/mcif/misc/axi/04_Perip)
               的额外 RTL 目录/文件列表(operator 下相对路径)。os.walk(src_dir) 扫不到
               这些,不填会漏 → 编译 can't find module。目录整拷、文件单拷到算子 core/common/。
               算子文件全在 src_dir 内(推荐)则留空。写法:["ops/myhelp", "common/misc/adder.v"]。
               (旧名 extra_dirs 仍认,与 common 合并)                   [可选, 默认 []]
  mcif_hint    专用 MCIF 文件名关键字                        [可选, 默认 = key]
  verify       验证流程:"selfcontained"(自包含 tb)/"soc" /"none"(还没有 tb:导出不生成 run_<key>.sh)
                                                              [可选, 默认 "selfcontained"]
  tb_name      自包含 tb 目录名(verify=selfcontained 时用)  [可选, 默认 "tb_<key>"]

  【GUI 可调旋钮(JSON 也能声明,双击算子弹配置框,与内置算子同款)】
  tout_param   核独立阵列并行度 module 参数名(如 "MYOP_TOUT");填了→节点出「阵列 Tout
               (8/16/32)」下拉,生成器例化传 .<tout_param>(值)。不填→跟全局`Tout,无旋钮。 [可选]
  tin_param    核独立 base_Tin 参数名(如 "MYOP_TIN");填了→出 base_Tin 下拉(约束
               Tout≤Tin≤2×Tout)。多数算子不填(base_Tin 跟自己 Tout)。                  [可选]
  int8         对外 M_AXI 紧密 INT8(每通道 8bit=8×Tout)。true→生成器用 `I8_AXI_DAT_WIDTH;
               false(默认)=FP16 路 16×Tout。                                            [可选]
  per_ch_bits  节点上 M_AXI 每通道位宽(缺省按 int8 推:int8→8,否则 16)。                [可选]
  dw_macro     算子私有对外宽宏(如 "`POOL_AXI_DAT_WIDTH");有私有阵列宏时填。              [可选]
  needs_pool_defines  生成顶层要 `include "POOL_defines.vh"。true/false                   [可选]
  has_done     核已引出 done_o(CSR done 同源+中断)。true→生成器连 done。               [可选]
  res_add      节点出「ResAdd 残差加」复选框。true→有此复选框。                          [可选]
  cache_spec   片上缓存旋钮 [[gui_key,标签,kind,choices_or_null,default],...]:
                 kind="buf_log2bits"→容量下拉(choices=null 用默认档) /
                 "bram_num"→BRAM 个数 / "wt_max_num"→权重条数。缺省 []=无缓存旋钮。      [可选]
  cache_params {gui_key: RTL壳参数名} —— cache_spec 的 gui_key → 核例化参数名,生成器对
               「非默认」项拼 .参数(value)。有 cache_spec 就配对。                        [可选]
  subfuncs     可裁子功能 [[prop,标签,DISABLE宏,内部块id],...]:节点出「保留 X」复选框,
               取消勾选→导出 +define+<宏> 不例化。缺省 []=无。                            [可选]

JSON 与内置算子(conv/elem/matrix/convint8/pool)合并时:内置项不被 JSON 覆盖(以内置为准)。
"""
from __future__ import annotations

import json
import sys
import os

# custom_ops.json 与本文件同目录(gui/)。两个调用方(gui/* 和 top/gen_acc_top.py)
# 都通过本模块定位,故路径以本文件为锚,稳定。
_HERE = os.path.dirname(os.path.abspath(__file__))
REGISTRY_PATH = os.path.join(_HERE, "custom_ops.json")
REPO_ROOT = os.path.normpath(os.path.join(_HERE, ".."))
ACC_DIR = os.path.join(REPO_ROOT, "src", "operator")


def rtl_root_abs(spec: dict) -> str:
    """该算子 src_dir / shell / common 的根目录(绝对路径)。没写 rtl_root → src/operator。"""
    r = (spec or {}).get("rtl_root")
    if not r:
        return ACC_DIR
    return os.path.normpath(r if os.path.isabs(r) else os.path.join(REPO_ROOT, r))


def resolve_import_paths(spec: dict, json_dir: str) -> dict:
    """「从 JSON 导入」:把 spec 里相对的 rtl_root 按那份 JSON 的目录解析,
    再换成仓库内相对路径(仓库外 → 绝对路径),这样注册表不依赖当时的工作目录。返回新 dict。"""
    s = dict(spec)
    r = s.get("rtl_root")
    if r and not os.path.isabs(r):
        ab = os.path.normpath(os.path.join(json_dir, r))
        try:
            rel = os.path.relpath(ab, REPO_ROOT)
        except ValueError:          # Windows 上不同盘符
            rel = None
        s["rtl_root"] = (rel.replace(os.sep, "/") if rel and not rel.startswith("..") else ab)
    return s

# 内置算子清单从 gui/ops_builtin.json(唯一真相源)推导,不硬编码:
#   清单漏掉一个内置算子(比如 pool)的话,自定义算子取同名会静默撞车。
BUILTIN_JSON_PATH = os.path.join(_HERE, "ops_builtin.json")
with open(BUILTIN_JSON_PATH, encoding="utf-8") as _f:
    _BUILTIN_DATA = {k: v for k, v in json.load(_f).items() if not k.startswith("__")}
# 内置算子 key(JSON 里不必、也不应重复定义这些核心项)
BUILTIN_KEYS = set(_BUILTIN_DATA)
# 内置算子已占用的 mem idx(用于校验新算子 idx 不撞;由各算子 gen.mems 推导)
BUILTIN_MEM_IDX = {m["idx"] for v in _BUILTIN_DATA.values() for m in v["gen"].get("mems", [])}


def load() -> dict:
    """读 custom_ops.json,返回 {key: spec}。文件不存在 → {}。坏 JSON → 抛异常(让调用方决定)。"""
    if not os.path.exists(REGISTRY_PATH):
        return {}
    with open(REGISTRY_PATH, encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError("custom_ops.json 顶层必须是 {key: spec} 字典")
    return data


def save(registry: dict) -> None:
    """把 {key: spec} 写回 custom_ops.json(覆盖,带缩进便于人读/手改)。"""
    with open(REGISTRY_PATH, "w", encoding="utf-8") as f:
        json.dump(registry, f, ensure_ascii=False, indent=2)
        f.write("\n")


# ---- params-style schema:JSON 直接列算子 top 的真实 Verilog module parameter ----
#   每条 params[<PARAM_NAME>] = {role, tunable, choices?, default?}:
#     role   —— 这个 parameter 是哪种旋钮(决定它映射到哪个内部字段):
#       "tout"       阵列并行度(如 CONV_TOUT)     → tout_param + tout_configurable
#       "tin"        输入并行度 base_Tin(CONV_TIN) → tin_param  + tin_configurable
#       "dat_buf"    数据缓存容量 log2bits          → cache_spec[buf_log2bits] + cache_params
#       "wt_buf"     权重缓存容量 log2bits          → cache_spec[buf_log2bits] + cache_params
#       "dat_bram"   数据 BRAM 个数                 → cache_spec[bram_num]     + cache_params
#       "wt_max_num" Filter 权重条数                → cache_spec[wt_max_num]   + cache_params
#       "axi_width"  M_AXI_DATA_WIDTH(派生,不手填) → 忽略(随 Tout 算,提示用)
#       "fixed"/其它 架构常量(M_AXI_ID_WIDTH/SRAM_AW)→ 记录展示,不生成旋钮
#     tunable —— true=可调(出 GUI 下拉,须给 choices);"no"/false=固定(只记 default 展示)
#     choices —— 可调档位列表(tunable=true 必填);default —— 默认值
#   role→cache_spec 的 GUI 键 / 标签 / kind 固定约定(与内置算子对齐):
_ROLE_CACHE = {   # role: (gui_key, 标签, kind)
    "dat_buf":    ("dat_buf_log2bits", "数据缓存容量", "buf_log2bits"),
    "wt_buf":     ("wt_buf_log2bits",  "权重缓存容量", "buf_log2bits"),
    "dat_bram":   ("dat_bram_num",     "数据 BRAM 个数", "bram_num"),
    "wt_max_num": ("filter_wt_max_num","Filter 权重条数", "wt_max_num"),
}
# 容量下拉标签 ↔ log2bits(与 acc_nodes._OpNodeBase.BUF_CHOICES 一致;此处独立备一份,
#   custom_ops 不 import acc_nodes)。buf_log2bits role 的 params choices 给 log2 数字,
#   展开时反查成 (标签, log2) 对,喂给节点 cache_spec(节点按标签显示、按 log2 存)。
_BUF_LABELS = [("64Kb", 18), ("128Kb", 19), ("256Kb", 20), ("512Kb", 21), ("1Mb", 22)]
_LOG2_TO_LABEL = {b: name for name, b in _BUF_LABELS}


def _expand_params(spec: dict) -> dict:
    """把 params-style 声明反推成底层内部字段(tout_param/cache_spec/cache_params/…)。

    不改原对象;无 params 块 → 原样返回(向后兼容旧的字段化 JSON)。
    显式写了内部字段(tout_param 等)的以显式为准,params 只补未显式的部分。"""
    params = spec.get("params")
    if not params:
        return spec
    s = dict(spec)
    cache_spec = list(s.get("cache_spec") or [])
    cache_params = dict(s.get("cache_params") or {})
    seen_cache_keys = {c[0] for c in cache_spec if isinstance(c, (list, tuple)) and c}
    for pname, meta in params.items():
        role = (meta or {}).get("role", "fixed")
        tunable = (meta or {}).get("tunable", False) is True
        default = (meta or {}).get("default")
        choices = (meta or {}).get("choices")
        if role == "tout":
            if tunable and "tout_param" not in s:
                s["tout_param"] = pname
        elif role == "tin":
            if tunable and "tin_param" not in s:
                s["tin_param"] = pname
        elif role in _ROLE_CACHE:
            if tunable:
                gui_key, label, kind = _ROLE_CACHE[role]
                if gui_key not in seen_cache_keys:
                    if kind == "buf_log2bits":
                        # params choices 是 log2 数字 → 反查成 (标签,log2) 对;None → 节点用全档
                        ch = ([[_LOG2_TO_LABEL[c], c] for c in choices if c in _LOG2_TO_LABEL]
                              if choices else None)
                    else:
                        # bram_num / wt_max_num:下拉直接用数字字符串
                        ch = [str(c) for c in choices] if choices else None
                    cache_spec.append([gui_key, label, kind, ch, default])
                    cache_params[gui_key] = pname
                    seen_cache_keys.add(gui_key)
        # role in ("axi_width","fixed",…):派生/常量,不生成旋钮(仅展示用)
    if cache_spec:
        s["cache_spec"] = cache_spec
        s["cache_params"] = cache_params
    return s


def _spec_defaults(key: str, spec: dict) -> dict:
    """补全可选字段的默认值,返回规整后的 spec(不改原对象)。"""
    s = _expand_params(spec)        # 先把 params-style 展开成内部字段
    s = dict(s)
    s.setdefault("mems", [])
    s.setdefault("conflict_keys", [])
    s.setdefault("node_name", f"{key} 核 (独立 AXI)")
    s.setdefault("out", f"op_{key}")
    s.setdefault("mcif_hint", key)
    s.setdefault("verify", "selfcontained")
    s.setdefault("tb_name", f"tb_{key}")
    # —— GUI 旋钮字段默认(不填 = 无该旋钮,退回默认档,与旧行为一致)——
    s.setdefault("tout_param", None)
    s.setdefault("tin_param", None)
    s.setdefault("int8", False)
    s.setdefault("per_ch_bits", 8 if s.get("int8") else 16)
    s.setdefault("dw_macro", None)
    s.setdefault("needs_pool_defines", False)
    s.setdefault("has_done", False)
    s.setdefault("res_add", False)
    s.setdefault("cache_spec", [])
    s.setdefault("cache_params", {})
    s.setdefault("subfuncs", [])
    # common:src_dir 外的额外依赖目录/文件(导出拷进算子 core/common/);extra_dirs 是旧别名。
    s["common"] = list(s.get("common", []) or []) + list(s.get("extra_dirs", []) or [])
    s.pop("extra_dirs", None)
    return s


def loaded_specs() -> dict:
    """加载并补默认值的自定义算子 {key: spec};坏文件时返回 {} 并吞掉异常(给运行时用,避免崩)。"""
    try:
        raw = load()
    except Exception:
        return {}
    return {k: _spec_defaults(k, v) for k, v in raw.items()}


def validate(key: str, spec: dict, existing: dict) -> list[str]:
    """校验一条新算子登记是否合法。返回错误信息列表(空=合法)。

    existing = 已有的自定义算子表(不含本 key);内置项另查。
    """
    errs = []
    if not key or not key.isidentifier():
        errs.append(f"op_key「{key}」非法(需是合法标识符,如 myconv)")
    if key in BUILTIN_KEYS:
        errs.append(f"op_key「{key}」与内置算子冲突,换个名")
    if key in existing:
        errs.append(f"op_key「{key}」已注册过")
    if not spec.get("mod"):
        errs.append("缺 mod(算子 AXI 壳模块名)")
    if not spec.get("inst"):
        errs.append("缺 inst(例化实例名)")
    # mem idx 不能和内置/其他自定义算子撞(除非显式 conflict 互斥;这里只挡硬撞)
    used = set(BUILTIN_MEM_IDX)
    for ek, ev in existing.items():
        for m in ev.get("mems", []):
            used.add(m["idx"])
    conflict_ok = set(spec.get("conflict_keys", []))
    for m in spec.get("mems", []):
        idx = m.get("idx")
        if idx is None or "aw" not in m or "dw" not in m:
            errs.append(f"mem 口缺字段(需 idx/aw/dw):{m}")
            continue
        # 若与内置 mem idx 撞,必须声明和占用该 idx 的算子互斥(像 convint8 占 0/1、与 conv 互斥)
        if idx in used and not conflict_ok:
            errs.append(
                f"mem idx={idx} 已被占用;若有意复用请在 conflict_keys 里声明与之互斥的算子")
    # —— 旋钮字段结构校验(填了才查;不填不影响)——
    cspec = spec.get("cache_spec") or []
    cparm = spec.get("cache_params") or {}
    for c in cspec:
        if not (isinstance(c, (list, tuple)) and len(c) == 5):
            errs.append(f"cache_spec 每项须是 [gui_key,标签,kind,choices_or_null,default] 5 元:{c}")
            continue
        if c[2] not in ("buf_log2bits", "bram_num", "wt_max_num", "rows", "kmax", "rd_dw"):
            errs.append(f"cache_spec kind 非法「{c[2]}」(须 buf_log2bits/bram_num/wt_max_num/rows/kmax/rd_dw)")
        if c[0] not in cparm:
            errs.append(f"cache_spec 项「{c[0]}」在 cache_params 里没有对应的 RTL 参数名(生成器需要它)")
    for s in (spec.get("subfuncs") or []):
        if not (isinstance(s, (list, tuple)) and len(s) == 4):
            errs.append(f"subfuncs 每项须是 [prop,标签,DISABLE宏,内部块id] 4 元:{s}")
    # common:每项须是 rtl_root(默认 src/operator)下真实存在的目录或文件(不存在 → 导出会漏 → 编译报错)
    _acc = rtl_root_abs(spec)
    _root_name = spec.get("rtl_root") or "src/operator"
    if spec.get("rtl_root") and not os.path.isdir(_acc):
        errs.append(f"rtl_root「{spec['rtl_root']}」不是存在的目录")
    for rel in list(spec.get("common", []) or []) + list(spec.get("extra_dirs", []) or []):
        if not os.path.exists(os.path.join(_acc, rel)):
            errs.append(f"common 依赖「{rel}」在 {_root_name} 下不存在(应是目录或 .v/.sv/.vh 文件的相对路径)")
    # src_dir / shell 填了就必须真的在 —— 这里不查的话,导入照样成功,
    #   到「导出工程」才抛 FileNotFoundError,还留下半个导出目录(README 自带的 dummy 样例就会这样)。
    if spec.get("src_dir") and not os.path.isdir(os.path.join(_acc, spec["src_dir"])):
        errs.append(f"src_dir「{spec['src_dir']}」在 {_root_name} 下不存在")
    if spec.get("shell") and not os.path.isfile(os.path.join(_acc, spec["shell"])):
        errs.append(f"shell「{spec['shell']}」在 {_root_name} 下不存在")
    if spec.get("tin_param") and not spec.get("tout_param"):
        errs.append("有 tin_param 就得有 tout_param(base_Tin 约束 Tout≤Tin≤2×Tout,需先有 Tout 旋钮)")
    errs += _premise_errors(key, spec)
    return errs


def _premise_errors(key: str, spec: dict) -> list[str]:
    """定理前提登记表(models/premise_check.py):没有 Lean 模型(formal 块)的算子要显式写 no_formal_guarantee: true。"""
    _m = os.path.join(os.path.dirname(_HERE), "models")
    if _m not in sys.path:
        sys.path.insert(0, _m)
    import premise_check
    return premise_check.custom_spec_errors(key, spec)
