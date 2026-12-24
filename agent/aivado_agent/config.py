"""配置 —— 一处集中，可被 JSON 文件与 CLI 参数覆盖。"""
from __future__ import annotations

import json
from dataclasses import dataclass, field, fields


def _default_board_actions() -> dict:
    # 示例模板，指向 Qwen 部署文档里的真实脚本；board_dry_run=True 时只回显不真跑。
    #   把 cmd 改成你的真命令、确认无误后再把 board_dry_run 设 False。
    return {
        # 两条都用仓库内的脚本(不能写开发机上的路径,别人拿到就是死路):权重校验用 blob_sum.py 算全字节 sum32,
        #   重灌/烧 bit 用 load_sd_any.tcl(它自己会比对 sum32,不符不烧)。仍可按本文件顶部说明改成
        #   你自己的命令;board_dry_run 默认 True,确认无误再关。
        "checksum": {
            "cmd": "python fpga/zcu102_psddr/board/blob_sum.py models/qwen_hw.bin",
            "desc": "算权重 blob 的全字节 sum32(与 load_sd_any.tcl 的板上校验同一判据)",
        },
        "reprogram": {
            "cmd": "xsct fpga/zcu102_psddr/board/load_sd_any.tcl qwen",
            "desc": "FSBL 起 DDR + SD 灌权重(自动比对 sum32)+ 烧匹配的 bit",
        },
        "mrd": {
            "cmd": "xsct -eval mrd {addr} 1",
            "desc": "读一个内存地址（{addr} 十六进制）",
        },
    }


@dataclass
class Config:
    # ---- backend 选择 ----
    backend: str = "fake"                 # fake | fpga | local_hf

    # ---- fpga backend ----
    port: str = "COM4"
    baud: int = 1_000_000
    idle_timeout: float = 120.0
    # 注：prompt 长度由预算器按 ctx_limit-n_gen 保证，backend 只做同口径安全网

    # ---- fake backend ----
    fake_delay: float = 0.0               # 每块延时，模拟慢板子（调大体验"慢"）

    # ---- local_hf backend（本地全速开发/对拍）----
    model_path: str = "../models/qwen"    # HF 模型目录（相对 agent/）
    device: str = "cpu"

    # ---- tokenizer（PC 侧分词，驱动真板子的前提）----
    tokenizer_dir: str = "../models/qwen"

    # ---- agent 循环 ----
    ctx_limit: int = 256          # 板子硬上下文墙（MAXTOK）；预算保证 n_prompt+n_gen ≤ 此
    prefill_cap: int = 120        # 板端 prefill 单趟硬上限(serve 静默夹断 np>120,预算必须遵守)
    n_gen: int = 48               # 决策阶段生成上限（短）
    n_gen_answer: int = 96        # 综述阶段生成上限（长）
    max_tool_calls: int = 2
    max_repair: int = 1           # 畸形工具调用的纠正重试
    tool_result_tokens: int = 80  # 工具结果回灌前截断
    keep_turns: int = 4
    log_path: str = ""            # transcript 落盘路径（空=不落盘）

    # ---- 提前停止(serve v2 host-stop 钩子;老固件也兼容,只是不省时) ----
    early_stop: bool = True       # 答案首行完整/工具 JSON 齐 → 发中断字节掐板子,不硬凑 n_gen

    # ---- 工具 ----
    file_root: str = "."                  # read_file/list_dir 限制根目录
    workspace: str = "workspace"          # write_file 唯一可写目录(相对 agent/,沙箱)
    board_actions: dict = field(default_factory=_default_board_actions)
    board_timeout: float = 60.0
    board_dry_run: bool = True            # 默认只回显板控命令，接对了再设 False

    @classmethod
    def load(cls, path: str | None) -> "Config":
        cfg = cls()
        if path:
            data = json.load(open(path, "r", encoding="utf-8"))
            cfg.apply(data)
        return cfg

    def apply(self, data: dict) -> None:
        known = {f.name for f in fields(self)}
        for k, v in data.items():
            if k in known:
                setattr(self, k, v)
            else:
                print(f"[config] 忽略未知字段 {k!r}")
