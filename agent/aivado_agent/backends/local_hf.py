"""LocalHFBackend —— 用 transformers 在 PC 上跑同一个 Qwen 模型。

用途：agent 逻辑的全速开发/回归。行为尽量贴近板子（同一 tokenizer、贪心解码），
但速度快几个数量级，且能对拍板子首 token（Qwen golden: prompt "The capital of
France is" → 首 gen id=12095 " Paris"）。

注意：这跑的是标准 fp16/fp32 前向，不是板子的 F2W/定点近似，逐 token 不保证 bit-exact；
它的价值是让你先把 agent 编排调对，再上真板子验精度。
"""
from __future__ import annotations

import time
from typing import Iterator, Optional

from .base import BaseBackend, GenStats, Prompt


class LocalHFBackend(BaseBackend):
    name = "local_hf"

    def __init__(
        self,
        model_path: str,
        device: str = "cpu",
        dtype: str = "float32",
        greedy: bool = True,
    ) -> None:
        super().__init__()
        try:
            import torch  # noqa: F401
            from transformers import AutoModelForCausalLM, AutoTokenizer
        except ImportError as e:  # pragma: no cover
            raise RuntimeError(
                "缺依赖：pip install torch transformers（建议在 WSL torch env 里跑）"
            ) from e
        import torch
        self._torch = torch
        self.greedy = greedy
        self.device = device
        self.tok = AutoTokenizer.from_pretrained(model_path)
        self.model = AutoModelForCausalLM.from_pretrained(
            model_path, torch_dtype=getattr(torch, dtype)
        ).to(device).eval()

    def generate(self, prompt: Prompt, n_gen: int) -> Iterator[str]:
        torch = self._torch
        t0 = time.time()
        ids = prompt.ids or self.tok(prompt.text).input_ids
        input_ids = torch.tensor([ids], device=self.device)
        prev_len = input_ids.shape[1]
        gen_count = 0
        reason = "max"
        with torch.no_grad():
            for _ in range(n_gen):
                out = self.model(input_ids)
                logits = out.logits[0, -1]
                if self.greedy:
                    nxt = int(logits.argmax())
                else:
                    probs = torch.softmax(logits, dim=-1)
                    nxt = int(torch.multinomial(probs, 1))
                if nxt == self.tok.eos_token_id:
                    reason = "eos"
                    break
                input_ids = torch.cat(
                    [input_ids, torch.tensor([[nxt]], device=self.device)], dim=1
                )
                gen_count += 1
                # 增量解码：只 decode 新增部分（贴近板子的流式）
                piece = self.tok.decode(
                    input_ids[0, prev_len + gen_count - 1 : prev_len + gen_count]
                )
                if piece:
                    yield piece
        self.last_stats = GenStats(
            n_prompt=len(ids), n_gen=gen_count,
            seconds=time.time() - t0, stopped_reason=reason,
        )
