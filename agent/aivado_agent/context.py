"""ContextBuilder + token 预算器 —— 对付 256 token 墙的核心。

板子上下文 ≤256（`MAXTOK 256`）且每轮全量重发（无 KV）。越过 256 的位置没有 RoPE 表
→ 直接吐垃圾。所以工作上下文必须**保证放得下**：

  build(reserve=n_gen) 迭代裁剪，保证 n_prompt ≤ ctx_limit - reserve：
    编码 → 超了就丢最低优先级（老历史 → 截摘要）→ 再编码 → 直到放下；
    结构性裁到底还放不下（system+工具本身太大）→ 硬截 ids 并置 truncated 告警。

产出 Prompt(text, ids)：
  * ids 走 chat template（instruct 模型的正确编码），发给板子——**预算以它为准**；
  * text 是可读 plain 渲染，给 fake/local backend 解析和日志。
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Optional

from .backends.base import Prompt
from .tokenizer import Tokenizer


@dataclass
class Turn:
    role: str      # "user" | "assistant"
    content: str


@dataclass
class ContextBuilder:
    tokenizer: Tokenizer
    system_prompt: str
    tool_schemas: str = ""            # 每工具一行的精简 schema
    ctx_limit: int = 256              # 板子硬上下文墙（MAXTOK）
    default_reserve: int = 64         # 默认给生成留的 token 数
    prefill_cap: int = 120            # 板端 prefill 单趟硬上限(硬件激活 BUF 128KB=Tt×512×2B,
                                      #   serve 会静默夹断 np>120——超限的 prompt 被砍【尾】,
                                      #   问题+assistant 引导头直接消失。预算只按
                                      #   ctx_limit-reserve=208 卡的话 ctx≥122 的回合
                                      #   全部翻车(回声/tool:calc/车轱辘),分界线正是 120)
    fold_history: bool = False        # 旧轮次折成一行 [earlier]。默认关(
                                      #   折叠格式反而诱发 [earlier]/Q-A 续写车轱辘;多轮问题的
                                      #   根源是 write_file 微扰,由按需隐藏工具解决——
                                      #   非写意图回合的提示词与 §10.11 验证配方逐字节一致)

    # 会话状态
    summary: str = ""                 # 滚动摘要（更早轮次折叠成一两句）
    history: list[Turn] = field(default_factory=list)

    def add_user(self, text: str) -> None:
        self.history.append(Turn("user", text))

    def add_assistant(self, text: str) -> None:
        self.history.append(Turn("assistant", text))

    # ---- 构建一次生成的 Prompt，保证 n_prompt ≤ ctx_limit - reserve ----
    def build(self, tool_results: Optional[list[str]] = None,
              reserve: Optional[int] = None,
              extra_user: Optional[str] = None) -> Prompt:
        reserve = self.default_reserve if reserve is None else reserve
        target = max(16, min(self.ctx_limit - reserve, self.prefill_cap))   # n_prompt 上限

        hist = list(self.history)
        summary = self.summary
        while True:
            messages = self._assemble(hist, summary, tool_results, extra_user)
            ids, n = self._encode(messages)
            if n <= target:
                text = self._render_plain(messages)
                return Prompt(text=text, ids=ids)
            # 放不下：先丢最老的历史（保留最后一条 user），再截摘要
            if len(hist) > 1:
                hist = hist[1:]
                continue
            if summary:
                summary = summary[: len(summary) // 2] if len(summary) > 40 else ""
                continue
            # 结构性裁到底仍超（system+工具本身太大）→ 硬截 ids 兜底，置 truncated
            text = self._render_plain(messages)
            cut = ids[:target] if ids else ids
            return Prompt(text=text, ids=cut, truncated=True)

    # ---- 组装 messages（固定渲染顺序）----
    def _assemble(self, hist: list[Turn], summary: str,
                  tool_results: Optional[list[str]],
                  extra_user: Optional[str] = None) -> list[dict]:
        # 工具清单在前、指令在后:0.5B 近因偏置强,最后一句必须是"直接回答",
        #   否则模型盯着紧邻的工具清单满嘴工具、不答题(板测实证)。
        if self.tool_schemas:
            sys_content = "Tools:\n" + self.tool_schemas + "\n" + self.system_prompt
        else:
            sys_content = self.system_prompt
        if tool_results:
            # 收尾轮摘掉 few-shot 例句(板测:0.5B 在拿到 TOOL_RESULT 后会去接例句跑题)
            qi = sys_content.find("\nQ:")
            if qi > 0:
                sys_content = sys_content[:qi]
        messages = [{"role": "system", "content": sys_content}]
        if summary:
            messages.append({"role": "system", "content": f"[对话摘要] {summary}"})
        # 折叠:当前 user 问题之前的所有轮次压成一行系统备注(与 few-shot 例句同构),
        #   保证 transcript 里只有【一个】user 问题——否则 0.5B 答第一个不答最新的。
        cur = None
        old = list(hist)
        if old and old[-1].role == "user":
            cur = old.pop()
        if old and self.fold_history:
            # 格式禁用 Q:/A: 记号(板测:与 few-shot 例句同形 → 模型无限续写 Q/A 车轱辘),
            #   用中性的 "问 -> 答" 单行。
            pairs, i = [], 0
            while i < len(old):
                if (old[i].role == "user" and i + 1 < len(old)
                        and old[i + 1].role == "assistant"):
                    pairs.append(f"{old[i].content} -> {old[i+1].content}")
                    i += 2
                else:
                    pairs.append(old[i].content)
                    i += 1
            messages.append({"role": "system", "content": "[earlier] " + " | ".join(pairs)})
        elif old:
            for t in old:
                messages.append({"role": t.role, "content": t.content})
        if cur is not None:
            messages.append({"role": "user", "content": cur.content})
        if tool_results:
            # 工具结果作为一条 user 消息塞回（小模型对 role=tool 支持不稳，用 user 更稳）
            # 尾句硬指令:不加会被 system 里的 few-shot 例句带偏跑题
            joined = "\n".join(tool_results)
            messages.append({"role": "user",
                             "content": f"TOOL_RESULT: {joined}\nState the final answer now."})
        if extra_user:
            # 纠正提示等临时注入（不进长期历史）
            messages.append({"role": "user", "content": extra_user})
        return messages

    def _encode(self, messages: list[dict]) -> tuple[list[int], int]:
        """返回 (ids, token 数)。有真 tokenizer 用真 ids；否则字符估计（n 仍可比较）。"""
        text = self._render_plain(messages)
        ids = self.tokenizer.apply_chat_template(messages) or self.tokenizer.encode(text)
        if ids:
            return ids, len(ids)
        return [], self.tokenizer.count(text)

    @staticmethod
    def _render_plain(messages: list[dict]) -> str:
        return "\n".join(f"{m['role']}: {m['content']}" for m in messages) + "\nassistant:"

    # ---- 供上层观测 ----
    def working_tokens(self, reserve: Optional[int] = None) -> int:
        return self.build(reserve=reserve).n_tokens
