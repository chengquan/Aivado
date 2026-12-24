"""board_action —— 板控助手的核心工具（你的杀手级 demo）。

关键：LLM 推理占着那条 1Mbaud UART，板控绝不抢同一条口。板控走独立通道
（xsct/JTAG 的 mrd/mwr、跑 testbench 的 shell 命令），命令模板放 config 由你填真值。

安全护栏：
  * 白名单：只有 config 里定义的具名 action 能跑，模型不能执行任意 shell。
  * 参数校验：填进模板占位符的值只允许 [\\w./:x+-]（无空格/无 shell 元字符）→ 防注入。
  * 非 shell 执行：模板 shlex 切成 argv，subprocess(shell=False)。
  * dry_run：默认只回显命令不真跑，你把命令接对了再关掉。
"""
from __future__ import annotations

import re
import shlex
import subprocess
from typing import Optional

from .base import ToolError, ToolRegistry

_ARG_OK = re.compile(r"^[\w./:x+\-]+$")   # 参数值白名单：地址/路径/十六进制等，无 shell 元字符


def make_board_action(
    actions: dict,           # name -> {"cmd": "...模板，含 {占位符}...", "desc": "...", "cwd": 可选}
    timeout: float = 60.0,
    dry_run: bool = True,
    output_tail: int = 1200,
):
    """构造 board_action 工具函数。actions 为空时给出配置提示（不报错）。"""

    def _fill(template: str, args: dict) -> list[str]:
        # 先把非占位符部分 shlex 切开，再逐 token 做占位符替换（防止值里带空格拆出新参数）
        argv = shlex.split(template)
        out = []
        for tok in argv:
            def repl(m):
                key = m.group(1)
                if key not in args:
                    raise ToolError(f"action 缺参数 {{{key}}}")
                val = str(args[key])
                if not _ARG_OK.match(val):
                    raise ToolError(f"参数 {key}={val!r} 非法（只允许字母数字 . / : x + -）")
                return val
            out.append(re.sub(r"\{(\w+)\}", repl, tok))
        return out

    def board_action(args: dict) -> str:
        # 用法提示必须走 ToolError:普通 return 会被确定性短路当成"成功结果"直接交卷,
        #   还进历史污染后续轮。
        name = str(args.get("action", "")).strip()
        if not name:
            if not actions:
                raise ToolError("尚未配置任何 board action（config.board_actions）")
            raise ToolError("缺 action 参数；可用：" + ", ".join(actions))
        spec = actions.get(name)
        if spec is None:
            raise ToolError(f"未知 action {name!r}；可用：{', '.join(actions) or '(空)'}")

        template = spec["cmd"]
        extra = {k: v for k, v in args.items() if k != "action"}
        argv = _fill(template, extra)

        if dry_run:
            return f"[board dry-run] 将执行：{' '.join(argv)}\n（config.board_dry_run=False 后真跑）"

        try:
            r = subprocess.run(
                argv, cwd=spec.get("cwd"), timeout=timeout,
                capture_output=True, text=True,
            )
        except subprocess.TimeoutExpired:
            raise ToolError(f"action {name} 超时（>{timeout}s）")
        out = (r.stdout or "") + (("\n[stderr]\n" + r.stderr) if r.stderr else "")
        out = out.strip()[-output_tail:]
        return f"[board {name} rc={r.returncode}]\n{out or '(无输出)'}"

    return board_action


def register_board(reg: ToolRegistry, cfg) -> None:
    fn = make_board_action(
        actions=cfg.board_actions,
        timeout=cfg.board_timeout,
        dry_run=cfg.board_dry_run,
    )
    hint = "action" + (":" + "|".join(cfg.board_actions) if cfg.board_actions else "")
    reg.add(
        "board_action",
        "run board op",   # 极简英文(中文长句要 ~20tok)
        fn, args_hint=hint, danger=True,
    )
