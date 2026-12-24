#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
gen_acc_top.py —— 算子 SoC 顶层生成器(对接「拖块组装」方向)。

输入:一份算子清单(下方 DEFAULT_OPS,或外部 JSON)。每个算子描述:
  - mod   : 算子模块名(如 conv_shell、pool_shell)
  - inst  : 例化实例名(如 u_conv)
  - ctrl_win : 控制地址窗口号(S_AXI_ADDR 选路字段的值;CPU 改基址对应这个)
  - mems  : 该算子私有片上 SRAM 口列表,每个 {idx, aw, dw}
              idx=mem 编号,aw=地址位宽,dw=数据位宽

输出:一个平铺顶层 aivado_acc_flat(_gen).v(可 -o 改名)—— 把 N 个算子用两个参数化 crossbar
  (common_axi_lite_xbar_1ton + axi_xbar_Nto1)串成一个 SoC。对外接口固定
  (S_AXI + M_AXI + 所有 mem 口 + model_sw + clk/csb_clk/rst_n),平铺顶层直接对外单层结构。

加一个算子:在 DEFAULT_OPS 里加一项 + 重跑本脚本,顶层自动重生成。
  crossbar 端口数由 N 自动撑开(genvar),不用手改 crossbar。

用法:
  python3 gen_acc_top.py                       # 用 DEFAULT_OPS,写 aivado_acc_flat_gen.v
  python3 gen_acc_top.py -o aivado_acc_flat.v   # 指定输出名
  python3 gen_acc_top.py --ops ops.json -o x.v  # 用外部 JSON 算子清单
"""
import io, re
import argparse, json, math, sys, os

#   Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

# ---- 算子库:key → 算子描述。GUI 拖块/命令行 --keys 按 key 取用。----
#   与 gui/acc_nodes.py 的节点 op_key 一一对应。加新算子在此登记一项即可。
# tout_param: 该算子核"独立阵列并行度"的 module parameter 名(已为各算子做了 Tout 参数化)。
#   生成器给每算子例化时传各自的 <OP>_TOUT 顶层参数 → 算子对外 AXI 宽随之 = MAX_DAT_DW*Tout*Tb。
#   None 表示该算子核尚未参数化(仍跟全局 `Tout),只能用全局宽。
# tin_param: 该算子核"独立输入并行度 base_Tin"的 module parameter 名(仅 conv/convint8 有真旋钮)。
#   生成器给该算子例化时传 <OP>_TIN 顶层参数 → 覆盖核默认的全局 `base_Tin。约束 Tout<=Tin<=2*Tout。
#   None = 该算子无独立 Tin(matrix 锁 s_Tin=Tout / pool 用 POOL_ 宏 / elem 用 CONV1D_Tin)→ 不传,跟自己 Tout。
# cache_params: {GUI 配置键: RTL 壳参数名} —— 每算子独立片上缓存容量旋钮(都已 RTL 参数化)。
#   GUI 键约定:dat_buf_log2bits(数据缓存总 bit log2)/ dat_bram_num(数据 BRAM 个数)/
#               wt_buf_log2bits(权重缓存总 bit log2)/ filter_wt_max_num(Elem Filter 权重条数)。
#   生成器只对"GUI 给了非默认值"的键拼 .参数(value),其余继承核默认宏(不传时生成结果不变)。
# ---- 内置算子清单:从 gui/ops_builtin.json(唯一真相源)加载 ----
#   每算子的 gen 段就是这里的条目;改内置算子定义 → 改那个 JSON。
#   pool 特例字段:tout_param=None(走 POOL_ 宏体系)/ dw_macro / needs_pool_defines。
def _load_builtin_library():
    gui_dir = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                            "..", "..", "..", "gui"))
    with open(os.path.join(gui_dir, "ops_builtin.json"), encoding="utf-8") as f:
        data = json.load(f)
    lib = {k: v["gen"] for k, v in data.items() if not k.startswith("__")}
    for e in lib.values():
        e.setdefault("mems", [])   # JSON 里空 mems 可省略;下游按 op["mems"] 直接下标
    #   能在建 bit 时裁的格式角色(fmt_params):单位 → 它的壳上这些角色对应的例化参数名
    fmt = {k: {r["param"] for roles in v.get("fmt_params", {}).values() for r in roles.values()}
           for k, v in data.items() if not k.startswith("__")}
    return lib, fmt


OP_LIBRARY, FMT_PARAMS = _load_builtin_library()

# ---- params-style JSON 展开(与 gui/custom_ops.py 的 _expand_params 同规则,生成器侧独立实现,
#      避免 import gui)。只推生成器要的字段:tout_param / tin_param / cache_params。----
_GEN_ROLE_CACHE_KEY = {"dat_buf": "dat_buf_log2bits", "wt_buf": "wt_buf_log2bits",
                       "dat_bram": "dat_bram_num", "wt_max_num": "filter_wt_max_num"}
def _expand_json_params(spec):
    params = spec.get("params")
    if not params:
        return spec
    s = dict(spec)
    cparams = dict(s.get("cache_params") or {})
    for pname, meta in params.items():
        role = (meta or {}).get("role", "fixed")
        if (meta or {}).get("tunable", False) is not True:
            continue
        if role == "tout" and "tout_param" not in s:
            s["tout_param"] = pname
        elif role == "tin" and "tin_param" not in s:
            s["tin_param"] = pname
        elif role in _GEN_ROLE_CACHE_KEY:
            cparams.setdefault(_GEN_ROLE_CACHE_KEY[role], pname)
    if cparams:
        s["cache_params"] = cparams
    return s


# ---- 合并 GUI 注册的自定义算子(gui/custom_ops.json)----
#   让 --keys 也能认 GUI「注册新算子」加进来的算子,不必手改本文件。
#   gen 只需要 mod/inst/mems 三个字段,其余(节点名/导出路径)是 GUI/export 用的,这里忽略。
def _merge_custom_ops():
    gui_dir = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                            "..", "..", "..", "gui"))
    reg = os.path.join(gui_dir, "custom_ops.json")
    if not os.path.exists(reg):
        return
    try:
        with open(reg, encoding="utf-8") as f:
            data = json.load(f)
        for k, spec in (data or {}).items():
            if k in OP_LIBRARY:        # 不覆盖内置核心算子
                continue
            if not spec.get("mod") or not spec.get("inst"):
                continue
            spec = _expand_json_params(spec)   # params-style → 内部字段(tout_param/cache_params…)
            # 接线字段 + 旋钮字段(让自定义算子也能 per-op Tout/Tin/缓存/INT8 宽)。
            #   生成器只认 OP_LIBRARY 里这些键;GUI/export 各自的 merge 认自己那份。
            ent = {"mod": spec["mod"], "inst": spec["inst"],
                   "mems": spec.get("mems", [])}
            if spec.get("tout_param"):          ent["tout_param"] = spec["tout_param"]
            if spec.get("tin_param"):           ent["tin_param"]  = spec["tin_param"]
            if spec.get("int8"):                ent["int8"]       = True
            if spec.get("dw_macro"):            ent["dw_macro"]   = spec["dw_macro"]
            if spec.get("needs_pool_defines"):  ent["needs_pool_defines"] = True
            if spec.get("has_done"):            ent["has_done"]   = True
            if spec.get("cache_params"):        ent["cache_params"] = spec["cache_params"]
            if spec.get("fixed_params"):        ent["fixed_params"] = spec["fixed_params"]
            OP_LIBRARY[k] = ent
    except Exception:
        pass   # 坏 JSON 不应让顶层生成崩;GUI 侧会先校验

_merge_custom_ops()

# 默认算子顺序:4 算子(conv@0 / convint8@1 / elem@2 / matrix@3),与手写母版 aivado_acc_flat.v
# 的默认 4 算子顺序对齐。无 --keys 时生成的默认顶层即此 4 算子版。
DEFAULT_KEYS = ["conv", "convint8", "elem", "matrix"]


# ---- per-op AXI 数据宽度推导 ----
#   算子对外 M_AXI 天然宽 = MAX_DAT_DW(16) * Tout * Tb(1) = 16*Tout(见 TOP_defines.vh:54)。
#   Tout=8→128, Tout=16→256。SoC/DRAM 侧总线固定 BUS_DW=128(=16*8)。
MAX_DAT_DW = 16          # `MAX_DW
TB         = 1           # `Tb
DEFAULT_BUS_DW = 128     # 统一总线/SoC 位宽默认档(=MAX_DAT_DW*8*Tb);可由 --bus-dw / gen(bus_dw=) 覆盖
DEFAULT_TOUT = 8         # 全局 `Tout 默认档(无 per-op 覆盖时各算子用此)

I8_DAT_DW  = 8           # `I8_DAT_DW(INT8 真 8bit);convint8 对外 M_AXI = 8*Tout(窄)

#   per-op 显式档能取的值(各算子壳的 TOUT 参数在这些档上都编过;8 / 16 / 32 有 OOC 扫描,4 和 64 只在仿真里用过)
TOUT_TIERS = (4, 8, 16, 32, 64)


def op_dw_of(tout, int8=False):
    """算子天然 M_AXI 位宽。通用 = 16*Tout;INT8 算子(convint8) = 8*Tout(窄,省带宽)。"""
    return (I8_DAT_DW if int8 else MAX_DAT_DW) * int(tout) * TB


MAX_CTRL_WIN = 15        # 控制窗口号上限:addr[21:18] 4bit 选路 → 窗口 0..15(每窗 0x40000,CSR 口共 4MB)


def fixed_ctrl_ports(key):
    """一个算子单元的固定控制窗口:[(算子名, 端口前缀, 窗口号), ...];没有固定窗口的单元返回 []。

    matrix / elem 是算子组(matrix_group:gemm / softmax / ln / chpool;elem_group:elem / filter),
    convdw 是融合壳(conv 的 convi8 寄存器 + dw 的寄存器)。它们一个单元带几个控制窗口,窗口号写死在
    gui/ops_builtin.json 的 gen.ctrl_ports 里 —— 固件按算子名找窗口(acc_addr_map.h 的 ACC_WIN_*),
    这几个号不能随画布顺序漂。"""
    spec = OP_LIBRARY.get(key) or {}
    return [(p["op"], p["prefix"], int(p["win"])) for p in spec.get("ctrl_ports", [])]


def ctrl_ports(op):
    """一个已分配窗口的算子单元(ops_from_keys 的产物)的全部控制口:[(算子名, 端口前缀, 窗口号), ...]。
    单窗口算子只有一个口,前缀为空(端口叫 S_AXI_* / done_o)。"""
    fixed = fixed_ctrl_ports(op.get("key", ""))
    return fixed if fixed else [(op.get("key", op["mod"]), "", op["ctrl_win"])]


def assign_ctrl_windows(keys, win_map=None):
    """给算子分配控制窗口号,返回 {key: win}。GUI/生成器/导出三方共用这一个分配器,保证同配。

    带固定窗口的单元(fixed_ctrl_ports:matrix / elem / convdw)先占住自己的全部窗口,返回值里给它的第一个窗口。
    win_map = {key: win} 显式指定(GUI 节点上选的「CSR 窗口」),只对单窗口算子有效;其余算子按 keys
    顺序填【最小空闲窗口】。
    非法(重复窗口 / 越界 0..MAX_CTRL_WIN / 给固定窗口的单元指定了别的窗口)→ ValueError,由调用方呈现。"""
    explicit = {}
    taken = {}                            # 窗口号 → 占它的单元(固定窗口 + 显式指定)
    for k in keys:
        for _, _, w in fixed_ctrl_ports(k):
            taken.setdefault(w, []).append(k)
    for k, v in (win_map or {}).items():
        if k not in keys:
            continue                      # 画布残留/未导出的算子,忽略
        v = int(v)
        fixed = fixed_ctrl_ports(k)
        if fixed:
            if v != fixed[0][2]:
                raise ValueError("算子组 {0} 的控制窗口是固定的({1}),不能改成 {2}".format(
                    k, "/".join("%s=%d" % (n, w) for n, _, w in fixed), v))
            continue
        if not (0 <= v <= MAX_CTRL_WIN):
            raise ValueError("算子 {0} 的 CSR 窗口 {1} 越界(合法 0..{2})".format(k, v, MAX_CTRL_WIN))
        explicit[k] = v
    dup = dict((w, list(ks)) for w, ks in taken.items())
    for k, v in explicit.items():
        dup.setdefault(v, []).append(k)
    clash = {v: ks for v, ks in dup.items() if len(ks) > 1}
    if clash:
        raise ValueError("CSR 窗口冲突:" + ";".join(
            "窗口 {0} ← {1}".format(v, "/".join(ks)) for v, ks in sorted(clash.items())))
    wins = dict(explicit)
    for k in keys:
        if fixed_ctrl_ports(k):
            wins[k] = fixed_ctrl_ports(k)[0][2]
    used = set(explicit.values()) | set(taken)
    nxt = 0
    for k in keys:
        if k in wins:
            continue
        while nxt in used:
            nxt += 1
        if nxt > MAX_CTRL_WIN:
            raise ValueError("窗口不够分:{0} 个算子 + 显式占位超出 0..{1}".format(len(keys), MAX_CTRL_WIN))
        wins[k] = nxt
        used.add(nxt)
    return wins


def ops_from_keys(keys, tout_map=None, buf_map=None, tin_map=None, win_map=None, fmt_map=None):
    """按 key 列表从 OP_LIBRARY 取算子,ctrl_win 默认按列表顺序 0,1,2,... 自动分配;
    win_map={key:win} 可显式指定某算子的控制窗口(GUI「CSR 窗口」下拉),其余算子
    填最小空闲窗口(assign_ctrl_windows)。出现空窗口时生成器会补 AXI-Lite stub。
    tout_map: {key: tout} —— 每算子独立 Tout 显式覆盖(GUI/导出传入)。
    tin_map:  {key: tin}  —— 每算子独立 base_Tin 显式覆盖(仅 conv/convint8 有 tin_param)。
              缺省/未列出 → 不传 Tin 参数(用核默认全局 `base_Tin)。
    buf_map:  {key: {dat_bram_num?, dat_buf_log2bits?}} —— 每算子独立数据缓存容量覆盖。
              缺省/未列出 → 不传缓存参数(用核默认宏)。
    fmt_map:  {key: {参数名: "16'hXXXX"}} —— 建 bit 时裁的格式掩码(ops_builtin.json 的 fmt_params,例 mx 的 WT_FMT_SET)。
              只有选的格式超出交付的选择时才有;缺省/未列出 → 不传(壳的默认值 = 交付的掩码)。

    两种 Tout 来源(互不打架):
      (1) 全局宏 `Tout —— 由编译期 +define+TOUT_T16 控制,影响所有"=`Tout"的参数默认值。
      (2) per-op 显式覆盖 —— tout_map 给某算子指定 Tout,生成器对该算子例化时显式传
          .<TOUT_PARAM>(值),覆盖宏默认。

    规则:
      - 某 key 不在 tout_map 里(或核未参数化 tout_param=None)→ "继承全局宏":
          不传 tout 参数(让 =`Tout 生效),宽度用宏字符串 `AXI_DAT_WIDTH。
          → 默认导出 / 默认全局档时不传任何 tout 参数,全局档 TOUT_T16 也照常生效。
      - 某 key 在 tout_map 里且核已参数化 → "per-op 显式":
          例化时传 .<TOUT_PARAM>(t),宽度用字面量 16*t。
    spec 字段:
      override(bool)=是否 per-op 显式;tout(int|None)=显式值;tout_str/dw_str=生成用字符串。"""
    tout_map = tout_map or {}
    buf_map  = buf_map or {}
    tin_map  = tin_map or {}
    fmt_map  = fmt_map or {}
    wins = assign_ctrl_windows(keys, win_map)
    ops = []
    for k in keys:
        if k not in OP_LIBRARY:
            raise KeyError("未知算子 key: {0}(库里有:{1})".format(k, ", ".join(OP_LIBRARY)))
        spec = dict(OP_LIBRARY[k])
        spec["key"] = k          # DISABLE_<KEY> 守卫用
        spec["ctrl_win"] = wins[k]
        param = spec.get("tout_param")
        is_int8 = bool(spec.get("int8"))            # convint8:对外 M_AXI = 8*Tout(窄)
        if k in tout_map and param is not None:
            t = int(tout_map[k])
            if t not in TOUT_TIERS:
                raise ValueError("算子 {0} 的 Tout = {1}:只有 {2} 这几档".format(k, t, " / ".join(str(x) for x in TOUT_TIERS)))
            spec["override"] = True
            spec["tout"]     = t
            spec["tout_str"] = str(t)
            spec["dw_str"]   = str(op_dw_of(t, is_int8))   # 字面量宽:INT8=8*t,通用=16*t
        else:
            # 继承宏:不传 tout 参数,宽度跟随宏。
            spec["override"] = False
            spec["tout"]     = None
            spec["tout_str"] = "`Tout"
            # 宽度宏优先级:① 算子私有 dw_macro(pool=`POOL_AXI_DAT_WIDTH=8*`POOL_Tout,随 POOL_T* 宏)
            #   ② INT8 算子 = `I8_AXI_DAT_WIDTH(8*Tout) ③ matrix = `MATRIX_AXI_DAT_WIDTH(随 MATRIX_TOUT,
            #   避免全局 128 截断 256 写命令包→LN 挂死)④ elem = `EL_AXI_DAT_WIDTH(随 EL_TOUT,
            #   同款截断:板级只传 EL_TOUT_T16 时壳 128/核 256,295bit 写包截 167→elem 首调死)
            #   ⑤ 通用 = `AXI_DAT_WIDTH(16*Tout)。
            if spec.get("dw_macro"):
                spec["dw_str"] = spec["dw_macro"]
            elif is_int8:
                spec["dw_str"] = "`I8_AXI_DAT_WIDTH"
            elif k == "matrix":
                spec["dw_str"] = "`MATRIX_AXI_DAT_WIDTH"
            elif k == "elem":
                spec["dw_str"] = "`EL_AXI_DAT_WIDTH"
            else:
                spec["dw_str"] = "`AXI_DAT_WIDTH"
        # —— 每算子独立 base_Tin 覆盖(仅 conv/convint8 有 tin_param;GUI 给了非默认才传)——
        #   约束 Tout<=Tin<=2*Tout;不传则用核默认全局 `base_Tin。
        tinp = spec.get("tin_param")
        if k in tin_map and tinp is not None:
            spec["tin_override"] = True
            spec["tin"]          = int(tin_map[k])
            #   阵列约束 Tout ≤ Tin ≤ 2·Tout(只在这个算子的 Tout 也是显式给的时候查得了;继承全局档时由构建宏那边管)
            if spec["tout"] is not None and not (spec["tout"] <= spec["tin"] <= 2 * spec["tout"]):
                raise ValueError("算子 {0}:Tin = {1} 不满足 Tout ≤ Tin ≤ 2·Tout(Tout = {2})".format(k, spec["tin"], spec["tout"]))
        else:
            spec["tin_override"] = False
            spec["tin"]          = None
        # —— 每算子片上缓存容量覆盖(仅 GUI 给了非默认值才传;其余继承核默认宏)——
        #   cache_params 把 GUI 键映射到该算子的 RTL 壳参数名;只拼 buf_map 里出现的键。
        spec["buf_params"] = []     # [(rtl_param_name, value), ...] 直接拼到例化 #(...)
        bspec = buf_map.get(k) or {}
        cmap  = spec.get("cache_params") or {}
        for gui_key, rtl_param in cmap.items():
            if gui_key in bspec:
                spec["buf_params"].append((rtl_param, int(bspec[gui_key])))
        # —— 格式掩码(只有选的格式超出交付的选择时才给;值原样拼进例化 #(...))——
        spec["fmt_sets"] = []       # [(rtl_param_name, "16'hXXXX"), ...]
        for pname, val in sorted((fmt_map.get(k) or {}).items()):
            if pname not in FMT_PARAMS.get(k, set()):
                raise ValueError("算子 {0} 没有格式参数 {1}(ops_builtin.json 的 fmt_params 里有:{2})".format(
                    k, pname, ", ".join(sorted(FMT_PARAMS.get(k, set()))) or "无"))
            if not re.fullmatch(r"16'h[0-9A-Fa-f]{4}", str(val)):
                raise ValueError("算子 {0} 的 {1} = {2!r}:要写成 16'hXXXX".format(k, pname, val))
            spec["fmt_sets"].append((pname, str(val)))
        ops.append(spec)
    return ops


DEFAULT_OPS = ops_from_keys(DEFAULT_KEYS)


def guardable_keys(top_v):
    """扫一个已生成的扁平顶层,返回其中【真有 `ifndef DISABLE_<KEY>` 守卫】的算子 key。

    ★为什么要扫 RTL 而不是写一张表:守卫是 --disable-guards 生成的,哪个顶层带哪些守卫
      会随生成命令变。手抄的 DISABLE 表在加算子时容易漏改,漏了就会把 keys 里没有的算子
      建进 bit(例如 depthwise 在 32×32 上白占 79 个 DSP,64×32+1MB 那档 WNS -1.385 收不了时序)。
      读 RTL = 读唯一真相源,加算子时不必记得改任何表。
    """
    try:
        txt = io.open(top_v, encoding="utf-8", errors="replace").read()
    except OSError:
        return []
    found = set(m.lower() for m in re.findall(r"DISABLE_([A-Z0-9_]+)", txt))
    return [k for k in OP_LIBRARY if k in found]

def sel_w(n):
    """ceil(log2(n)),与 crossbar 内 SEL_W 默认表对齐;n<=1 取 1。"""
    if n <= 1: return 1
    return max(1, math.ceil(math.log2(n)))

# ---- --disable-guards:编译期裁算子(+define+DISABLE_<KEY>)所需的 stub 文本 ----
#   一份生成的顶层同时服务多种 build(CNN 关 conv/elem/matrix、LLM 关 conv),裁掉的单元的每个控制窗口
#   接 common_axi_lite_stub(写丢弃,读回 0)、done 接 0,mem / b_* 口 tie-off。
def _disable_stub_ctrl(op, k):
    key = op.get("key", op["mod"]).upper()
    wins = [w for _, _, w in ctrl_ports(op)]
    L = ["`else",
         "// 【编译期裁剪 {0}】(+define+DISABLE_{1}):窗口 {2} 接 stub,mem 口 tie-off".format(
             op["mod"], key, " / ".join(str(w) for w in wins))]
    for w in wins:
        L += _stub_lines(w, '')
    for m in op.get("mems", []):
        i, aw, dw = m["idx"], m.get("aw", 13), m.get("dw", 128)
        L.append("assign acc_mem{i}_wen=1'b0; assign acc_mem{i}_waddr={aw}'b0; assign acc_mem{i}_wdata={dw}'b0; "
                 "assign acc_mem{i}_ren=1'b0; assign acc_mem{i}_raddr={aw}'b0;".format(i=i, aw=aw, dw=dw))
    L.append("`endif // DISABLE_{0}".format(key))
    return L

def _disable_stub_rsz(op, k, bus):
    key = op.get("key", op["mod"]).upper()
    return ["`else",
        "// 【裁 {0}】u_rsz_{1} 裁 → 数据 xbar b_*[{1}] tie-off".format(key, k),
        "assign b_awid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]={{M_AXI_ID_WIDTH{{1'b0}}}};".format(k=k),
        "assign b_awaddr[{k}*32 +: 32]=32'b0; assign b_awlen[{k}*8 +: 8]=8'b0; assign b_awsize[{k}*3 +: 3]=3'b0; "
        "assign b_awburst[{k}*2 +: 2]=2'b0; assign b_awvalid[{k}]=1'b0;".format(k=k),
        "assign b_wdata[{k}*{b} +: {b}]={{{b}{{1'b0}}}}; assign b_wstrb[{k}*({b}/8) +: ({b}/8)]={{({b}/8){{1'b0}}}}; "
        "assign b_wlast[{k}]=1'b0; assign b_wvalid[{k}]=1'b0; assign b_bready[{k}]=1'b0;".format(k=k, b=bus),
        "assign b_arid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]={{M_AXI_ID_WIDTH{{1'b0}}}};".format(k=k),
        "assign b_araddr[{k}*32 +: 32]=32'b0; assign b_arlen[{k}*8 +: 8]=8'b0; assign b_arsize[{k}*3 +: 3]=3'b0; "
        "assign b_arburst[{k}*2 +: 2]=2'b0; assign b_arvalid[{k}]=1'b0; assign b_rready[{k}]=1'b0;".format(k=k),
        "`endif // DISABLE_{0}".format(key)]


# ---- gen() 的分节 helper ----
#   gen() 只是一张【目录】:生成文件自上而下的每一段,
#   各由下面一个 _emit_* 发射(定义顺序 = 调用顺序 = 生成文件里的顺序)。约定:
#     - 每个 helper 只往 add(= 行列表 L 的 append)里追加自己那一段的行,不返回值、不改 ops;
#     - 需要的量(ops / N / NWIN / SELW / BUS / 各开关)全部显式传参,名字与 gen() 里一致;
#     - 开关(ila / arr_macros / narrow_acc_dw / disable_guards)的判断留在 helper 里,
#       这样「注释 + if + 段体」在同一处,不拆开。
def _has_conv_wt_rd512(ops):
    """生成的顶层里要不要带 INT8 卷积权重装载 512 位那几段(`ifdef CONV_WT_RD_DW / ACC_RD512 包着,不开宏时网表不变)。
    开法两种,效果一样:ACC_CONV_WT_RD512(acc_rd512.vh 推出 ACC_RD512 + CONV_WT_RD_DW = 512;研究 build 用),
    或 ACC_RD512 + CONV_WT_RD_DW=512(DSE / 导出那一套名字,见 models/platform_rd.json 的 intake.conv_wt)。
    两个缺一个就不接宽口(卷积照旧 256,有效位宽 = min(平台, 装载))。
    只有 convint8(conv_shell 的 INT8 档)有 M_AXI_WT_* 口;别的算子集合生成出来的文件一个字节不变。"""
    return any(op.get("key") == "convint8" for op in ops)


def _rd512_units(ops):
    """--rd512 用:本顶层里能用平台 512 位读口的两家在不在 → (矩阵组那个算子或 None, MX 那个算子或 None)。"""
    mat = next((op for op in ops if op.get("mod") == "matrix_group"), None)
    mx = next((op for op in ops if op.get("mod") == "mx_shell"), None)
    return mat, mx


def _check_rd512(ops):
    """--rd512 的前提:有矩阵组或 MX(否则没人用这条读口),而且没有 convint8
    (卷积的 512 位权重装载也接 dmax_*,见 _emit_conv_rd512;三家共用一条读口的仲裁没有做,不悄悄接错)。"""
    mat, mx = _rd512_units(ops)
    if mat is None and mx is None:
        raise ValueError("--rd512:算子里要有 matrix 或 mx(平台 512 位读口 dmax_* 只有这两家用;卷积的 512 位装载不用这个开关)")
    if _has_conv_wt_rd512(ops):
        raise ValueError("--rd512:和 convint8 不能在同一份顶层里(卷积的 512 位权重装载也接 dmax_*,三家之间没有仲裁)")


def _emit_includes_and_width_macros(add, ops, arr_macros, rd512=False):
    """文件最顶上:`include 行 + 需要时的 CI8_ARR_* / MATRIX_AXI_DAT_WIDTH / EL_AXI_DAT_WIDTH 宏定义。"""
    # ---------- 文件头 ----------
    add('`include "TOP_defines.vh"')
    # 含 matrix / elem 时引入档位标志头:下面两段按 MATRIX_TOUT_T* / EL_TOUT_T* 定位宽,这两组标志
    #   (只给全局 TOUT_T* 时)由 acc_tier_flags.vh 推出来。顶层不 include 它的话,标志要等 MATRIX_defines /
    #   ELEM_defines 被别的文件读过才有 —— 顶层排在前面编译时口宽就退回 *8(台账第 2 节)。
    #   只 include 这个只有标志的头,不 include 整个 MATRIX_defines / ELEM_defines(那会把顶层的 `Tout 改成算子的档)。
    if any(op.get("mod") in ("matrix_group", "elem_group") for op in ops):
        add('`include "acc_tier_flags.vh"')
    # 含 INT8 算子(convint8)时引入其专属宏头(I8_AXI_DAT_WIDTH=8*Tout 窄对外 AXI)。
    if any(op.get("int8") for op in ops):
        add('`include "CONV_defines.vh"')
    # 含 pool 时引入其私有宏头(POOL_AXI_DAT_WIDTH=8*`POOL_Tout,随 POOL_T* 宏)。
    #   否则 pool 端口宽 `POOL_AXI_DAT_WIDTH 解析不到 → 编译报错 / 退回错误宽度。
    if any(op.get("needs_pool_defines") for op in ops):
        add('`include "POOL_defines.vh"')
    # 含 convint8 时引入平台 512 位读口的总开关头:ACC_CONV_WT_RD512 → ACC_RD512(dmax_* 端口,见下面的端口表和 u_convint8)
    if _has_conv_wt_rd512(ops):
        add('`include "acc_rd512.vh"     // ACC_CONV_WT_RD512 → ACC_RD512(平台的 512 位读口 dmax_*)+ CONV_WT_RD_DW = 512')
        # 平台 512(ACC_RD512)和卷积装载(CONV_WT_RD_DW)两个都有才接宽口:有效位宽 = min(平台, 装载),
        #   只给装载不给平台时卷积照旧 256(和 DSE 的算法一致,不报错;models/platform_rd.json)
        add('`ifdef ACC_RD512')
        add('  `ifdef CONV_WT_RD_DW')
        add('    `define CI8_WT_RD_WIDE   // u_convint8 的权重装载走 dmax_*,一拍 `CONV_WT_RD_DW 位')
        add('  `endif')
        add('`endif')
        # u_convint8 参数表的尾巴:宽口时多一个 WT_RD_DW,否则展开成空(例化行只有一份,不开宏时预处理结果和原来逐字相同;
        #   不能把整行例化包进 `ifdef:check_operator_guards 会把它当成「已有守卫」)
        add('`ifdef CI8_WT_RD_WIDE')
        add('  `define CI8_WT_RD_PARAM ,.WT_RD_DW(`CONV_WT_RD_DW)')
        add('`else')
        add('  `define CI8_WT_RD_PARAM')
        add('`endif')
    # --rd512:矩阵组 GEMM 的宽装载 / MX 的 512 位读口走平台的 dmax_*(和手写 aivado_acc_flat.v 同一套接法)。
    #   不带这个开关时下面一行都不发,生成出来的文件一个字节不变。
    if rd512:
        add('`include "acc_rd512.vh"     // ACC_RD512 = ACC_MX_RD512 或 ACC_GEMM_WT_RD512:平台的 512 位读口 dmax_*')
        mx = _rd512_units(ops)[1]
        if mx is not None:
            # u_mx 参数表的尾巴:ACC_MX_RD512 时读口 512 位(同手写顶层);否则照 --buf 给的 RD_DW(没给 = 壳的缺省 `MX_RD_DW)。
            #   写成宏、例化行只留一份,理由同 CI8_WT_RD_PARAM
            rd = [v for p, v in mx.get("buf_params", []) if p == "RD_DW"]
            add('`ifdef ACC_MX_RD512')
            add('  `define ACC_TOP_MX_RD_PARAM ,.RD_DW(512)')
            add('`else')
            add('  `define ACC_TOP_MX_RD_PARAM' + (' ,.RD_DW({0})'.format(rd[0]) if rd else ''))
            add('`endif')
    # --arr-macros:算子阵列尺寸【显式化】,不依赖打架的全局 base_Tin 宏
    #   (TOP_defines vs CONV_defines)。默认 TIN=TOUT=`Tout(方阵);build 可外部覆盖。
    if arr_macros and any(op.get("int8") for op in ops):
        add('`ifndef CI8_ARR_TOUT')
        add('  `define CI8_ARR_TOUT `Tout')
        add('`endif')
        add('`ifndef CI8_ARR_TIN')
        add('  `define CI8_ARR_TIN `Tout')
        add('`endif')
    # matrix 私有对外位宽 MATRIX_AXI_DAT_WIDTH(随 MATRIX_TOUT_T* 宏,不受全局 `Tout 污染):
    #   顶层 include TOP_defines 时全局 `Tout=8 → `AXI_DAT_WIDTH=128;但 matrix 算子内部若
    #   +define+MATRIX_TOUT_T16 则跑 256 → 用全局 128 接线会把 295bit 写命令包截到 167bit →
    #   LN 写 burst 死锁(Tout8 时 128=128 不截,Tout16 起才截)。故独立按 MATRIX_TOUT 档算 matrix 位宽。
    if any(op.get("mod") == "matrix_group" for op in ops):
        add('`ifdef MATRIX_TOUT_T4')
        add('    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*4*`Tb)')
        add('`elsif MATRIX_TOUT_T16')
        add('    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*16*`Tb)')
        add('`elsif MATRIX_TOUT_T32')
        add('    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*32*`Tb)')
        # 只传全局 TOUT_T* 时,acc_tier_flags.vh 已推出同档的 MATRIX_TOUT_T*,这里不另写 `elsif TOUT_T* 兜底:
        #   显式给 MATRIX_TOUT_T8、又给全局 TOUT_T16 时,兜底会把口宽算成 16 档,和核内的 8 档不符
        add('`else')
        add('    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*8*`Tb)')
        add('`endif')
    # elem 私有对外位宽 EL_AXI_DAT_WIDTH(随 EL_TOUT_T* 宏,不受全局 `Tout 污染):
    #   与 matrix 同案:板级只传 EL_TOUT_T16(无全局 TOUT_T16)时,壳按全局 `Tout=8 例化 128bit,
    #   核内 elem_top 却按 EL_TOUT=16 打 295bit 写命令包 → 截 167bit → elem 首调写死锁
    #   (Vivado Synth 8-689 宽度告警即此案指纹;sim 巧合传全局档掩盖)。
    if any(op.get("mod") == "elem_group" for op in ops):
        add('`ifdef EL_TOUT_T4')
        add('    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*4*`Tb)')
        add('`elsif EL_TOUT_T16')
        add('    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*16*`Tb)')
        add('`elsif EL_TOUT_T32')
        add('    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*32*`Tb)')
        # 全局 TOUT_T* 的兜底同 MATRIX 那段:由 acc_tier_flags.vh 推出 EL_TOUT_T*
        add('`else')
        add('    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*8*`Tb)')
        add('`endif')


def _emit_banner_comment(add, ops, module_name, N, SELW):
    """头注释块:文件说明、【精确重生成命令】(回显 sys.argv)、控制窗口 → 算子对照表。"""
    add('//-----------------------------------------------------------------')
    add('// {0}.v —— 【平铺版加速器顶层,自动生成,勿手改】由 gen_acc_top.py 生成。'.format(module_name))
    add('//   镜像手写 aivado_acc_flat.v:{0} 个算子 + 双 crossbar + CSR-intercept +'.format(N))
    add('//   MMIO-ctrl + u_rsz_out + u_dma_wide + IRQ 边沿检测,全部平铺同一层。')
    add('//   对外端口:clk_i/rst_i + csr_* + mem_* + dma_* + intr_o。')
    # 把【精确重生成命令】写进产物本身(由 sys.argv 自动回显,不会写错):生成文件必须能被生成器
    #   逐字重建,手写补进生成文件的内容会在下一次重生成时丢掉。
    _argv = ' '.join(sys.argv[1:])
    add('//   ★本文件的【精确重生成命令】:')
    add('//     python src/operator/top/gen_acc_top.py {0}'.format(_argv))
    add('//   算子集合/模块名来自【唯一真相源】gui/ops_builtin.json。')
    add('//   ⚠ 不带原有开关重跑会丢掉:DISABLE_* 编译期裁剪守卫、ILA 探针、CI8_ARR 阵列尺寸宏、')
    add('//     窄 INT8 公共总线 ACC_DW —— 交付 build 依赖这四项。加/减算子改 --keys 即可。')
    add('//   控制地址窗口(csr_*addr 选路字段,SEL_LO=18,SEL_W={0};done / 中断位号 = 窗口号):'.format(SELW))
    for w, name, op in sorted((w, name, op) for op in ops for name, _, w in ctrl_ports(op)):
        add('//     窗口 {0} → {1}({2} 的 {3})'.format(w, name, op["mod"], op["inst"]))
    add('//   没列出的窗口接 common_axi_lite_stub(写丢弃,读回 0 = ID 寄存器读到「没有算子」)。')
    add('//-----------------------------------------------------------------')


# 端口的行尾注释。
#   AXI / AXI-Lite 通道信号按通道 + 作用说;说法与 scripts/rtl_port_comments.py 相同。
_AXI_PORT_CM = {
    "AWID": "写地址通道:事务 ID", "AWADDR": "写地址通道:首拍地址", "AWLEN": "写地址通道:突发拍数 - 1",
    "AWBURST": "写地址通道:突发类型", "AWVALID": "写地址通道:有效", "AWREADY": "写地址通道:就绪",
    "WDATA": "写数据通道:数据", "WSTRB": "写数据通道:字节选通", "WLAST": "写数据通道:突发的最后一拍",
    "WVALID": "写数据通道:有效", "WREADY": "写数据通道:就绪",
    "BID": "写响应通道:事务 ID", "BRESP": "写响应通道:响应码", "BVALID": "写响应通道:有效", "BREADY": "写响应通道:就绪",
    "ARID": "读地址通道:事务 ID", "ARADDR": "读地址通道:首拍地址", "ARLEN": "读地址通道:突发拍数 - 1",
    "ARBURST": "读地址通道:突发类型", "ARVALID": "读地址通道:有效", "ARREADY": "读地址通道:就绪",
    "RID": "读数据通道:事务 ID", "RDATA": "读数据通道:数据", "RRESP": "读数据通道:响应码",
    "RLAST": "读数据通道:突发的最后一拍", "RVALID": "读数据通道:有效", "RREADY": "读数据通道:就绪",
}


def _port_comment(name):
    """顶层端口名 -> 行尾注释;不认识的返回空串(那一行就不加注释)。"""
    fixed = {"clk_i": "时钟", "rst_i": "复位,高有效;取反成 rst_n 给算子和两个 xbar",
             "intr_o": "= |(IRQ_PEND & IRQ_EN),电平"}
    if name in fixed:
        return fixed[name]
    m = re.match(r"^(csr|mem|dma)_([a-z]+)_[io]$", name)
    return _AXI_PORT_CM.get(m.group(2).upper(), "") if m else ""


def _emit_module_ports(add, module_name, N, conv512=False, rd512=False):
    """module 声明:参数表 + 对外端口表(csr_* / mem_* / dma_* / intr_o;conv512 / rd512 时再加 `ifdef ACC_RD512 的 dmax_*)。"""
    def P(line):
        """一行端口声明:补上行尾注释。"""
        cm = _port_comment(line.split()[-1])
        add((line.ljust(54) + '// ' + cm) if cm else line)

    add('module {0}'.format(module_name))
    add('#(')
    add('     parameter integer M_AXI_ID_WIDTH   = 4')
    add('    ,parameter integer M_AXI_DATA_WIDTH = 128')
    add('    ,parameter integer DMA_DW           = 32')
    add('    // 数据 xbar 的写授权方式(见 axi_xbar_Nto1 的 AW_ONLY_GRANT)。AUTO=1:算子位宽 != 总线位宽')
    add('    //   (走升宽 / 降宽 resizer)的主口自动置 1;AUTO=0:直接用 MASK(bit i = 主口 i)。')
    add('    ,parameter integer XBAR_AW_ONLY_AUTO = 1')
    add("    ,parameter [{0}:0]   XBAR_AW_ONLY_MASK = {1}'b0".format(N - 1, N))
    add(')')
    add('(')
    P('     input          clk_i')
    P('    ,input          rst_i')
    add('')
    add('    // ---- CSR face: AXI4-Lite slave (control registers) ----')
    P('    ,input          csr_awvalid_i')
    P('    ,input  [31:0]  csr_awaddr_i')
    P('    ,input          csr_wvalid_i')
    P('    ,input  [31:0]  csr_wdata_i')
    P('    ,input  [ 3:0]  csr_wstrb_i')
    P('    ,input          csr_bready_i')
    P('    ,input          csr_arvalid_i')
    P('    ,input  [31:0]  csr_araddr_i')
    P('    ,input          csr_rready_i')
    P('    ,output         csr_awready_o')
    P('    ,output         csr_wready_o')
    P('    ,output         csr_bvalid_o')
    P('    ,output [ 1:0]  csr_bresp_o')
    P('    ,output         csr_arready_o')
    P('    ,output         csr_rvalid_o')
    P('    ,output [31:0]  csr_rdata_o')
    P('    ,output [ 1:0]  csr_rresp_o')
    add('')
    add('    // ---- MMIO face: AXI4-Lite slave (on-chip buffer window) ----')
    P('    ,input          mem_awvalid_i')
    P('    ,input  [31:0]  mem_awaddr_i')
    P('    ,input          mem_wvalid_i')
    P('    ,input  [31:0]  mem_wdata_i')
    P('    ,input  [ 3:0]  mem_wstrb_i')
    P('    ,input          mem_bready_i')
    P('    ,input          mem_arvalid_i')
    P('    ,input  [31:0]  mem_araddr_i')
    P('    ,input          mem_rready_i')
    P('    ,output         mem_awready_o')
    P('    ,output         mem_wready_o')
    P('    ,output         mem_bvalid_o')
    P('    ,output [ 1:0]  mem_bresp_o')
    P('    ,output         mem_arready_o')
    P('    ,output         mem_rvalid_o')
    P('    ,output [31:0]  mem_rdata_o')
    P('    ,output [ 1:0]  mem_rresp_o')
    add('')
    add('    // ---- AXI4 DMA master (位宽 = DMA_DW) ----')
    P('    ,output [M_AXI_ID_WIDTH-1:0]    dma_awid_o')
    P('    ,output [31:0]                  dma_awaddr_o')
    P('    ,output [7:0]                   dma_awlen_o')
    P('    ,output [1:0]                   dma_awburst_o')
    P('    ,output                         dma_awvalid_o')
    P('    ,input                          dma_awready_i')
    P('    ,output [DMA_DW-1:0]            dma_wdata_o')
    P('    ,output [DMA_DW/8-1:0]          dma_wstrb_o')
    P('    ,output                         dma_wlast_o')
    P('    ,output                         dma_wvalid_o')
    P('    ,input                          dma_wready_i')
    P('    ,input  [M_AXI_ID_WIDTH-1:0]    dma_bid_i')
    P('    ,input  [1:0]                   dma_bresp_i')
    P('    ,input                          dma_bvalid_i')
    P('    ,output                         dma_bready_o')
    P('    ,output [M_AXI_ID_WIDTH-1:0]    dma_arid_o')
    P('    ,output [31:0]                  dma_araddr_o')
    P('    ,output [7:0]                   dma_arlen_o')
    P('    ,output [1:0]                   dma_arburst_o')
    P('    ,output                         dma_arvalid_o')
    P('    ,input                          dma_arready_i')
    P('    ,input  [M_AXI_ID_WIDTH-1:0]    dma_rid_i')
    P('    ,input  [DMA_DW-1:0]            dma_rdata_i')
    P('    ,input  [1:0]                   dma_rresp_i')
    P('    ,input                          dma_rlast_i')
    P('    ,input                          dma_rvalid_i')
    P('    ,output                         dma_rready_o')
    if conv512:
        # 和手写 aivado_acc_flat.v 的 dmax_* 同名同宽:SoC(soc.v / biriscv_soc.v)和板级顶层在 ACC_RD512 下按这组名字穿线
        add('`ifdef ACC_RD512')
        add('    // ---- 平台的 512 位只读主口(ACC_RD512,见 acc_rd512.vh;默认不编):不进 u_data_xbar,板级顶层经 axi_rd_2path')
        add('    //      拆到两条 256 位链(HP2 / HP3)。本顶层里用它的只有 u_convint8 的权重装载(CONV_WT_RD_DW) ----')
        add('    ,output [M_AXI_ID_WIDTH-1:0]    dmax_arid_o       // 读 DMA 的 ARID(恒 0)')
        add('    ,output [31:0]                  dmax_araddr_o     // 读地址通道:首拍地址(64 字节对齐)')
        add('    ,output [7:0]                   dmax_arlen_o      // 512 位拍数 - 1(conv_shell 里的 axi_rd_4kb_split_mo 保证不跨 4 KB)')
        add('    ,output                         dmax_arvalid_o    // 读地址通道:有效')
        add('    ,input                          dmax_arready_i    // 读地址通道:就绪')
        add('    ,input  [511:0]                 dmax_rdata_i      // 读数据通道:数据')
        add('    ,input  [1:0]                   dmax_rresp_i      // 读数据通道:响应码(两条链里较重的那个,axi_rd_2path 给)')
        add('    ,input                          dmax_rlast_i      // 读数据通道:突发末拍')
        add('    ,input                          dmax_rvalid_i     // 读数据通道:有效')
        add('    ,output                         dmax_rready_o     // 读数据通道:就绪')
        add('`endif')
    elif rd512:
        # --rd512:同一组口(名字、位宽和手写 aivado_acc_flat.v 的 dmax_* 相同),用它的是矩阵组 GEMM 的宽装载和 MX 的读口
        add('`ifdef ACC_RD512')
        add('    // ---- 平台的 512 位只读主口(ACC_RD512,见 acc_rd512.vh;默认不编):不进 u_data_xbar,板级顶层经 axi_rd_2path')
        add('    //      拆到两条 256 位链(HP2 / HP3)。用它的:MX 算子的读口(ACC_MX_RD512)、矩阵组 GEMM 的宽装载')
        add('    //      (ACC_GEMM_WT_RD512,F2W + FP16 权重一拍两行);两家都编进来时 u_rd512_arb 分时 ----')
        add('    ,output [M_AXI_ID_WIDTH-1:0]    dmax_arid_o       // 读 DMA 的 ARID(恒 0)')
        add('    ,output [31:0]                  dmax_araddr_o     // 读地址通道:首拍地址(64 字节对齐)')
        add('    ,output [7:0]                   dmax_arlen_o      // 512 位拍数 - 1(两家的读 DMA 都保证不跨 4 KB)')
        add('    ,output                         dmax_arvalid_o    // 读地址通道:有效')
        add('    ,input                          dmax_arready_i    // 读地址通道:就绪')
        add('    ,input  [511:0]                 dmax_rdata_i      // 读数据通道:数据')
        add('    ,input  [1:0]                   dmax_rresp_i      // 读数据通道:响应码(两条链里较重的那个,axi_rd_2path 给)')
        add('    ,input                          dmax_rlast_i      // 读数据通道:突发末拍')
        add('    ,input                          dmax_rvalid_i     // 读数据通道:有效')
        add('    ,output                         dmax_rready_o     // 读数据通道:就绪')
        add('`endif')
    add('')
    add('    // ---- interrupt ----')
    P('    ,output         intr_o')
    add(');')
    add('')


def _emit_rst_and_acc_dw(add, narrow_acc_dw, ops=()):
    """模块体开头:rst_n + 公共总线宽 localparam ACC_DW(--narrow-acc-dw 时带 CI8_NARROW_ACC 变体)。
    有算子按 per-op 显式档(--tout)例化时,总线取「全局档的宽」和「显式档里最宽的那个」两者的大值:
      显式档比全局档宽的算子不会在自己的 resizer 里被降宽(那样它的带宽被总线卡住),窄的算子走升宽(g_up)。
      没有显式档时发出的文字和以前逐字相同(交付的顶层不变)。"""
    add('wire rst_n = ~rst_i;')
    wide = [int(op["dw_str"]) for op in ops if op.get("override")]
    name = 'ACC_DW_TIER' if wide else 'ACC_DW'
    if narrow_acc_dw:
        add('`ifdef CI8_NARROW_ACC')
        add('// ★CNN 全 INT8(convint8+pool 均 8*Tout):公共总线=INT8 原生宽 8*Tout(256@T32),')
        add('//   去掉 INT8 被上采到 FP16 宽(16*Tout)再降回的多余往返。')
        add('localparam integer {0} = `I8_AXI_DAT_WIDTH;'.format(name))
        add('`else')
        add('localparam integer {0} = `AXI_DAT_WIDTH;'.format(name))
        add('`endif')
    else:
        add('localparam integer {0} = `AXI_DAT_WIDTH;'.format(name))
    if wide:
        w = max(wide)
        add('// 公共总线 = 全局档的宽与 per-op 显式档里最宽的那个({0} 位)取大:宽的算子不在自己的 resizer 里降宽,'.format(w))
        add('//   窄的算子升宽接上来(数据 xbar 对它们按 AW_ONLY_GRANT 授权,见 XAW_*)。')
        add('localparam integer ACC_DW = (ACC_DW_TIER > {0}) ? ACC_DW_TIER : {0};'.format(w))
    add('')


def _emit_csr_intercept(add, NWIN):
    """段 1):CSR intercept FSM —— model_sw / IRQ CSR 本地应答,其余转给控制 xbar(acc_*);含 acc_op_done 声明。"""
    # ---------- PREPEND:CSR intercept FSM(与手写 flat 一致,op 无关,只随窗口数 NWIN)----------
    add('//=================================================================')
    add('// 1) CSR intercept FSM (model_sw @0x400 + IRQ CSR @0x404/0x408/0x40C)')
    add('//=================================================================')
    add("localparam [31:0] MODEL_SW_OFF = 32'h400;")
    add("localparam [11:0] IRQ_EN_OFF   = 12'h404;")
    add("localparam [11:0] IRQ_PEND_OFF = 12'h408;")
    add("localparam [11:0] IRQ_CLR_OFF  = 12'h40C;")
    add('')
    add('localparam integer ACC_NWIN = {0};  // 控制窗口数'.format(NWIN))
    # done 的位号 = 窗口号:没有算子的窗口那一位恒 0。宽度跟着窗口数走(写死宽度会把第 6 个及以后算子的 done 截掉)。
    add('wire [ACC_NWIN-1:0] acc_op_done;  // bit w = 窗口 w 那个算子的 STATUS.done 电平')
    add('')
    add('reg model_sw_q;')
    add('')
    add('wire aw_hit_msw = (csr_awaddr_i[11:0] == MODEL_SW_OFF[11:0]);')
    add('wire ar_hit_msw = (csr_araddr_i[11:0] == MODEL_SW_OFF[11:0]);')
    add('wire aw_hit_irq = (csr_awaddr_i[11:0] == IRQ_EN_OFF) || (csr_awaddr_i[11:0] == IRQ_CLR_OFF);')
    add('wire ar_hit_irq = (csr_araddr_i[11:0] == IRQ_EN_OFF) || (csr_araddr_i[11:0] == IRQ_PEND_OFF)')
    add('                  || (csr_araddr_i[11:0] == IRQ_CLR_OFF);')
    add('wire aw_hit_local = aw_hit_msw | aw_hit_irq;')
    add('wire ar_hit_local = ar_hit_msw | ar_hit_irq;')
    add('')
    add("localparam [1:0] L_IDLE=2'd0, L_WR=2'd1, L_RD=2'd2;")
    add('reg [1:0] l_state_q;')
    add('')
    add('wire l_accept_rd = (l_state_q==L_IDLE) &&  csr_arvalid_i && ar_hit_local;')
    add('wire l_accept_wr = (l_state_q==L_IDLE) && ~csr_arvalid_i && csr_awvalid_i && csr_wvalid_i && aw_hit_local;')
    add('')
    add('always @(posedge clk_i or posedge rst_i) begin')
    add('    if (rst_i) begin')
    add("        model_sw_q <= 1'b0;")
    add('        l_state_q  <= L_IDLE;')
    add('    end else case (l_state_q)')
    add('        L_IDLE: begin')
    add('            if (l_accept_rd)      l_state_q <= L_RD;')
    add('            else if (l_accept_wr) begin')
    add('                if (aw_hit_msw) model_sw_q <= csr_wdata_i[0];')
    add('                l_state_q  <= L_WR;')
    add('            end')
    add('        end')
    add('        L_WR: if (csr_bready_i) l_state_q <= L_IDLE;')
    add('        L_RD: if (csr_rready_i) l_state_q <= L_IDLE;')
    add('        default: l_state_q <= L_IDLE;')
    add('    endcase')
    add('end')
    add('')
    add('wire wr_is_local = l_accept_wr || (l_state_q==L_WR);')
    add('wire rd_is_local = l_accept_rd || (l_state_q==L_RD);')
    add('')
    add('wire        acc_awvalid = csr_awvalid_i & ~(csr_awvalid_i & aw_hit_local);')
    add('wire        acc_wvalid  = csr_wvalid_i  & ~(csr_awvalid_i & aw_hit_local);')
    add('wire        acc_arvalid = csr_arvalid_i & ~ar_hit_local;')
    add('wire        acc_awready, acc_wready, acc_bvalid, acc_arready, acc_rvalid;')
    add('wire [31:0] acc_rdata;')
    add('wire [1:0]  acc_bresp, acc_rresp;')
    add('')
    add('assign csr_awready_o = wr_is_local ? l_accept_wr             : acc_awready;')
    add('assign csr_wready_o  = wr_is_local ? l_accept_wr             : acc_wready;')
    add('assign csr_bvalid_o  = wr_is_local ? (l_state_q==L_WR)       : acc_bvalid;')
    add("assign csr_bresp_o   = wr_is_local ? 2'b00                   : acc_bresp;")
    add('assign csr_arready_o = rd_is_local ? l_accept_rd             : acc_arready;')
    add('assign csr_rvalid_o  = rd_is_local ? (l_state_q==L_RD)       : acc_rvalid;')
    add('wire [31:0] local_rdata =')
    add("      (csr_araddr_i[11:0]==IRQ_PEND_OFF) ? {{(32-ACC_NWIN){1'b0}}, irq_pend_q} :")
    add("      (csr_araddr_i[11:0]==IRQ_EN_OFF)   ? {{(32-ACC_NWIN){1'b0}}, irq_en_q}   :")
    add("                                           {31'b0, model_sw_q};")
    add('assign csr_rdata_o   = rd_is_local ? local_rdata             : acc_rdata;')
    add("assign csr_rresp_o   = rd_is_local ? 2'b00                   : acc_rresp;")
    add('')


def _emit_mmio_ctrl(add):
    """段 2):8 个片上 mem 口的 acc_mem* 线声明 + u_acc_mmio 例化。"""
    # ---------- PREPEND:MMIO ctrl(恒引出全 8 mem 口;仅本子集用到的接算子)----------
    add('//=================================================================')
    add('// 2) MMIO ctrl —— 8 个片上 mem 口共享给算子(本子集未用到的口挂空)。')
    add('//=================================================================')
    add('wire          acc_mem0_wen;  wire [11:0] acc_mem0_waddr;  wire [255:0] acc_mem0_wdata;')
    add('wire          acc_mem0_ren;  wire [11:0] acc_mem0_raddr;  wire [255:0] acc_mem0_rdata;')
    add('wire          acc_mem1_wen;  wire [12:0] acc_mem1_waddr;  wire [127:0] acc_mem1_wdata;')
    add('wire          acc_mem1_ren;  wire [12:0] acc_mem1_raddr;  wire [127:0] acc_mem1_rdata;')
    add('wire          acc_mem2_wen;  wire [12:0] acc_mem2_waddr;  wire [127:0] acc_mem2_wdata;')
    add('wire          acc_mem2_ren;  wire [12:0] acc_mem2_raddr;  wire [127:0] acc_mem2_rdata;')
    add('wire          acc_mem3_wen;  wire [12:0] acc_mem3_waddr;  wire [127:0] acc_mem3_wdata;')
    add('wire          acc_mem3_ren;  wire [12:0] acc_mem3_raddr;  wire [127:0] acc_mem3_rdata;')
    add('wire          acc_mem4_wen;  wire [12:0] acc_mem4_waddr;  wire [127:0] acc_mem4_wdata;')
    add('wire          acc_mem4_ren;  wire [12:0] acc_mem4_raddr;  wire [127:0] acc_mem4_rdata;')
    add('wire          acc_mem5_wen;  wire [ 8:0] acc_mem5_waddr;  wire [127:0] acc_mem5_wdata;')
    add('wire          acc_mem5_ren;  wire [ 8:0] acc_mem5_raddr;  wire [127:0] acc_mem5_rdata;')
    add('wire          acc_mem6_wen;  wire [11:0] acc_mem6_waddr;  wire [127:0] acc_mem6_wdata;')
    add('wire          acc_mem6_ren;  wire [11:0] acc_mem6_raddr;  wire [127:0] acc_mem6_rdata;')
    add('wire          acc_mem7_wen;  wire [12:0] acc_mem7_waddr;  wire [127:0] acc_mem7_wdata;')
    add('wire          acc_mem7_ren;  wire [12:0] acc_mem7_raddr;  wire [127:0] acc_mem7_rdata;')
    add('')
    add('acc_sram256_mmio_ctrl_8mem #(.RD_LATENCY(1)) u_acc_mmio')
    add('(')
    add('     .clk_i          (clk_i)')
    add('    ,.rst_ni         (rst_n)')
    add('    ,.S_AXI_AWVALID(mem_awvalid_i)')
    add('    ,.S_AXI_AWREADY(mem_awready_o)')
    add('    ,.S_AXI_AWADDR (mem_awaddr_i)')
    add('    ,.S_AXI_WDATA  (mem_wdata_i)')
    add('    ,.S_AXI_WVALID (mem_wvalid_i)')
    add('    ,.S_AXI_WREADY (mem_wready_o)')
    add('    ,.S_AXI_WSTRB  (mem_wstrb_i)')
    add('    ,.S_AXI_BRESP  (mem_bresp_o)')
    add('    ,.S_AXI_BVALID (mem_bvalid_o)')
    add('    ,.S_AXI_BREADY (mem_bready_i)')
    add('    ,.S_AXI_ARVALID(mem_arvalid_i)')
    add('    ,.S_AXI_ARREADY(mem_arready_o)')
    add('    ,.S_AXI_ARADDR (mem_araddr_i)')
    add('    ,.S_AXI_RDATA  (mem_rdata_o)')
    add('    ,.S_AXI_RRESP  (mem_rresp_o)')
    add('    ,.S_AXI_RVALID (mem_rvalid_o)')
    add('    ,.S_AXI_RREADY (mem_rready_i)')
    for i in range(8):
        add('    ,.mem{i}_wen(acc_mem{i}_wen), .mem{i}_waddr(acc_mem{i}_waddr), .mem{i}_wdata(acc_mem{i}_wdata)'.format(i=i))
        add('    ,.mem{i}_ren(acc_mem{i}_ren), .mem{i}_raddr(acc_mem{i}_raddr), .mem{i}_rdata(acc_mem{i}_rdata)'.format(i=i))
    add(');')
    add('')


def _emit_acc_top_banner(add):
    """段 3) 的抬头注释 + localparam ACC_TOP_DW(从这里到数据 xbar 为止都属于段 3)。"""
    add('//=================================================================')
    add('// 3) 加速器主体 —— 控制 crossbar + 算子 + per-op resizer + 数据 xbar')
    add('//    S_AXI ← 上方 CSR intercept 的 acc_* 信号;M_AXI → accw_* 宽口(下方 u_rsz_out 收窄)。')
    add('//=================================================================')
    add('localparam integer ACC_TOP_DW = ACC_DW;')
    add('')


def _emit_ctrl_xbar(add, NWIN):
    """段 3):控制 crossbar —— 北向 NWIN 组 c_* 线声明 + u_ctrl_xbar(1→NWIN)例化。"""
    # ---------- 控制 crossbar:flatten 北向 NWIN 组 S_AXI(S 侧接 CSR-intercept 的 acc_*)----------
    #   算子接第「ctrl_win」片(默认恒等 = 第 k 片);显式窗口留下的空片由下方 stub 应答。
    add('    // ---- 控制 crossbar 北向 {0} 组 S_AXI(flatten,接各算子)----'.format(NWIN))
    add('    wire [{0}-1:0]    c_awvalid, c_awready, c_wvalid, c_wready, c_bvalid, c_bready;'.format(NWIN))
    add('    wire [{0}-1:0]    c_arvalid, c_arready, c_rvalid, c_rready;'.format(NWIN))
    add('    wire [{0}*32-1:0] c_awaddr, c_wdata, c_araddr, c_rdata;'.format(NWIN))
    add('    wire [{0}*4-1:0]  c_wstrb;'.format(NWIN))
    add('    wire [{0}*2-1:0]  c_bresp, c_rresp;'.format(NWIN))
    add('')
    add('    common_axi_lite_xbar_1ton #(.N_SLV(ACC_NWIN), .SEL_LO(18)) u_ctrl_xbar')
    add('    (')
    add('        .clk(clk_i), .rst_n(rst_n),')
    add('        .S_AWVALID(acc_awvalid),.S_AWREADY(acc_awready),.S_AWADDR(csr_awaddr_i),')
    add('        .S_WDATA(csr_wdata_i),.S_WVALID(acc_wvalid),.S_WREADY(acc_wready),.S_WSTRB(csr_wstrb_i),')
    add('        .S_BRESP(acc_bresp),.S_BVALID(acc_bvalid),.S_BREADY(csr_bready_i),')
    add('        .S_ARVALID(acc_arvalid),.S_ARREADY(acc_arready),.S_ARADDR(csr_araddr_i),')
    add('        .S_RDATA(acc_rdata),.S_RRESP(acc_rresp),.S_RVALID(acc_rvalid),.S_RREADY(csr_rready_i),')
    add('        .M_AWVALID(c_awvalid),.M_AWREADY(c_awready),.M_AWADDR(c_awaddr),')
    add('        .M_WDATA(c_wdata),.M_WVALID(c_wvalid),.M_WREADY(c_wready),.M_WSTRB(c_wstrb),')
    add('        .M_BRESP(c_bresp),.M_BVALID(c_bvalid),.M_BREADY(c_bready),')
    add('        .M_ARVALID(c_arvalid),.M_ARREADY(c_arready),.M_ARADDR(c_araddr),')
    add('        .M_RDATA(c_rdata),.M_RRESP(c_rresp),.M_RVALID(c_rvalid),.M_RREADY(c_rready)')
    add('    );')
    add('')


def _stub_lines(w, indent):
    """窗口 w 的 common_axi_lite_stub 例化 + 该窗口 done 接 0。"""
    return [indent + 'common_axi_lite_stub u_win{0}_stub ('.format(w),
            indent + '    .clk(clk_i), .rst_n(rst_n),',
            indent + '    ' + _ctrl_conn("", w),
            indent + ');',
            indent + "assign acc_op_done[{0}] = 1'b0;".format(w)]


def _ctrl_conn(prefix, w):
    """一个 AXI-Lite 从口(端口名前缀 prefix)接到控制 xbar 北向第 w 片的连线串。"""
    sig = [("AWVALID", "c_awvalid[{w}]"), ("AWREADY", "c_awready[{w}]"), ("AWADDR", "c_awaddr[{w}*32 +: 32]"),
           ("WDATA", "c_wdata[{w}*32 +: 32]"), ("WVALID", "c_wvalid[{w}]"), ("WREADY", "c_wready[{w}]"),
           ("WSTRB", "c_wstrb[{w}*4 +: 4]"), ("BRESP", "c_bresp[{w}*2 +: 2]"), ("BVALID", "c_bvalid[{w}]"),
           ("BREADY", "c_bready[{w}]"), ("ARVALID", "c_arvalid[{w}]"), ("ARREADY", "c_arready[{w}]"),
           ("ARADDR", "c_araddr[{w}*32 +: 32]"), ("RDATA", "c_rdata[{w}*32 +: 32]"), ("RRESP", "c_rresp[{w}*2 +: 2]"),
           ("RVALID", "c_rvalid[{w}]"), ("RREADY", "c_rready[{w}]")]
    return ', '.join('.{0}S_AXI_{1}({2})'.format(prefix, n, c.format(w=w)) for n, c in sig)


def _emit_gap_window_stubs(add, ops, NWIN):
    """段 3):没挂算子的控制窗口,各接一个 common_axi_lite_stub(写丢弃,读回 0;没有空洞时一行都不发)。"""
    #   xbar 北向第 g 片没挂算子 → 必须有从设备应答,否则 CPU 误访该窗口会挂死。
    #   读回 0 = ID 寄存器的算子编号 0,固件据此知道这个窗口没有算子。
    gap_wins = sorted(set(range(NWIN)) - {w for op in ops for _, _, w in ctrl_ports(op)})
    for g in gap_wins:
        add('    // ---- 窗口 {0}:没有算子 ----'.format(g))
        for _l in _stub_lines(g, '    '):
            add(_l)
        add('')


def _emit_op_axi_flat_decls(add, N):
    """段 3):各算子 M_AXI 的控制/地址类 flatten 线 d_*(与数据位宽无关,N 路拼一根)。"""
    # ---------- 数据通路:per-op 算子 M_AXI(各自天然宽)→ per-op resizer → 128 总线 xbar ----------
    add('    // ---- 各算子 M_AXI 北向信号(控制类信号宽度无关 → 仍 flatten;数据 W/R 类 per-op 宽 → 分路声明)----')
    add('    // 控制/地址类(与位宽无关,N 路 flatten):')
    add('    wire [{0}*M_AXI_ID_WIDTH-1:0]   d_awid, d_bid, d_arid, d_rid;'.format(N))
    add('    wire [{0}*32-1:0]               d_awaddr, d_araddr;'.format(N))
    add('    wire [{0}*8-1:0]                d_awlen, d_arlen;'.format(N))
    add('    wire [{0}*3-1:0]                d_awsize, d_awprot, d_arsize, d_arprot;'.format(N))
    add('    wire [{0}*2-1:0]                d_awburst, d_bresp, d_arburst, d_rresp;'.format(N))
    add('    wire [{0}*4-1:0]                d_awcache, d_awqos, d_arcache, d_arqos;'.format(N))
    add('    wire [{0}-1:0]                  d_awlock, d_awvalid, d_awready, d_arlock, d_arvalid, d_arready;'.format(N))
    add('    wire [{0}-1:0]                  d_wlast, d_wvalid, d_wready, d_bvalid, d_bready, d_rlast, d_rvalid, d_rready;'.format(N))


def _emit_ila_debug_wires(add, ops, ila):
    """段 3):--ila 的 mark_debug 探针线(dbg_ci8_* / dbg_dma_* / id 探针);不开或没有 INT8 算子时不发。"""
    # --ila:ILA 调试线。只抓【第一个 INT8 算子】的读/写握手 —— 避开可能被 DISABLE 裁掉的
    #   算子那些悬空位。同时引出装配边界的 AR/R id 与 op 侧读地址(定位 tag/saved-id 错配)。
    if ila:
        _i8 = next((j for j, o in enumerate(ops) if o.get("int8")), None)
        if _i8 is not None:
            j = _i8
            add('    // ★ILA 专用调试线:只抓 {0} 算子(索引{1},有驱动)的读/写握手'.format(ops[j]["mod"], j))
            for sig in ['arvalid', 'arready', 'rvalid', 'rready', 'rlast', 'awvalid', 'awready',
                        'wvalid', 'wready', 'wlast', 'bvalid']:
                add('    (* mark_debug="true" *) wire dbg_ci8_{s:8s} = d_{s}[{j}];'.format(s=sig, j=j))
            for nm, src_ in [('arvalid','dma_arvalid_o'), ('arready','dma_arready_i'),
                             ('rvalid','dma_rvalid_i'),   ('rready','dma_rready_o'),
                             ('rlast','dma_rlast_i'),     ('awvalid','dma_awvalid_o'),
                             ('awready','dma_awready_i'), ('wvalid','dma_wvalid_o'),
                             ('wready','dma_wready_i'),   ('bvalid','dma_bvalid_i')]:
                add('    (* mark_debug="true" *) wire dbg_dma_{0:8s} = {1};'.format(nm, src_))
            add('    // ★装配边界 ID 探针:op{0} ↔ resizer 的 AR/R id + DDR 侧 AR/R id(tag)。'.format(j))
            add('    (* mark_debug="true" *) wire [M_AXI_ID_WIDTH-1:0] dbg_ci8_arid = '
                'd_arid[{j}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH];'.format(j=j))
            add('    (* mark_debug="true" *) wire [M_AXI_ID_WIDTH-1:0] dbg_ci8_rid  = '
                'd_rid [{j}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH];'.format(j=j))
            add('    (* mark_debug="true" *) wire [M_AXI_ID_WIDTH-1:0] dbg_dma_arid = dma_arid_o;')
            add('    (* mark_debug="true" *) wire [M_AXI_ID_WIDTH-1:0] dbg_dma_rid  = dma_rid_i;')
            add('    // op{0} M_AXI 读地址(mcif base+offset 之后、任何 resizer 之前)。'.format(j))
            add('    (* mark_debug="true" *) wire [31:0] dbg3_ci8_araddr = d_araddr[{j}*32 +: 32];'.format(j=j))


def _emit_op_axi_data_decls(add, ops):
    """段 3):各算子 M_AXI 的数据类线 d{k}_wdata / d{k}_rdata / d{k}_wstrb(per-op 天然宽,分路声明)。"""
    add('    // 数据类(per-op 算子天然宽 W/R):算子 k 的 W/R 总线宽 = dw_str[k]')
    for k, op in enumerate(ops):
        dw, t = op["dw_str"], op["tout_str"]
        add('    wire [{dw}-1:0]   d{k}_wdata, d{k}_rdata;   // {mod}: op_dw={dw} (Tout={t})'.format(
            k=k, dw=dw, mod=op["mod"], t=t))
        add('    wire [({dw})/8-1:0] d{k}_wstrb;'.format(k=k, dw=dw))
    add('')


def _emit_bus_decls(add, N, BUS):
    """段 3):per-op resizer 输出侧的 flatten 线 b_*(已收到统一总线宽 BUS,接数据 xbar)。"""
    add('    // ---- per-op resizer 输出(已收到统一总线宽 {1})的总线,flatten 接 xbar slave 侧 ----'.format(N, BUS))
    add('    wire [{0}*M_AXI_ID_WIDTH-1:0]   b_awid, b_bid, b_arid, b_rid;'.format(N))
    add('    wire [{0}*32-1:0]               b_awaddr, b_araddr;'.format(N))
    add('    wire [{0}*8-1:0]                b_awlen, b_arlen;'.format(N))
    add('    wire [{0}*3-1:0]                b_awsize, b_arsize;'.format(N))
    add('    wire [{0}*2-1:0]                b_awburst, b_bresp, b_arburst, b_rresp;'.format(N))
    add('    wire [{0}*3-1:0]                b_awprot, b_arprot;'.format(N))
    add('    wire [{0}*4-1:0]                b_awcache, b_awqos, b_arcache, b_arqos;'.format(N))
    add('    wire [{0}-1:0]                  b_awlock, b_arlock;'.format(N))
    add('    wire [{0}-1:0]                  b_awvalid, b_awready, b_arvalid, b_arready;'.format(N))
    add('    wire [{0}*{1}-1:0]              b_wdata, b_rdata;'.format(N, BUS))
    add('    wire [{0}*({1}/8)-1:0]          b_wstrb;'.format(N, BUS))
    add('    wire [{0}-1:0]                  b_wlast, b_wvalid, b_wready, b_bvalid, b_bready, b_rlast, b_rvalid, b_rready;'.format(N))
    add('')


def _emit_op_instances(add, ops, disable_guards, arr_macros, rd512=False):
    """段 3):逐算子例化(参数 / S_AXI 控制口 / mem 口 / M_AXI 数据口 / done_o);带 DISABLE_<KEY> 守卫时附 stub。
    rd512(--rd512):矩阵组多接 G_AXI_*(GEMM 宽装载的 512 位读口)、MX 的读通道在 ACC_MX_RD512 时改接平台的 dmax_*
      (两家都在时各出一组线 g5_* / x5_*,由 _emit_rd512 里的 u_rd512_arb 合到 dmax_*),接法照手写 aivado_acc_flat.v。"""
    # ---------- 逐算子例化 ----------
    rd_mat, rd_mx = _rd512_units(ops) if rd512 else (None, None)
    for k, op in enumerate(ops):
        mod, inst = op["mod"], op["inst"]
        dw, tparam = op["dw_str"], op.get("tout_param")
        src = 'per-op 显式 Tout={0}'.format(op["tout"]) if op["override"] else '继承全局宏 `Tout'
        add('    // ===== 数据口 {0}:{1}(控制窗口 {2},{3} → op_dw={4}) ====='.format(
            k, mod, " / ".join("%s %d" % (n, w) for n, _, w in ctrl_ports(op)), src, dw))
        if op is rd_mat:
            # GEMM 宽装载的 512 位读口(矩阵组的 G_AXI_*):MX 的读口不走平台 512 时直接就是 dmax_*,两家都走时经 u_rd512_arb
            add('`ifdef ACC_GEMM_WT_RD512')
            add('    wire [M_AXI_ID_WIDTH-1:0] g5_arid;  wire [31:0] g5_araddr;  wire [7:0] g5_arlen;  wire g5_arvalid, g5_arready;')
            add('    wire [511:0]              g5_rdata; wire [1:0]  g5_rresp;   wire g5_rlast, g5_rvalid, g5_rready;')
            add('    generate if (2 * {0} != 512) begin : g_gemm_rd512_width_check'.format(dw))
            add('        ACC_GEMM_WT_RD512_needs_MATRIX_TOUT_T16 u_width_check ();   // 故意不存在的模块:宽装载一拍两行 = 512 位只在 Tout 16 成立')
            add('    end endgenerate')
            add('`endif')
        if op is rd_mx and rd_mat is not None:
            # MX 的 512 位读口:GEMM 宽装载也在时经 u_rd512_arb
            add('`ifdef ACC_MX_RD512')
            add('`ifdef ACC_GEMM_WT_RD512')
            add('    wire [M_AXI_ID_WIDTH-1:0] x5_arid;  wire [31:0] x5_araddr;  wire [7:0] x5_arlen;  wire x5_arvalid, x5_arready;')
            add('    wire [511:0]              x5_rdata; wire [1:0]  x5_rresp;   wire x5_rlast, x5_rvalid, x5_rready;')
            add('`endif')
            add('`endif')
        if disable_guards and op.get("key") in disable_guards:
            add('`ifndef DISABLE_{0}'.format(op.get("key", mod).upper()))
        # 参数:M_AXI 数据宽 = 算子天然宽 op_dw;仅 per-op 显式覆盖时才传 <TOUT_PARAM>(否则继承宏)。
        params = ['.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH)', '.M_AXI_DATA_WIDTH({0})'.format(dw)]
        # 固定参数(同一个壳例化成不同的档,例如 conv_shell 的 PREC):原样照抄注册表 gen.fixed_params
        for pname, pval in (op.get("fixed_params") or {}).items():
            params.append('.{0}({1})'.format(pname, pval))
        if op["override"] and tparam is not None:
            params.append('.{0}({1})'.format(tparam, op["tout"]))
        # base_Tin per-op 覆盖(仅 conv/convint8 且 GUI 给了非默认值才传;否则继承核默认宏)。
        tinparam = op.get("tin_param")
        if op.get("tin_override") and tinparam is not None:
            params.append('.{0}({1})'.format(tinparam, op["tin"]))
        # 数据缓存容量覆盖(仅 GUI 给了非默认值才传;否则用核默认宏)。
        for pname, pval in op.get("buf_params", []):
            if op is rd_mx and pname == "RD_DW":
                continue          # --rd512:MX 的 RD_DW 由参数表尾巴 `ACC_TOP_MX_RD_PARAM 给(见文件头)
            params.append('.{0}({1})'.format(pname, pval))
        # 格式掩码(选的格式超出交付的选择时才有;否则壳的默认值就是交付的掩码)
        for pname, pval in op.get("fmt_sets", []):
            params.append('.{0}({1})'.format(pname, pval))
        # --arr-macros:INT8 算子阵列尺寸走显式宏,不吃全局 base_Tin 的歧义
        if arr_macros and op.get("int8") and tparam is not None:
            params.append('.{0}(`CI8_ARR_TOUT)'.format(tparam))
            if op.get("tout_axi_param"):     # 只算 M_AXI 默认宽的那个 Tout 参数(融合壳 convdw_shell 有)
                params.append('.{0}(`CI8_ARR_TOUT)'.format(op["tout_axi_param"]))
            if op.get("tin_param"):
                params.append('.{0}(`CI8_ARR_TIN)'.format(op["tin_param"]))
        conv512 = op.get("key") == "convint8"
        # CI8_WT_RD_WIDE(ACC_RD512 且 CONV_WT_RD_DW;ACC_CONV_WT_RD512 两个都推出来):权重装载走自己的 M_AXI_WT_* 读口
        #   (接平台的 dmax_*);参数表尾巴 `CI8_WT_RD_PARAM 不开时展开成空(见文件头)
        add('    {0} #({1}{3}) {2}'.format(mod, ','.join(params), inst,
                                          '`CI8_WT_RD_PARAM' if conv512 else '`ACC_TOP_MX_RD_PARAM' if op is rd_mx else ''))
        add('    (')
        # model_sw 只有带片上 mem 口的单元才有(它切换那几块 SRAM 的归属)
        add('        .clk(clk_i),.rst_n(rst_n),' + ('.model_sw(model_sw_q),' if op["mems"] else ''))
        # 控制口:每个口接控制 xbar 北向第「窗口号」片;done 接 acc_op_done 的同号位
        for name, prefix, w in ctrl_ports(op):
            add('        ' + _ctrl_conn(prefix, w) + ',')
            if op.get('has_done'):
                add('        .{0}done_o(acc_op_done[{1}]),'.format(prefix, w))
        # mem 口:接 u_acc_mmio 驱动的内部 acc_mem* 总线(非顶层端口)
        #   壳上的口名默认 mem<idx>;同一个壳在不同档占不同的 mem 号时(conv_shell 的 INT8 档占 6 / 7,
        #   壳上仍叫 mem0 / mem1),注册表用 mems[].port 写明口名。
        for m in op["mems"]:
            i = m["idx"]
            p = m.get("port", "mem%d" % i)
            add('        .{p}_wen(acc_mem{i}_wen),.{p}_waddr(acc_mem{i}_waddr),.{p}_wdata(acc_mem{i}_wdata),'
                '.{p}_ren(acc_mem{i}_ren),.{p}_raddr(acc_mem{i}_raddr),.{p}_rdata(acc_mem{i}_rdata),'.format(i=i, p=p))
        if conv512:
            # 权重读口(只读,512 位):直通 dmax_*;ARID 恒 0 在下面 dmax 那一段给。不开宏时不接(conv_shell 里那几个口接死)
            add('`ifdef CI8_WT_RD_WIDE')
            add('        .M_AXI_WT_ARADDR(dmax_araddr_o),.M_AXI_WT_ARLEN(dmax_arlen_o),.M_AXI_WT_ARVALID(dmax_arvalid_o),'
                '.M_AXI_WT_ARREADY(dmax_arready_i),')
            add('        .M_AXI_WT_RDATA(dmax_rdata_i[`CONV_WT_RD_DW-1:0]),.M_AXI_WT_RRESP(dmax_rresp_i),.M_AXI_WT_RLAST(dmax_rlast_i),'
                '.M_AXI_WT_RVALID(dmax_rvalid_i),.M_AXI_WT_RREADY(dmax_rready_o),')
            add('`endif')
        # M_AXI 数据口:接 flatten 向量第 k 片
        add('        .M_AXI_AWID(d_awid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_AWADDR(d_awaddr[{k}*32 +: 32]),'
            '.M_AXI_AWLEN(d_awlen[{k}*8 +: 8]),.M_AXI_AWSIZE(d_awsize[{k}*3 +: 3]),.M_AXI_AWBURST(d_awburst[{k}*2 +: 2]),'
            '.M_AXI_AWLOCK(d_awlock[{k}]),.M_AXI_AWCACHE(d_awcache[{k}*4 +: 4]),.M_AXI_AWPROT(d_awprot[{k}*3 +: 3]),'
            '.M_AXI_AWQOS(d_awqos[{k}*4 +: 4]),.M_AXI_AWVALID(d_awvalid[{k}]),.M_AXI_AWREADY(d_awready[{k}]),'.format(k=k))
        add('        .M_AXI_WDATA(d{k}_wdata),'
            '.M_AXI_WSTRB(d{k}_wstrb),.M_AXI_WLAST(d_wlast[{k}]),'
            '.M_AXI_WVALID(d_wvalid[{k}]),.M_AXI_WREADY(d_wready[{k}]),'
            '.M_AXI_BID(d_bid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_BRESP(d_bresp[{k}*2 +: 2]),'
            '.M_AXI_BVALID(d_bvalid[{k}]),.M_AXI_BREADY(d_bready[{k}]),'.format(k=k))
        if op is rd_mx:
            # ACC_MX_RD512:读通道(512 位)不进 u_data_xbar,直接出 dmax_*(GEMM 宽装载也在时先到 x5_*);写通道照旧走第 k 片
            def _mx_rd(pfx, o, i):
                add('        .M_AXI_ARID({p}arid{o}),.M_AXI_ARADDR({p}araddr{o}),.M_AXI_ARLEN({p}arlen{o}),.M_AXI_ARSIZE(),'
                    '.M_AXI_ARBURST(),.M_AXI_ARLOCK(),.M_AXI_ARCACHE(),.M_AXI_ARPROT(),.M_AXI_ARQOS(),'
                    '.M_AXI_ARVALID({p}arvalid{o}),.M_AXI_ARREADY({p}arready{i}),'.format(p=pfx, o=o, i=i))
                add("        .M_AXI_RID({{M_AXI_ID_WIDTH{{1'b0}}}}),.M_AXI_RDATA({p}rdata{i}),.M_AXI_RRESP({p}rresp{i}),"
                    '.M_AXI_RLAST({p}rlast{i}),.M_AXI_RVALID({p}rvalid{i}),.M_AXI_RREADY({p}rready{o})'.format(p=pfx, o=o, i=i))
            add('`ifdef ACC_MX_RD512')
            if rd_mat is not None:
                add('`ifdef ACC_GEMM_WT_RD512')
                _mx_rd('x5_', '', '')
                add('`else')
            _mx_rd('dmax_', '_o', '_i')
            if rd_mat is not None:
                add('`endif')
            add('`else')
        add('        .M_AXI_ARID(d_arid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_ARADDR(d_araddr[{k}*32 +: 32]),'
            '.M_AXI_ARLEN(d_arlen[{k}*8 +: 8]),.M_AXI_ARSIZE(d_arsize[{k}*3 +: 3]),.M_AXI_ARBURST(d_arburst[{k}*2 +: 2]),'
            '.M_AXI_ARLOCK(d_arlock[{k}]),.M_AXI_ARCACHE(d_arcache[{k}*4 +: 4]),.M_AXI_ARPROT(d_arprot[{k}*3 +: 3]),'
            '.M_AXI_ARQOS(d_arqos[{k}*4 +: 4]),.M_AXI_ARVALID(d_arvalid[{k}]),.M_AXI_ARREADY(d_arready[{k}]),'.format(k=k))
        add('        .M_AXI_RID(d_rid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_RDATA(d{k}_rdata),'
            '.M_AXI_RRESP(d_rresp[{k}*2 +: 2]),.M_AXI_RLAST(d_rlast[{k}]),.M_AXI_RVALID(d_rvalid[{k}]),.M_AXI_RREADY(d_rready[{k}])'
            .format(k=k))
        if op is rd_mx:
            add('`endif')
        if op is rd_mat:
            add('`ifdef ACC_GEMM_WT_RD512')
            add('       ,.G_AXI_ARID(g5_arid),.G_AXI_ARADDR(g5_araddr),.G_AXI_ARLEN(g5_arlen),.G_AXI_ARVALID(g5_arvalid),.G_AXI_ARREADY(g5_arready),')
            add('        .G_AXI_RDATA(g5_rdata),.G_AXI_RRESP(g5_rresp),.G_AXI_RLAST(g5_rlast),.G_AXI_RVALID(g5_rvalid),.G_AXI_RREADY(g5_rready)')
            add('`endif')
        add('    );')
        if op is rd_mx:
            add('`ifdef ACC_MX_RD512')
            add('    // u_data_xbar 的 {0} 号口只剩写:读通道不发请求,读响应也到不了这里'.format(k))
            add("    assign d_arid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH] = {{M_AXI_ID_WIDTH{{1'b0}}}};".format(k=k))
            add("    assign d_araddr[{k}*32 +: 32] = 32'd0;  assign d_arlen[{k}*8 +: 8] = 8'd0;  assign d_arsize[{k}*3 +: 3] = 3'd0;  "
                "assign d_arburst[{k}*2 +: 2] = 2'd1;".format(k=k))
            add("    assign d_arlock[{k}] = 1'b0;  assign d_arcache[{k}*4 +: 4] = 4'd0;  assign d_arprot[{k}*3 +: 3] = 3'd0;  "
                "assign d_arqos[{k}*4 +: 4] = 4'd0;".format(k=k))
            add("    assign d_arvalid[{k}] = 1'b0;  assign d_rready[{k}] = 1'b1;".format(k=k))
            add('`endif')
        # 没引出 done_o 的算子(自定义算子可能如此):它的窗口那一位 done 接 0
        if not op.get('has_done'):
            for name, _, w in ctrl_ports(op):
                add("    assign acc_op_done[{0}] = 1'b0;   // {1} 没有 done_o".format(w, name))
        if disable_guards and op.get("key") in disable_guards:
            for _l in _disable_stub_ctrl(op, k): add(_l)
        add('')


def _emit_conv_rd512(add, ops, disable_guards):
    """段 3) 尾:平台 512 位读口 dmax_* 在生成的顶层里的去向(只有含 convint8 时发射;不开 ACC_RD512 时整段不编)。
    CI8_WT_RD_WIDE(文件头推出:ACC_RD512 且 CONV_WT_RD_DW):dmax_* 就是 u_convint8 的权重读口(上面例化里接好了),这里只补 ARID = 0。
    只开了平台(ACC_RD512)、卷积仍收 256 位:dmax_* 空着(ARVALID = 0)。
    MX / GEMM 的 512 位读口(ACC_MX_RD512 / ACC_GEMM_WT_RD512)只在手写 aivado_acc_flat.v 里接,生成的顶层里没人接,报错。
    报错的办法同手写顶层:例化一个故意不存在的模块,综合 / 仿真在这里停下,不悄悄接死。"""
    if not _has_conv_wt_rd512(ops):
        return
    add('`ifdef ACC_RD512')
    add('// ---- 平台的 512 位读口 dmax_*:本顶层里只给 u_convint8 的权重装载用(CI8_WT_RD_WIDE,见文件头) ----')
    add('`ifdef CI8_WT_RD_WIDE')
    add("    assign dmax_arid_o = {M_AXI_ID_WIDTH{1'b0}};   // 卷积的权重读口一次只有一笔在途,不带 ID")
    if disable_guards and "convint8" in disable_guards:
        add('`ifdef DISABLE_CONVINT8')
        add('    CONV_WT_RD_DW_needs_convint8 u_conv512_dis_check ();   // 故意不存在的模块:卷积裁掉了,dmax_* 没人驱动')
        add('`endif')
    add('`else')
    add("    assign dmax_arid_o = {M_AXI_ID_WIDTH{1'b0}};  assign dmax_araddr_o = 32'd0;  assign dmax_arlen_o = 8'd0;")
    add("    assign dmax_arvalid_o = 1'b0;  assign dmax_rready_o = 1'b1;   // 只开了平台、卷积仍收 256 位:dmax_* 空着")
    add('`endif')
    add('`ifdef ACC_MX_RD512')
    add('    ACC_MX_RD512_needs_hand_written_top u_mx512_check ();   // 故意不存在的模块:MX 的 512 位读口只在 aivado_acc_flat.v 里接')
    add('`endif')
    add('`ifdef ACC_GEMM_WT_RD512')
    add('    ACC_GEMM_WT_RD512_needs_hand_written_top u_gemm512_check ();   // 故意不存在的模块:GEMM 宽装载只在 aivado_acc_flat.v 里接')
    add('`endif')
    add('`endif')
    add('')


def _emit_rd512(add, ops, disable_guards):
    """段 3) 尾(--rd512):平台 512 位读口 dmax_* 的归属,接法照手写 aivado_acc_flat.v(不开 ACC_RD512 时整段不编)。
    只有 GEMM 宽装载(ACC_GEMM_WT_RD512)→ g5_* 直连 dmax_*;只有 MX(ACC_MX_RD512)→ u_mx 的读通道在例化里已经接了 dmax_*;
    两家都在 → u_rd512_arb(axi_rd_arb2_rr,按突发轮流)。宏开了而那个算子不在本顶层(或被 DISABLE_* 裁掉)→ 例化一个故意不存在的
    模块,综合 / 仿真在这里停下;只开了平台(ACC_RD512 / ACC_CONV_WT_RD512)而这两家都没开 → dmax_* 空着(ARVALID = 0)。"""
    mat, mx = _rd512_units(ops)
    dg = disable_guards or ()
    add('`ifdef ACC_RD512')
    add('// ---- 平台的 512 位读口 dmax_* 的归属:只有 GEMM → 直连;只有 MX → u_mx 的读通道(例化里);两家都在 → u_rd512_arb(按突发轮流) ----')
    add('`ifdef ACC_GEMM_WT_RD512')
    if mat is None:
        add('    ACC_GEMM_WT_RD512_needs_matrix_in_this_top u_gemm512_check ();   // 故意不存在的模块:本顶层没有矩阵组')
    else:
        if mat.get("key") in dg:
            add('`ifdef DISABLE_{0}'.format(mat.get("key").upper()))
            add('    ACC_GEMM_WT_RD512_needs_matrix_in_this_top u_gemm512_dis_check ();   // 故意不存在的模块:矩阵组裁掉了,g5_* 没人驱动')
            add('`endif')
        if mx is not None:
            add('`ifdef ACC_MX_RD512')
            add('    axi_rd_arb2_rr #(.IDW(M_AXI_ID_WIDTH), .DW(512)) u_rd512_arb (')
            add('        .clk(clk_i), .rst_n(rst_n),')
            add('        .s0_arid(x5_arid), .s0_araddr(x5_araddr), .s0_arlen(x5_arlen), .s0_arvalid(x5_arvalid), .s0_arready(x5_arready),')
            add('        .s0_rdata(x5_rdata), .s0_rresp(x5_rresp), .s0_rlast(x5_rlast), .s0_rvalid(x5_rvalid), .s0_rready(x5_rready),')
            add('        .s1_arid(g5_arid), .s1_araddr(g5_araddr), .s1_arlen(g5_arlen), .s1_arvalid(g5_arvalid), .s1_arready(g5_arready),')
            add('        .s1_rdata(g5_rdata), .s1_rresp(g5_rresp), .s1_rlast(g5_rlast), .s1_rvalid(g5_rvalid), .s1_rready(g5_rready),')
            add('        .m_arid(dmax_arid_o), .m_araddr(dmax_araddr_o), .m_arlen(dmax_arlen_o), .m_arvalid(dmax_arvalid_o), .m_arready(dmax_arready_i),')
            add('        .m_rdata(dmax_rdata_i), .m_rresp(dmax_rresp_i), .m_rlast(dmax_rlast_i), .m_rvalid(dmax_rvalid_i), .m_rready(dmax_rready_o)')
            add('    );')
            add('`else')
        add('    assign dmax_arid_o = g5_arid;  assign dmax_araddr_o = g5_araddr;  assign dmax_arlen_o = g5_arlen;')
        add('    assign dmax_arvalid_o = g5_arvalid;  assign g5_arready = dmax_arready_i;')
        add('    assign g5_rdata = dmax_rdata_i;  assign g5_rresp = dmax_rresp_i;  assign g5_rlast = dmax_rlast_i;')
        add('    assign g5_rvalid = dmax_rvalid_i;  assign dmax_rready_o = g5_rready;')
        if mx is not None:
            add('`endif')
    add('`endif')
    add('`ifdef ACC_MX_RD512')
    if mx is None:
        add('    ACC_MX_RD512_needs_mx_in_this_top u_mx512_check ();   // 故意不存在的模块:本顶层没有 MX 算子')
    elif mx.get("key") in dg:
        add('`ifdef DISABLE_{0}'.format(mx.get("key").upper()))
        add('    ACC_MX_RD512_needs_mx_in_this_top u_mx512_dis_check ();   // 故意不存在的模块:MX 裁掉了,dmax_* / x5_* 没人驱动')
        add('`endif')
    add('`else')
    add('`ifndef ACC_GEMM_WT_RD512')
    add("    assign dmax_arid_o = {M_AXI_ID_WIDTH{1'b0}};  assign dmax_araddr_o = 32'd0;  assign dmax_arlen_o = 8'd0;")
    add("    assign dmax_arvalid_o = 1'b0;  assign dmax_rready_o = 1'b1;   // 只开了平台,这两家都没开:dmax_* 空着")
    add('`endif')
    add('`endif')
    add('`endif')
    add('')


def _emit_op_resizers(add, ops, BUS, disable_guards):
    """段 3):逐算子 axi_width_resizer u_rsz_k(d_* / d{k}_* → b_* 第 k 片);带守卫时附 b_* tie-off。"""
    # ---------- per-op AXI 宽度转换器(算子天然宽 → 统一 BUS_DW)----------
    #   关键:收窄在算子【外部】,算子内部接口不缩。op_dw==BUS_DW(Tout<=8)时 resizer 直通;
    #     op_dw>BUS_DW(Tout=16→256)时 resizer 下采 256→128(= Vivado SmartConnect 式 sizer)。
    add('    // ===== per-op AXI 宽度转换器:各算子天然宽 → 统一总线 {0} ====='.format(BUS))
    add('    //   收窄发生在算子【外部】(算子内部接口不缩)。op_dw==总线宽 直通;>总线宽 下采。')
    for k, op in enumerate(ops):
        dw = op["dw_str"]
        if op["override"]:
            note = '显式 Tout={0}:S_DW={1},等宽则直通/更宽则下采到总线'.format(op["tout"], dw)
        else:
            note = '随全局宏:`Tout<=8 等宽直通 / =16 下采 256->128'
        add('    // 算子 {0} {1}:S_DW={2} → M_DW={3} ({4})'.format(k, op["mod"], dw, BUS, note))
        if disable_guards and op.get("key") in disable_guards:
            add('`ifndef DISABLE_{0}'.format(op.get("key", op["mod"]).upper()))
        add('    axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH),.S_DW({dw}),.M_DW({bus})) u_rsz_{k}'.format(
            dw=dw, bus=BUS, k=k))
        add('    (')
        add('        .clk_i(clk_i),.rst_i(rst_i),')
        # slave 侧 = 算子 M_AXI(per-op 宽)
        add('        .s_awid_i(d_awid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_awaddr_i(d_awaddr[{k}*32 +: 32]),'
            '.s_awlen_i(d_awlen[{k}*8 +: 8]),.s_awsize_i(d_awsize[{k}*3 +: 3]),.s_awburst_i(d_awburst[{k}*2 +: 2]),'
            '.s_awvalid_i(d_awvalid[{k}]),.s_awready_o(d_awready[{k}]),'.format(k=k))
        add('        .s_wdata_i(d{k}_wdata),.s_wstrb_i(d{k}_wstrb),.s_wlast_i(d_wlast[{k}]),'
            '.s_wvalid_i(d_wvalid[{k}]),.s_wready_o(d_wready[{k}]),'.format(k=k))
        add('        .s_bid_o(d_bid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_bresp_o(d_bresp[{k}*2 +: 2]),'
            '.s_bvalid_o(d_bvalid[{k}]),.s_bready_i(d_bready[{k}]),'.format(k=k))
        add('        .s_arid_i(d_arid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_araddr_i(d_araddr[{k}*32 +: 32]),'
            '.s_arlen_i(d_arlen[{k}*8 +: 8]),.s_arsize_i(d_arsize[{k}*3 +: 3]),.s_arburst_i(d_arburst[{k}*2 +: 2]),'
            '.s_arvalid_i(d_arvalid[{k}]),.s_arready_o(d_arready[{k}]),'.format(k=k))
        add('        .s_rid_o(d_rid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_rdata_o(d{k}_rdata),'
            '.s_rresp_o(d_rresp[{k}*2 +: 2]),.s_rlast_o(d_rlast[{k}]),.s_rvalid_o(d_rvalid[{k}]),.s_rready_i(d_rready[{k}]),'.format(k=k))
        # master 侧 = 统一总线宽,接 b_* 总线第 k 片
        add('        .m_awid_o(b_awid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_awaddr_o(b_awaddr[{k}*32 +: 32]),'
            '.m_awlen_o(b_awlen[{k}*8 +: 8]),.m_awsize_o(b_awsize[{k}*3 +: 3]),.m_awburst_o(b_awburst[{k}*2 +: 2]),'
            '.m_awvalid_o(b_awvalid[{k}]),.m_awready_i(b_awready[{k}]),'.format(k=k))
        add('        .m_wdata_o(b_wdata[{k}*{bus} +: {bus}]),.m_wstrb_o(b_wstrb[{k}*({bus}/8) +: ({bus}/8)]),'
            '.m_wlast_o(b_wlast[{k}]),.m_wvalid_o(b_wvalid[{k}]),.m_wready_i(b_wready[{k}]),'.format(k=k, bus=BUS))
        add('        .m_bid_i(b_bid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_bresp_i(b_bresp[{k}*2 +: 2]),'
            '.m_bvalid_i(b_bvalid[{k}]),.m_bready_o(b_bready[{k}]),'.format(k=k))
        add('        .m_arid_o(b_arid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_araddr_o(b_araddr[{k}*32 +: 32]),'
            '.m_arlen_o(b_arlen[{k}*8 +: 8]),.m_arsize_o(b_arsize[{k}*3 +: 3]),.m_arburst_o(b_arburst[{k}*2 +: 2]),'
            '.m_arvalid_o(b_arvalid[{k}]),.m_arready_i(b_arready[{k}]),'.format(k=k))
        add('        .m_rid_i(b_rid[{k}*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_rdata_i(b_rdata[{k}*{bus} +: {bus}]),'
            '.m_rresp_i(b_rresp[{k}*2 +: 2]),.m_rlast_i(b_rlast[{k}]),.m_rvalid_i(b_rvalid[{k}]),.m_rready_o(b_rready[{k}])'.format(k=k, bus=BUS))
        add('    );')
        if disable_guards and op.get("key") in disable_guards:
            for _l in _disable_stub_rsz(op, k, BUS): add(_l)
        add('')


def _emit_aux_bypass(add):
    """段 3):awlock/awcache/awprot/awqos/ar* 辅助信号绕过 resizer,d_* 直连 b_*。"""
    # resizer 不透传 awlock/awcache/awprot/awqos/arlock/...(其 master 口无这些信号),
    #   所以把算子原始辅助信号【绕过 resizer】直连 xbar。
    add('    // ---- 辅助信号(awlock/awcache/awprot/awqos/ar*)绕过 resizer 直连 xbar ----')
    add('    assign b_awlock  = d_awlock;')
    add('    assign b_awcache = d_awcache;')
    add('    assign b_awprot  = d_awprot;')
    add('    assign b_awqos   = d_awqos;')
    add('    assign b_arlock  = d_arlock;')
    add('    assign b_arcache = d_arcache;')
    add('    assign b_arprot  = d_arprot;')
    add('    assign b_arqos   = d_arqos;')
    add('')


def _emit_data_xbar(add, ops, N, BUS, disable_guards):
    """段 3):数据 crossbar —— XAW_k / XBAR_AW_ONLY localparam + u_data_xbar(N→1)例化,出 accw_* 宽口。"""
    # ---------- 数据互联:统一总线宽的 N→1 仲裁 → accw_* 宽口(不直连顶层)----------
    add('    // ===== 数据互联:{0} 路(已统一 {1})→ N→1 仲裁 → accw_* 宽口 ====='.format(N, BUS))
    add('    //   各路已被 per-op resizer 收到 {0};此 xbar 在统一位宽上做固定优先级仲裁。'.format(BUS))
    # 变宽主口(算子位宽 ≠ 总线位宽)要 AW-only 授权:resizer 升宽、降宽两个分支都是「AW 握手后才给 W」,
    #   xbar 要等 AW、W 同时有效就互等死锁(2026-12-10 以前只给升宽的口置位,降宽的口会挂;见 docs/rtl-cleanup/2026-12-10-m08-check.md)。
    #   等宽的口走直通,W 不等 AW,置 0。
    #   被 DISABLE_* 裁掉的主口恒 0(其位宽宏在裁剪构建里可能根本没定义)。
    add('    // 变宽主口(算子位宽 != {0},经 resizer 升宽或降宽)要 AW-only 授权,否则与 resizer 的「AW 握手后才给 W」互等死锁;'.format(BUS))
    add('    //   等宽的口走直通(W 不等 AW),置 0。')
    add('    //   被 DISABLE_* 裁掉的主口恒 0(其位宽宏在裁剪构建里可能根本没定义)。')
    for k, op in enumerate(ops):
        guarded = bool(disable_guards and op.get("key") in disable_guards)
        if guarded:
            add('`ifndef DISABLE_{0}'.format(op.get("key", op["mod"]).upper()))
        add('    localparam [0:0] XAW_{0} = ({1} != {2});'.format(k, op["dw_str"], BUS))
        if guarded:
            add('`else')
            add("    localparam [0:0] XAW_{0} = 1'b0;".format(k))
            add('`endif')
    add('    localparam [{0}:0] XBAR_AW_ONLY = XBAR_AW_ONLY_AUTO ? {{{1}}} : XBAR_AW_ONLY_MASK;'.format(
        N - 1, ', '.join('XAW_{0}'.format(k) for k in reversed(range(N)))))
    add('    axi_xbar_Nto1 #(.N_MST({0}),.ID_WIDTH(M_AXI_ID_WIDTH),.DATA_WIDTH({1}),.AW_ONLY_GRANT(XBAR_AW_ONLY)) u_data_xbar'.format(N, BUS))
    add('    (')
    add('        .clk(clk_i),.rst_n(rst_n),')
    add('        .S_AWID(b_awid),.S_AWADDR(b_awaddr),.S_AWLEN(b_awlen),.S_AWSIZE(b_awsize),.S_AWBURST(b_awburst),'
        '.S_AWLOCK(b_awlock),.S_AWCACHE(b_awcache),.S_AWPROT(b_awprot),.S_AWQOS(b_awqos),'
        '.S_AWVALID(b_awvalid),.S_AWREADY(b_awready),')
    add('        .S_WDATA(b_wdata),.S_WSTRB(b_wstrb),.S_WLAST(b_wlast),.S_WVALID(b_wvalid),.S_WREADY(b_wready),')
    add('        .S_BID(b_bid),.S_BRESP(b_bresp),.S_BVALID(b_bvalid),.S_BREADY(b_bready),')
    add('        .S_ARID(b_arid),.S_ARADDR(b_araddr),.S_ARLEN(b_arlen),.S_ARSIZE(b_arsize),.S_ARBURST(b_arburst),'
        '.S_ARLOCK(b_arlock),.S_ARCACHE(b_arcache),.S_ARPROT(b_arprot),.S_ARQOS(b_arqos),'
        '.S_ARVALID(b_arvalid),.S_ARREADY(b_arready),')
    add('        .S_RID(b_rid),.S_RDATA(b_rdata),.S_RRESP(b_rresp),.S_RLAST(b_rlast),.S_RVALID(b_rvalid),.S_RREADY(b_rready),')
    add('        .M_AWID(accw_awid),.M_AWADDR(accw_awaddr),.M_AWLEN(accw_awlen),.M_AWSIZE(accw_awsize),.M_AWBURST(accw_awburst),'
        '.M_AWLOCK(accw_awlock),.M_AWCACHE(accw_awcache),.M_AWPROT(accw_awprot),.M_AWQOS(accw_awqos),'
        '.M_AWVALID(accw_awvalid),.M_AWREADY(accw_awready),')
    add('        .M_WDATA(accw_wdata),.M_WSTRB(accw_wstrb),.M_WLAST(accw_wlast),.M_WVALID(accw_wvalid),.M_WREADY(accw_wready),')
    add('        .M_BID(accw_bid),.M_BRESP(accw_bresp),.M_BVALID(accw_bvalid),.M_BREADY(accw_bready),')
    add('        .M_ARID(accw_arid),.M_ARADDR(accw_araddr),.M_ARLEN(accw_arlen),.M_ARSIZE(accw_arsize),.M_ARBURST(accw_arburst),'
        '.M_ARLOCK(accw_arlock),.M_ARCACHE(accw_arcache),.M_ARPROT(accw_arprot),.M_ARQOS(accw_arqos),'
        '.M_ARVALID(accw_arvalid),.M_ARREADY(accw_arready),')
    add('        .M_RID(accw_rid),.M_RDATA(accw_rdata),.M_RRESP(accw_rresp),.M_RLAST(accw_rlast),.M_RVALID(accw_rvalid),.M_RREADY(accw_rready)')
    add('    );')
    add('')


def _emit_dwconv(add):
    """段 4):accw_* 线声明 + u_rsz_out(ACC_DW → M_AXI_DATA_WIDTH)。"""
    # ---------- APPEND:u_rsz_out(ACC_DW→128)——与手写 flat 一致,op 无关 ----------
    add('//=================================================================')
    add('// 4) 宽(ACC_DW)→ 窄(128)宽度转换 u_rsz_out。')
    add('//=================================================================')
    add('wire [M_AXI_ID_WIDTH-1:0] accw_awid;   wire [31:0] accw_awaddr; wire [7:0] accw_awlen;')
    add('wire [2:0] accw_awsize; wire [1:0] accw_awburst; wire accw_awlock;')
    add('wire [3:0] accw_awcache; wire [2:0] accw_awprot; wire [3:0] accw_awqos;')
    add('wire accw_awvalid; wire accw_awready;')
    add('wire [ACC_DW-1:0] accw_wdata; wire [ACC_DW/8-1:0] accw_wstrb;')
    add('wire accw_wlast; wire accw_wvalid; wire accw_wready;')
    add('wire [M_AXI_ID_WIDTH-1:0] accw_bid; wire [1:0] accw_bresp; wire accw_bvalid; wire accw_bready;')
    add('wire [M_AXI_ID_WIDTH-1:0] accw_arid; wire [31:0] accw_araddr; wire [7:0] accw_arlen;')
    add('wire [2:0] accw_arsize; wire [1:0] accw_arburst; wire accw_arlock;')
    add('wire [3:0] accw_arcache; wire [2:0] accw_arprot; wire [3:0] accw_arqos;')
    add('wire accw_arvalid; wire accw_arready;')
    add('wire [M_AXI_ID_WIDTH-1:0] accw_rid; wire [ACC_DW-1:0] accw_rdata;')
    add('wire [1:0] accw_rresp; wire accw_rlast; wire accw_rvalid; wire accw_rready;')
    add('')
    add('assign w128_awlock=accw_awlock; assign w128_awcache=accw_awcache;')
    add('assign w128_awprot=accw_awprot; assign w128_awqos=accw_awqos;')
    add('assign w128_arlock=accw_arlock; assign w128_arcache=accw_arcache;')
    add('assign w128_arprot=accw_arprot; assign w128_arqos=accw_arqos;')
    add('axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(ACC_DW), .M_DW(M_AXI_DATA_WIDTH)) u_rsz_out')
    add('(')
    add('     .clk_i(clk_i), .rst_i(rst_i)')
    add('    ,.s_awid_i(accw_awid), .s_awaddr_i(accw_awaddr), .s_awlen_i(accw_awlen)')
    add('    ,.s_awsize_i(accw_awsize), .s_awburst_i(accw_awburst), .s_awvalid_i(accw_awvalid), .s_awready_o(accw_awready)')
    add('    ,.s_wdata_i(accw_wdata), .s_wstrb_i(accw_wstrb), .s_wlast_i(accw_wlast), .s_wvalid_i(accw_wvalid), .s_wready_o(accw_wready)')
    add('    ,.s_bid_o(accw_bid), .s_bresp_o(accw_bresp), .s_bvalid_o(accw_bvalid), .s_bready_i(accw_bready)')
    add('    ,.s_arid_i(accw_arid), .s_araddr_i(accw_araddr), .s_arlen_i(accw_arlen)')
    add('    ,.s_arsize_i(accw_arsize), .s_arburst_i(accw_arburst), .s_arvalid_i(accw_arvalid), .s_arready_o(accw_arready)')
    add('    ,.s_rid_o(accw_rid), .s_rdata_o(accw_rdata), .s_rresp_o(accw_rresp), .s_rlast_o(accw_rlast), .s_rvalid_o(accw_rvalid), .s_rready_i(accw_rready)')
    add('    ,.m_awid_o(w128_awid), .m_awaddr_o(w128_awaddr), .m_awlen_o(w128_awlen), .m_awsize_o(w128_awsize), .m_awburst_o(w128_awburst), .m_awvalid_o(w128_awvalid), .m_awready_i(w128_awready)')
    add('    ,.m_wdata_o(w128_wdata), .m_wstrb_o(w128_wstrb), .m_wlast_o(w128_wlast), .m_wvalid_o(w128_wvalid), .m_wready_i(w128_wready)')
    add('    ,.m_bid_i(w128_bid), .m_bresp_i(w128_bresp), .m_bvalid_i(w128_bvalid), .m_bready_o(w128_bready)')
    add('    ,.m_arid_o(w128_arid), .m_araddr_o(w128_araddr), .m_arlen_o(w128_arlen), .m_arsize_o(w128_arsize), .m_arburst_o(w128_arburst), .m_arvalid_o(w128_arvalid), .m_arready_i(w128_arready)')
    add('    ,.m_rid_i(w128_rid), .m_rdata_i(w128_rdata), .m_rresp_i(w128_rresp), .m_rlast_i(w128_rlast), .m_rvalid_i(w128_rvalid), .m_rready_o(w128_rready)')
    add(')')
    add(';')
    add('')


def _emit_dma_wide(add, ila):
    """段 5):w128_* 线声明 + u_dma_wide(M_AXI_DATA_WIDTH → DMA_DW);--ila 时带 .DBG_PROBE(1)。"""
    # ---------- APPEND:u_dma_wide(128→DMA_DW)——与手写 flat 一致,op 无关 ----------
    add('//=================================================================')
    add('// 5) 128 -> DMA_DW 宽度转换 u_dma_wide。')
    add('//=================================================================')
    add('wire [M_AXI_ID_WIDTH-1:0]    w128_awid;   wire [31:0] w128_awaddr; wire [7:0] w128_awlen;')
    add('wire [2:0] w128_awsize; wire [1:0] w128_awburst; wire w128_awlock;')
    add('wire [3:0] w128_awcache; wire [2:0] w128_awprot; wire [3:0] w128_awqos;')
    add('wire w128_awvalid; wire w128_awready;')
    add('wire [M_AXI_DATA_WIDTH-1:0]  w128_wdata;  wire [M_AXI_DATA_WIDTH/8-1:0] w128_wstrb;')
    add('wire w128_wlast; wire w128_wvalid; wire w128_wready;')
    add('wire [M_AXI_ID_WIDTH-1:0]    w128_bid;    wire [1:0] w128_bresp; wire w128_bvalid; wire w128_bready;')
    add('wire [M_AXI_ID_WIDTH-1:0]    w128_arid;   wire [31:0] w128_araddr; wire [7:0] w128_arlen;')
    add('wire [2:0] w128_arsize; wire [1:0] w128_arburst; wire w128_arlock;')
    add('wire [3:0] w128_arcache; wire [2:0] w128_arprot; wire [3:0] w128_arqos;')
    add('wire w128_arvalid; wire w128_arready;')
    add('wire [M_AXI_ID_WIDTH-1:0]    w128_rid;    wire [M_AXI_DATA_WIDTH-1:0] w128_rdata;')
    add('wire [1:0] w128_rresp; wire w128_rlast; wire w128_rvalid; wire w128_rready;')
    add('')
    add('wire [2:0] dma_awsize_nc, dma_arsize_nc;')
    #   .UP_RD_PIPE(1):矩阵口比 DRAM 窄时(Tout 8 + 256 位 DRAM,GUI 默认档)升宽读路多笔在途。
    add('axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(M_AXI_DATA_WIDTH), .M_DW(DMA_DW){0}, .UP_RD_PIPE(1)) u_dma_wide'
        .format(', .DBG_PROBE(1)' if ila else ''))
    add('(')
    add('     .clk_i(clk_i) ,.rst_i(rst_i)')
    add('    ,.s_awid_i(w128_awid)     ,.s_awaddr_i(w128_awaddr) ,.s_awlen_i(w128_awlen)')
    add('    ,.s_awsize_i(w128_awsize) ,.s_awburst_i(w128_awburst) ,.s_awvalid_i(w128_awvalid)')
    add('    ,.s_awready_o(w128_awready)')
    add('    ,.s_wdata_i(w128_wdata)   ,.s_wstrb_i(w128_wstrb) ,.s_wlast_i(w128_wlast)')
    add('    ,.s_wvalid_i(w128_wvalid) ,.s_wready_o(w128_wready)')
    add('    ,.s_bid_o(w128_bid)       ,.s_bresp_o(w128_bresp) ,.s_bvalid_o(w128_bvalid) ,.s_bready_i(w128_bready)')
    add('    ,.s_arid_i(w128_arid)     ,.s_araddr_i(w128_araddr) ,.s_arlen_i(w128_arlen)')
    add('    ,.s_arsize_i(w128_arsize) ,.s_arburst_i(w128_arburst) ,.s_arvalid_i(w128_arvalid)')
    add('    ,.s_arready_o(w128_arready)')
    add('    ,.s_rid_o(w128_rid)       ,.s_rdata_o(w128_rdata) ,.s_rresp_o(w128_rresp)')
    add('    ,.s_rlast_o(w128_rlast)   ,.s_rvalid_o(w128_rvalid) ,.s_rready_i(w128_rready)')
    add('    ,.m_awid_o(dma_awid_o)     ,.m_awaddr_o(dma_awaddr_o) ,.m_awlen_o(dma_awlen_o)')
    add('    ,.m_awsize_o(dma_awsize_nc) ,.m_awburst_o(dma_awburst_o) ,.m_awvalid_o(dma_awvalid_o) ,.m_awready_i(dma_awready_i)')
    add('    ,.m_wdata_o(dma_wdata_o)   ,.m_wstrb_o(dma_wstrb_o) ,.m_wlast_o(dma_wlast_o)')
    add('    ,.m_wvalid_o(dma_wvalid_o) ,.m_wready_i(dma_wready_i)')
    add('    ,.m_bid_i(dma_bid_i)       ,.m_bresp_i(dma_bresp_i) ,.m_bvalid_i(dma_bvalid_i) ,.m_bready_o(dma_bready_o)')
    add('    ,.m_arid_o(dma_arid_o)     ,.m_araddr_o(dma_araddr_o) ,.m_arlen_o(dma_arlen_o)')
    add('    ,.m_arsize_o(dma_arsize_nc) ,.m_arburst_o(dma_arburst_o) ,.m_arvalid_o(dma_arvalid_o) ,.m_arready_i(dma_arready_i)')
    add('    ,.m_rid_i(dma_rid_i)       ,.m_rdata_i(dma_rdata_i) ,.m_rresp_i(dma_rresp_i)')
    add('    ,.m_rlast_i(dma_rlast_i)   ,.m_rvalid_i(dma_rvalid_i) ,.m_rready_o(dma_rready_o)')
    add(')')
    add(';')
    add('')


def _emit_done_irq(add):
    """段 6):算子 done 上升沿 → irq_pend / irq_en → intr_o。位号 = 窗口号,宽度 ACC_NWIN。"""
    # ---------- APPEND:算子 done 中断逻辑 —— 与手写 flat 一致,op 无关 ----------
    add('//=================================================================')
    add('// 6) 算子 done 中断逻辑。')
    add('//=================================================================')
    add('reg  [ACC_NWIN-1:0] acc_op_done_d;')
    add('wire [ACC_NWIN-1:0] done_rise = acc_op_done & ~acc_op_done_d;')
    add('reg  [ACC_NWIN-1:0] irq_pend_q;')
    add('reg  [ACC_NWIN-1:0] irq_en_q;')
    add('wire irq_en_wr  = l_accept_wr & (csr_awaddr_i[11:0]==IRQ_EN_OFF);')
    add('wire irq_clr_wr = l_accept_wr & (csr_awaddr_i[11:0]==IRQ_CLR_OFF);')
    add('')
    add('always @(posedge clk_i or posedge rst_i) begin')
    add('    if (rst_i) begin')
    add("        acc_op_done_d <= {ACC_NWIN{1'b0}};")
    add("        irq_pend_q    <= {ACC_NWIN{1'b0}};")
    add("        irq_en_q      <= {ACC_NWIN{1'b0}};")
    add('    end else begin')
    add('        acc_op_done_d <= acc_op_done;')
    add("        irq_pend_q <= (irq_pend_q & ~(irq_clr_wr ? csr_wdata_i[ACC_NWIN-1:0] : {ACC_NWIN{1'b0}})) | done_rise;")
    add('        if (irq_en_wr) irq_en_q <= csr_wdata_i[ACC_NWIN-1:0];')
    add('    end')
    add('end')
    add('')
    add('assign intr_o = |(irq_pend_q & irq_en_q);')
    add('')


def gen(ops, module_name, bus_dw=DEFAULT_BUS_DW,
        disable_guards=None, ila=False, arr_macros=False, narrow_acc_dw=False, rd512=False):
    """生成【平铺版】加速器顶层(镜像手写 aivado_acc_flat.v,但参数化到任意算子子集)。

    结构一层化:CSR-intercept FSM / MMIO-ctrl / 控制 crossbar / N 个算子 /
    per-op resizer / 数据 xbar / u_rsz_out / u_dma_wide / IRQ 边沿检测 全部平铺同级。
    对外端口:clk_i/rst_i + csr_* + mem_* + dma_* + intr_o。片上 mem 口不上顶层,而是
    u_acc_mmio 驱动的内部 acc_mem* 总线,直连算子。

    per-op 循环体:控制 xbar 声明+例化 / d_*、d{k}_*、b_* 数据通路声明 / 算子例化 /
      per-op resizer / 辅助信号旁路 / 数据 xbar。

    bus_dw:保留签名兼容;平铺版内部统一总线宽恒 = ACC_DW(= `AXI_DAT_WIDTH),
      再由 u_rsz_out 收到 128、u_dma_wide 收到 DMA_DW,与手写 flat 顶层一致。
    rd512(--rd512):把手写顶层里「矩阵组 GEMM 宽装载 / MX 读口走平台 512 位读口 dmax_*」那几段也发出来
      (全部包在 `ifdef ACC_RD512 / ACC_GEMM_WT_RD512 / ACC_MX_RD512 里)。缺省 False:生成的文件和以前逐字节相同。
    """
    if rd512:
        _check_rd512(ops)
    N = len(ops)
    # 窗口空间 NWIN = 最大窗口号 + 1(算子组一个单元占几个窗口,所以 NWIN 一般大于 N)。
    #   done / 中断的位号 = 窗口号,宽度同 NWIN。
    NWIN = max(w for op in ops for _, _, w in ctrl_ports(op)) + 1
    SELW = sel_w(NWIN)
    L = []
    add = L.append
    # 平铺版内部统一总线宽恒 = ACC_TOP_DW = ACC_DW(= `AXI_DAT_WIDTH),与手写 flat 一致。
    #   per-op resizer 把各算子天然宽收/直到 ACC_TOP_DW;数据 xbar 在此宽上 N→1 仲裁;
    #   之后 u_rsz_out(ACC_DW→128)→ u_dma_wide(128→DMA_DW)。
    BUS = 'ACC_TOP_DW'

    # 收集所有 mem 口(按算子顺序),仅用于把「本子集实际用到」的 mem 索引连到算子。
    #   u_acc_mmio 恒引出全 8 个 mem 口(与手写 flat 一致);未被算子用到的挂空。
    used_mem_idx = set()
    for op in ops:
        for m in op["mems"]:
            used_mem_idx.add(m["idx"])

    # ======== 以下按【生成文件自上而下的顺序】逐段发射,每段一个 _emit_* helper(定义就在本函数上方)。
    #          想知道生成的 .v 长什么样,读这张目录即可;想改某一段,去改对应的 helper。 ========
    # ---- 文件头 + module 声明 ----
    _emit_includes_and_width_macros(add, ops, arr_macros, rd512)   # `include + CI8_ARR_* / MX_ / EL_ 位宽宏链
    _emit_banner_comment(add, ops, module_name, N, SELW)      # 头注释:重生成命令 + 控制窗口对照表
    _emit_module_ports(add, module_name, N,                   # module 参数表 + 对外端口表
                       conv512=_has_conv_wt_rd512(ops),       #   (含 convint8 时多一组 `ifdef ACC_RD512 的 dmax_*;
                       rd512=rd512)                           #    --rd512 时也是这一组,给矩阵组 / MX 用)
    _emit_rst_and_acc_dw(add, narrow_acc_dw, ops)             # rst_n + localparam ACC_DW(有显式档时取最宽)
    # ---- 1) / 2):外壳前半(不看算子是谁,只随算子个数 N)----
    _emit_csr_intercept(add, NWIN)                            # 1) CSR intercept FSM + acc_op_done 声明
    _emit_mmio_ctrl(add)                                      # 2) acc_mem* 线 + u_acc_mmio
    # ---- 3) 加速器主体:控制 xbar → 算子 → per-op resizer → 数据 xbar ----
    _emit_acc_top_banner(add)                                 # 3) 抬头注释 + localparam ACC_TOP_DW
    _emit_ctrl_xbar(add, NWIN)                                # c_* 线 + u_ctrl_xbar(1→NWIN)
    _emit_gap_window_stubs(add, ops, NWIN)                    # 没有算子的控制窗口接 stub
    _emit_op_axi_flat_decls(add, N)                           # d_*:算子 M_AXI 控制/地址类 flatten 线
    _emit_ila_debug_wires(add, ops, ila)                      # --ila:mark_debug 探针线
    _emit_op_axi_data_decls(add, ops)                         # d{k}_wdata/rdata/wstrb:per-op 天然宽
    _emit_bus_decls(add, N, BUS)                              # b_*:resizer 之后、统一总线宽的 flatten 线
    _emit_op_instances(add, ops, disable_guards, arr_macros, rd512)  # N 个算子例化(+ DISABLE_* 守卫与 stub)
    _emit_conv_rd512(add, ops, disable_guards)                # 含 convint8 时:dmax_* 的去向(`ifdef ACC_RD512)
    if rd512:
        _emit_rd512(add, ops, disable_guards)                 # --rd512:dmax_* 归矩阵组 GEMM 宽装载 / MX 读口(`ifdef ACC_RD512)
    #   (acc_op_done 宽度跟着窗口数走,这里不给 acc_op_done[N..4] 补 tie-0:N<5 时那是越界赋值,
    #    仿真报 SELRANGE / MULTIDRIVEN,综合报 Synth 8-324。)
    _emit_op_resizers(add, ops, BUS, disable_guards)          # u_rsz_k:算子天然宽 → 统一总线宽
    _emit_aux_bypass(add)                                     # awlock/awcache/... 绕过 resizer 直连
    _emit_data_xbar(add, ops, N, BUS, disable_guards)         # XAW_k + u_data_xbar(N→1)→ accw_*
    # ---- 4) / 5) / 6):外壳后半(与算子集合无关)----
    _emit_dwconv(add)                                         # 4) accw_* 线 + u_rsz_out(ACC_DW→128)
    _emit_dma_wide(add, ila)                                  # 5) w128_* 线 + u_dma_wide(128→DMA_DW)
    _emit_done_irq(add)                                       # 6) done 上升沿 → irq_pend/irq_en → intr_o
    add('endmodule')
    return '\n'.join(L) + '\n'

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--keys', help='算子 key 列表(逗号分隔,如 conv,elem,matrix;GUI 用这个)')
    ap.add_argument('--tout', help='per-op Tout 覆盖 JSON,如 \'{"conv":16}\'(只对已参数化核生效;'
                                   '缺省/未列出的算子继承全局宏 `Tout)')
    ap.add_argument('--tin', help='per-op base_Tin 覆盖 JSON,如 \'{"conv":32}\'(只对 conv/convint8 生效;'
                                  '约束 Tout<=Tin<=2*Tout;缺省/未列出继承全局 `base_Tin)')
    ap.add_argument('--buf', help='per-op 数据缓存容量覆盖 JSON,如 '
                                  '\'{"conv":{"dat_buf_log2bits":21,"dat_bram_num":2}}\'(只对已参数化核生效)')
    ap.add_argument('--win', help='per-op 控制窗口(CSR 窗口)显式指定 JSON,如 \'{"convint8":10}\''
                                  '(基址 = 0x96000000 + win*0x40000,合法 0..15,不能重复;matrix / elem / convdw '
                                  '的窗口是固定的;未列出的算子按 keys 顺序填最小空闲窗口;空窗口自动补 stub)')
    ap.add_argument('--fmt', help='格式掩码 JSON,如 \'{"mx":{"WT_FMT_SET":"16\'h3080"}}\'(参数名见 ops_builtin.json 的 '
                                  'fmt_params;只在选的格式超出交付的选择时给,写成例化参数;未列出的算子用壳的默认掩码)')
    ap.add_argument('--bus-dw', type=int, default=DEFAULT_BUS_DW,
                    help='保留兼容,不影响生成的 RTL:平铺顶层内部数据总线恒 = ACC_DW(由 Tout 档决定),'
                         '见 gen() 头注;也不会写成 M_AXI_DATA_WIDTH 字面量。')
    ap.add_argument('--ops', help='外部算子清单 JSON(缺省用内置 DEFAULT_OPS)')
    ap.add_argument('--narrow-acc-dw', action='store_true',
                    help='ACC_DW 加 `ifdef CI8_NARROW_ACC 变体(全 INT8 build 用 INT8 原生宽公共总线)。')
    ap.add_argument('--disable-guards', nargs='?', const='ALL', default=None,
                    metavar='KEYS',
                    help='给指定算子(逗号分隔;不带值=全部)的例化包一层 `ifndef DISABLE_<KEY>,'
                         '`else 分支给窗口 stub + mem/done/b_* tie-off。一份顶层即可服务多种 '
                         'build(如 CNN build 用 +define+DISABLE_CONV/ELEM/MATRIX 裁掉不用的算子)。')
    ap.add_argument('--rd512', action='store_true',
                    help='发射平台 512 位读口 dmax_*(`ifdef ACC_RD512)和它在本顶层里的接线:矩阵组 GEMM 的宽装载'
                         '(ACC_GEMM_WT_RD512)、MX 的 512 位读口(ACC_MX_RD512),两家都在时加 axi_rd_arb2_rr;接法照手写 '
                         'aivado_acc_flat.v。要有 matrix 或 mx,不能和 convint8 同用(卷积的 512 位装载含 convint8 时自动带)。'
                         '不带这个开关,生成的文件不变。')
    ap.add_argument('--ila', action='store_true',
                    help='发射 ILA 调试线(mark_debug)+ u_dma_wide 的 .DBG_PROBE(1)。')
    ap.add_argument('--arr-macros', action='store_true',
                    help='INT8 算子阵列尺寸走显式宏 CI8_ARR_TOUT/CI8_ARR_TIN(默认 = `Tout),'
                         '不吃 TOP_defines 与 CONV_defines 里 base_Tin 的歧义。')
    ap.add_argument('-o', '--out', help='输出 .v 文件名(缺省 aivado_acc_flat_gen.v)')
    ap.add_argument('-m', '--module', help='生成的模块名(缺省 aivado_acc_flat)')
    args = ap.parse_args()

    tout_map = {}
    if args.tout:
        tout_map = {k: int(v) for k, v in json.loads(args.tout).items()}
    tin_map = {}
    if args.tin:
        tin_map = {k: int(v) for k, v in json.loads(args.tin).items()}
    buf_map = {}
    if args.buf:
        buf_map = json.loads(args.buf)
    win_map = {}
    if args.win:
        win_map = {k: int(v) for k, v in json.loads(args.win).items()}
    fmt_map = json.loads(args.fmt) if args.fmt else {}

    ops = DEFAULT_OPS
    if args.keys:
        ops = ops_from_keys([k.strip() for k in args.keys.split(',') if k.strip()],
                            tout_map=tout_map, buf_map=buf_map, tin_map=tin_map, win_map=win_map,
                            fmt_map=fmt_map)
    elif args.ops:
        with open(args.ops) as f:
            ops = json.load(f)
    elif tout_map or tin_map or buf_map or win_map or fmt_map:
        ops = ops_from_keys(DEFAULT_KEYS, tout_map=tout_map, buf_map=buf_map, tin_map=tin_map,
                            win_map=win_map, fmt_map=fmt_map)
    N = len(ops)
    # 平铺版:默认模块名 = aivado_acc_flat(与手写 flat 顶层一致);默认输出 = aivado_acc_flat_gen.v。
    #   导出/GUI 侧可用 -m / -o 覆盖为 per-export 名。
    module_name = args.module or 'aivado_acc_flat'
    out = args.out or 'aivado_acc_flat_gen.v'

    _dg = None
    if args.disable_guards:
        _dg = ({o.get('key') for o in ops} if args.disable_guards == 'ALL'
               else {x.strip() for x in args.disable_guards.split(',') if x.strip()})
    text = gen(ops, module_name, bus_dw=args.bus_dw,
               disable_guards=_dg, ila=args.ila, arr_macros=args.arr_macros,
               narrow_acc_dw=args.narrow_acc_dw, rd512=args.rd512)
    #   ：必须显式 encoding/newline —— 原生 Windows Python 默认 cp1252，
    #     写含中文注释的生成文件会抛 UnicodeEncodeError，而 open(p,"w") 在抛之前
    #     **已经把文件截成 0 字节**：在 Windows 上跑一次这个生成器，就毁掉 src/ 里
    #     那份入库 RTL（单一真相源）。newline 同样必要，否则生成物变 CRLF、整文件 diff。
    with io.open(out, 'w', encoding='utf-8', newline='\n') as f:
        f.write(text)
    #   这一行会出现在导出日志里([顶层] 那一行),跟着 AIVADO_LANG 走(见 scripts/aivado_i18n.py;这里只有一句,不引那个模块)
    _en = os.environ.get('AIVADO_LANG', '').strip().lower().startswith('en')
    print(('generated {0} (module {1}, N={2} operators, BUS_DW={3})' if _en else
           '生成 {0}(module {1},N={2} 算子,BUS_DW={3})').format(out, module_name, N, args.bus_dw))

if __name__ == '__main__':
    main()
