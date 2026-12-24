#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_all.py —— 一条命令跑完所有【不需要板子、不需要 Vivado、不需要参数】的仓库自检。

    python scripts/check_all.py            # 全跑,任一失败则非零退出
    python scripts/check_all.py --list     # 只列出会跑哪些,不执行
    python scripts/check_all.py -k calib   # 只跑名字里含 calib 的那几项
    python scripts/check_all.py -g repro   # 只跑一组(repro/nums/rtl/alive;--list 按组列出来)

为什么有这个入口:守卫脚本散在 scripts/ 和 models/ 下,分开跑容易漏;
  这里收成一个入口,提交前跑一次。

**跑不了的不在这里**,别误以为"全绿=全对":
  - `scripts/check_ifdef_port.py` 需要 `--file/--macro/--reference`,而 reference 是交付树里的
    文件(不在仓库),只能手工按 docs/from-src-fabric性能缺口-定位与修复.md 的命令跑;
  - 11 个全 SoC 算子仿真台要 Verilator + 裸机工具链,跑一轮几十分钟 → `bash tb/regress_all.sh`;
    (这里只有 flow-smoke 的第四步用 Verilator:三个导出工程的台,约 3 分钟;没有 Verilator 时那一项是 SKIP)
  - 板级 golden 要真板子 → `python aivado.py deploy <model> --skip-weights`;
  - 综合/时序要 Vivado → `fpga/*/build_*.tcl`。
"""
import argparse
import os
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY = sys.executable
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from aivado_i18n import T  # noqa: E402  中英输出(默认中文;AIVADO_LANG=en 出英文)

#   (名字, 命令, 一句话说明)
CHECKS = [
    ("doc-links",    [PY, "scripts/check_doc_links.py"],
     T("markdown 内部链接没有死链", "no dead internal links in the markdown")),
    ("doc-paths",    [PY, "scripts/check_doc_paths.py"],
     T("源码、脚本、清单、文档里以纯文本写的 docs/….md 路径都要真有这个文件(工作日志挪进 docs/archive/ 之后,"
       "注释和清单字段里的文档名不会再不报错地失效;改进清单 §22 第 6 条)",
       "every plain-text docs/....md path in code, scripts, manifests and docs names an existing file (after the work logs "
       "moved to docs/archive/, document names in comments and manifest fields can no longer go stale silently; tracker 22 item 6)")),
    ("portable",     [PY, "scripts/check_portable_paths.py"],
     T("交付路径上的脚本没有写死开发机路径", "scripts on the delivery path do not hard-code the developer machine's paths")),
    ("host-leaks",   [PY, "scripts/check_host_leaks.py"],
     T("入库文件(日志、报告、文档)里没有开发机的账户名、WSL 家目录、机器名(改进清单 §22 第 29 条;修复:--fix)",
       "no tracked file (logs, reports, docs) names the development machine's account, WSL home or host name "
       "(tracker 22 item 29; repair with --fix)")),
    ("axi-params",   [PY, "scripts/check_axi_param_consistency.py"],
     T("各算子的共享 AXI 宏(AXI_BURST_LEN)取值一致", "the shared AXI macro (AXI_BURST_LEN) has the same value in every operator")),
    ("manifests",    [PY, "models/deploy/check_manifests.py"],
     T("46 个部署清单(另有算子自测清单)引用的文件都在",
       "every file referenced by the 46 deployment manifests (plus the operator self-test manifests) exists")),
    ("recipe-bit",   [PY, "scripts/check_recipe_vs_deploy.py"],
     T("DSE 推荐的 build recipe 与【实际烧上板的那颗 bit】一致(不一致要登记+写理由)",
       "the build recipe DSE recommends matches the bit actually programmed on the board (differences must be registered with a reason)")),
    ("op-guards",    [PY, "scripts/check_operator_guards.py"],
     T("平铺顶层里的可选算子都能用 DISABLE_<OP> 裁掉(漏一个,裁不掉的算子会拖垮时序,例:WNS -1.385)",
       "every optional operator in the flat top can be removed with DISABLE_<OP> (an operator that cannot be removed can wreck timing, e.g. WNS -1.385)")),
    ("load-addrs",   [PY, "scripts/check_load_addrs.py"],
     T("部署清单往板上装的东西不撞固件镜像/裸机栈,两条装载项之间也不重叠",
       "what the manifests load onto the board does not overlap the firmware image / bare-metal stack, nor each other")),
    ("gen-artifacts",[PY, "scripts/check_generated_artifacts.py"],
     T("入库的生成产物都能被它的生成器逐字节重现(抓「手改生成文件」)",
       "every committed generated file is reproduced byte for byte by its generator (catches hand-edited generated files)")),
    ("split-mo",     [PY, "scripts/check_split_mo_copy.py"],
     T("卷积权重宽读口用的多笔在途拆分器 axi_rd_4kb_split_mo.v 和 axi_rd_4kb_split.v 的 SPLIT_MULTI_OUTSTANDING 那一支逻辑逐行相同",
       "the multi-outstanding splitter copy used by the conv wide weight port (axi_rd_4kb_split_mo.v) matches the "
       "SPLIT_MULTI_OUTSTANDING branch of axi_rd_4kb_split.v line for line")),
    ("rtl-lean",     [PY, "scripts/check_rtl_lean_equiv.py"],
     T("RTL → Lean 机检对应(4 KB 读拆分器两个分支和卷积权重口那份拷贝 × DW 8..1024;INT8 卷积点积核 × TIN 8..64 × INT8 / INT4 权重):yosys 重新抽网表、和入库的生成文件逐字节比,"
       "WSL 里重证 32 个组合(拆分器逐拍和参考机相等 + 每笔突发切块 = Split4k.lean 的 spSplit;点积核加法树每一级 = 模型的 pairSum、输出 = Int8Mac.dot),公理只许三条标准的;"
       "反例对照:改坏的 RTL 副本(拆分器不拆 / 页界算错,点积核部分和位宽写死 20 / INT4 权重零扩展)必须证不过且有内核算出的反例,意思不变的改写必须证过;没有 yosys / WSL 则 SKIP",
       "machine-checked RTL -> Lean correspondence (4 KB read splitter, both branches and the conv weight-port copy x DW 8..1024; INT8 conv dot-product core x TIN 8..64 x INT8/INT4 weights): yosys re-extracts "
       "the netlist and it must match the committed generated files byte for byte, the 32 proofs are re-checked in WSL "
       "(splitter: cycle-exact equality with the reference machine + every burst is cut exactly as spSplit in Split4k.lean; "
       "MAC: every adder-tree level equals the model's pairSum and the output equals Int8Mac.dot), only "
       "the three standard axioms; negative controls: broken RTL copies (no split / wrong page bound; partial sum hard-coded to 20 bits / "
       "zero-extended INT4 weights) must fail and have a kernel-computed counterexample, a meaning-preserving rewrite must still pass; SKIP without yosys / WSL")),
    ("fw-md5",      [PY, "scripts/check_firmware_md5.py"],
     T("部署清单记的 firmware_md5 能用清单自己那条命令重编出来(要裸机工具链,没有就 SKIP;重编到临时目录,不动 sdk/baremetal/build/ 里 deploy 要读的固件)",
       "the firmware_md5 in each manifest is reproduced by the manifest's own build command (needs the bare-metal toolchain, else SKIP; "
       "it builds into a scratch directory and leaves the firmware that deploy reads in sdk/baremetal/build/ alone)")),
    ("llm-fwgen",    [PY, "scripts/check_llm_fwgen.py"],
     T("交付的 transformer 固件(acc_qwen / gpt2 / gemma / deit.c)就是 gen_llm_firmware.py 从模型描述 + DSE 映射生成的那份,"
       "两次生成逐字节相同,清单的 firmware_build / until / expect 和规格一致(docs/自动生成边界.md)",
       "the shipped transformer firmware (acc_qwen / gpt2 / gemma / deit.c) is exactly what gen_llm_firmware.py generates from "
       "the model description + DSE mapping, two generations are byte-identical, and the manifests' firmware_build / until / "
       "expect agree with the specs")),
    ("dse-struct",   [PY, "models/verify_structural.py"],
     T("未标定的结构式 vs Tout8/DW128 bench 点(误差应与历史记录一致)",
       "uncalibrated structural formulas vs. the Tout8/DW128 bench points (errors should match the recorded history)")),
    ("dse-calib",    [PY, "models/verify_calib.py"],
     T("逐算子标定 vs 交付 bit 实测拍数(逐算子/整模型误差表)",
       "per-operator calibration vs. cycles measured on the shipped bits (per-operator / whole-model error tables)")),
    ("dse-hwcost",   [PY, "models/verify_hwcost.py"],
     T("硬件成本(LUT)估算 vs 12 颗 bit 的 post-route 实测", "hardware cost (LUT) estimate vs. post-route numbers of 12 bitstreams")),
    ("dse-valid",    [PY, "models/dse_validation.py", "--check"],
     T("DSE 标定 / 留出验证(docs/rtl-cleanup/2026-12-10-dse-validation.md):登记的卷积网格拟合和数据对得上,论文 5 个 FPGA 点"
       "仍是 0.6 ~ 5.8%,纯 PS 上 7 组量过 ≥ 2 套硬件的排序预测最优 = 实测最优,统一重建的事先登记预测文件在;"
       "留一硬件档(LOTO,models/dse_loto.py)的分档卷积拟合对得上、新档的 loto_tier 登记段在",
       "DSE calibration / held-out validation: the registered conv grid fit matches its data, the paper's 5 FPGA points are "
       "still 0.6-5.8%, the 7 pure-PS groups with >= 2 measured configurations rank the measured optimum first, and the "
       "pre-registered predictions for the unified rebuild are present; the leave-one-hardware-tier-out (LOTO, models/dse_loto.py) "
       "per-tier conv fits match their data and the loto_tier pre-registration section is present")),
    ("dse-lean",     [PY, "scripts/check_dse_lean.py"],
     T("DSE 的 Python 实现(models/dse.py)与 Lean 模型(formal/AivadoFormal/Dse.lean + DseRd.lean)逐项一致:成本 / 预算 / 档位 / "
       "选型全部、读通路的登记表和两段选择全部,层延迟(含各读通路)取一部分网格(快档;全量 `--full`);Lean 在 WSL 里,没有则 SKIP",
       "DSE's Python implementation (models/dse.py) agrees item by item with the Lean model (formal/AivadoFormal/Dse.lean + "
       "DseRd.lean): all cost / budget / tier / selection items, the read-path registry and the two-stage selection, and part "
       "of the layer-latency grid incl. every read path (fast mode; `--full` for all); "
       "Lean runs in WSL, SKIP without it")),
    ("dse-select",   [PY, "scripts/check_dse_select_lean.py"],
     T("DSE 的整套选择(第一段 + 读通路宽度 + dse_to_build.pick_rd)由 Lean 编出来的 `lake exe dseselect` 照 dse.py 导出的"
       "候选表重做一遍(读通路合法性 Lean 自己判),13 个模型 × 2 块板子与 dse.py 逐字节相同(改进清单第 32 条;"
       "Lean 在 WSL 里,没有则 SKIP)",
       "DSE's whole selection (stage 1 + read-path width + dse_to_build.pick_rd) is redone by the compiled Lean program "
       "`lake exe dseselect` from the candidate table dse.py exports (Lean decides read-path legality itself); "
       "byte-identical to dse.py for 13 models x 2 boards (tracker item 32; Lean runs in WSL, SKIP without it)")),
    ("strict-assurance", [PY, "scripts/check_strict_assurance.py"],
     T("DSE 选择证书 + Lean 独立检查器(lake exe dsecert:自己枚举定义域(含 MX 档)、查合法性、重做选择),两级保证:"
       "cost-checked(A 级,Lean 还重算每一项代价和预算)11 份、trusted-cost(B 级,没建模的代价项取表里的,合同逐项列出 + sha256)"
       "16 份,Python 预言的级别 / 信任条数与 Lean 逐份相同;反向对照(删 / 加候选、改建了模的代价、翻合法性 / MX 档标定 / 读口、"
       "改声称的选择 / 缓存 / δ)都查得出来,信任的代价项照实印「查不出」;aivado generate --strict-assurance[=LEVEL] 端到端"
       "(改进清单第 51、67 条;Lean 在 WSL 里,没有则 SKIP)",
       "DSE selection certificate + independent Lean checker (lake exe dsecert: enumerates the domain incl. MX tiers, checks "
       "legality, redoes the selection) at two levels: cost-checked (Level A, Lean also recomputes every cost term and the "
       "budget) for 11 manifests, trusted-cost (Level B, unmodeled cost terms are taken from the table and listed with sha256 "
       "in the contract) for 16; Python's predicted level and trusted counts equal Lean's for every manifest; negative "
       "controls (drop / add a candidate, perturb a modeled cost, flip legality / MX tier calibration / read port, change the "
       "claimed choice / buffer / delta) are all caught, trusted cost terms are reported as not caught; aivado generate "
       "--strict-assurance[=LEVEL] end to end (tracker items 51, 67; Lean runs in WSL, SKIP without it)")),
    ("premises",     [PY, "scripts/check_premises.py"],
     T("定理前提登记表:models/premises.json == Lean 生成的那一份(formal/AivadoFormal/Premises.lean,lake exe premises),"
       "docs/定理前提登记表.md 从它生成;每条静态前提都有反例配置,在 CLI generate / DSE 输出 / GUI 导出 / 自定义算子"
       "每条路径上被拒,交付的配置全过(models/test_premise_check.py);Lean 不在时只做结构检查(SKIP)",
       "theorem premise registry: models/premises.json == the copy Lean generates (formal/AivadoFormal/Premises.lean, "
       "lake exe premises), docs/定理前提登记表.md is generated from it; every static premise has a counterexample "
       "configuration that is refused on every path (CLI generate / DSE output / GUI export / custom operators) and the "
       "delivered configurations pass (models/test_premise_check.py); structure checks only (SKIP) without Lean")),
    ("extract-diff", [PY, "scripts/check_extract_diff.py"],
     T("前提登记表的 Python 参数抽取(信任边界 trust:py_params;改进清单第 66 条)的差分检查:premise_check 从导出参数 / 构建宏 / "
       "层表算出的环境 vs 第二来源(生成工程和交付 bit 的 Verilator 展开参数、交付固件的层表和硬件宏)vs Lean 的 P.eval"
       "(lake exe premeval);快档 = 9 份清单 + 快照里全部随机导出器配置当场重算、现场展开一颗交付 bit,全量(--full)和负对照"
       "(--inject all)见 docs/rtl-cleanup/2026-12-10-loto-extract.md;已查清的差别 F1–F7 单列,不算新的不一致",
       "differential check of the premise registry's Python parameter extraction (trust boundary trust:py_params, tracker "
       "item 66): the environments premise_check derives from export arguments / build defines / layer tables vs a second "
       "source (Verilator-elaborated parameters of generated projects and delivered bits, layer tables and hardware macros "
       "of the delivered firmware) vs Lean P.eval (lake exe premeval); quick mode = 9 manifests + every random exporter "
       "configuration in the snapshot recomputed live plus one delivered bit elaborated live; full mode (--full) and the "
       "negative control (--inject all) are in docs/rtl-cleanup/2026-12-10-loto-extract.md; known differences F1-F7 are "
       "listed separately and are not new mismatches")),
    ("second-gen",   [PY, "scripts/check_second_gen.py"],
     T("第二个生成器上的前提登记表(FlexiGen 的 VersaCore 空间阵列 + 先做的 hls4ml 1.3.1 Dense):formal/secondgen/"
       "{flexigen,hls4ml}_premise{s,_cover,_sound}.json == lake exe flexigenprem / hls4mlprem 的输出(同一个假设完备性检查器和 "
       "Admissible 生成器,参数换成各自的表);FINN 的 finn/finn_premise{s,_cover,_sound}.json == lake exe finnprem;两套扫描 == 入库的 JSON;FlexiGen 的展开网格 / chiseltest 记录、hls4ml 的 C-sim 记录"
       "的结论还成立;Lean 不在时 SKIP",
       "premise registry on a second generator (FlexiGen's VersaCore spatial array, plus the earlier hls4ml 1.3.1 Dense "
       "layer): formal/secondgen/{flexigen,hls4ml}_premise{s,_cover,_sound}.json == the output of lake exe flexigenprem / "
       "hls4mlprem (same coverage checker and Admissible generator, instantiated with their tables); FINN's "
       "finn/finn_premise{s,_cover,_sound}.json == lake exe finnprem; both sweeps == the "
       "committed JSON; the recorded FlexiGen elaboration grid / chiseltest results and hls4ml C-sim results still hold; "
       "SKIP without Lean")),
    ("contracts",    [PY, "scripts/check_contracts.py"],
     T("每份交付清单的保证合同(assurance_contract.json:证明 + 静态查过 / 起跑检查拒绝 / 只有测试 / 只上报 / 假设)"
       "能从清单的模型按 generate 那条路重现、两次生成逐字相同、等于入库的 models/contracts/<清单>.json;"
       "分类只从登记表的保证人种类推;v3 加了选择的保证级别(cost-checked / trusted-cost / none)和逐实例的协同仿真状态"
       "(改进清单 §22 第 44 条、第 67 条)",
       "the assurance contract of every delivered manifest (assurance_contract.json: proven+static / enforced at run time / "
       "tested only / reported only / assumed) is reproduced from the manifest's model along the generate path, two "
       "generations are byte-identical and equal the committed models/contracts/<manifest>.json; the classes derive "
       "from the registry's guard kinds only; v3 adds the selection assurance level (cost-checked / trusted-cost / none) "
       "and the per-instance co-simulation status (tracker 22 item 44, item 67)")),
    ("cosim-coverage", [PY, "scripts/check_cosim_coverage.py"],
     T("每份交付清单的每个算子实例,它的档 / 模式在冻结提交 frozen-1210 上协同仿真过没有:models/cosim_coverage.json 从冻结回归"
       "记录逐字重新生成;28 份清单的合同 cosim 一节逐份列出,没仿真过的实例全部印出来,必须在已知例外表里登记原因"
       "(新的、过时的都算失败;补缺口的 gap 作业之后例外是 0 个);改缓存 / MX 格式、去掉补缺口记录的反向对照必须报 NOT co-simulated(改进清单第 67 条)",
       "for every operator instance of every delivered manifest, whether its exact tier / mode was co-simulated on the frozen "
       "commit frozen-1210: models/cosim_coverage.json regenerates byte-identically from the frozen regression record; the "
       "contracts' cosim sections are listed for all 27 manifests, every instance that was not co-simulated is printed and "
       "must be in the known-exception table with a reason (new or stale entries fail; 0 exceptions since the gap jobs); "
       "buffer / MX-format negative controls and dropping the gap-job record must report NOT co-simulated (tracker item 67)")),
    ("flow-smoke",   [PY, "scripts/check_flow_smoke.py"],
     T("论文流程(import-hf -> dse -> generate)在干净 clone 里跑得通,且导出算子集 == DSE 选的;导出的工程真的拿去仿真:"
       "resnet20 / vgg16 的自包含卷积台(逐位对 golden,被测档位 == DSE 选的)+ 一张 DSE 配了 512 位 GEMM 权重读通路的 "
       "transformer 层表的整颗 SoC(mvm,512 位读口要真的成交过);约 3 分钟,没有 Verilator 时 SKIP",
       "the paper flow (import-hf -> dse -> generate) runs in a clean clone, and the exported operator set == DSE's choice; "
       "the exported projects are really simulated: the self-contained conv testbench of resnet20 / vgg16 (bit-exact against "
       "the golden, tested tier == DSE's choice) + the whole SoC of one transformer table DSE configured with the 512-bit GEMM "
       "weight read path (mvm; the 512-bit read port must really carry traffic); about 3 minutes, SKIP without Verilator")),
    ("export-hp",    [PY, "scripts/check_export_hp_ports.py"],
     T("导出工程的纯 PS 板级脚本按读通路宏开 HP 口(ACC_MX_RD512 / ACC_RD512 → HP2 + HP3,ACC_WT_HP3 → HP3,256 只用 HP0),"
       "设置和主仓库 build_ps_common.tcl 一样,顶层真把口接上;导出器只有纯 PS 平台(没有板级内存选项);"
       "仓库里每一份 .tcl 都是完整的 Tcl 脚本(tclsh info complete;静态,不跑 Vivado)",
       "the exported pure-PS board script opens the HP ports its read-path macros need (ACC_MX_RD512 / ACC_RD512 -> HP2 + HP3, "
       "ACC_WT_HP3 -> HP3, 256 -> HP0 only) with the main repo's build_ps_common.tcl settings, the top really wires them; "
       "the exporter has the pure-PS platform only (no board-memory option); every tracked .tcl is a complete Tcl script (tclsh info complete; "
       "static, no Vivado)")),
    ("no-pl-ddr",    [PY, "scripts/check_no_pl_ddr.py"],
     T("PL DDR4 平台(只有 PL DDR4 的顶层 / 混合平台 / MEM=pl)2026-12-09 删了,不许不声不响地回来:活文件里不点名它们"
       "(说了「删了 / 以前」的行、声明 PL-DDR-HISTORY 的历史文档除外),删掉的路径不回来,build_ps_common.tcl 只认 PLAT only,"
       "清单全指向纯 PS bit(tracker 26)",
       "the PL-DDR4 platforms (PL-only top / mixed platform / MEM=pl), removed 2026-12-09, cannot come back silently: no live file "
       "names them (except lines that say they were removed and history docs marked PL-DDR-HISTORY), deleted paths stay deleted, "
       "build_ps_common.tcl accepts PLAT only, every manifest names a pure-PS bit (tracker 26)")),
    ("cli-errors",   [PY, "scripts/test_cli_errors.py"],
     T("各子命令吃到坏输入(空文件 / 坏 JSON / BOM / 目录 / 不存在的盘 / 写错的层表 / 多余的选项 …,72 条)时:"
       "没有 traceback、退出码对、报错里有关键字",
       "every subcommand on bad input (empty file / broken JSON / BOM / a directory / a missing drive / a wrong layer table / "
       "an unknown option ..., 72 cases): no traceback, the right exit code, the key words in the message")),
    ("gui-smoke",    [PY, "scripts/check_gui_smoke.py"],
     T("GUI 无头起得来、6 条内置示例点名的算子都真出现在画布上;"
       "再把【全算子画布】发射成结构 RTL,每个算子都要出实例(缺依赖则 SKIP)",
       "the GUI starts headless and the operators named by the 6 built-in examples really appear on the canvas; "
       "the all-operator canvas is emitted as structural RTL with an instance per operator (SKIP if dependencies are missing)")),
    ("agent-tests",  [PY, "agent/tests/test_agent.py"],
     T("PC 端板控助手:上下文预算/工具解析/工作区越界 等断言(零依赖,不碰板子)",
       "PC-side board assistant: assertions on context budget / tool parsing / workspace bounds (no dependencies, no board)")),
    ("agent-smoke",  [PY, "agent/tests/smoke_fake.py"],
     T("PC 端板控助手:fake backend 跑通整条流水线(工具循环/board dry-run/长对话折叠)",
       "PC-side board assistant: the whole pipeline on a fake backend (tool loop / board dry-run / long-conversation folding)")),
    ("claimed-nums", [PY, "scripts/check_claimed_numbers.py"],
     T("文档/代码里引用的标定误差数字 == 校验脚本现在真的印出来的值",
       "calibration error numbers quoted in docs/code == what the verification scripts print now")),
    ("op-tb-cover",   [PY, "scripts/check_op_tb_coverage.py"],
     T("算子注册表登记的 tb,导出工程里真的拿得到"
       "(登记了却不在 tb/ 下的 tb 会被无声少带,run_sim.sh all 全绿却没验到主算子,例:tb_convdw_fuse)",
       "every testbench registered for an operator is really present in an exported project "
       "(a registered tb that is not under tb/ is silently left out and run_sim.sh all goes green "
       "without testing the main operator, e.g. tb_convdw_fuse)")),
    ("build-envvar",  [PY, "scripts/check_build_cmd_envvars.py"],
     T("build 脚本自己要求的环境变量,所有引用那条命令的地方都带着"
       "(例:清单里漏了 GELU_PIPE7 -> 静默建出另一颗没验证过的 bit)",
       "every place that quotes a build command sets the env vars that build script requires "
       "(e.g. GELU_PIPE7 missing in a manifest -> a different, unverified bit is built silently)")),
    ("mmcm-divide",  [PY, "scripts/check_mmcm_divide.py"],
     T("MMCM 分频档位在硬件上合法(0.125 的整数倍),且**实际落地**的时钟与 UART_BIT_DIV 配套"
       "(非法档位如 13.333 能跑完综合/实现/时序,到 write_bitstream 前才被 DRC 挡死,几小时机时出不了 bit;"
       "判据④⑤ 看实际落地的值而不只看「两个 define 都写了」:靠**共享的** uart_lite 默认 BIT_DIV 的脚本,"
       "默认值一改波特率就会无声变掉)",
       "MMCM divider settings are legal in hardware (multiples of 0.125), and the clock **actually produced** matches "
       "UART_BIT_DIV (an illegal setting such as 13.333 runs through synthesis/implementation/timing and is only blocked "
       "by DRC before write_bitstream -- hours, no bit; criteria ④⑤ check the value actually used, not just that both "
       "defines are present: a script relying on the **shared** uart_lite default BIT_DIV changes baud silently "
       "when that default changes)")),
    ("build-artifacts", [PY, "scripts/check_build_artifacts.py"],
     T("每份自己布线的 FPGA build 脚本都留下 post-route dcp + util/timing/power(用户硬性要求)"
       "(dcp 丢了就没法事后换时序角重分析,「时序不收敛却能跑」这类问题要靠它定位,"
       "见 docs/踩坑总账-开发教训汇总.md §9.52)",
       "every FPGA build script that routes leaves a post-route dcp + util/timing/power reports (a hard requirement) "
       "(without the dcp you cannot re-analyse another timing corner later, which is what a \"fails timing but works\" "
       "case needs, pitfall log docs/踩坑总账-开发教训汇总.md (Chinese) §9.52)")),
    ("dead-defines", [PY, "scripts/check_dead_defines.py"],
     T("build 脚本传的每个 -verilog_define, 入库 RTL 里得真有人读(否则要登记理由)"
       "(危害不是多传一个宏, 是照宏名理解行为的人会以为它是个开关; 例: 没人读的 DRAM_WIDE、"
       "XBAR_INORDER_ID —— 后者对应的修是无条件形态)",
       "every -verilog_define passed by a build script is really read by committed RTL (otherwise register a reason) "
       "(the harm is not an extra macro, it is that people reading the macro name think it is a switch; e.g. DRAM_WIDE "
       "with no reader, XBAR_INORDER_ID whose fix is unconditional)")),
    ("softfloat",    [PY, "scripts/check_softfloat_pow2.py"],
     T("裸机固件里不得对逐元素数据访问做软浮点乘 2 的幂(指数移位逐位等价且快 4 倍;实测 313 vs 82 拍/元素,"
       "见 docs/踩坑总账-开发教训汇总.md §9.44)",
       "bare-metal firmware must not multiply element-wise data by powers of 2 in soft float (an exponent shift is "
       "bit-identical and 4× faster; measured 313 vs 82 cycles/element, pitfall log docs/踩坑总账-开发教训汇总.md (Chinese) §9.44)")),
    ("rtl-forks",    [PY, "scripts/check_rtl_forks.py"],
     T("fork 出来的近似副本不许单边漂移"
       "（判据是「两份之间的 diff 本身」，两边一起改会自动放行；登记表是空的，只防新出现的 fork）",
       "forked near-copies of RTL must not drift on one side only "
       "(the criterion is the diff between the two copies itself, so changing both passes; the registry is empty and the check only catches new forks)")),
    ("tier-params",  [PY, "scripts/check_tier_params.py"],
     T("算子树里档位(Tout / Tin / *_TOUT …)只从顶层往下用参数传:例化有档位参数的模块时必须显式传(档位参数 = 默认值带档位宏的,"
       "或名字是 TOUT / TIN / *_TOUT / *_TIN 且默认值不由同模块别的参数算出的);自带负对照"
       "(改进清单 E6:父模块参数说 32、子模块按默认值跑 16,编译不报错)",
       "below the top, tiers (Tout / Tin / *_TOUT ...) only flow down as parameters: instantiating a module that has a "
       "tier parameter (default is a tier macro, or the name is TOUT / TIN / *_TOUT / *_TIN and the default is not derived "
       "from another parameter) must pass it explicitly; runs its own negative control (tracker E6: parent says 32, child "
       "runs its default 16, and nothing fails to compile)")),
    ("perop-tiers",  [PY, "scripts/test_perop_tiers.py"],
     T("逐算子档位(改进清单 33):导出端定档规则(混合档只给偏离全局档的算子传 Tout,depthwise 不能单独定档,Tin ∈ [Tout, 2·Tout])/"
       "生成器(混合档顶层 ACC_DW = 最宽算子,非法档直接报错)/ DSE 面积模型对整加速器 OOC ≤ 0.5%、单版式域模型联合 == 一个档;"
       "抽取差分的三条修复:给了 --defines 的画布 build_stage2.tcl 和 run_sim.sh 同一套档位宏、冲突的拒绝(F1),"
       "只有 depthwise 的工程 include 都找得到(F3),钉 rd 不落到 RTL 故意展开失败的 GEMM 两行(F7)",
       "per-operator tiers (tracker 33): export tier rules (a mixed config passes Tout only to ops off the global tier, depthwise "
       "cannot have its own tier, Tin in [Tout, 2*Tout]) / generator (mixed top ACC_DW = widest op, illegal tiers rejected) / "
       "DSE area model within 0.5% of whole-accelerator OOC, joint == uniform on single-layout-domain models; the three "
       "extraction-diff fixes: with --defines, build_stage2.tcl and run_sim.sh carry the same tier macros and conflicts are "
       "refused (F1), a depthwise-only project resolves every include (F3), pinning rd never lands on the GEMM two-row "
       "combination the RTL refuses (F7)")),
    ("macro-incl",   [PY, "scripts/check_rtl_macro_includes.py"],
     T("RTL 文件用到的宏都要在它自己 include 的头里有定义,推导出来的档位标志要 include 推导它的头"
       "(例:按 EL_TOUT_T16 / MATRIX_TOUT_T16 定口宽却不 include 推导它们的头,"
       "文件编译顺序一变口宽就退回 128 位,仿真台卡死)",
       "every macro an RTL file uses is defined in the headers it includes itself, and derived tier flags come with "
       "the header that derives them (e.g. sizing M_AXI ports from EL_TOUT_T16 / MATRIX_TOUT_T16 without including the "
       "header deriving them: a different file order shrinks the ports to 128 bits and the benches hang)")),
    ("cosim-exit",   [PY, "scripts/check_cosim_exit.py"],
     T("仿真对拍脚本失败时必须非零退出:构建失败、仿真失败、缺 PASS 行、计数为 0 都不许退出 0"
       "(例:以 `fi` 结尾、`| tee ||` 拿到的是 tee 的退出码 —— 读不到 LUT 也 rc=0)",
       "co-simulation scripts exit non-zero on failure: build failure, sim failure, missing PASS line or zero counts "
       "(e.g. ending in `fi`, or `| tee ||` taking tee's status -- a run without its LUT still exits 0)")),
    ("fw-windows",   [PY, "scripts/check_fw_windows.py"],
     T("固件(sdk/baremetal + sdk/linux)里没有写死的 CSR 窗口号 / 窗口基址:一律取自 acc_addr_map.h(Linux 用 acc_operator.h);"
       "写死的在交付 SoC 上没事,编给导出工程就写错算子",
       "no hard-coded CSR window numbers / window bases in the firmware (sdk/baremetal + sdk/linux): they come from acc_addr_map.h "
       "(acc_operator.h on Linux); a hard-coded one works on the shipped SoC but writes the wrong operator in an exported project")),
    ("csr-gen",      [PY, "scripts/test_gen_csr.py"],
     T("寄存器描述生成器:scripts/csr/specs 下的描述都能生成 RTL / C 头 / 寄存器表;仓库里的生成物"
       "(各算子的 <名字>_csr.v、sdk 的 <名字>_csr.h、docs/csr/ 和 docs/CSR-寄存器表.md)没有过期;"
       "生成的 dw_csr.v 过 iverilog 单元测试(start/done/err/busy 语义、映射外地址;没有 iverilog 则 SKIP)",
       "the register-spec generator: every spec under scripts/csr/specs generates RTL / C header / table; the generated "
       "files in the tree (<name>_csr.v, sdk <name>_csr.h, docs/csr/, docs/CSR-寄存器表.md) are up to date; the "
       "generated dw_csr.v passes its iverilog unit test (start/done/err/busy, out-of-map offsets; SKIP without iverilog)")),
    ("fmt-decl",     [PY, "scripts/check_fmt_decl.py"],
     T("格式登记四处一致:gui/ops_builtin.json 的 formats / fmt_params、CSR 规格的 fmt_set、RTL 的 WT_FMT_SUPPORTED 与宏默认值、"
       "DSE 配方的四个角色;src/ 里不直接比较格式编号(一律 fmt_in)",
       "the format registry agrees in four places: formats / fmt_params in gui/ops_builtin.json, fmt_set of the CSR specs, "
       "WT_FMT_SUPPORTED and the macro defaults in the RTL, the four roles of the DSE recipes; no direct comparison of "
       "format codes in src/ (always fmt_in)")),
    ("naming",       [PY, "scripts/check_naming.py"],
     T("命名规范(只报告,不拦):RTL 文件名==module、同名文件、tb 命名、脚本名、头注释写错文件名、"
       "新代码里的 yokatta/qsoc、矩阵档位宏的旧名(MX_TOUT_T* -> MATRIX_TOUT_T*)、docs 文件名日期",
       "naming conventions (report only, never fails): RTL file == module, duplicate names, tb names, script names, "
       "headers naming the wrong file, yokatta/qsoc in new code, old matrix tier macro names (MX_TOUT_T* -> MATRIX_TOUT_T*), dates in doc file names")),
    ("legacy-name",  [PY, "scripts/check_naming.py", "--rule", "legacy-live", "--strict"],
     T("代码目录(src、scripts、sdk、gui、agent、models、fpga、tb、build-os、tools)里不再出现旧名 yokatta"
       "(登记过的例外见 check_naming.py 的 LEGACY_ALLOW)",
       "the old name yokatta no longer appears in the code directories (src, scripts, sdk, gui, agent, models, fpga, tb, "
       "build-os, tools); registered exceptions are in LEGACY_ALLOW of check_naming.py")),
    ("gui-i18n",     [PY, "scripts/check_gui_i18n.py"],
     T("GUI 里用户看得见的中文都包了 T() 且有英文映射"
       "（默认语言是英语；T() 查不到会**回落原文**、"
       "照样显示中文而且不报错）",
       "every user-visible Chinese string in the GUI is wrapped in T() and has an English mapping "
       "(the default language is English; a missing mapping **falls back to the original**, "
       "showing Chinese without any error)")),
    ("syntax",       [PY, "scripts/check_syntax.py"],
     T("所有跟踪的 .py 能解析、.sh 能过 bash -n", "every tracked .py parses and every .sh passes bash -n")),
]


#   为什么分组:一长串名字排在一起时,第一次用的人看不出哪几条跟自己有关。
#     按**你关心什么**切,不按脚本在哪个目录。不改 CHECKS 的元组(它按 3 元解包),放旁边。
GROUP_OF = {
    "portable": "repro", "host-leaks": "repro", "manifests": "repro", "load-addrs": "repro", "fw-md5": "repro",
    "gen-artifacts": "repro", "flow-smoke": "repro", "export-hp": "repro", "no-pl-ddr": "repro", "llm-fwgen": "repro",
    "dse-struct": "nums", "dse-calib": "nums", "dse-hwcost": "nums", "dse-valid": "nums", "dse-lean": "nums", "dse-select": "nums", "strict-assurance": "nums", "premises": "nums", "extract-diff": "nums", "second-gen": "nums", "contracts": "nums", "cosim-coverage": "nums",
    "claimed-nums": "nums", "recipe-bit": "nums",
    "axi-params": "rtl", "op-guards": "rtl", "softfloat": "rtl",
    "mmcm-divide": "rtl", "build-envvar": "repro", "op-tb-cover": "repro",
    "build-artifacts": "repro",
    "dead-defines": "rtl",   # 构建产物留全才谈得上"事后还能复现/重分析"
    "doc-paths": "repro", "rtl-forks": "rtl", "split-mo": "rtl", "rtl-lean": "rtl", "tier-params": "rtl", "perop-tiers": "rtl", "macro-incl": "rtl", "cosim-exit": "repro", "csr-gen": "rtl", "fmt-decl": "rtl", "naming": "rtl",
    "fw-windows": "rtl",
    "gui-i18n": "alive",
    "gui-smoke": "alive", "agent-tests": "alive", "agent-smoke": "alive", "cli-errors": "alive",
    "doc-links": "alive", "syntax": "alive",
}
GROUP_DESC = [
    ("repro", T("clone 下来能不能复现 —— 路径没写死开发机 / 清单引用的文件都在 / 装载地址不撞 / "
                "交付固件能重编出同一个 md5 / 生成产物能被生成器重现 / 整条流程跑得通",
                "can a clone reproduce it -- no hard-coded developer paths / manifest files exist / load addresses "
                "do not collide / shipped firmware rebuilds to the same md5 / generated files are reproducible / the whole flow runs")),
    ("nums",  T("文档与论文里的数字可不可信 —— 三张误差表(结构式/逐算子标定/硬件成本)+ "
                "DSE 推荐的 recipe == 实际烧上板的那颗 bit + 文档引用的数字 == 脚本现在印的",
                "are the numbers in the docs and paper trustworthy -- three error tables (structural / per-operator "
                "calibration / hardware cost) + DSE's recipe == the bit on the board + numbers quoted in docs == what the scripts print")),
    ("rtl",   T("改了 RTL/固件会不会踩已知的坑 —— 共享 AXI 宏一致 / 可选算子都能裁 / MMCM 分频档位硬件合法 / "
                "不对逐元素访问做软浮点乘 2 的幂",
                "will an RTL/firmware change hit a known pitfall -- shared AXI macros consistent / optional operators "
                "removable / MMCM dividers legal / no soft-float power-of-2 multiplies on element-wise data")),
    ("alive", T("工具本身还活着 —— GUI 无头起得来 / 板控助手 / markdown 没死链 / 语法",
                "do the tools still run -- headless GUI / board assistant / no dead markdown links / syntax")),
]


def main():
    # Before argparse: `--help` prints Chinese too, and a piped Windows console is cp1252.
    for _s in (sys.stdout, sys.stderr):
        try:
            _s.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass
    ap = argparse.ArgumentParser(prog="python aivado.py check", description=T("跑完所有离线自检", "run all offline self-checks"))
    ap.add_argument("--list", action="store_true", help=T("只列出,不执行", "only list, do not run"))
    ap.add_argument("-k", "--keyword", help=T("只跑名字里含该关键字的项", "only run checks whose name contains this word"))
    ap.add_argument("-g", "--group", choices=[g for g, _ in GROUP_DESC],
                    help=T("只跑某一组(repro/nums/rtl/alive;`--list` 会按组列出来)",
                           "only run one group (repro/nums/rtl/alive; `--list` shows them by group)"))
    a = ap.parse_args()
    os.chdir(ROOT)

    todo = [c for c in CHECKS if not a.keyword or a.keyword in c[0]]
    if a.group:
        todo = [c for c in todo if GROUP_OF.get(c[0]) == a.group]
        if not todo:
            print(T("❌ -g %r 一项都没匹配上。", "❌ -g %r matched no check.") % a.group, file=sys.stderr)
            return 1
    #   `-k` 打错字时不能印「0/0 通过」并 **退出码 0** ——
    #     也就是一条什么都没跑的命令报成功。这正是本仓库最在意的那种假绿灯
    #     (同 踩坑总账 §9.29/§9.31/§9.40:「没跑」不能显示成 PASS)。
    #     CI 里写成 `check -k flow` 之后有人把那项改名,就会静默变成 0 项全绿。
    #     负对照:`python scripts/check_all.py -k zzz` 必须 FAIL、退出码非 0。
    if a.keyword and not todo:
        print(T("❌ -k %r 一项都没匹配上 —— 这条命令什么都没跑。", "❌ -k %r matched no check -- this command ran nothing.")
              % a.keyword, file=sys.stderr)
        print(T("   现有 %d 项的名字:%s", "   the %d existing checks: %s") % (len(CHECKS), ", ".join(c[0] for c in CHECKS)),
              file=sys.stderr)
        print(T("   (`--list` 可看名字+说明。一项都没跑时退出 1,不印「0/0 通过」。)",
                "   (`--list` shows names + descriptions. Running no check exits 1 instead of printing \"0/0 passed\".)"),
              file=sys.stderr)
        return 1
    if a.list:
        #   按组列;组内保持 CHECKS 的原顺序(那个顺序是「先便宜后贵」,别打乱)
        shown = set()
        for g, gdesc in GROUP_DESC:
            rows = [c for c in todo if GROUP_OF.get(c[0]) == g]
            if not rows:
                continue
            print("\n[%s] %s" % (g, gdesc))
            for name, cmd, desc in rows:
                print("  %-13s %-50s %s" % (name, " ".join(cmd[1:]), desc))
                shown.add(name)
        rest = [c for c in todo if c[0] not in shown]
        if rest:
            #   没归组的项:显著列出来 —— 新增检查忘了归组就会掉进这里,不能静默
            #   给用户看的只说事实;「该补进 GROUP_OF」是写给改这个脚本的人的,只在 AIVADO_DEV=1 时加。
            print(T("\n[其他] 还没有归到上面四组里的检查(不带 -g 时照常跑,-g 跑不到它们)",
                    "\n[other] checks not yet assigned to one of the four groups above (they run without -g; -g does not reach them)")
                  + (T("  ★开发者:写进 GROUP_OF", "  ★developers: add them to GROUP_OF") if os.environ.get("AIVADO_DEV") else ""))
            for name, cmd, desc in rest:
                print("  %-13s %-50s %s" % (name, " ".join(cmd[1:]), desc))
        print()
        #   这一行印项数:项数是文档里被引用的数字(REPRODUCE.md / docs/README.md
        #     都写着「N 项离线自检」);check_claimed_numbers.py 拿这行当真相源,防止文档里的项数漂移。
        #   check_claimed_numbers.py 按「共 N 项」取这个数(它跑本脚本时固定用中文)
        print(T("共 %d 项", "%d checks in total") % len(todo))
        return 0

    #   各项检查固定用中文跑:不少检查按工具的中文输出取行(check_flow_smoke、check_claimed_numbers ……),
    #     而它们自己的输出本来就是中文。AIVADO_LANG=en 只换本脚本自己印的那几行。
    env = dict(os.environ, PYTHONIOENCODING="utf-8", AIVADO_LANG="zh")
    results = []
    for name, cmd, desc in todo:
        t0 = time.time()
        r = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8",
                           errors="replace", env=env)
        dt = time.time() - t0
        #   rc==2 约定为 SKIP(该检查的依赖不在这台机器上),既不算通过也不算失败 ——
        #     把「没跑」显示成 PASS 就是在仓库里种永绿灯(判据同 踩坑总账 §9.29 / §9.31)。
        st = "PASS" if r.returncode == 0 else ("SKIP" if r.returncode == 2 else "FAIL")
        ok = (st != "FAIL")
        results.append((name, st, dt))
        print("=" * 78)
        print("== %-12s %s   (%.1fs)  %s"
              % (name, st if st != "FAIL" else "**FAIL**", dt, desc))
        body = (r.stdout or "").rstrip()
        if not ok:
            body = (body + "\n" + (r.stderr or "")).rstrip()
        #   失败时全打;成功时只留尾部摘要(逐算子误差表那种本来就要看)
        lines = body.splitlines()
        if ok and len(lines) > 24:
            lines = [T("   ...(略 %d 行)", "   ...(%d lines omitted)") % (len(lines) - 24)] + lines[-24:]
        for ln in lines:
            print("   " + ln)

    print("=" * 78)
    nbad = sum(1 for _, st, _ in results if st == "FAIL")
    nskip = sum(1 for _, st, _ in results if st == "SKIP")
    for name, st, dt in results:
        print("  %-12s %s  %.1fs" % (name, st, dt))
    #   失败的名字要打在【最后一行】:这行常常是唯一被看到的一行(管道里 `| tail -5`、
    #     CI 摘要、截图),只报个 "10/11" 不说是哪一项,等于要人重跑一遍才知道查哪儿。
    print(T("\n%d/%d 通过%s%s", "\n%d/%d passed%s%s") % (
        len(results) - nbad - nskip, len(results) - nskip,
        T(",%d 项跳过(依赖不在**这个 shell**,不算通过;跳过项自己会说怎么才能真跑)",
          ", %d skipped (a dependency is missing in **this shell**; not counted as passed; each skipped check says how "
          "to really run it)") % nskip if nskip else "",
        T("。", ".") if not nbad else T(" —— 失败: %s", " -- failed: %s") % ", ".join(n for n, st, _ in results if st == "FAIL")))
    print(T("★注意:板级 golden / Verilator 仿真台 / 综合 不在本入口内,见文件头说明。",
            "★note: on-board golden checks / Verilator testbenches / synthesis are not part of this entry point, "
            "see the file header."))
    return 0 if nbad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
