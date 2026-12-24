"""Backend 抽象层 —— 整个 agent 的 keystone。

一个 generate() 把"底下是 FPGA 真板子还是本地 HF 模型"藏起来。
agent 逻辑只依赖这个接口 → 你在本地模型上全速开发/调试，配置一改就切真板子。

硬约束（来自 acc_qwen.c / chat_debug.py）：
  * 板子每 token 秒级~十几秒，无 KV cache（O(T²)），上下文 ≤256 token。
  * 板子每次请求无状态：PC 每轮发完整 token 串，PC 100% 掌控状态。
  * 入=token ids，出=板上 detoken 的文本流（拿不到 logits / stop-seq）。
所以接口设计成：喂一个自包含的 Prompt（含 text 和 ids），流式吐文本。
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Iterator, Protocol, runtime_checkable


@dataclass
class Prompt:
    """一次生成的完整输入。text 与 ids 是同一段内容的两种视图。

    - FpgaSerialBackend 用 ids（板子只认 token id）。
    - Fake / LocalHF 可以用 text（本地开发省去必须装 tokenizer）。
    ContextBuilder 负责把各段拼成 text 并（在有 tokenizer 时）编码成 ids。
    """
    text: str
    ids: list[int] = field(default_factory=list)
    truncated: bool = False   # 结构性裁剪仍放不下、被硬截 ids 时置位（应告警）

    @property
    def n_tokens(self) -> int:
        # 有真 ids 用真长度；否则按 ~4 字符/token 粗估（仅用于日志/预算兜底）
        return len(self.ids) if self.ids else max(1, len(self.text) // 4)


@dataclass
class GenStats:
    """一次生成的可观测指标 —— 慢 backend 下这些是调优的命脉。"""
    n_prompt: int = 0
    n_gen: int = 0
    seconds: float = 0.0
    stopped_reason: str = ""   # "done" | "eos" | "max" | "timeout" | "host-stop"
    prefill_s: float = 0.0     # 首 token 出现前的耗时(≈prefill+串口;0=后端未测)
    decode_tok_s: float = 0.0  # 稳态 decode 速率(首 token 后;0=不足 2 token 未测)

    @property
    def tok_per_s(self) -> float:
        return self.n_gen / self.seconds if self.seconds > 0 else 0.0


@runtime_checkable
class LLMBackend(Protocol):
    """唯一接口。实现者：FakeBackend / FpgaSerialBackend / LocalHFBackend。"""

    name: str

    def generate(self, prompt: Prompt, n_gen: int) -> Iterator[str]:
        """流式生成。逐块 yield 文本（已滤掉 <<...>> 协议标记）。

        约定：生成结束时正常返回（StopIteration）。实现应把耗时/停止原因
        写进 self.last_stats（GenStats），供 agent 层观测。
        """
        ...


class BaseBackend:
    """公共基类：持有 last_stats，子类填充即可。"""
    name: str = "base"

    def __init__(self) -> None:
        self.last_stats = GenStats()

    def generate(self, prompt: Prompt, n_gen: int) -> Iterator[str]:  # pragma: no cover
        raise NotImplementedError

    def close(self) -> None:
        pass
