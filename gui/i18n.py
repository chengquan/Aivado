# -*- coding: utf-8 -*-
"""GUI 中英双语(i18n)。默认英语。
用法:UI 文字包一层 T("中文原文") —— 英语模式返回字典里的英文,中文模式返回原文(key 本身)。
切换:set_lang("en"|"zh");查询:current_lang()。
字典 key = 中文原文(代码里保留中文当 key,最小侵入);value = 英文。
新增 UI 文字:直接 T("新中文"),漏翻则英语模式回落显示中文(不崩,提醒补翻)。
"""

_LANG = "en"   # 默认英语

def set_lang(lang):
    global _LANG
    _LANG = "zh" if lang == "zh" else "en"

def current_lang():
    return _LANG

import re as _re
# 剥离渲染不出的彩色 emoji(WSLg 等无 emoji 字体环境会显示成 □ 豆腐块)。
#   只剥彩色 emoji 区段;保留普通符号 → ↔ ⚠(常规字体都有)。
_EMOJI = _re.compile(
    "[\U0001F300-\U0001FAFF\U00002700-\U000027BF\U0001F000-\U0001F0FF"
    "\U00002600-\U000026FF\U0001F1E6-\U0001F1FF\U0000FE00-\U0000FE0F\U00002B00-\U00002BFF]")
_EMOJI_SP = _re.compile(_EMOJI.pattern + "+ ")

def _strip_emoji(s):
    #   连 emoji 后面紧跟的一个空格一起去掉:只去 emoji 的话,「点 '🔧 Check AXI Params'」会成
    #   「' Check AXI Params'」,引号后面多一个空格。
    return _EMOJI.sub("", _EMOJI_SP.sub("", s)).replace("  ", " ").strip()

def T(s):
    """翻译:英语模式查表(缺则回落原文),中文模式直接返回原文。两种都剥掉彩色 emoji。"""
    out = s if _LANG == "zh" else _EN.get(s, s)
    return _strip_emoji(out)

# 中文原文 → 英文。技术术语/emoji/占位符/HTML 原样保留。
_EN = {
    # ---- 工具栏按钮 / 菜单 ----
    "添加 IP ▾": "Add IP ▾",
    "打开示例 ▾": "Open Example ▾",
    # ---- 文件菜单(新建/保存/打开工程).quan ----
    "文件 ▾": "File ▾",
    "🆕 新建工程(空白画布)": "🆕 New Project (blank canvas)",
    "💾 保存工程…": "💾 Save Project…",
    "📂 打开工程…": "📂 Open Project…",
    "保存工程": "Save Project",
    "打开工程": "Open Project",
    "保存失败": "Save Failed",
    "打开失败": "Open Failed",
    "Aivado 工程 (*.{ext});;所有文件 (*)": "Aivado Project (*.{ext});;All Files (*)",
    "已保存工程 → {p}": "Project saved → {p}",
    "已打开工程 ← {p}": "Project opened ← {p}",
    "不是有效的 Aivado 工程文件": "Not a valid Aivado project file",
    # ---- 内置示例名(Open Example ▾ 下拉)----
    "★TinyStories LLM (matrix+elem+pool, Tout16)": "★TinyStories LLM (matrix+elem+pool, Tout16)",
    "MNIST 全硬件链 (convint8 + pool)": "MNIST all-HW chain (convint8 + pool)",
    "五算子全集 (conv+convint8+elem+matrix+pool)": "All 5 ops (conv+convint8+elem+matrix+pool)",
    "仅 ConvInt8 (最小单算子)": "ConvInt8 only (minimal single op)",
    "★混合档:Conv=16(256→128) 其余=8 直连": "★Mixed tier: Conv=16(256→128), rest=8 direct",
    "★宽路 DRAM_DW=256(方案②)": "★Wide path DRAM_DW=256 (plan ②)",
    "🧹 整理布局": "🧹 Tidy Layout",
    "📊 DSE 设计空间探索": "📊 Design Space Exploration",
    "🗺 加速器地址映射": "🗺 Accelerator Address Map",
    "➕ 注册新算子(登记自动化)": "➕ Register New Op (Automation)",
    "AXI 参数检查（编译式）": "AXI Parameter Check (compile-style)",
    "➕ 注册新算子": "➕ Register New Op",
    "📂 从 JSON 导入": "📂 Import from JSON",
    "🆕 空白画布": "🆕 Blank Canvas",
    "📦 导出工程": "📦 Export Project",
    "👁 预览配置": "👁 Preview Config",
    "🗺 地址映射": "🗺 Address Map",
    "🔧 检查 AXI 参数": "🔧 Check AXI Params",
    "适配视图 (F)": "Fit View (F)",
    "🔍 钻入算子 (X)": "🔍 Drill Into Op (X)",
    "⬆ 返回主体 (Z)": "⬆ Back to Top (Z)",
    "📊 DSE": "📊 DSE",
    "🗺 地址": "🗺 Map",
    "适配 (F)": "Fit (F)",
    "🔍 钻入 (X)": "🔍 Drill (X)",
    "⬆ 返回 (Z)": "⬆ Back (Z)",
    "关闭": "Close",

    # ---- 窗口 / 面板标题 ----
    "Aivado — 拖块搭 AI SoC": "Aivado — Compose AI SoC by Blocks",
    "节点参数(双击节点编辑)": "Node Parameters (double-click a node to edit)",
    "生成结果 / 配置预览": "Generated Output / Config Preview",

    # ---- 状态栏 / 提示 / 消息 ----
    "从「添加 IP」放节点 → 连成链路 → 「导出工程」产出可独立验证的工程。":
        "Place nodes via 'Add IP' → wire them up → 'Export Project' yields a standalone verifiable project.",
    "已在内部子图 — 按 Z 返回主体工程": "Inside sub-graph — press Z to return to the top project",
    "先选中一个算子节点,再按 X 看它的内部架构":
        "Select an operator node first, then press X to view its internal architecture",
    "空白画布:已放 RISC-V + DRAM 底座。从「添加 IP」拖 crossbar/resizer/算子,":
        "Blank canvas: RISC-V + DRAM base placed. Drag crossbar/resizer/ops from 'Add IP',",
    "⚠ 连线两端位宽不等(%db ↔ %db):连线保留,记得「🔧 检查 AXI 参数」核对或插 resizer":
        "⚠ Width mismatch across link (%db ↔ %db): link kept; run '🔧 Check AXI Params' or insert a resizer",
    "✗ 连接被拒:": "✗ Connection rejected: ",
    "⚠ 位宽 %s 不支持(只支持 %s);IP 按最近合法值处理":
        "⚠ Width %s unsupported (only %s); IP snapped to nearest legal value",
    "⚠ 改位宽后有 %d 处两端不匹配(连线保留);点「🔧 检查 AXI 参数」查看全部":
        "⚠ After width change, %d mismatches remain (links kept); click '🔧 Check AXI Params' for all",
    "📂 已从 JSON 导入算子": "📂 Operator imported from JSON",
    "已返回主体工程。": "Returned to the top project.",
    "❌ 导出失败": "❌ Export failed",
    "把画布上所有节点按标准列式布局重新排开(零重叠),修节点挤在一起":
        "Re-arrange all nodes into standard column layout (no overlap); fixes crowded nodes",
    "提示：选中算子后按 <b>X</b> 看内部子图、按 <b>Z</b> 返回。":
        "Tip: select an op then press <b>X</b> for its sub-graph, <b>Z</b> to return.",

    # ---- 注册新算子对话框(占位提示) ----
    "op_key,如 myconv(合法标识符)": "op_key, e.g. myconv (valid identifier)",
    "AXI 壳模块名,如 myconv_shell": "AXI shell module name, e.g. myconv_shell",
    "例化实例名,如 u_myconv": "Instance name, e.g. u_myconv",
    "(可选)节点显示名": "(optional) node display name",
    "算子核源目录(src/operator 下),如 ops/myconv": "Op core source dir (under src/operator), e.g. ops/myconv",
    "AXI 壳文件(src/operator 下),如 ops/myconv/myconv_shell.v":
        "AXI shell file (under src/operator), e.g. ops/myconv/myconv_shell.v",
    "(可选)专用 MCIF 文件名关键字,默认=op_key": "(optional) dedicated MCIF filename keyword, default = op_key",
    "私有 SRAM:idx:aw:dw,多个逗号隔,如 6:13:128。无则留空":
        "Private SRAM: idx:aw:dw, comma-separated, e.g. 6:13:128. Leave blank if none",
    "(可选)互斥算子 key,逗号隔(抢同片 mem 时填)":
        "(optional) mutually-exclusive op keys, comma-separated (fill when sharing on-chip mem)",
    "自包含 tb 目录名,默认 tb_<op_key>": "Self-contained tb dir name, default tb_<op_key>",
    "(可选)核 Tout 参数名,如 MYOP_TOUT → 出「阵列 Tout」下拉。留空=无旋钮":
        "(optional) core Tout param name, e.g. MYOP_TOUT → shows 'Array Tout' dropdown. Blank = no knob",
    "把<b>已写好</b>的算子登记进 GUI(不生成 RTL)。算子 RTL 需:\\n":
        "Register an <b>already-written</b> operator into the GUI (no RTL generated). The op RTL needs:\\n",
    "<b>可调旋钮(可选)</b> —— 缓存/子功能等复杂旋钮请手编 custom_ops.json(见头注释):":
        "<b>Tunable knobs (optional)</b> — for cache/sub-feature complex knobs, edit custom_ops.json by hand (see header):",

    # ---- 节点属性面板内说明(HTML) ----
    "等宽直通(0开销)": "Equal-width passthrough (zero cost)",
    "<b>32(零回归基线)</b>:加速器 128→32 经 32b axi4_arb 合流 → 32b DRAM。逐位等价历史结构。":
        "<b>32 (zero-regression baseline)</b>: accelerator 128→32 via 32b axi4_arb → 32b DRAM. Bit-exact to legacy.",
    "= 自动分配(按画布顺序填最小空闲窗口)":
        "= auto-assign (fill lowest free window by canvas order)",
    "<b>32</b> (固定,CPU/boot 合并流)": "<b>32</b> (fixed, CPU/boot merged stream)",
    "<b>128</b> (固定)": "<b>128</b> (fixed)",
    "<b>axi_arb_wide (2→1)</b> 固定 2 inport": "<b>axi_arb_wide (2→1)</b> fixed 2 inports",
    "in0=CPU 升宽流(u_cpu_upsizer) · in1=加速器宽 DMA(u_dma_wide)":
        "in0 = CPU upsized stream (u_cpu_upsizer) · in1 = accelerator wide DMA (u_dma_wide)",
    "<i>⚠ 仅展示/标注用:导出时 resizer 的 S_DW/M_DW 由生成器【自动】从各算子 Tout + ":
        "<i>⚠ Display/annotation only: on export, resizer S_DW/M_DW are set <b>automatically</b> by the generator from each op's Tout + ",
    "<b>32</b> (AXI4-Lite,控制面固定)": "<b>32</b> (AXI4-Lite, control-plane fixed)",
    "<i>★可手动加减口(像 Vivado 加 master/slave)。每个口接一个算子。":
        "<i>★ Add/remove ports manually (like adding master/slave in Vivado). Each port connects one operator.",
    "<b>axi4_arb (3→1, 32b)</b> 固定": "<b>axi4_arb (3→1, 32b)</b> fixed",
    "0=JTAG调试 · 1=cpu_d(访存) · 2=cpu_i(取指)(加速器旁路,不进 arb)":
        "0 = JTAG debug · 1 = cpu_d (data) · 2 = cpu_i (fetch) (accelerator bypasses arb)",
    "<b>32</b> (全 32b)": "<b>32</b> (all 32b)",
    "<i>SoC 固定 4 inport 仲裁器,结构不可配(只读)。</i>":
        "<i>SoC fixed 4-inport arbiter; structure not configurable (read-only).</i>",
    "<i>顶层 biriscv_soc #(.DRAM_DW)→soc→aivado_acc_flat #(.DMA_DW(DRAM_DW))。":
        "<i>Top: biriscv_soc #(.DRAM_DW) → soc → aivado_acc_flat #(.DMA_DW(DRAM_DW)).",
    "⚠️ <b>实验性</b>:该核高 Tout 档输出未验证。":
        "⚠️ <b>Experimental</b>: this core's high-Tout output is unverified.",
    "<i>权重 BRAM 个数随 Tout 公式联动自动缩放;缓存总容量可在下方单独设。</i>":
        "<i>Weight BRAM count auto-scales with Tout formula; total cache size set separately below.</i>",
    "<i>该核暂未做独立 Tout 参数化（跟全局档），阵列尺寸不可单独配。</i>":
        "<i>This core is not independently Tout-parameterized (follows global tier); array size not separately configurable.</i>",
    "<b>片上缓存</b>(按硬件 SRAM 资源调,独立于 Tout):":
        "<b>On-chip cache</b> (tune per hardware SRAM resources, independent of Tout):",
    "<i>导出/驱动按此设 pooling_method:max=1(LeNet 常用) · min=0 · avg=2。</i>":
        "<i>Export/driver set pooling_method accordingly: max=1 (common in LeNet) · min=0 · avg=2.</i>",

    # ---- 复选框 / 选项 ----
    "对外 M_AXI 紧密 INT8(8×Tout);不勾=FP16 路 16×Tout":
        "External M_AXI packed INT8 (8×Tout); unchecked = FP16 path 16×Tout",
    "核有 ResAdd 残差旁路(出复选框)": "Core has ResAdd residual bypass (shows checkbox)",
    "核已引出 done_o(接 CSR done + 中断)": "Core exposes done_o (to CSR done + interrupt)",
    "启用 ResAdd 残差加 (conv + INT8 残差)": "Enable ResAdd residual (conv + INT8 residual)",

    # ---- 错误 / 消息标题 ----
    "算子已存在": "Operator already exists",
    "算子互斥": "Operators mutually exclusive",
    "整理布局": "Tidy Layout",
    "CSR 窗口配置非法": "Illegal CSR window config",
    "地址映射": "Address Map",
    "格式错": "Format error",
    "校验未通过": "Validation failed",
    "写入失败": "Write failed",
    "已写入但需重启": "Written, restart required",
    "读取失败": "Read failed",
    "算子": "Operators",
    "互联与底座": "Interconnect and base SoC",
    "❌ 没有导出:画布上有 %d 个必须先修的错误": "❌ Not exported: the canvas has %d error(s) that must be fixed first",
    "导出前的检查没能跑完:%s": "The pre-export check could not finish: %s",
    "这个 JSON 不是算子描述文件。": "This JSON is not an operator description file (it should map operator names to operator descriptions; see gui/examples/dummy_op.json).",
    "全部未通过校验": "All failed validation",
    "导入完成": "Import complete",
    "空画布": "Blank canvas",
    "Tout 档位非法组合": "Illegal Tout tier combination",
    "base_Tin 档位非法": "Illegal base_Tin tier",
    "导出成功": "Export succeeded",

    # ---- 节点名(NODE_NAME) ----
    "控制 crossbar common_axi_lite_xbar_1ton": "Control crossbar common_axi_lite_xbar_1ton",
    "数据 crossbar axi_xbar_Nto1": "Data crossbar axi_xbar_Nto1",
    "per-op 位宽转换器 axi_width_resizer (u_rsz_k)": "Per-op width resizer axi_width_resizer (u_rsz_k)",
    "仲裁后位宽转换器 axi_width_resizer (u_rsz_out)": "Post-arb width resizer axi_width_resizer (u_rsz_out)",
    "加速器 DMA 末级 axi_width_resizer (u_dma_wide, 128→DRAM_DW)":
        "Accelerator DMA final resizer axi_width_resizer (u_dma_wide, 128→DRAM_DW)",
    "SoC 仲裁器 axi4_arb (3→1, 32b)": "SoC arbiter axi4_arb (3→1, 32b)",
    "CPU 升宽器 axi_width_resizer (u_cpu_upsizer, 32→DRAM_DW)":
        "CPU upsizer axi_width_resizer (u_cpu_upsizer, 32→DRAM_DW)",
    "宽仲裁器 axi_arb_wide (2→1, DRAM_DW)": "Wide arbiter axi_arb_wide (2→1, DRAM_DW)",
    "片外 DRAM (off-chip)": "Off-chip DRAM",
    "biRISC-V SoC (底座)": "biRISC-V SoC (base)",

    # ---- 端口名 ----
    "算子 M_AXI (S_DW)": "Op M_AXI (S_DW)",
    "总线 M_AXI (M_DW)": "Bus M_AXI (M_DW)",
    "总线 (ACC_DW)": "Bus (ACC_DW)",
    "SoC 总线 (128)": "SoC bus (128)",
    "→ 宽 arb in1 (DRAM_DW)": "→ wide arb in1 (DRAM_DW)",
    "CPU/boot 合并流 (32b)": "CPU/boot merged stream (32b)",
    "→ 宽 arb (DRAM_DW)": "→ wide arb (DRAM_DW)",
    # ---- 定理前提登记表(models/premise_check.py)----
    "定理前提不满足": "Theorem premise violated",
    "无形式化保证(这个算子没有 Lean 模型;导出工程的 README 会标出来)":
        "No formal guarantee (this operator has no Lean model; the exported README says so)",
    "要有形式化保证:在 gui/custom_ops.json 里给这个算子加 formal 块(lean_module / theorems / vectors),见 docs/定理前提登记表.md":
        "For a formal guarantee add a formal block (lean_module / theorems / vectors) to this operator in gui/custom_ops.json; "
        "see docs/定理前提登记表.md",
    "按定理前提算 DRAM_DW 失败,用缺省 %s": "Could not derive DRAM_DW from the theorem premises; using the default %s",
    "⚠ 没有形式化保证的算子(登记里写了 no_formal_guarantee):":
        "⚠ Operators without a formal guarantee (no_formal_guarantee is set):",
}

# ---- 第二批:节点名 / 端口名 / 属性 label / 内部标题(含插值占位符,保留 {}/%d/符号)----
_EN.update({
    # 属性面板 label
    "位置": "Position", "映射": "Mapping", "互斥": "Mutex", "接口": "Interface",
    "说明": "Notes", "状态": "Status", "结构": "Structure", "约束": "Constraint",
    "数据通路": "Datapath", "地址窗口": "Address Window", "控制窗口": "Control Window",
    "当前配置": "Current Config", "CSR 基址": "CSR Base", "AXI 位宽": "AXI Width",
    "私有 SRAM": "Private SRAM", "M_AXI 位宽": "M_AXI Width", "S_AXI 位宽": "S_AXI Width",
    "inport 映射": "inport Mapping", "数据位宽 DRAM_DW": "Data Width DRAM_DW",
    "(双击算子配置)": "(double-click op to configure)",
    "ResAdd 残差加": "ResAdd residual", "下游(随 DRAM_DW)": "Downstream (follows DRAM_DW)",
    # 属性 value / 端口/结构说明
    "地址 32b / 数据 32b(全 32b)": "addr 32b / data 32b (all 32b)",
    "地址 32b / 数据 = DRAM_DW(全宽)": "addr 32b / data = DRAM_DW (full width)",
    "地址 32b / 数据 32b (AXI4-Lite)": "addr 32b / data 32b (AXI4-Lite)",
    "地址 32b / 数据 32b (AXI4-Lite,控制面)": "addr 32b / data 32b (AXI4-Lite, control-plane)",
    "地址 32b / 数据 = DRAM_DW (32/64/128/256 可配)": "addr 32b / data = DRAM_DW (32/64/128/256 configurable)",
    "地址 32b / 数据 = DATA_WIDTH(可配 32/64/128/256,须=总线宽 BUS_DW)":
        "addr 32b / data = DATA_WIDTH (configurable 32/64/128/256, must = bus width BUS_DW)",
    "数据地址由 CSR 配的 read/write_base_addr 决定":
        "Data address determined by CSR read/write_base_addr",
    # 端口/结构(带占位符)
    "N 进 1 出 (N→1)": "N in 1 out (N→1)", "1 进 N 出 (1→N)": "1 in N out (1→N)",
    "2 进 1 出 (2→1, 固定;2 个独立 inport)": "2 in 1 out (2→1, fixed; 2 independent inports)",
    "3 进 1 出 (3→1, 固定;只合 CPU 三路,加速器旁路)":
        "3 in 1 out (3→1, fixed; merges 3 CPU paths only, accelerator bypasses)",
    "S_AXI 1 in(控制 32b) · M_AXI 1 out(数据 %db)":
        "S_AXI 1 in (control 32b) · M_AXI 1 out (data %db)",
    "扇入 N = N_MST = 算子数(≤4);固定优先级仲裁,ID 高位打来源":
        "Fan-in N = N_MST = op count (≤4); fixed-priority arb, source tagged in ID high bits",
    "永远在,不可裁。取指(cpu_i)+访存(cpu_d)+JTAG 调试(dbg)各一路进 arb":
        "Always present, not removable. fetch (cpu_i) + data (cpu_d) + JTAG debug (dbg), one each into arb",
    "配置流 32b(AXI4-Lite) · 取指/访存/JTAG 32b → 经 axi4_arb 汇 DRAM":
        "Config stream 32b (AXI4-Lite) · fetch/data/JTAG 32b → merged to DRAM via axi4_arb",
    "0=JTAG调试 · 1=cpu_d(访存) · 2=cpu_i(取指) → outport→升宽器→2→1宽arb→DRAM。":
        "0 = JTAG debug · 1 = cpu_d (data) · 2 = cpu_i (fetch) → outport→upsizer→2→1 wide arb→DRAM.",
    "in0=CPU 升宽流(u_cpu_upsizer 32→DRAM_DW) · in1=加速器宽 DMA(u_dma_wide 128→DRAM_DW) ":
        "in0 = CPU upsized (u_cpu_upsizer 32→DRAM_DW) · in1 = accel wide DMA (u_dma_wide 128→DRAM_DW) ",
    "DRAM_DW=32:加速器 128→32 经 32b axi4_arb 合流(零回归);":
        "DRAM_DW=32: accelerator 128→32 merged via 32b axi4_arb (zero-regression);",
    "片外 (off-chip,tb=axi4_ram_wide #(.DATA_WIDTH(DRAM_DW)))":
        "Off-chip (tb = axi4_ram_wide #(.DATA_WIDTH(DRAM_DW)))",
    "合并出 BUS_DW 总线 → 仲裁后 resizer u_rsz_out(在平铺顶层 aivado_acc_flat 内)。":
        "Merges to BUS_DW bus → post-arb resizer u_rsz_out (inside flattened top aivado_acc_flat).",
    # 算子核节点名(ops_builtin.json)
    "Conv 核 (独立 AXI)": "Conv core (standalone AXI)",
    "ConvInt8 核 (INT8×INT8, 独立 AXI)": "ConvInt8 core (INT8×INT8, standalone AXI)",
    "Elementwise (独立 AXI)": "Elementwise (standalone AXI)",
    "Matrix (含 Softmax/LN/CHpool/MVM/MVMtrp)": "Matrix (Softmax/LN/CHpool/MVM/MVMtrp)",
    "Pool 核 (INT8 空间池化, 独立 AXI)": "Pool core (INT8 spatial pooling, standalone AXI)",
    # 带插值的(保留 {})
    "CSR窗口={_w}": "CSR window={_w}",
    "保留 {label}": "Keep {label}",
    " · 数据 {dw_txt}": " · data {dw_txt}",
    "{key} 核 (独立 AXI)": "{key} core (standalone AXI)",
    "与 ": "with ",
})

# ---- 第三批:端口显示名(连线键不动,只翻显示)+ 剩余属性 value ----
_EN.update({
    "配置流 (→CSR, 32b)": "Config (→CSR, 32b)",
    "取指 cpu_i (→arb, 32b)": "Fetch cpu_i (→arb, 32b)",
    "访存 cpu_d (→arb, 32b)": "Data cpu_d (→arb, 32b)",
    "JTAG调试 dbg (→arb inport0, 32b)": "JTAG dbg (→arb inport0, 32b)",
    "CPU slave (AXI4-Lite, 32b)": "CPU slave (AXI4-Lite, 32b)",
    "S_AXI (CSR 控制口)": "S_AXI (CSR control)",
    "M_AXI (DMA 数据口)": "M_AXI (DMA data)",
    "DRAM master×1 (→升宽器→2→1宽arb, 32b)": "DRAM master×1 (→upsizer→2→1 wide arb, 32b)",
    "in0 CPU升宽 (DRAM_DW)": "in0 CPU upsized (DRAM_DW)",
    "in1 加速器宽DMA (DRAM_DW)": "in1 accel wide DMA (DRAM_DW)",
    "inport[0] JTAG调试 (32b)": "inport[0] JTAG debug (32b)",
    "inport[1] cpu_d 访存 (32b)": "inport[1] cpu_d data (32b)",
    "inport[2] cpu_i 取指 (32b)": "inport[2] cpu_i fetch (32b)",
    # RiscvSocNode 属性 value
    "配置流 32b(AXI4-Lite) · 取指/访存/JTAG 32b → 经 axi4_arb 汇 DRAM":
        "Config 32b (AXI4-Lite) · fetch/data/JTAG 32b → merged to DRAM via axi4_arb",
})

# ---- 第四批:报告区动态文本(带 {} 占位符,format 前翻译模板) ----
_EN.update({
    "画布上还没有算子节点。从「添加 IP」放节点。":
        "No operator nodes on canvas yet. Place nodes via 'Add IP'.",
    "当前配置:{n} 个算子": "Current config: {n} operator(s)",
    "  ⚠ CSR 窗口配置非法(重复/越界)——双击算子改「CSR 窗口」,或点「检查 AXI 参数」看详情":
        "  ⚠ Illegal CSR window config (duplicate/out-of-range) — double-click op to change 'CSR window', or click 'Check AXI Params' for details",
    "(显式)": "(explicit)",
    "  窗口 {win}: {k}  CSR 基址 0x{base:08x}{mark}": "  Window {win}: {k}  CSR base 0x{base:08x}{mark}",
    "  窗口 {g}: (空)      生成器补 AXI-Lite stub(写丢弃 / 读 0)":
        "  Window {g}: (empty)  generator adds AXI-Lite stub (writes dropped / reads 0)",
    "crossbar 参数:控制 N_SLV = {nw}(最大窗口号 + 1)· 数据 N_MST = {n}(自动撑开)":
        "crossbar params: control N_SLV = {nw} (highest window + 1) · data N_MST = {n} (auto-expand)",
    "将生成模块:aivado_acc_flat({n} 算子平铺顶层)":
        "Module to generate: aivado_acc_flat ({n}-operator flattened top)",
})

# ---- 第五批:算子内部子图 / 对话框字段 / 消息 / 属性(占位符 %d/%s/{}原样保留)----
_EN.update({
    # 简短标签
    "无": "none", "自动": "auto", "直通": "passthrough", "子功能": "sub-function",
    "(空)": "(empty)", "仲裁器": "Arbiter", "互联类型": "Interconnect Type",
    "池化方式": "Pooling Method", "数据位宽": "Data Width", "启用残差加": "Enable ResAdd",
    "节点显示名": "Node Display Name", "CSR 窗口": "CSR Window",
    "保留 SPI": "Keep SPI", "保留 GPIO": "Keep GPIO", "(无可配参数)": "(no configurable params)",
    "自包含 tb 名": "Self-contained tb name", "MCIF 关键字": "MCIF keyword",
    "Tout 参数名": "Tout param name", "控制寄存器(窗口)": "Control regs (window)",
    "结果写回 DRAM": "Write result back to DRAM", "(无私有SRAM)": "(no private SRAM)",
    "实例名 inst *": "Instance name inst *", "壳模块名 mod *": "Shell module name mod *",
    "验证流程 verify": "Verify flow", "私有 SRAM mems": "Private SRAM mems",
    "部分和累加 → FP20": "Partial-sum accumulate → FP20", "输出位宽 DRAM_DW": "Output Width DRAM_DW",
    "层归一化(mem2/3)": "LayerNorm (mem2/3)", "读两路输入(经 MCIF)": "Read 2 inputs (via MCIF)",
    "算子核目录 src_dir": "Op core dir src_dir", "AXI 壳文件 shell": "AXI shell file shell",
    "阵列 Tout(输出并行度)": "Array Tout (output parallelism)",
    "输入并行度 base_Tin": "Input parallelism base_Tin", "通道池化(Tout_ACC)": "Channel pooling (Tout_ACC)",
    "数据位宽 DATA_WIDTH": "Data Width DATA_WIDTH", "输入位宽 S_DW (算子侧)": "Input Width S_DW (op side)",
    "Elementwise 核内部": "Elementwise core internals", "私有 SRAM": "Private SRAM",
    "S_AXI 控制寄存器(窗口1)": "S_AXI control regs (window 1)",
    "数据位宽(int)。默认 128。": "Data width (int). Default 128.",
    "ResAdd (INT8, 可选)": "ResAdd (INT8, optional)", "DRAM 数据位宽 DRAM_DW": "DRAM Data Width DRAM_DW",
    "输入位宽 S_DW (CPU 侧)": "Input Width S_DW (CPU side)",
    "满 16-INT8 笔写回 DRAM": "Write full 16-INT8 batch back to DRAM",
    "输入位宽 S_DW (SoC 总线)": "Input Width S_DW (SoC bus)",
    "卷积循环 FSM(出激活/权重读地址)": "Conv loop FSM (emits act/weight read addr)",
    "输出位宽 M_DW (=BUS_DW)": "Output Width M_DW (=BUS_DW)", "输出位宽 M_DW = DRAM_DW": "Output Width M_DW = DRAM_DW",
    "片上激活/权重 SRAM + 取数 FSM": "On-chip act/weight SRAM + fetch FSM",
    "INT8 激活/权重 DMA(经 MCIF)": "INT8 act/weight DMA (via MCIF)",
    "S_AXI 控制寄存器,配尺寸/基址/start": "S_AXI control regs: size/base/start",
    "激活/权重 DMA(经 MCIF 读 DRAM)": "Act/weight DMA (read DRAM via MCIF)",
    "dat + Wt 读(Wt 口与 Aux 复用)": "dat + Wt read (Wt port shares with Aux)",
    "逐元素运算(add/mul…)或 Filter 路": "Element-wise (add/mul…) or Filter path",
    "2 通道组 8+8 → 紧密 16 INT8/像素": "2 channel groups 8+8 → packed 16 INT8/pixel",
    "脉动阵列 FP16×INT4 乘累加 → FP20": "Systolic array FP16×INT4 MAC → FP20",
    "数据位宽 DATA_WIDTH = DRAM_DW": "Data Width DATA_WIDTH = DRAM_DW",
    "脉动阵列 INT8×INT8 → INT20 部分和": "Systolic array INT8×INT8 → INT20 partial sum",
    "biRISC-V RV32 + JTAG 调试(SBA)": "biRISC-V RV32 + JTAG debug (SBA)",
    "BN/残差加 + FP20→FP16 + wdma 写回": "BN/residual + FP20→FP16 + wdma writeback",
    "INT8 残差加 + 饱和(节点勾 ResAdd 才启用)": "INT8 residual + saturate (enabled only when node checks ResAdd)",
    "FP20 累加 + 除法(用 Conv 的 Argmax)": "FP20 accumulate + divide (uses Conv's Argmax)",
    "INT8 激活/权重 SRAM(独立 mem6/7)+ 取数": "INT8 act/weight SRAM (dedicated mem6/7) + fetch",
    "卷积 FSM(chout 内层 reorder,配紧密打包)": "Conv FSM (chout inner reorder, for packed layout)",
    "MVM/Trans/FWtrans 脉动阵列(mem4/5)": "MVM/Trans/FWtrans systolic array (mem4/5)",
    "Conv 核内部 (FP16×INT4 → FP20 累加 → FP16)": "Conv core internals (FP16×INT4 → FP20 accum → FP16)",
    "位宽桥:输入口=S_DW(固定/手调),输出口=M_DW(固定/手调)。":
        "Width bridge: input = S_DW (fixed/manual), output = M_DW (fixed/manual).",
    "取消勾选 → 导出 +define+{macro} 不例化 + 子图不画":
        "Uncheck → export +define+{macro}, not instantiated, sub-graph not drawn",
    "Matrix 核内部 (含 Softmax/LN/CHpool/MVM/MVMtrp)": "Matrix core internals (Softmax/LN/CHpool/MVM/MVMtrp)",
    "ConvInt8 核内部 (INT8×INT8 → INT32 → requantize → INT8)":
        "ConvInt8 core internals (INT8×INT8 → INT32 → requantize → INT8)",
    "INT32 累加 + requantize(右移+饱和)→ INT8": "INT32 accumulate + requantize (shift+saturate) → INT8",
    "子画布里的「内部子模块」节点(只展示,不参与生成)。":
        "'Internal sub-block' node in sub-graph (display only, not part of generation).",
})

# ---- 第六批:带占位符的消息/动态文本(%d/%s/{} 原样保留;.format/% 前翻译模板)----
_EN.update({
    "下采→%d": "downsize→%d", "上采 g_up→%d": "upsize g_up→%d",
    "下采 128→{v}": "downsize 128→{v}", "上采 128→{v}": "upsize 128→{v}",
    "窗口 {g}": "Window {g}", "窗口 {win}": "Window {win}",
    "请先添加 IP 节点。": "Please add IP nodes first.",
    "加载示例出错: {e}": "Error loading example: {e}",
    "建空白画布出错: {e}": "Error creating blank canvas: {e}",
    " 抢 mem,不能共存": " contends for mem, cannot coexist",
    "画布上没有算子节点": "No operator nodes on canvas",
    "✅ AXI 参数检查通过": "AXI parameter check passed",
    "📦 已导出: {dest}": "Exported: {dest}",
    "Language / 语言": "Language / 语言",
    "互斥算子 conflict": "Mutually-exclusive op conflict",
    "\\n❌ 导出失败: {e}": "\\nExport failed: {e}",
    "上采 g_up {s}→{m}": "upsize g_up {s}→{m}",
    "✅ 已配置算子「{op_key}」": "Configured operator '{op_key}'",
    "整理时出错(不影响画布):\\n{e}": "Error while tidying (canvas unaffected):\\n{e}",
    "%s S_DW=%d→128 合法": "%s S_DW=%d→128 legal",
    "%s 的 S_DW=%d 非标准位宽": "%s S_DW=%d is a non-standard width",
    "❌ AXI 参数检查发现 %d 个错误": "AXI parameter check found %d error(s)",
    "导出可达:BUS_DW=%d 反映在生成顶层": "Export-reachable: BUS_DW=%d reflected in generated top",
    "位宽不匹配:%s(%db) → %s(%db)": "Width mismatch: %s(%db) → %s(%db)",
    "地址 32b / 数据 %db": "addr 32b / data %db",
    "地址 32b / 数据 %db (Tout8)": "addr 32b / data %db (Tout8)",
    "CSR 窗口:%s(双击算子改「CSR 窗口」)": "CSR window: %s (double-click op to change 'CSR window')",
    "内部架构:{op_key} — 按 Z 返回主体工程": "Internals: {op_key} — press Z to return to top project",
    "地址 32b / 数据 = %d×Tout = %db": "addr 32b / data = %d×Tout = %db",
    "(自定义算子,专用 MCIF 见 export 登记)": "(custom op, dedicated MCIF via export registration)",
    "{n.NODE_NAME}:端口数 → {nN}(手动)": "{n.NODE_NAME}: port count → {nN} (manual)",
    "已连 {nconn} 根线 · 画布算子数 = {nop}": "{nconn} links connected · canvas op count = {nop}",
    "%d 进 1 出 (%d→1)  ★扇入上限=%d=算子数": "%d in 1 out (%d→1)  ★fan-in max=%d=op count",
    "%d in · 1 out · 数据 128b (%d→1)": "%d in · 1 out · data 128b (%d→1)",
    "下采 {s}→{m}(每宽beat拆{s//m}窄beat)": "downsize {s}→{m} (each wide beat split into {s//m} narrow beats)",
    "✅ 已注册算子「{key}」→ 现在可在「添加 IP」里拖它":
        "Registered operator '{key}' → now draggable from 'Add IP'",
    "地址 32b(不变);数据 32 → DRAM_DW(升宽)": "addr 32b (unchanged); data 32 → DRAM_DW (upsized)",
    "地址 32b;数据 128 → DRAM_DW(DMA_DW)": "addr 32b; data 128 → DRAM_DW (DMA_DW)",
    "其后末级统一走 u_dma_wide(128→DMA_DW)。": "Then final stage goes through u_dma_wide (128→DMA_DW).",
    "导出可达性自检:当前参数均为默认档(零回归),无需特殊导出标志":
        "Export-reachability self-check: all params at default tier (zero-regression), no special export flag needed",
    "地址 32b;数据 ACC_DW → M_DW(=BUS_DW)": "addr 32b; data ACC_DW → M_DW (=BUS_DW)",
    "缺 axi4_arb:CPU 取指/访存/JTAG 三路无法合并": "Missing axi4_arb: CPU fetch/data/JTAG cannot be merged",
    "BUS_DW=%d:未在生成顶层找到对应位宽字面量(请人工确认)":
        "BUS_DW=%d: no matching width literal found in generated top (please verify manually)",
    "<b style='color:#c80'>警告:</b><br>": "<b style='color:#c80'>Warning:</b><br>",
    "控制 crossbar %d口 全连 = N_SLV=算子数=%d": "Control crossbar %d ports all connected = N_SLV = op count = %d",
    "数据 crossbar %d口 全连 = N_MST=算子数=%d": "Data crossbar %d ports all connected = N_MST = op count = %d",
    "导出可达:DRAM_DW=%d 已写进 run_sim.sh 默认": "Export-reachable: DRAM_DW=%d written into run_sim.sh default",
    "%s 是 %dto1:最多接 %d 个 master(=算子数,已满)": "%s is %dto1: max %d masters (= op count, full)",
    "%s 是 1to%d:最多扇出 %d 个 slave(=算子数,已满)": "%s is 1to%d: max %d slaves fan-out (= op count, full)",
    "<b style='color:#c33'>错误(必须修):</b><br>": "<b style='color:#c33'>Error (must fix):</b><br>",
    "地址 32b(两端不变);数据 S_DW=%db → M_DW=%db(%s)": "addr 32b (both unchanged); data S_DW=%db → M_DW=%db (%s)",
    "地址 32b;数据 ACC_DW=%db → M_DW=%db(=BUS_DW)": "addr 32b; data ACC_DW=%db → M_DW=%db (=BUS_DW)",
    "导出可达:全局 Tout=%d 已写进 run_sim.sh(TOUT_T%d)": "Export-reachable: global Tout=%d written into run_sim.sh (TOUT_T%d)",
    "GUI 选了 Pool method=%s 但【导出未体现】→ GUI↔导出断链":
        "GUI selected Pool method=%s but <not reflected in export> → GUI↔export disconnect",
    "全局 Tout=%d 但【导出未体现】(run_sim 没有 TOUT_T%d)":
        "Global Tout=%d but <not reflected in export> (run_sim has no TOUT_T%d)",
    "地址 32b(两端不变);数据 S_DW(随算子) → M_DW(=BUS_DW)":
        "addr 32b (both unchanged); data S_DW (per op) → M_DW (=BUS_DW)",
    "axi_arb_wide 扇入 %d %s 2(in0=CPU升宽·in1=加速器宽)":
        "axi_arb_wide fan-in %d %s 2 (in0=CPU upsized · in1=accel wide)",
    "= Tout（{tv}）　<i>该核 base_Tin 跟随 Tout，无独立旋钮</i>":
        "= Tout ({tv})　<i>this core's base_Tin follows Tout, no separate knob</i>",
    "DRAM_DW>32:加速器宽 DMA + CPU 升宽流经 axi_arb_wide 合流":
        "DRAM_DW>32: accel wide DMA + CPU upsized stream merged via axi_arb_wide",
    "导出可达:Pool method=%s 已写进 run_sim.sh(POOL_METHOD)": "Export-reachable: Pool method=%s written into run_sim.sh (POOL_METHOD)",
    "地址 32b / 数据 = %d×Tout(选 8→%db · 16→%db · 32→%db)":
        "addr 32b / data = %d×Tout (8→%db · 16→%db · 32→%db)",
})

# ---- 第七批:最后的 UI 消息/检查结果/HTML(docstring 不翻,只翻上屏的)----
_EN.update({
    "%d 进 1 出 (%d→1)": "%d in 1 out (%d→1)",
    "悬空口:%s 的「%s」未连接": "Dangling port: '%s' of %s not connected",
    "CSR 窗口分配合法:%s%s": "CSR window assignment legal: %s%s",
    "DRAM 数据位宽(int)。默认 32(零回归基线)。": "DRAM data width (int). Default 32 (zero-regression baseline).",
    "✗ 窗口 {w} 已被「{'/'.join(clash)}」显式占用——导出会拦截":
        "✗ Window {w} already explicitly taken by '{'/'.join(clash)}' — export will block",
    "控制 crossbar:%d 口/已连 %d/算子数 %d(导出按算子数 %d 生成 N_SLV)":
        "Control crossbar: %d ports / %d connected / %d ops (export generates N_SLV per op count %d)",
    "128==DMA_DW 直通;<128 降;>128(256)升。统一宽路恒例化(一件覆盖各档)。":
        "128==DMA_DW passthrough; <128 downsize; >128(256) upsize. Unified wide path always instantiated (one covers all tiers).",
    "数据 crossbar:%d 口/已连 %d/算子数 %d(导出按算子数 %d 生成 N_MST)":
        "Data crossbar: %d ports / %d connected / %d ops (export generates N_MST per op count %d)",
    "GUI 选了 DRAM_DW=%d 但【导出未体现】(run_sim 默认非该值)→ GUI↔导出断链":
        "GUI selected DRAM_DW=%d but <not reflected in export> (run_sim default differs) → GUI↔export disconnect",
    "axi4_arb 扇入 %d %s 3(只合 CPU 三路:JTAG/cpu_d/cpu_i;加速器旁路)":
        "axi4_arb fan-in %d %s 3 (merges 3 CPU paths: JTAG/cpu_d/cpu_i; accelerator bypasses)",
    "每算子一个(仲裁前)。S_DW=M_DW 直通;S_DW<M_DW 上采 g_up;S_DW>M_DW 下采。":
        "One per op (pre-arb). S_DW=M_DW passthrough; S_DW<M_DW upsize g_up; S_DW>M_DW downsize.",
    "DRAM_DW=%d 缺加速器宽末级(u_dma_wide,128→DRAM_DW):加速器 DMA 未独立穿出":
        "DRAM_DW=%d missing accelerator wide final stage (u_dma_wide, 128→DRAM_DW): accel DMA not routed out independently",
    "★2026-07:加速器 DMA 恒走独立宽路旁路本 arb,故只 3 路(原 inport3 加速器口已删)。 ":
        "★2026-07: accel DMA always takes independent wide path bypassing this arb, so only 3 paths (former inport3 accel port removed). ",
    "其后统一走 u_dma_wide(128→DRAM_DW)+ axi_arb_wide 宽路旁路 32b arb。":
        "Then unified via u_dma_wide (128→DRAM_DW) + axi_arb_wide wide-path bypassing 32b arb.",
    "<b>{v}b</b> = 内部统一总线宽 BUS_DW(须与相邻 resizer/算子总线侧一致;不一致连线会被拒)":
        "<b>{v}b</b> = internal unified bus width BUS_DW (must match adjacent resizer/op bus side; mismatch links rejected)",
    "= 自动分配,当前 = 窗口 {w}(基址 0x{0x96000000 + w*0x40000:08x};随画布顺序变)":
        "= auto-assign, current = window {w} (base 0x{0x96000000 + w*0x40000:08x}; varies with canvas order)",
    "→ CSR 基址固定 = <b>0x{0x96000000 + w*0x40000:08x}</b>(加/删算子不漂移)":
        "→ CSR base fixed = <b>0x{0x96000000 + w*0x40000:08x}</b> (no drift on add/remove op)",
    "DRAM_DW=%d 缺宽仲裁器 axi_arb_wide(2→1,u_dram_arb):CPU 流与加速器宽流无法合并":
        "DRAM_DW=%d missing wide arbiter axi_arb_wide (2→1, u_dram_arb): CPU stream and accel wide stream cannot merge",
    "DRAM_DW=%d 缺 CPU 升宽器(u_cpu_upsizer):CPU 流无法升到 DRAM_DW(=32 时为直通)":
        "DRAM_DW=%d missing CPU upsizer (u_cpu_upsizer): CPU stream cannot rise to DRAM_DW (passthrough when =32)",
    "把 CPU/boot 32b 合并流升宽到 DRAM_DW → axi_arb_wide in0。仅 DRAM_DW>32 存在。":
        "Upsize CPU/boot 32b merged stream to DRAM_DW → axi_arb_wide in0. Exists only when DRAM_DW>32.",
    "→ 对外 M_AXI 数据宽 = {per_ch} × {t} = <b>{w} bit</b>（{note}）{tin_note}":
        "→ external M_AXI data width = {per_ch} × {t} = <b>{w} bit</b> ({note}){tin_note}",
    "★仅 DRAM_DW=32 档;DRAM_DW>32 时加速器走宽路旁路,本 arb 只合 CPU/boot 流再经 CpuUpsizer 升宽。":
        "★DRAM_DW=32 tier only; when DRAM_DW>32 accelerator takes wide path bypass, this arb merges only CPU/boot then upsizes via CpuUpsizer.",
    "aivado_acc_flat 内例化(.S_DW=ACC_DW,.M_DW=BUS_DW)。S_DW=M_DW 直通;否则上/下采。仲裁【后】。":
        "Instantiated inside aivado_acc_flat (.S_DW=ACC_DW, .M_DW=BUS_DW). S_DW=M_DW passthrough; else up/down-size. Post-arb.",
    "<b>{v}(方案② 宽路)</b>:加速器宽 DMA(u_dma_wide 128→{v})+ CPU 升宽(u_cpu_upsizer 32→{v})":
        "<b>{v} (scheme-2 wide path)</b>: accel wide DMA (u_dma_wide 128→{v}) + CPU upsize (u_cpu_upsizer 32→{v})",
    "<span style='color:#3a3'>所有连线位宽匹配、crossbar 扇入扇出≤N、无悬空、resizer 位宽合法。可导出。</span>":
        "<span style='color:#3a3'>All link widths match, crossbar fan-in/out ≤N, no dangling, resizer widths legal. Ready to export.</span>",
    "DRAM_DW=%d 统一宽路件齐全且位宽一致(加速器独立 u_dma_wide + CPU u_cpu_upsizer + axi_arb_wide 2→1)":
        "DRAM_DW=%d unified wide-path components complete and width-consistent (accel u_dma_wide + CPU u_cpu_upsizer + axi_arb_wide 2→1)",
    "控制 crossbar(common_axi_lite_xbar_1ton)。CPU 一个 AXI4-Lite slave → 按 addr[21:18] 分发到各算子的 CSR 窗口。":
        "Control crossbar (common_axi_lite_xbar_1ton). One CPU AXI4-Lite slave → dispatched by addr[21:18] to each operator's CSR window.",
    "→ outport=宽 DRAM(mem_*)。biriscv_soc g_dramwide: axi_arb_wide #(.DATA_WIDTH(DRAM_DW))。":
        "→ outport = wide DRAM (mem_*). biriscv_soc g_dramwide: axi_arb_wide #(.DATA_WIDTH(DRAM_DW)).",
})

# 补:Import 按钮新名
_EN.update({
    "📂 从 JSON 导入算子": "📂 Import Ops from JSON",
})

# crossbar 结构串(1 进 N 出方向)等
_EN.update({
    "1 进 %d 出 (1→%d)  ★扇出上限=%d=算子数": "1 in %d out (1→%d)  ★fan-out max=%d=op count",
    "1 进 %d 出 (1→%d)": "1 in %d out (1→%d)",
    "1 in · %d out · 控制 32b (1→%d)": "1 in · %d out · control 32b (1→%d)",
    "1 进 %d 出 (1→%d)  ★扇出上限=%d=算子数(超了拒绝)": "1 in %d out (1→%d)  ★fan-out max=%d=op count (rejected if exceeded)",
    "(空窗口 {_gaps} 由生成器 stub 应答)": "(empty windows {_gaps} answered by generator stub)",
    "%s 是 %dto1:最多接 %d 个 master(=算子数,已满)": "%s is %dto1: max %d masters (= op count, full)",
})

# 补:check_axi 弹窗头
_EN.update({
    "<b>{head}</b>　(算子数 N={n_op})<br>": "<b>{head}</b>　(op count N={n_op})<br>",
})

#   DSE 窗口对「没建模的层」的提示。CLI 的报告一直在大声标,GUI 也得标
#     —— 仓库里 10 个模型全是 100% 建模的,所以这条**内部永远触发不到**,
#     只有自带模型的用户会撞上,而那正是这条能力服务的人。
_EN.update({
    "%s ⚠未建模": "%s ⚠not modelled",
    "这个层的类型没有建过模,套的是 conv 通用式 —— 数字不可信,整模型的总数也把它算进去了":
        "This layer type has no cost model, so it falls back to the generic conv formula. "
        "Its numbers are not trustworthy, and the whole-model total includes them.",
    "★★ 未建模层:{n} / {tot} 层({pct:.0f}%)—— 这些层的数字不可信。"
    "类型:{kinds}。它们套的是 conv 通用式(算得出数,但没人为这个类型建过模);"
    "上面的整网总数**把它们也加进去了**,所以整模型的数同样不可信。":
        "★★ Not modelled: {n} of {tot} layers ({pct:.0f}%). These layers' numbers are not "
        "trustworthy. Types: {kinds}. They fall back to the generic conv formula, which produces "
        "a number but was never calibrated for these types, and the whole-net total above "
        "**includes them**, so the whole-model figure is not trustworthy either.",
})

#   补齐「走了 T() 却没有英文映射」的一批 —— 这些在 EN 模式下
#     原样显示中文(T() 查不到就返回原串)。key 是从 AST 取出来的,不是手敲的。
_EN.update({
    '⚡ 导出自由网表 (GUI→RTL)':
        '⚡ Export free-form netlist (GUI→RTL)',
    '✅ 已按 DSE 结果生成画布:%s %d×%d,算子 %s。':
        '✅ Canvas built from the DSE result: %s %d×%d, operators %s.',
    '上采 g_up %d→128(INT8 路省带宽)':
        'Upsize g_up %d→128 (saves bandwidth on the INT8 path)',
    '下采 %d→128':
        'Downsize %d→128',
    '保存画布存档':
        'Save canvas archive',
    '保存自由网表 (.v)':
        'Save free-form netlist (.v)',
    '地址 32b / 数据 = DATA_WIDTH=%db(须=总线宽 BUS_DW)':
        'Address 32b / data = DATA_WIDTH=%db (must equal the bus width BUS_DW)',
    '导出可达性自检:试导出失败(%s)':
        'Export reachability self-check: trial export failed (%s)',
    '导出可达性自检跳过(import export_project 失败:%s)':
        'Export reachability self-check skipped (importing export_project failed: %s)',
    '整理时出错(不影响画布):\n{e}':
        'Tidy layout failed; the canvas is unaffected:\n{e}',
    '检查无误后要保存为 .quan 画布存档吗?\n(想先检查画布就点「稍后」,之后随时「文件 ▾ → 保存」)':
        "Save this canvas as a .quan archive now that you have checked it?\n(Choose 'Later' to inspect the canvas first; you can save any time from 'File ▾ → Save'.)",
    '每算子一个(仲裁前)。本算子 S_DW=%d → 128:%s。':
        'One per operator, before arbitration. This operator: S_DW=%d → 128 (%s).',
    '稍后(我先看看)':
        'Later, let me look first',
    '自由网表':
        'Free-form netlist',
    '自由网表出错':
        'Free-form netlist failed',
    '自由网表已导出:%s(实例 %d,DRC %d 条)':
        'Free-form netlist exported: %s (%d instances, %d DRC items)',
    '💾 保存为 .quan…':
        '💾 Save as .quan…',
})

#   第二批:把 DSE/配置对话框里原本直接写死的中文包进 T() 之后,
#     这里补上它们的英文。i18n 的设计就是「漏翻回落中文、提醒补翻」,这些是欠账。
_EN.update({
    'SoC 时钟频率(cyc→µs 换算);默认 100MHz=真板。改动即重算。':
        'SoC clock, used for the cycles-to-us conversion. Default 100MHz = the real board. Changing it re-runs the estimate.',
    '按 ZCU102 预算选最优阵列 → 在主画布摆出对应 SoC(算子+resizer+crossbar+CPU),可直接导出工程':
        'Pick the best array under the ZCU102 budget, then lay out the matching SoC on the main canvas (operators + resizers + crossbars + CPU), ready to export.',
    'ⓘ 解析绝对 µs 是估算(不同模型 0.5×~3.7× 偏差、方向不定)——用于【相对比较 + 找瓶颈 dma/compute】;绝对延迟看 MEASURED(板级 golden 实测,已知模型)。':
        'ⓘ Absolute us is an estimate (0.5x-3.7x off depending on the model, in either direction). Use it for relative comparison and for finding the dma/compute bottleneck; for absolute latency see MEASURED (board golden, known models only).',
    '空白画布:已放 RISC-V + DRAM 底座。从「添加 IP」拖 crossbar/resizer/算子,手动连线;双击 crossbar 可手动加减端口。':
        "Blank canvas: RISC-V + DRAM base placed. Drag crossbars/resizers/operators from 'Add IP' and wire them up; double-click a crossbar to add or remove ports.",
    '说明:① 控制路 — 寄存器地址 = CSR 基址 0x96000000 + 窗口号 × 0x40000 + 寄存器偏移,窗口由 addr[21:18] 选(16 个);\n每个算子一张寄存器表(docs/csr/<算子>_csr.md,固件用 acc_csr.h 的 <算子>_WR / _START / _DONE);\n② model_sw=1 时该算子私有 SRAM 经 PERIPH7 给 CPU 直访,=0 时归算子数据通路;\n③ 数据路(DMA) — 算子读写 DRAM(0x80000000 段),基址由 driver 运行期配,不在此固定表。':
        "Notes: (1) Control path. Register address = CSR base 0x96000000 + window × 0x40000 + register offset; addr[21:18] selects one of 16 windows.\nEach operator has its own register table (docs/csr/<op>_csr.md; firmware uses <OP>_WR / _START / _DONE from acc_csr.h).\n(2) With model_sw=1 that operator's private SRAM is exposed to the CPU through PERIPH7; with 0 it belongs to the operator's datapath.\n(3) Data path (DMA). Operators read and write DRAM (the 0x80000000 region); the base address is set by the driver at run time and is not fixed in this table.",
    '把<b>已写好</b>的算子登记进 GUI(不生成 RTL)。算子 RTL 需:\n① 算子核放 src/operator/0X_<你的算子>/;\n② AXI 壳模块 <Op>_acc(端口名照 conv_shell:S_AXI/M_AXI/memN/clk…);\n③ 自包含 tb 放 tb/<tb名>/(tb当CSR主+backdoor DRAM 做 golden 比对)。\n填好下面字段 → 写进 gui/custom_ops.json,gen/节点/导出都会自动认。':
        'Register an <b>already written</b> operator with the GUI (this does not generate RTL). The operator RTL needs:\n(1) the operator core under src/operator/0X_&lt;your_op&gt;/;\n(2) an AXI shell module &lt;Op&gt;_acc (port names following conv_shell: S_AXI/M_AXI/memN/clk...);\n(3) a self-contained testbench under tb/&lt;name&gt;/ (the bench drives CSRs and compares against a backdoor-DRAM golden).\nFill in the fields below and they are written to gui/custom_ops.json, which the generator, the node library and the exporter all pick up automatically.',
    '找不到主画布(无 _load_example).':
        'Main canvas not found (no _load_example).',
    '画布上还没有算子节点。\n从「添加 IP」放节点。':
        "No operator nodes on the canvas yet.\nAdd one from 'Add IP'.",
    '<b>%s 个算子 · 顶层 acc_%sop_top</b>  (控制 CSR 基址 0x96000000 / PERIPH6,每算子窗口跨度 0x40000;片上 SRAM 0x97000000 / PERIPH7)':
        '<b>%s operators · top acc_%sop_top</b>  (control CSR base 0x96000000 / PERIPH6, 0x40000 per-operator window span; on-chip SRAM 0x97000000 / PERIPH7)',
    '配置 AXI 接口:%s':
        'Configure AXI interface: %s',
    '配置算子:%s':
        'Configure operator: %s',
    '内部架构:%s — 按 Z 返回主体工程':
        'Internal architecture: %s — press Z to go back to the top-level project',
    '请先添加节点。':
        'Add a node first.',
    'DSE→画布: %s %d×%d, 算子 %s, DRAM_DW=%d — 可直接导出工程':
        'DSE to canvas: %s %d×%d, operators %s, DRAM_DW=%d, ready to export',
    '— (未知模型)':
        '— (unknown model)',
    '本模型无板级实测锚点,下列为解析估算':
        'No board measurement anchor for this model; everything below is an analytic estimate',
    '%s cyc @ %d MHz(估算)':
        '%s cyc @ %d MHz (estimate)',
    'UNIFIED-HW BEST · 可建(ZCU102)':
        'UNIFIED-HW BEST · buildable (ZCU102)',
    '已写进 custom_ops.json,但动态注册节点失败,重启 GUI 即可看到。':
        'Written to custom_ops.json, but registering the node dynamically failed. Restart the GUI to see it.',
    '<i>biriscv_soc g_dramwide:axi_width_resizer #(.S_DW(32),.M_DW(DRAM_DW)) u_cpu_upsizer。把 CPU 32b 合流升宽 → axi_arb_wide in0。仅 DRAM_DW>32。</i>':
        '<i>biriscv_soc g_dramwide: axi_width_resizer #(.S_DW(32),.M_DW(DRAM_DW)) u_cpu_upsizer. Upsizes the merged 32b CPU stream into axi_arb_wide in0. Only when DRAM_DW&gt;32.</i>',
    '保留 %s':
        'Keep %s',
    '取消勾选 → 导出 +define+%s 不例化 + 子图不画':
        'Unchecked: export with +define+%s, so it is not instantiated and not drawn in the sub-graph',
    '配置算子「%s」':
        "Configure operator '%s'",
    '配置「%s」':
        "Configure '%s'",
    '✅ 已配置算子「%s」':
        "✅ Operator '%s' configured",
    '📦 已导出: %s':
        '📦 Exported: %s',
    '已导出自包含工程到:\n  %s\n\n目录分类:\n  rtl/interconnect  顶层+双crossbar+wrapper\n  rtl/op_<算子>     每算子一文件夹(含专用MCIF)\n  rtl/shared_*      共享浮点/公共件\n  rtl/cpu_soc       CPU+SoC\n  mcu_sw/           MCU 裸机\n  sim/              仿真环境\n\n进该目录跑:bash run_sim.sh':
        'Self-contained project exported to:\n  %s\n\nLayout:\n  rtl/interconnect  top level + both crossbars + wrapper\n  rtl/op_<op>       one folder per operator (with its own MCIF)\n  rtl/shared_*      shared floating point and common blocks\n  rtl/cpu_soc       CPU + SoC\n  mcu_sw/           MCU bare metal\n  sim/              simulation environment\n\nRun it from that directory with: bash run_sim.sh',
    'DSE→config 桥失败: %s':
        'DSE to config bridge failed: %s',
    '建画布失败: %s':
        'Building the canvas failed: %s',
    'Tout%d · Tin%d · %dKB · DW%d(估算)⚠ 纯按延迟的最优是 Tout%d·Tin%d·DW%d(%.1f µs),但%s':
        'Tout%d · Tin%d · %dKB · DW%d (estimate) ⚠ the latency-only optimum is Tout%d·Tin%d·DW%d (%.1f us), but %s',
    'UNIFIED-HW BEST ⚠ 建不出来':
        'UNIFIED-HW BEST ⚠ not buildable',
    '「%s」顶层只需 1 个(已帮你选中现有的)。顶层 = 单 RISC-V + 单 DRAM + 双 crossbar;resizer/arb 等可多个。':
        "Only one '%s' is needed at the top level; the existing one is now selected. The top level is a single RISC-V + a single DRAM + two crossbars; resizers and arbiters may be multiple.",
    '「%s」已在画布上,每种算子只能一个。\n\n当前架构每种算子的实例名/私有 SRAM 口是固定的,同种放 2 个会冲突。\n需要并行多个同种算子(如 2 个 Conv)需先扩展 gen_acc_top 的算子库\n(区分实例名 + 错开 mem 口 + 各占独立控制窗口)。':
        "'%s' is already on the canvas, and there can only be one of each operator.\n\nIn this architecture each operator's instance name and private SRAM port are fixed, so two of the same kind collide.\nRunning several of the same operator in parallel (two Convs, say) first needs the gen_acc_top operator library extended\n(distinct instance names + staggered mem ports + a control window each).",
    '「%s」与画布上的 %s 互斥,不能同时存在。\n\n它们共享同一片私有 SRAM(mem0/mem1)和同款 MCIF,同时例化会抢资源、\n生成的顶层编译失败。请先删掉冲突算子再添加。':
        "'%s' and the '%s' already on the canvas are mutually exclusive.\n\nThey share the same private SRAM (mem0/mem1) and the same MCIF, so instantiating both fights over resources and\nthe generated top level fails to compile. Remove the conflicting operator first.",
    '<i>aivado_acc_flat g_dmawide:axi_width_resizer #(.S_DW(128),.M_DW(DMA_DW)) u_dma_wide。加速器宽 DMA → axi_arb_wide in1。仅 DRAM_DW>32(取代 u_dma_downsizer)。<br>⚠ 导出真正的 DRAM 宽以 <b>DRAM 节点的 DRAM_DW</b> 为准(此 M_DW 仅展示,应与之一致)。</i>':
        "<i>aivado_acc_flat g_dmawide: axi_width_resizer #(.S_DW(128),.M_DW(DMA_DW)) u_dma_wide. The accelerator's wide DMA into axi_arb_wide in1. Only when DRAM_DW&gt;32 (it replaces u_dma_downsizer).<br>⚠ The real exported DRAM width comes from <b>the DRAM node's DRAM_DW</b>; this M_DW is display only and should agree with it.</i>",
    '→ 对外 M_AXI 数据宽 = %s × %s = <b>%s bit</b>（%s）%s':
        '→ external M_AXI data width = %s × %s = <b>%s bit</b> (%s)%s',
    '加载 netlister 失败: %s':
        'Loading the netlister failed: %s',
    'Tout%d · Tin%d · %dKB · DW%d(估算)· 左侧所选范围内没有能建出来的阵列档(%s)':
        'Tout%d · Tin%d · %dKB · DW%d (estimate) · no buildable array tier within the range selected on the left (%s)',
    'Tout%d · Tin%d · %dKB · DW%d(估算)%s':
        'Tout%d · Tin%d · %dKB · DW%d (estimate)%s',
    '<i>biriscv_soc g_dramwide:axi_arb_wide #(.DATA_WIDTH(DRAM_DW)) u_dram_arb → 宽 DRAM。仅 DRAM_DW>32 存在。<br>⚠ 导出真正的 DRAM 宽以 <b>DRAM 节点的 DRAM_DW</b> 为准(此值仅展示,应与之一致)。</i>':
        "<i>biriscv_soc g_dramwide: axi_arb_wide #(.DATA_WIDTH(DRAM_DW)) u_dram_arb into the wide DRAM. Exists only when DRAM_DW&gt;32.<br>⚠ The real exported DRAM width comes from <b>the DRAM node's DRAM_DW</b>; this value is display only and should agree with it.</i>",
    'DRAM_DW=%s → 已按%s重建画布':
        'DRAM_DW=%s, canvas rebuilt for the %s',
    '= Tout（%s）\u3000<i>该核 base_Tin 跟随 Tout，无独立旋钮</i>':
        "= Tout (%s)\u3000<i>this core's base_Tin follows Tout; there is no separate knob</i>",
    '✗ 窗口 %s 已被「%s」占用——导出会拦截':
        "✗ Window %s is explicitly taken by '%s'; export will reject it",
    '→ CSR 基址固定 = <b>0x%08x</b>(加/删算子不漂移)':
        '→ CSR base fixed at <b>0x%08x</b> (it does not drift when operators are added or removed)',
    '= 自动分配,当前 = 窗口 %s(基址 0x%08x;随画布顺序变)':
        '= auto-assigned; currently window %s (base 0x%08x; it moves with canvas order)',
    'Tout=32 需要全局 base_Tin=32(编译期宏 TIN_T32),它会使 Tout<32 的算子\n违反约束 base_Tin ≤ 2×Tout。因此 Tout=32 只能【所有可配算子统一选 32】,\n不能与 8/16 混用。当前档位:%s。\n\n请把所有算子的「阵列 Tout」都改成 32,或都改回 8/16。':
        "Tout=32 requires a global base_Tin=32 (the compile-time macro TIN_T32), which would make any\noperator with Tout<32 violate base_Tin <= 2xTout. So Tout=32 is only legal when EVERY configurable operator picks 32,\nand cannot be mixed with 8/16. Current tiers: %s.\n\nSet 'array Tout' to 32 on every operator, or put them all back to 8/16.",
    '<i>⚠ 仅展示/标注用:导出时 resizer 的 S_DW/M_DW 由生成器【自动】从各算子 Tout + BUS_DW 推导(per-op 自动插 resizer),此处手调值<b>不写进导出</b>。用于可视化确认转换路径;若手调值与实际不符,「检查 AXI 参数」会提示。</i>':
        "<i>⚠ Display and annotation only. On export a resizer's S_DW/M_DW are derived <b>automatically</b> by the generator from each operator's Tout and BUS_DW (one resizer is inserted per operator), so values set here are <b>not written into the export</b>. They are for visually confirming the conversion path; if they disagree with the real ones, 'Check AXI Params' says so.</i>",
    '%s:端口数 → %s(手动)':
        '%s: port count %s (set manually)',
    '算子「%s」:base_Tin=%s 不满足约束 Tout ≤ base_Tin ≤ 2×Tout(当前 Tout=%s,合法 base_Tin ∈ [%s, %s])。\n\n请在该算子配置对话框里调整「输入并行度 base_Tin」。':
        "Operator '%s': base_Tin=%s does not satisfy Tout <= base_Tin <= 2xTout (Tout is %s here, so base_Tin must be in [%s, %s]).\n\nAdjust 'input parallelism base_Tin' in that operator's configuration dialog.",
    '· 可建(ZCU102)':
        ' · buildable (ZCU102)',
    '<i>★可手动加减口(像 Vivado 加 master/slave)。每个口接一个算子。<b>导出时以画布算子数为准</b> —— 口数 ≠ 算子数会在「检查 AXI 参数」里提示。</i>':
        "<i>★ Ports can be added or removed by hand, the way you add masters/slaves in Vivado. One port per operator. <b>On export the operator count on the canvas wins</b>, and a port count that differs from the operator count is reported by 'Check AXI Params'.</i>",
    '方案② 宽路':
        'wide path (option 2)',
    '32b 路':
        '32b path',
    '下采 %s→%s(每宽beat拆%s窄beat)':
        'Downsize %s to %s (each wide beat splits into %s narrow beats)',
    '上采 g_up %s→%s':
        'Upsize g_up %s to %s',
    '<b>%sb</b> = 内部统一总线宽 BUS_DW(须与相邻 resizer/算子总线侧一致;不一致连线会被拒)':
        '<b>%sb</b> = the internal bus width BUS_DW. It must match the bus side of the adjacent resizer or operator; a mismatch gets the link rejected.',
    '<i>顶层 biriscv_soc #(.DRAM_DW)→soc→aivado_acc_flat #(.DMA_DW(DRAM_DW))。tb=axi4_ram_wide #(.DATA_WIDTH(DRAM_DW))。改后会按对应路重建画布。</i>':
        '<i>Top level biriscv_soc #(.DRAM_DW) into soc into aivado_acc_flat #(.DMA_DW(DRAM_DW)). Bench: axi4_ram_wide #(.DATA_WIDTH(DRAM_DW)). Changing this rebuilds the canvas for the matching path.</i>',
    '<b>%s(方案② 宽路)</b>:加速器宽 DMA(u_dma_wide 128→%s)+ CPU 升宽(u_cpu_upsizer 32→%s) 在 axi_arb_wide(2→1)合流 → %sb 宽 DRAM。':
        "<b>%s (wide path, option 2)</b>: the accelerator's wide DMA (u_dma_wide 128 to %s) and the CPU upsizer (u_cpu_upsizer 32 to %s) merge in axi_arb_wide (2 to 1) into %sb wide DRAM.",
})

# ----EN 模式下仍然显示中文的那批 ----
#   这一批都【不是】字面量直接写在 UI 调用里,所以 scripts/check_gui_i18n.py 看不到:
#     · 节点名 / 端口名 / 属性标签与属性值 —— 经 i18n_hook 以**变量**进 T();
#     · gui/ops_builtin.json 里的缓存标签、提示文字 —— 同样以变量进 T();
#     · 拼进报告区 / 表头 / 文件对话框标题的文字 —— 不经 UI_CALLS 名单里的调用。
#   它们由 scripts/check_gui_smoke.py 的「EN 模式下画布与对话框里不许有中文」那一步守着
#   (运行时把整个 GUI 走一遍,而不是扫源码)。
_EN.update({
    # 工具栏 / 菜单
    '主工具栏': 'Main Toolbar',
    '导出可达性自检:当前参数均为默认档(零回归),无需特殊导出标志':
        'Export reachability self-check: every parameter is at its default tier (zero regression), so no special export flag is needed',
    '视图 ▾': 'View ▾',
    '打开示例': 'Open Example',
    '💾 保存工程': '💾 Save Project',
    '💾 另存为…': '💾 Save As…',
    '📦 导出工程…': '📦 Export Project…',
    '⚡ 导出自由网表 (GUI→RTL)…': '⚡ Export free-form netlist (GUI→RTL)…',
    '📂 从 JSON 导入算子…': '📂 Import Ops from JSON…',
    'MNIST 全硬件链 (convint8 + pool, 全 Tout8 零重排)':
        'MNIST all-HW chain (convint8 + pool, all Tout8, no re-ordering)',
    # 未保存提示
    '未保存的修改': 'Unsaved Changes',
    '画布有未保存的修改,继续会丢掉它们。': 'The canvas has unsaved changes. Continuing will discard them.',
    '要先保存工程吗?': 'Save the project first?',
    '保存': 'Save',
    '不保存': "Don't Save",
    '取消': 'Cancel',
    # 检查 AXI 参数
    "<span style='color:#3a3'>没有错误,可以导出。上面 %d 条警告不拦导出,但请逐条看一眼。</span>":
        "<span style='color:#3a3'>No errors, so export is allowed. The %d warning(s) above do not block export, but read each one.</span>",
    '对外引脚(按设计不在画布内连线):%s 的「%s」':
        "External pin (left unconnected on the canvas by design): '%s' port '%s'",
    '已通过的检查项(%d):': 'Checks that passed (%d):',
    # 算子配置对话框
    '加速器公共总线取画布上最宽的算子,比它窄的经 axi_width_resizer 升宽接入':
        "the accelerator's shared bus takes the canvas's widest operator; narrower ones are up-sized by axi_width_resizer",
    '直通到 128 总线(等宽,零回归)': 'passes straight through to the 128 bus (same width, zero regression)',
    '经 axi_width_resizer 上采(g_up)到 128 总线(INT8 路省带宽)':
        'upsized by axi_width_resizer (g_up) to the 128 bus (the INT8 path saves bandwidth)',
    '经 %d→128 converter 下采到 128 总线': 'downsized to the 128 bus by a %d to 128 converter',
    '合法': 'legal',
    "<span style='color:#c33'>非法:需 Tout ≤ base_Tin ≤ 2×Tout,即 base_Tin ∈ [%d, %d]</span>":
        "<span style='color:#c33'>illegal: Tout ≤ base_Tin ≤ 2×Tout is required, so base_Tin must be in [%d, %d]</span>",
    "<span style='color:#c80'>Tout=32 不能与 8/16 混用:画布上其它算子现在是 Tout=%s。全部统一后才能导出。</span>":
        "<span style='color:#c80'>Tout=32 cannot be mixed with 8/16: the other operators on the canvas are at Tout=%s. Export only works once they all agree.</span>",
    '片上阵列 = base_Tin %d × Tout %d': 'on-chip array = base_Tin %d × Tout %d',
    'base_Tin 不满足 Tout ≤ base_Tin ≤ 2×Tout,先改成合法组合':
        'base_Tin violates Tout ≤ base_Tin ≤ 2×Tout. Pick a legal combination first.',
    '数据缓存容量': 'Data cache size',
    '数据 BRAM 个数': 'Data BRAM count',
    '权重缓存容量': 'Weight cache size',
    '数据缓存容量 (GEMM)': 'Data cache size (GEMM)',
    '权重缓存容量 (GEMM)': 'Weight cache size (GEMM)',
    'MX 阵列行数(一遍权重给几个 token)': 'MX array rows (tokens sharing one weight pass)',
    'MX 激活缓存:K 上限': 'MX activation buffer: max K',
    'MX 读口一拍几位(512 要接 512 位读通路)': 'MX read port width (512 needs a 512-bit read path)',
    '权重装载一拍几位(512 要接 512 位读通路;DSE 按 models/platform_rd.json 选)': 'weight loader width (512 needs a 512-bit read path; the DSE picks it from models/platform_rd.json)',
    'GEMM 权重装载一拍几位(512 要接 512 位读通路;DSE 按 models/platform_rd.json 选)': 'GEMM weight loader width (512 needs a 512-bit read path; the DSE picks it from models/platform_rd.json)',
    '读不出算子注册表': 'Cannot read the operator registry',
    '平台读通路(位)': 'Platform read path (bits)',
    '<i>64 / 128 / 256 = 一个 HP 口,DRAM_DW 跟着取这个位宽(阵列小、算子一拍收的位数少时窄的就够,省面积);512 = 两个 HP 口(HP2 / HP3 两条 256 位链)。读通路比算子一拍收的位数宽是白加,窄了就慢;64 位时板级顶层先 64 → 128 升宽再进 HP0。DSE 的选择见报告「五、平台读通路」(models/platform_rd.json)。</i>': "<i>64 / 128 / 256 = one HP port, and DRAM_DW takes the same width (a small array whose operators take few bits per beat needs no more, and the narrow path saves area); 512 = two HP ports (two 256-bit chains on HP2 / HP3). A read path wider than the operators take per beat buys nothing, a narrower one is slower; at 64 bits the board top up-sizes 64 → 128 before HP0. The DSE's choice is in report section 5 (models/platform_rd.json).</i>",
    '<i>256 = 一个 HP 口(交付);512 = 两个 HP 口(HP2 / HP3 两条 256 位链)。只加宽平台、算子仍一拍收 256 位时几乎不快(板上 Qwen FP16 −1.2%);要和算子的「权重装载 512」/ MX 读口 512 一起选。导出时写平台宏(models/platform_rd.json),DSE 的选择见报告「五、平台读通路」。</i>': "<i>256 = one HP port (delivered); 512 = two HP ports (two 256-bit chains on HP2 / HP3). Widening only the platform while the operators still take 256 bits per beat is barely faster (board: Qwen FP16 −1.2%); pick it together with an operator's 512-bit weight loader / MX read port. Export writes the platform macros (models/platform_rd.json); the DSE's choice is in report section 5, platform read path.</i>",
    'Filter 权重条数': 'Filter weight entries',
    'CSR窗口=%s': 'CSR window=%s',
    # AXI 接口配置对话框
    '输入(slave)口数 N': 'Input (slave) ports N',
    '输出(master)口数 N': 'Output (master) ports N',
    # 地址映射
    '算子': 'Operator',
    'model_sw 寄存器': 'model_sw register',
    '私有 SRAM 口': 'Private SRAM port',
    'SRAM 地址': 'SRAM address',
    'stub(写丢弃 OKAY / 读 0)': 'stub (writes dropped with OKAY / reads return 0)',
    # 导出
    '选择导出目录(将在其下建子文件夹)': 'Choose the export directory (a sub-folder is created inside it)',
    '导出工程到:\n%s\n\n全量拷贝 RTL + CPU/SoC + MCU 裸机 + 仿真环境,按功能分类摆放,请稍候…':
        'Exporting the project to:\n%s\n\nCopying all RTL + CPU/SoC + MCU bare metal + simulation environment, sorted by function. Please wait…',
    '=== AXI 位宽转换器 IP(axi_width_resizer)===': '=== AXI width converter IP (axi_width_resizer) ===',
    '上采': 'upsize',
    '下采': 'downsize',
    '注:互联(common_axi_interconnect)已对每路算子按位宽自动插 resizer;\n      拖放此 IP 用于显式标注/确认转换路径,实际 RTL 由互联生成。\n      宽路件(u_cpu_upsizer/u_dma_wide)= 方案② DRAM_DW>32,在 biriscv_soc/wrapper generate 内。\n':
        'Note: the interconnect (common_axi_interconnect) already inserts a resizer per operator according to its width;\n      placing this IP only annotates and confirms the conversion path, the real RTL comes from the interconnect.\n      The wide-path parts (u_cpu_upsizer/u_dma_wide) are option 2, DRAM_DW>32, inside the biriscv_soc/wrapper generate.\n',
    '❌ 导出失败: %s': '❌ Export failed: %s',
    '导出失败': 'Export Failed',
    '导出工程失败:%s: %s': 'Exporting the project failed: %s: %s',
    '目标目录:%s\n完整堆栈在「显示详情」里,也已写到下方的报告区。':
        "Target directory: %s\nThe full traceback is under 'Show Details' and was also written to the report panel below.",
    '⚠ 片上缓存总量 %dKB 超 Genesys2 可用预算 %dKB(70%%×2002KB BRAM)。占满易布线失败,建议调小部分算子缓存档位。':
        '⚠ Total on-chip cache %dKB exceeds the usable Genesys2 budget of %dKB (70%% of 2002KB BRAM). A full device tends to fail routing; shrink some operator caches.',
    # 自由网表报告
    '⚡ 自由原理图捕获 GUI→RTL(纯 Python,无 yosys)': '⚡ Free-form schematic capture GUI→RTL (pure Python, no yosys)',
    '已发射结构网表 → %s': 'Structural netlist written → %s',
    '实例 %d · 边 %d · 边界端口 %d · 行 %d': 'instances %d · edges %d · boundary ports %d · lines %d',
    '实例(节点 ↔ 实例 1:1):': 'Instances (node ↔ instance 1:1):',
    'DRC(%d 条,未连接口=接触 CPU 基座边界或需补线):':
        'DRC (%d item(s); an unconnected port either touches the CPU base boundary or needs a wire):',
    '跳过(目标节点未绑定 RTL 模块):': 'Skipped (the target node is not bound to an RTL module):',
    # 子图
    '【内部架构】%s\n\n每个块 = 一个 RTL 子模块,左→右是数据通路。\n按 Z(或点工具栏「返回主体 (Z)」)回到算子组装画布。':
        "[Internal architecture] %s\n\nEach block is one RTL sub-module; the datapath runs left to right.\nPress Z (or 'Back to Top (Z)' on the toolbar) to return to the operator canvas.",
    # 节点名
    'ConvDW 融合核 (conv 1x1 -> depthwise, 中间不落 DRAM)':
        'ConvDW fused core (conv 1x1 -> depthwise, nothing in between goes to DRAM)',
    'Depthwise 核 (INT8 逐通道 KxK, 独立 AXI)': 'Depthwise core (INT8 per-channel KxK, standalone AXI)',
    'MX 矩阵 × 向量 (GEMM 的 MX 档, 独立 AXI)': 'MX matrix × vector (the MX tier of GEMM, standalone AXI)',
    'DRAM 端口 · AXI master(→ 板级:PS DDR4 经 HP0)':
        'DRAM port · AXI master (→ board: PS DDR4 via HP0)',
    '次顶层 biriscv_soc 的 DRAM AXI master 端口;内存控制器在板级顶层(画布外面)。ZCU102 用 PS DDR4:主仓库交付的 CNN bit(纯 PS 平台,zcu102_top_psonly.v)把 SoC 的全部 DRAM 地址都经 S_AXI_HP0(128 位 @300 MHz,单口实测 4.69 GB/s)送进 PS DDR4(0x8000_0000 起 → PS 0x4000_0000 起,程序和栈在这一段、走 CPU cache;0xC000_0000 起 1 GiB → PS 0x0 起,权重、输入和激活在这一段),板上不用 PL DDR4。加速器一侧的上限 = DRAM_DW × SoC 时钟(256 位 × 100 MHz = 3.2 GB/s)。Genesys2:PL DDR3。地址 32b / 数据 = DRAM_DW(32/64/128/256 可配)':
        "The DRAM AXI master port of the sub-top biriscv_soc; the memory controllers sit in the board-level top (outside the canvas). ZCU102 uses the PS DDR4: the main repository's delivered CNN bits (pure-PS platform, zcu102_top_psonly.v) send every DRAM address of the SoC through S_AXI_HP0 (128 bit @ 300 MHz, 4.69 GB/s measured on one port) into the PS DDR4 (from 0x8000_0000 -> PS 0x4000_0000: program and stack, cached by the CPU; 1 GiB from 0xC000_0000 -> PS 0x0: weights, input, activations); the PL DDR4 is not used. The accelerator side is capped at DRAM_DW x SoC clock (256 bit x 100 MHz = 3.2 GB/s). Genesys2: PL DDR3. Address 32b / data = DRAM_DW (32/64/128/256)",
    '<b>接到哪块内存</b>(板级顶层决定,画布外):ZCU102 用 <b>PS DDR4 · HP0</b>(128 位 @300 MHz,单口实测 4.69 GB/s)—— 主仓库交付的 CNN bit 是纯 PS 平台,程序、栈、权重、输入、激活全在 PS DDR4,板上不用 PL DDR4;加速器一侧上限 = DRAM_DW × 100 MHz(256 位 = 3.2 GB/s)。Genesys2 只有 PL DDR3。':
        "<b>Which memory</b> (set by the board-level top, outside the canvas): ZCU102 uses the <b>PS DDR4 via HP0</b> (128 bit @ 300 MHz, 4.69 GB/s measured on one port) -- the main repository's delivered CNN bits are on the pure-PS platform: program, stack, weights, input and activations all live in the PS DDR4, and the PL DDR4 is not used; the accelerator side is capped at DRAM_DW x 100 MHz (3.2 GB/s at 256 bit). Genesys2 has PL DDR3 only.",
    '内存:ZCU102 全部在 PS DDR4(经 HP0);加速器侧上限 DRAM_DW × 100 MHz':
        'Memory: ZCU102 all in PS DDR4 (via HP0); accelerator side capped at DRAM_DW x 100 MHz',
    '内存': 'Memory',
    '加速器片上 SRAM scratchpad (acc_sram256_mmio_ctrl_8mem, 8 banks)':
        'Accelerator on-chip SRAM scratchpad (acc_sram256_mmio_ctrl_8mem, 8 banks)',
    '加速器读 4KB 拆分器 axi_rd_4kb_split (u_acc_rd_split)':
        'Accelerator read 4KB splitter axi_rd_4kb_split (u_acc_rd_split)',
    # 端口名(只换画布上的显示文字,连线用的键不动)
    'UART (→外部引脚 uart_tx/rx)': 'UART (→ external pins uart_tx/rx)',
    'SPI (→外部引脚 spi_clk/mosi/miso/cs)': 'SPI (→ external pins spi_clk/mosi/miso/cs)',
    'GPIO (→外部引脚 gpio)': 'GPIO (→ external pin gpio)',
    '加速器SRAM MMIO (→scratchpad, 32b)': 'Accelerator SRAM MMIO (→ scratchpad, 32b)',
    '加速器宽DMA读 (from u_dma_wide, DRAM_DW)': 'Accelerator wide-DMA read (from u_dma_wide, DRAM_DW)',
    '算子 scratchpad 口 (8 banks: mem0..7)': 'Operator scratchpad port (8 banks: mem0..7)',
    'AXI 总线 (mem_*, DRAM_DW)': 'AXI bus (mem_*, DRAM_DW)',
    # 节点上的属性标签
    '作用': 'Role',
    '边界端口': 'Boundary port',
    '数据位宽 DW(=DRAM_DW)': 'Data width DW (=DRAM_DW)',
    'VLA 扩展 mode': 'VLA extension modes',
    # 节点上的属性值(只读说明)
    '数据 %s': 'data %s',
    '直通(passthrough,零回归)': 'passthrough (zero regression)',
    '启用 %s': 'Enable %s',
    '启用 VLA 扩展 mode': 'Enable VLA extension modes',
    '启用(conv + FP16 残差)': 'Enable (conv + FP16 residual)',
    '启用(conv + INT8 残差)': 'Enable (conv + INT8 residual)',
    '与 %s 抢 mem,不能共存': 'Competes with %s for the same mem ports; they cannot coexist',
    '1 进 1 出(读突发拆分,写通道不经此件)': '1 in, 1 out (splits read bursts; the write channel bypasses it)',
    '1读1写(mcif_rd_1r + mcif_wr_1w)': '1 read, 1 write (mcif_rd_1r + mcif_wr_1w)',
    '2读1写(mcif_rd_2r:dat+Wt + mcif_wr_1w)': '2 reads, 1 write (mcif_rd_2r: dat+Wt + mcif_wr_1w)',
    '4读1写(conv_mcif,与 FP 档同一个)': '4 reads, 1 write (conv_mcif, the same one as the FP tier)',
    '4读1写(mcif_rd_4r + mcif_wr_1w)': '4 reads, 1 write (mcif_rd_4r + mcif_wr_1w)',
    'mem6(12b/128b), mem7(13b/128b) —— 独立,可与 Conv 共存':
        'mem6(12b/128b), mem7(13b/128b): its own ports, so it can coexist with Conv',
    '无外部口(K 行环形行缓冲在算子内部)': 'No external port (the K-row circular line buffer is inside the operator)',
    '无外部口(激活和块缩放在算子内部)': 'No external port (activations and block scales are kept inside the operator)',
    '无外部口(自带片上 ping-pong buffer)': 'No external port (it has its own on-chip ping-pong buffer)',
    '无私有数据缓存(纯流式);AUX 为共享件': 'No private data cache (pure streaming); AUX is a shared block',
    'MMIO 地址 32b / 数据 32b(AXI4-Lite);bank 数据宽 256b': 'MMIO address 32b / data 32b (AXI4-Lite); bank data width 256b',
    'S_AXI MMIO 从口 + 8 bank 直连算子(mem0..7 各 wen/waddr/wdata/ren/raddr/rdata)':
        'S_AXI MMIO slave port + 8 banks wired straight to the operators (mem0..7, each with wen/waddr/wdata/ren/raddr/rdata)',
    '地址 32b / 数据 = DRAM_DW(两端同宽)': 'address 32b / data = DRAM_DW (same width on both sides)',
    '地址 32b / 数据 = 8xTout;一个像素正好一拍,不需要通道重排':
        'address 32b / data = 8xTout; one pixel is exactly one beat, so no channel re-ordering is needed',
    '地址 32b / 数据固定 256b(一拍 16 个 FP16 激活或一拍权重)':
        'address 32b / data fixed at 256b (one beat = 16 FP16 activations or one weight beat)',
    '地址 32b / 数据 = 8×Tout(选 8→64b · 16→128b · 32→256b),外接 resizer 收/扩到总线宽':
        'address 32b / data = 8×Tout (8→64b · 16→128b · 32→256b); an external resizer brings it to the bus width',
    '次顶层 biriscv_soc 的 DRAM AXI master 端口;DDR4 控制器在板级顶层(外面)。地址 32b / 数据 = DRAM_DW(32/64/128/256 可配)':
        'The DRAM AXI master port of the second-level top biriscv_soc; the DDR4 controller lives in the board-level top (outside). Address 32b / data = DRAM_DW (32/64/128/256, configurable)',
    '合并出 BUS_DW 总线 → 仲裁后 resizer u_rsz_out(在平铺顶层 aivado_acc_flat 内)。其后统一走 u_dma_wide(128→DRAM_DW)+ axi_arb_wide 宽路旁路 32b arb。':
        'Merges into the BUS_DW bus, then the post-arbitration resizer u_rsz_out (inside the flattened top aivado_acc_flat). After that everything takes u_dma_wide (128 to DRAM_DW) + axi_arb_wide, the wide path that bypasses the 32b arbiter.',
    'aivado_acc_flat 内例化(.S_DW=ACC_DW,.M_DW=BUS_DW)。S_DW=M_DW 直通;否则上/下采。仲裁【后】。其后末级统一走 u_dma_wide(128→DMA_DW)。':
        'Instantiated inside aivado_acc_flat (.S_DW=ACC_DW, .M_DW=BUS_DW). Passthrough when S_DW=M_DW, otherwise up/downsizes. Sits AFTER arbitration. The final stage after it is always u_dma_wide (128 to DMA_DW).',
    'aivado_acc_flat g_dmawide:axi_width_resizer #(.S_DW(128),.M_DW(DMA_DW)) u_dma_wide。128==DMA_DW 直通;<128 降;>128(256)升。统一宽路恒例化(一件覆盖各档)。':
        'aivado_acc_flat g_dmawide: axi_width_resizer #(.S_DW(128),.M_DW(DMA_DW)) u_dma_wide. Passthrough when DMA_DW is 128; downsizes below 128; upsizes above (256). Always instantiated on the unified wide path (one block covers every tier).',
    'aivado_acc_flat 内:acc_sram256_mmio_ctrl_8mem #(.RD_LATENCY(1)) u_acc_mmio。算子中间激活的片上 scratchpad,8 独立 bank;CPU 经 SoC tap output7 MMIO 灌/取,算子经 mem0..7 口 compute。与算子 CSR(tap output6→u_ctrl_xbar)并列,同属加速器 MMIO 区。':
        'Inside aivado_acc_flat: acc_sram256_mmio_ctrl_8mem #(.RD_LATENCY(1)) u_acc_mmio. The on-chip scratchpad for intermediate activations, 8 independent banks; the CPU loads and reads it over MMIO through SoC tap output7, the operators compute through the mem0..7 ports. It sits beside the operator CSRs (tap output6 into u_ctrl_xbar) in the accelerator MMIO region.',
    'biriscv_soc g_dramwide:axi_rd_4kb_split #(.DW(DRAM_DW),.IDW(4)) u_acc_rd_split。跨 4KB 页边界的 INCR 读突发切成多笔下游突发→R 流拼接(真 MIG 跨界读会错,仿真模型不查)。位于 u_dma_wide 读口 → axi_arb_wide in1 之间;写通道直连不经此件。':
        'biriscv_soc g_dramwide: axi_rd_4kb_split #(.DW(DRAM_DW),.IDW(4)) u_acc_rd_split. An INCR read burst that crosses a 4KB page boundary is cut into several downstream bursts and the R stream is stitched back together (a real MIG returns wrong data on a crossing read; the simulation model does not check). It sits between the u_dma_wide read port and axi_arb_wide in1; the write channel is wired straight through.',
    'biriscv_soc g_dramwide:axi_width_resizer #(.S_DW(32),.M_DW(DRAM_DW)) u_cpu_upsizer。把 CPU/boot 32b 合并流升宽到 DRAM_DW → axi_arb_wide in0。统一宽路:所有档都在(32档为直通)。':
        'biriscv_soc g_dramwide: axi_width_resizer #(.S_DW(32),.M_DW(DRAM_DW)) u_cpu_upsizer. Upsizes the merged 32b CPU/boot stream to DRAM_DW into axi_arb_wide in0. On the unified wide path it exists at every tier (a passthrough at 32).',
    'in0=CPU 升宽流(u_cpu_upsizer 32→DRAM_DW) · in1=加速器宽 DMA(u_dma_wide 128→DRAM_DW) → outport=宽 DRAM(mem_*)。biriscv_soc g_dramwide: axi_arb_wide #(.DATA_WIDTH(DRAM_DW))。':
        'in0 = upsized CPU stream (u_cpu_upsizer 32 to DRAM_DW) · in1 = accelerator wide DMA (u_dma_wide 128 to DRAM_DW) → outport = wide DRAM (mem_*). biriscv_soc g_dramwide: axi_arb_wide #(.DATA_WIDTH(DRAM_DW)).',
    '0=JTAG调试 · 1=cpu_d(访存) · 2=cpu_i(取指) → outport→升宽器→2→1宽arb→DRAM。★2026-07 统一宽路(所有 DRAM_DW 档,含32):加速器 DMA 恒走独立宽路旁路本 arb,故只 3 路(原 inport3 加速器口已删)。本 arb 只合 CPU/boot 三路,再经 CpuUpsizer 升宽 → axi_arb_wide。':
        '0 = JTAG debug · 1 = cpu_d (load/store) · 2 = cpu_i (fetch) → outport → upsizer → 2-to-1 wide arbiter → DRAM. On the unified wide path (every DRAM_DW tier, 32 included) the accelerator DMA always takes its own wide path around this arbiter, hence only 3 inputs (the old accelerator inport3 is gone). This arbiter merges just the three CPU/boot streams, which CpuUpsizer then widens into axi_arb_wide.',
})

# ----DSE → 画布 → 导出 与 CLI 同一套参数;仿真 / 综合档位一致性 ----
_EN.update({
    "DSE→画布: %s %s, 算子 %s, DRAM_DW=%d — 可直接导出工程(与 aivado generate 同一套参数)":
        "DSE→Canvas: %s %s, ops %s, DRAM_DW=%d — ready to export (same parameters as aivado generate)",
    "✅ 已按 DSE 结果生成画布:%s %s,算子 %s。": "✅ Canvas generated from the DSE result: %s %s, ops %s.",
    "按 DSE 结果导出(模型 %s,与 aivado generate 同一套参数,含 %d 个构建宏)":
        "Exporting the DSE result (model %s, same parameters as aivado generate, %d build macros)",
    "画布在「DSE → 画布」之后改过(模型 %s),按手工画布导出:DSE 选的构建宏不再写进工程":
        "The canvas was edited after DSE → Canvas (model %s); exporting it as a hand-made design: "
        "the build macros DSE chose will not be written into the project",
    "按画布导出(手工设计)": "Exporting the canvas (hand-made design)",
    "画布已偏离 DSE 结果": "Canvas differs from the DSE result",
    "继续按当前画布导出?(要 DSE 那套,重新点 DSE → 生成画布)":
        "Export the current canvas anyway? (For the DSE configuration, run DSE → Generate Canvas again.)",
    "收集导出参数失败:%s": "Could not collect the export parameters: %s",
    "导出可达性自检跳过(收集导出参数失败:%s)": "Export reachability self-check skipped (could not collect the export parameters: %s)",
    "没找到导出树里的 ZCU102 build_stage2.tcl,档位一致性没查":
        "ZCU102 build_stage2.tcl not found in the exported tree; simulation/synthesis tier consistency not checked",
    "ZCU102 build_stage2.tcl 里没认出 synth_design 段,档位一致性没查":
        "No synth_design block recognised in the ZCU102 build_stage2.tcl; tier consistency not checked",
    "仿真与综合档位一致:run_sim.sh 与 build_stage2.tcl 都是 %s":
        "Simulation and synthesis use the same tiers: run_sim.sh and build_stage2.tcl both have %s",
    "(默认档)": "(default tiers)",
    "仿真与综合档位不一致:run_sim.sh %s ≠ build_stage2.tcl %s —— 照这棵树建出的 bit 不是仿真验过的设计":
        "Simulation and synthesis tiers differ: run_sim.sh %s ≠ build_stage2.tcl %s — a bit built from this tree "
        "is not the design that was simulated",
    # 检查 AXI:顶层固定件 / 算子没接 / BUS_DW 不生效
    "片外 DRAM": "Off-chip DRAM",
    "控制 crossbar": "Control crossbar",
    "数据 crossbar": "Data crossbar",
    "画布缺「%s」:导出总会生成带它的标准 SoC,画布和导出的工程对不上(「打开示例」可以重铺)":
        "The canvas has no \"%s\": export always generates the standard SoC with it, so the canvas and the exported "
        "project disagree (Open Example re-lays a complete canvas)",
    "算子「%s」的 %s 没接:画布上它不在控制 / 数据通路里":
        "Operator \"%s\": %s not connected — on the canvas it is not on the control / data path",
    "数据 crossbar 选了 DATA_WIDTH=%d:导出的 RTL 不受它影响(内部数据总线 = ACC_DW,由各算子 Tout 档决定),只是画布上的位宽标注":
        "Data crossbar DATA_WIDTH=%d does not change the exported RTL (the internal data bus is ACC_DW, set by the "
        "operators' Tout tiers); it only labels widths on the canvas",
    '<b>%sb</b>:只用于画布上的连线位宽标注 —— 导出的顶层里数据 crossbar 按 ACC_DW(由各算子 Tout 档决定)例化,'
    '这里改了不影响生成的 RTL。位宽不一致的连线会保留,在「检查 AXI 参数」里报出。':
        "<b>%sb</b>: only labels link widths on the canvas — in the exported top the data crossbar is instantiated "
        "at ACC_DW (set by the operators' Tout tiers), so changing this does not change the generated RTL. "
        "Links with mismatched widths are kept and reported by Check AXI Params.",
    "<b>32(零回归基线)</b>:同样走统一宽路 —— 加速器 u_dma_wide 128→32、CPU 升宽器直通,"
    "在 axi_arb_wide(2→1)合流 → 32b DRAM;与删掉的老 32b 路逐位等价。":
        "<b>32 (zero-regression baseline)</b>: also takes the unified wide path — accelerator u_dma_wide 128→32, "
        "CPU upsizer passthrough, merged in axi_arb_wide (2→1) → 32b DRAM; bit-identical to the removed old 32b path.",
    # 工具栏悬停提示
    "核对画布:连线位宽、crossbar 扇入扇出、悬空口、CSR 窗口;再试导出一次,确认 GUI 上的设置真写进了工程、仿真与综合档位一致":
        "Checks the canvas (link widths, crossbar fan-in/out, dangling ports, CSR windows), then does a trial export to "
        "confirm the GUI settings really reach the project and that simulation and synthesis use the same tiers",
    "每个算子的控制窗口 / CSR 基址 / 私有 SRAM 口": "Each operator's control window / CSR base / private SRAM ports",
    "生成可独立仿真、出 bit 的工程目录(RTL + CPU/SoC + 裸机驱动 + 仿真脚本 + FPGA 脚本)(Ctrl+E)":
        "Generates a self-contained project folder you can simulate and build a bitstream from "
        "(RTL + CPU/SoC + bare-metal drivers + simulation scripts + FPGA scripts) (Ctrl+E)",
    "载入模型 JSON,扫阵列 / 缓存 / DRAM 宽度 / 复用方案,估逐层延迟;「生成 → 画布」按 ZCU102 预算摆出推荐的 SoC":
        "Load a model JSON and sweep array / buffer / DRAM width / reuse to estimate per-layer latency; "
        "Generate → Canvas lays out the recommended SoC within the ZCU102 budget",
    "有选中就缩放到选中的节点,否则显示整张图": "Zoom to the selected nodes, or to the whole canvas if nothing is selected",
    "看选中算子的内部架构(只读子图)": "Show the selected operator's internal architecture (read-only sub-graph)",
    "从算子内部架构回到 SoC 画布": "Back from an operator's internals to the SoC canvas",
    # 导出摘要、长路径提示等
    "—— 导出器的详细日志 ——": "—— detailed exporter log ——",   # 日志跟 GUI 语言走,不再标 "(in Chinese)"
    "=== 导出摘要 ===": "=== Export summary ===",
    "目录:%s": "Folder: %s",
    "算子:%s": "Operators: %s",
    "阵列档 tout_tier=%s · DRAM_DW=%s · %d 个文件": "Array tier tout_tier=%s · DRAM_DW=%s · %d files",
    "接下来(在 WSL / Linux 里,进这个目录):": "Next (in WSL / Linux, from this folder):",
    "bash run_sim.sh all      # 仿真:每个算子跑一遍,对 golden": "bash run_sim.sh all      # simulate every operator against its golden",
    "bash fpga/zcu102/scripts/run_stage2.sh   # ZCU102 出 bit(要 Vivado)":
        "bash fpga/zcu102/scripts/run_stage2.sh   # build the ZCU102 bitstream (needs Vivado)",
    "其它脚本:%s": "Other scripts: %s",
    "导出路径太长": "Export path too long",
    "导出目录 %s\n里最深的文件会超过 Windows 的 259 字符路径上限(本机没开长路径),导出会中途失败。\n\n改用短一点的文件夹名 %s 吗?":
        "The deepest files under the export folder\n%s\nwould exceed Windows' 259-character path limit (long paths are "
        "not enabled on this machine), so the export would fail half-way.\n\nUse the shorter folder name %s instead?",
    "所选位置 %s 太深:导出树里最深的文件会超过 Windows 的 259 字符路径上限(本机没开长路径)。\n\n请选一个浅一点的目录(比如 C:\\work),或者在 Windows 里打开长路径支持。":
        "The chosen location %s is too deep: the deepest files of the export would exceed Windows' 259-character "
        "path limit (long paths are not enabled on this machine).\n\nPick a shallower folder (e.g. C:\\work), "
        "or enable long-path support in Windows.",
    "(进入内部视图后,之前的操作不能再撤销)": "(after entering an internal view, earlier edits can no longer be undone)",
    # 未保存提示、导出目录选择等
    "未保存的画布": "Unsaved canvas",
    "选择导出目录(空目录直接写进去;已有内容的目录会在其下新建一个子文件夹)":
        "Choose the export directory (an empty one is used as it is; in a non-empty one a subfolder is created)",
    "%s.%s(%s %s)未连接 → %s":
        "%s.%s (%s %s) not connected → %s",
    "tie 0/无配置":
        "tied to 0 / not configured",
    "悬空输出":
        "output left open",
    "%s(%s):接口推断失败 %s":
        "%s (%s): could not infer the interface: %s",
    "gui 不认识这个选项:%s\n用法:python aivado.py gui      (没有别的选项;语言用 --lang en|zh 或界面右上角的下拉)":
        "gui: unknown option: %s\nusage: python aivado.py gui      (no other options; language: --lang en|zh or the switch in the title bar)",
    "适配视图时没能给最右边的节点名留出位置(可能被裁掉一截)。":
        "Fit view could not leave room for the name of the rightmost node (it may be clipped).",
    "铺画布前没能暂停重绘(只影响观感:铺的过程会被看到)。":
        "Could not pause repainting before laying the canvas (cosmetic: the build-up is visible).",
    "「%s」是每个工程都要有的底座,不能删(其余选中的节点照常删除)。":
        "'%s' is the base every project needs and cannot be deleted (the other selected nodes were deleted).",
    "「%s」是每个工程都要有的底座,不能删。":
        "'%s' is the base every project needs and cannot be deleted.",
    "🧩 补齐标准底座…":
        "🧩 Complete the standard base…",
    "保留画布上的算子和它们的参数,把控制 / 数据 crossbar、各级位宽转换器、仲裁器、片上 SRAM、DRAM 端口按标准结构补齐并连好线":
        "Keeps the operators on the canvas with their settings and adds the control / data crossbars, width resizers, arbiters, on-chip SRAM and DRAM port in the standard structure, wired",
    "补齐标准底座":
        "Complete the standard base",
    "画布上还没有算子。先从「添加 IP」放至少一个算子,再补齐底座。":
        "There is no operator on the canvas yet. Add at least one from Add IP, then complete the base.",
    "现在在算子内部架构图里(只读);先按 Z 返回主体工程。":
        "You are inside an operator's internal diagram (read-only); press Z to go back to the top-level project first.",
    "将保留 %d 个算子(%s)和它们的全部参数,并按标准结构重建其余部分:\n控制 / 数据 crossbar、每个算子的位宽转换器、仲裁器、片上 SRAM、DRAM 端口,全部连好线。\n\n画布上手工放的基础设施节点和手工连的线会被标准的替换,这一步不能用 Ctrl+Z 撤销。继续?":
        "This keeps %d operator(s) (%s) with all their settings and rebuilds the rest in the standard structure:\ncontrol / data crossbars, a width resizer per operator, arbiters, on-chip SRAM and the DRAM port, all wired.\n\nInfrastructure nodes and links placed by hand are replaced by the standard ones; this step cannot be undone with Ctrl+Z. Continue?",
    "补齐底座后,算子 %s 的参数「%s」没能恢复成原来的值。":
        "After completing the base, option '%s' of operator %s could not be restored to its previous value.",
    "✅ 已补齐标准底座:%d 个算子保留原参数,其余节点和连线按标准结构建好。可以点「检查 AXI 参数」确认。":
        "✅ Standard base completed: %d operator(s) kept their settings, the other nodes and links were built in the standard structure. Run Check AXI Params to confirm.",
    "找不到这个文件:%s":
        "File not found: %s",
    "打不开这个文件(%s):%s":
        "Cannot open this file (%s): %s",
    "这个文件不是 UTF-8 编码(可能是 UTF-16 或 GBK)。用文本编辑器另存为 UTF-8 再试。":
        "This file is not UTF-8 text (it may be UTF-16 or GBK). Save it as UTF-8 in a text editor and try again.",
    "这个文件不是合法的 JSON:第 %d 行第 %d 列附近有语法错误(常见的是多了或少了逗号、引号、括号)。":
        "This file is not valid JSON: syntax error near line %d, column %d (usually a missing or extra comma, quote or bracket).",
    "这不是 Aivado 的工程文件(.quan)。工程文件由「文件 → 保存工程」存出来;模型层表请在「DSE 设计空间探索」里载入。":
        "This is not an Aivado project file (.quan). Project files are written by File > Save Project; load a model layer table in Design Space Exploration instead.",
    "模型换了(或上一次运行没有成功):上一次的结果已经清掉。点 ▶ 运行 DSE 重新算。":
        "The model changed (or the last run failed): the previous results were cleared. Click Run DSE to compute again.",
    "⚠ 实测是解码每个 token 的时间,和旁边「整段序列过一遍」的估算不是同一个量,不能直接相除":
        "⚠ the measurement is per decoded token; it is not the same quantity as the whole-sequence estimate next to it",
    "整网 · 选定硬件(与命令行 aivado dse 相同)":
        "Whole network on the selected hardware (same as the CLI)",
    "%s 拍 @ %d MHz · 阵列 Tin×Tout = %d×%d · %dKB · DW%d(右边「统一硬件最优」只在左侧勾选的范围内搜,所以可能不同)":
        "%s cyc @ %d MHz · array Tin×Tout = %d×%d · %dKB · DW%d (the 'best single hardware' card searches only the ranges ticked on the left, so it may differ)",
    "下界参考 · 做不到":
        "Lower bound, not achievable",
    "%s 拍:每层各用自己最优的硬件时的总和。整网只能用一套硬件,达不到这个数":
        "%s cyc: the sum when every layer gets its own best hardware. One network uses one hardware, so this is not reachable",
    "逐层:每层各自的最优(下界;整网用一套硬件的结论见上面的卡片)":
        "Per layer: each layer's own optimum (a lower bound; the single-hardware result is in the cards above)",
    "这一层自己的最优 (Tout·Tin·buf·DW)":
        "This layer's own optimum (Tout·Tin·buf·DW)",
    "延迟":
        "Latency",
    "拍":
        "cyc",
    "搬运":
        "data movement",
    "算力":
        "compute",
    "数值精度、MX 档位与目标函数(与命令行 aivado dse 相同)":
        "Numeric precision, MX tiers and objective (same as the command-line aivado dse)",
    "逐层延迟":
        "Latency per layer",
    "画布的环检测没能关掉:连成环的线(算子 ↔ DRAM)可能被拒绝。":
        "Could not switch off cycle detection on the canvas: links that close a loop (operator <-> DRAM) may be refused.",
    "节点的拖动整理没接上:新节点不会自动上色,松手后也不会推开重叠。":
        "The drag-tidy hook is not connected: new nodes are not tinted and overlaps are not pushed apart on release.",
    "参数联动没接上:改位宽、Tout、外设勾选之后,端口和说明不会自动刷新。":
        "The parameter hook is not connected: ports and notes will not refresh after a width, Tout or peripheral change.",
    "示例里的位宽转换器没能设好输入位宽(画布上还是默认值)。":
        "A width resizer of the example could not be given its input width (the canvas still shows the default).",
    "外设端口没能跟上勾选的变化。":
        "The peripheral ports could not follow the check boxes.",
    "画布数据没能按算子次序整理(按原始次序处理)。":
        "Could not order the canvas data by operator sequence (using the raw order).",
    "算子内部架构图的一种模块没能注册(图里会缺这一块)。":
        "A block type of the operator's internal diagram could not be registered (that block will be missing).",
    "算子内部架构图里有连线没画上(图不完整)。":
        "A link of the operator's internal diagram could not be drawn (the diagram is incomplete).",
    "节点的隐藏参数「%s」没能建出来。":
        "Hidden parameter '%s' of a node could not be created.",
    "crossbar 的端口没能补到要求的个数。":
        "The crossbar ports could not be grown to the requested count.",
    "节点的缓存档位「%s」没能设成默认值。":
        "Cache option '%s' of a node could not be set to its default.",
    "判断画布有没有未保存的修改时出错;在它恢复之前一律按「有修改」处理。":
        "Could not tell whether the canvas has unsaved changes; until this recovers it is treated as modified.",
    "刷新标题栏的未保存标记时出错。": "Could not refresh the unsaved-changes marker in the title bar.",
    "打开的画布上 crossbar 的口数没能按算子个数补齐。":
        "Could not grow the crossbar ports of the loaded canvas to the number of operators.",
    "打开的画布上有节点互相压着,没能自动推开(可以用「整理布局」)。":
        "Some nodes of the loaded canvas overlap and could not be pushed apart automatically (try Tidy Layout).",
    "已断开:%s → %s(一个口只接一根线;要找回按 Ctrl+Z)":
        "Disconnected: %s → %s (one link per port; press Ctrl+Z to get it back)",
    "(拖动时原来的连线若被顶掉,按 Ctrl+Z 找回)": "(if dragging dropped the previous link, Ctrl+Z restores it)",
    "现在在算子内部架构图里(只读);先按 Z 返回主体工程再添加 IP":
        "You are in an operator's internal view (read-only); press Z to go back to the SoC canvas before adding IP",
    # 右键菜单
    "配置…": "Configure…",
    "看内部架构 (X)": "Show internals (X)",
    "删除": "Delete",
    # 编辑菜单 / 节点信息栏
    "编辑 ▾": "Edit ▾",
    "撤销": "Undo",
    "重做": "Redo",
    "全选": "Select All",
    "删除选中 (Del)": "Delete Selected (Del)",
    "删除 %d 个节点": "Delete %d node(s)",
    "单击节点看它的信息;双击算子 / 接口节点打开配置框。":
        "Click a node to see its details; double-click an operator / interface node to configure it.",
    "选中了 %d 个节点": "%d nodes selected",
    "连线": "Links",
    "输入 %d / %d 已接,输出 %d / %d 已接": "inputs %d / %d connected, outputs %d / %d connected",
    "双击打开配置框(Tout / base_Tin / 缓存 / 子功能 / CSR 窗口);X 看内部架构。":
        "Double-click to configure (Tout / base_Tin / buffers / sub-features / CSR window); X shows its internals.",
    "双击打开 AXI 接口配置框。": "Double-click to configure the AXI interface.",
    "可调项在下面的属性面板里。": "Its settings are in the properties panel below.",
    # 导出到已有目录
    "导出目录已存在": "Export folder already exists",
    "目录已经有内容:\n%s": "The folder is not empty:\n%s",
    "直接导出会和上一次的文件混在一起。先清空这个目录再导出吗?":
        "Exporting now would mix with the previous export's files. Empty this folder first, then export?",
    "清空后导出": "Empty and export",
    "清空目录失败:%s": "Could not empty the folder: %s",
    # DSE 窗口的文字:源码里写中文,英文模式按这张表换。
    #   英文一侧与这个窗口一贯的英文逐字相同,EN 模式的界面不变(check_gui_smoke 按 "UNIFIED-HW BEST" 找卡片)。
    "Aivado — 设计空间探索": "Aivado — Design Space Exploration",
    "📂 载入模型 JSON…": "📂 Load Model JSON…",
    "MNIST 示例": "MNIST example",
    "解析成本模型 · SoC": "analytic cost model · SoC",
    "▶ 运行 DSE": "▶ Run DSE",
    "⚙ 生成 → 画布": "⚙ Generate → Canvas",
    "PE 阵列 — Tout": "PE ARRAY — Tout",
    "约束:Tout ≤ Tin ≤ 2×Tout": "constraint: Tout ≤ Tin ≤ 2×Tout",
    "片上缓存 (KB)": "On-chip buffer (KB)",
    "复用方案": "Reuse scheme",
    "报告": "Report",
    "每层前 N 名:": "Top-N per layer:",
    "载入模型 JSON": "Load model JSON",
    "模型 JSON 要有 layers 列表(见 dse.py --example)": "model JSON needs a 'layers' list (see dse.py --example)",
    "载入失败": "Load failed",
    "%s · %d 层": "%s · %d layers",
    "先载入一个模型。": "Load a model first.",
    "每组至少选一个。": "Select at least one option in each group.",
    "没有合法的 Tout/Tin 组合(要 Tout ≤ Tin ≤ 2×Tout)。": "No valid Tout/Tin combo (need Tout ≤ Tin ≤ 2×Tout).",
    "所选搜索空间里有的层一个合法配置都没有。": "Some layer has no valid config under the selected search space.",
    "DSE 失败": "DSE failed",
    "生成": "Generate",
    "在左边选好搜索空间,再点 ▶ 运行 DSE。": "Set the search space on the left, then press ▶ Run DSE.",
    "实测 · 板级 golden": "MEASURED · board golden",
    "解析估算 · 整网": "ANALYTIC WHOLE-NET",
    "统一硬件最优": "UNIFIED-HW BEST",
    "与命令行 aivado dse 相同的结论": "SAME AS `aivado dse`",
    "阵列 Tin×Tout = %d×%d · %dKB · DW%d(右边那张只在左侧所选范围内搜,所以可能不同)":
        "array Tin×Tout = %d×%d · %dKB · DW%d (the card to the right only searches the ranges selected on the left, so it can differ)",
    "ⓘ 这些数是按板上实测逐算子标定过的估算(交付档:CNN Tout32 / transformer Tout16,DRAM_DW=256)。":
        "ⓘ These numbers are estimates calibrated per operator against board measurements (shipped tiers: CNN Tout32 / transformer Tout16, DRAM_DW=256).",
    "统一硬件最优 · 可建(ZCU102)": "UNIFIED-HW BEST · buildable (ZCU102)",
    "统一硬件最优 ⚠ 建不出来": "UNIFIED-HW BEST ⚠ not buildable",
    "瓶颈": "BOTTLENECK",
    "占整网 %.0f%%": "%.0f%% of whole-net",
    "逐层最优": "Per-layer optimum",
    "逐层延迟 (µs)": "Per-layer latency (µs)",
    "层": "Layer",
    "类型": "Type",
    "形状": "Shape",
    "最优 (Tout·Tin·buf·DW)": "Best (Tout·Tin·buf·DW)",
    "复用": "Reuse",
    "延迟 µs": "Latency µs",
    "受限于": "Bound",
    # DSE 卡片:建不出来的原因
    "该模型没有 base_Tin 旋钮(只能 Tin=Tout)": "this model has no base_Tin knob (Tin must equal Tout)",
    "装不下 ZCU102": "does not fit the ZCU102",
    "DRAM_DW 至少要 %d 位(AXI 256 拍突发上限)": "DRAM_DW must be at least %d bits (AXI 256-beat burst limit)",
    # crossbar:一个口只接一根线
    "%s 的「%s」已经接了一个 master,每个口只接一个(要多接请双击 crossbar 加口)":
        "%s: \"%s\" already has a master; one per port (double-click the crossbar to add ports)",
    "%s 的「%s」已经接了一个 slave,每个口只接一个(要多接请双击 crossbar 加口)":
        "%s: \"%s\" already has a slave; one per port (double-click the crossbar to add ports)",
    # 节点说明文字更正(平铺顶层:8 个控制窗口、数据 crossbar 按 ACC_DW)
    "地址 32b / 数据 = ACC_DW(随 Tout 档);DATA_WIDTH 下拉只作画布标注":
        "addr 32b / data = ACC_DW (follows the Tout tier); the DATA_WIDTH drop-down only labels the canvas",
    "扇入 N = N_MST = 算子数(最多 8);固定优先级仲裁,ID 高位打来源":
        "Fan-in N = N_MST = op count (up to 8); fixed-priority arb, source tagged in ID high bits",
    "地址 32b / 画布标注 DATA_WIDTH=%db(导出的 RTL 按 ACC_DW,随 Tout 档)":
        "Address 32b / canvas label DATA_WIDTH=%db (the exported RTL uses ACC_DW, which follows the Tout tier)",
    '<b>%s 个算子 · 顶层 aivado_acc_flat</b>  (控制 CSR 基址 0x96000000 / PERIPH6,每算子窗口跨度 0x40000;片上 SRAM 0x97000000 / PERIPH7)':
        '<b>%s operators · top aivado_acc_flat</b>  (control CSR base 0x96000000 / PERIPH6, 0x40000 per-operator window span; on-chip SRAM 0x97000000 / PERIPH7)',
    # 从 JSON 导入算子
    "选择算子登记 JSON(custom_ops 格式)": "Choose an operator registration JSON (custom_ops format)",
    "顶层必须是 {op_key: spec} 字典": "The top level must be an {op_key: spec} object",
    "✅ 已导入 %d 个算子 → 「添加 IP」里可拖": "✅ Imported %d operator(s) → drag them from Add IP",
    "ℹ %d 个之前已经登记过,这次按 JSON 更新:%s": "ℹ %d already registered, updated from this JSON: %s",
    "ℹ 跳过 %d 个内置算子(%s):GUI 自带,以内置为准":
        "ℹ Skipped %d built-in operator(s) (%s): they ship with the GUI, the built-in definition wins",
    "⚠ %d 个没通过校验,没导入:": "⚠ %d failed validation and were not imported:",
})



# ---- 报出来的失败(acc_common.report_problem 等)----
_EN.update({
    '=== 没有做成的事(画布 / 导出可能和预期不一样)===':
        '=== Things that did not get done (the canvas / export may differ from what you expect) ===',
    '有一根线没连上:%s 的第 %d 个输出 → %s 的第 %d 个输入':
        'A wire could not be connected: %s, output %d → %s, input %d',
    'DRAM 节点的 DRAM_DW 没能设成 %s':
        'DRAM_DW of the DRAM node could not be set to %s',
    '%s 的位宽没能设成 %s':
        'The width of %s could not be set to %s',
    '%s 的 M_DW 没能设成 %s':
        'M_DW of %s could not be set to %s',
    '控制 crossbar 没能撑成 %d 个口':
        'The control crossbar could not be resized to %d ports',
    '数据 crossbar 没能撑成 %d 个口':
        'The data crossbar could not be resized to %d ports',
    '%s 的片上缓存档位读不出来,BRAM 总量里没算它':
        'The on-chip cache settings of %s cannot be read; it is missing from the BRAM total',
    '%s 的端口数没能跟上算子数 %d':
        'The port count of %s could not follow the operator count %d',
    '算子 %s 的「%s」读不出来(%s)':
        'Operator %s: option "%s" cannot be read (%s)',
    '算子 %s 的片上缓存档位读不出来(%s)':
        'The on-chip cache settings of operator %s cannot be read (%s)',
    '算子 %s 的 Tout 没能设成 %s(画布上还是默认值)':
        'Tout of operator %s could not be set to %s (the canvas still shows the default)',
    '算子 %s 的 base_Tin 没能设成 %s(画布上还是默认值)':
        'base_Tin of operator %s could not be set to %s (the canvas still shows the default)',
    '撤销没有做成':
        'Undo failed',
    '重做没有做成':
        'Redo failed',
    '「保存画布存档」这一步出错,画布还没有保存':
        'Saving the canvas archive failed; the canvas is not saved yet',
    '自定义算子「%s」没有装上(不会出现在「添加 IP」里)':
        'Custom operator "%s" could not be loaded (it will not appear under Add IP)',
    '%s 的缓存档位「%s」读不出来,导出时按默认值':
        '%s: cache setting "%s" cannot be read; the export uses the default',
    '外设裁剪选项「%s」读不出来,导出时按保留这个外设处理':
        'Peripheral option "%s" cannot be read; the export keeps this peripheral',
    'DRAM 节点的 DRAM_DW 读不出来(%s);下面几项按 32 检查,结果不可信':
        'DRAM_DW of the DRAM node cannot be read (%s); the items below are checked against 32 and are not reliable',
    '%s 的 S_DW 读不出来,这一项没有检查(%s)':
        'S_DW of %s cannot be read; this item was not checked (%s)',
    '%s 读不出来,没法和 DRAM_DW 比(%s)':
        '%s cannot be read, so it cannot be compared with DRAM_DW (%s)',
    '%s 的 %s 填的是「%s」,不是数字(界面和导出都会按默认值处理)':
        '%s: %s is "%s", not a number (the GUI and the export fall back to the default)',
    '有设置没有生效':
        'Settings not applied',
    '「%s」有 %d 项设置没有生效:%s':
        '"%s": %d setting(s) were not applied: %s',
    '「%s」的下面这些设置没有写到节点上,节点上还是原来的值:':
        'These settings of "%s" could not be written to the node; the node keeps its previous values:',
    '端口数':
        'port count',
    '算子选项读不出来':
        'Operator option cannot be read',
    '这一项读不出来,导出会按默认值走,和画布上显示的不一样。请重新打开这个算子的配置对话框设一遍。':
        'This option cannot be read, so the export would use the default, which differs from what the canvas shows. Open the configuration dialog of this operator and set it again.',
})

# ---- B4(2026-12):每个算子一个 CSR 窗口,addr[21:18] 选 16 个窗口 ----
_EN.update({
    '= 固定窗口(算子组每个成员一个):%s':
        '= fixed windows (one per member of the operator group): %s',
    '%s:窗口 %s 没有算子,自由网表不补应答桩(CPU 访问这些窗口会等不到响应;「导出工程」生成的顶层会补)':
        "%s: windows %s have no operator; the free-form netlist adds no response stub there (a CPU access to them would never get a response; the top generated by 'Export project' adds one)",
    '扇出 N_SLV = 最大窗口号 + 1;addr[21:18] 选窗口 0..15(空窗口补 stub)':
        'Fan-out N_SLV = highest window + 1; addr[21:18] selects window 0..15 (empty windows get a stub)',
    'win 0..15 → 0x96000000 + win*0x40000':
        'win 0..15 → 0x96000000 + win*0x40000',
    '每个子算子一张寄存器表、一个 CSR 窗口(3/6/7/8)':
        'One register file and one CSR window per sub-operator (3/6/7/8)',
    'elem 和 filter 各一张寄存器表、一个 CSR 窗口(2/9)':
        'elem and filter each have one register file and one CSR window (2/9)',
    'Elementwise 组 (elem / filter 两个算子,共用一个 MCIF)':
        'Elementwise group (two operators, elem / filter, sharing one MCIF)',
    'Matrix 组 (GEMM/Softmax/LN/CHPool 四个算子,共用一个 MCIF)':
        'Matrix group (four operators, GEMM/Softmax/LN/CHPool, sharing one MCIF)',
})

# ---- 导出:DSE 选择证书 + 保证级别(改进清单第 67 条)----
_EN.update({
    "选择证书:无(手工画布 / 改过的画布不是 DSE 的选择;保证合同写明 no selection certificate (GUI export))":
        "Selection certificate: none (a hand-made or edited canvas is not a DSE selection; the assurance contract "
        "says: no selection certificate (GUI export))",
    "选择证书:selection_certificate.json + model/selection_table.txt;保证级别 %s(和 aivado generate 同一份)":
        "Selection certificate: selection_certificate.json + model/selection_table.txt; assurance level %s "
        "(the same as aivado generate writes)",
})
