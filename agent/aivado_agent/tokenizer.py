"""PC 侧 tokenizer 封装 —— 板子只认 token id，分词/计数全在 PC 做。

- 有 transformers + 你的 models/qwen 目录时用真 BPE（与板子一致）。
- 没装 transformers 时降级为 ~4 字符/token 的粗估计数器：仍能跑 fake backend、
  仍能做上下文预算，只是不能驱动真板子（板子必须要真 ids）。
"""
from __future__ import annotations

from typing import Optional


class Tokenizer:
    def __init__(self, model_dir: Optional[str] = None):
        self._impl = None
        self._bpe = None          # qwen_bpe 纯 stdlib 降级(原生 Win python 无 transformers 也能驱动真板)
        self._model_dir = model_dir
        if model_dir:
            try:
                from transformers import AutoTokenizer
                self._impl = AutoTokenizer.from_pretrained(model_dir)
            except Exception:
                # 降级 1:models/qwen_bpe.py(与板上位精确验证过的同一实现,tools/chat_qwen.py 同款)
                try:
                    import os, sys
                    mdir = os.path.dirname(os.path.abspath(model_dir))
                    if mdir not in sys.path:
                        sys.path.insert(0, mdir)
                    import qwen_bpe  # type: ignore
                    self._bpe = qwen_bpe.QwenBPE()
                    print("[tokenizer] transformers 不可用 → 用 qwen_bpe(纯 stdlib,真 BPE)")
                except Exception as e2:
                    print(f"[tokenizer] 未能加载 {model_dir}({e2})→ 降级为字符估计")

    @property
    def real(self) -> bool:
        """是否是真 BPE（驱动真板子的前提）。"""
        return self._impl is not None or self._bpe is not None

    def encode(self, text: str) -> list[int]:
        if self._impl is not None:
            return list(self._impl(text).input_ids)
        if self._bpe is not None:
            return list(self._bpe.encode(text))
        return []  # 无真 tokenizer：返回空 ids（fake/local 用 text，fpga 会报错提示）

    def count(self, text: str) -> int:
        """token 数（预算用）。无真 tokenizer 时按 4 字符/token 粗估。"""
        if self._impl is not None:
            return len(self._impl(text).input_ids)
        if self._bpe is not None:
            return len(self._bpe.encode(text))
        return max(1, len(text) // 4)

    def decode(self, ids: list[int]) -> str:
        if self._impl is not None:
            return self._impl.decode(ids)
        if self._bpe is not None:
            return self._bpe.decode(ids)
        return ""

    def apply_chat_template(
        self, messages: list[dict], add_generation_prompt: bool = True
    ) -> Optional[list[int]]:
        """instruct 模型的正确编码方式（Qwen2.5 用 <|im_start|>role...）。

        返回 token ids；模型没有 chat_template 或无真 tokenizer 时返回 None，
        由调用方降级到 encode(plain_text)。
        """
        impl = self._impl
        if impl is not None and getattr(impl, "chat_template", None):
            return list(
                impl.apply_chat_template(
                    messages, add_generation_prompt=add_generation_prompt, tokenize=True
                )
            )
        if self._bpe is not None:
            # Qwen2.5 官方模板手工拼:降级路径若返回 None,上下文会退化成
            #   "role: content" 纯文本 → 拿 Instruct 当 base 用,是回声/事实错的重要根源。
            #   特殊 token 用固定 id(<|im_start|>=151644, <|im_end|>=151645),不走 BPE。
            IM_START, IM_END = 151644, 151645
            ids: list[int] = []
            for m in messages:
                ids += [IM_START] + self._bpe.encode(f"{m['role']}\n{m['content']}")
                ids += [IM_END] + self._bpe.encode("\n")
            if add_generation_prompt:
                ids += [IM_START] + self._bpe.encode("assistant\n")
            return ids
        return None
