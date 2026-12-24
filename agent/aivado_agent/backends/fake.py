"""FakeBackend —— 零依赖的脚本化 backend（不需要 torch，也不需要板子）。

作用：让整条 agent 流水线（上下文预算 → 生成 → 工具解析 → 再生成）
立刻能 `python run_agent.py --backend fake` 跑起来看效果，脱离 15s/token 的真板子。

它按 prompt 文本里的触发词返回预设回复，粗略模拟"小模型会先发一个工具调用、
拿到结果后再综述"的两步行为。仅供开发/自测，不是真模型。
"""
from __future__ import annotations

import re
import time
from typing import Iterator

from .base import BaseBackend, GenStats, Prompt


class FakeBackend(BaseBackend):
    name = "fake"

    def __init__(self, delay_per_chunk: float = 0.0) -> None:
        super().__init__()
        # delay 可模拟慢板子（默认 0，跑得飞快）。想体验"慢"就调大。
        self.delay = delay_per_chunk

    def generate(self, prompt: Prompt, n_gen: int) -> Iterator[str]:
        t0 = time.time()
        text = self._decide(prompt.text)
        chunks = re.findall(r"\S+\s*|\s+", text)  # 按词切，模拟流式
        emitted = 0
        for c in chunks[:n_gen]:
            if self.delay:
                time.sleep(self.delay)
            emitted += 1
            yield c
        self.last_stats = GenStats(
            n_prompt=prompt.n_tokens, n_gen=emitted,
            seconds=time.time() - t0, stopped_reason="done",
        )

    # ---- 极简"模型"：看 prompt 决定吐工具调用还是最终答案 ----
    def _decide(self, prompt: str) -> str:
        # 若上下文里已经有工具结果（TOOL_RESULT），说明是第二步 → 综述
        if "TOOL_RESULT" in prompt:
            m = re.search(r"TOOL_RESULT[^\n]*?=\s*([^\n]+)", prompt)
            val = m.group(1).strip() if m else "(结果)"
            return f"结果是 {val}。"

        # 第一步：从最后一段用户输入里找触发词
        user = prompt.rsplit("user:", 1)[-1] if "user:" in prompt else prompt

        m = re.search(r"(-?\d+(?:\.\d+)?)\s*([*+\-/])\s*(-?\d+(?:\.\d+)?)", user)
        if m:
            expr = f"{m.group(1)}{m.group(2)}{m.group(3)}"
            return f'<tool>{{"t":"calc","a":{{"expr":"{expr}"}}}}'

        if re.search(r"几点|时间|now|date|日期", user):
            return '<tool>{"t":"now","a":{}}'

        if re.search(r"校验字|checksum|寄存器|register|testbench|跑一下|板", user):
            return '<tool>{"t":"board_action","a":{"action":"checksum"}}'

        return "你好，我是板控助手（fake 模式）。试试：算 23*19 / 现在几点 / 报一下校验字。"
