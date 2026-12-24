"""单 agent 工具循环（Orchestrator）。

形态：决策 → 执行 → 综述，硬深度上限。因为每次 LLM 调用是秒×token 级的最贵一步，
不做开放式无限 ReAct。硬化点（对付真板子）：
  * 分阶段 n_gen：决策短、综述长（省真金白银的生成时间）
  * 工具结果回灌前按 token 预算截断（否则 2000 字文件塞爆 256 窗口）
  * 畸形工具调用给一次带纠正提示的重试
  * 每轮 transcript 落盘（回放/审计，永不发板子）
预算保证 n_prompt ≤ ctx_limit-reserve 由 ContextBuilder 负责。
"""
from __future__ import annotations

import json
import time
from typing import Callable, Optional

from .backends.base import LLMBackend
from .context import ContextBuilder
from .prompts import (
    CORRECTION_HINT, ECHO_FALLBACK, PARROT_HINT, SYSTEM_PROMPT, SYSTEM_PROMPT_WRITE,
    WRITE_RETRY_HINT, clean_answer, is_echo, looks_like_tool_attempt, math_intent,
    parse_tool_call, strip_tool_call, write_cmd, write_intent,
)
from .tokenizer import Tokenizer
from .tools import ToolRegistry

# on_event(kind, **data)。kind: prompt_built|chunk|gen_done|tool_call|tool_result|repair|answer
EventFn = Callable[..., None]


def _noop(*a, **k):
    pass


class Agent:
    def __init__(
        self,
        backend: LLMBackend,
        tokenizer: Tokenizer,
        tools: ToolRegistry,
        *,
        n_gen: int = 48,              # 决策阶段（可能出工具调用）——短
        n_gen_answer: int = 96,       # 综述阶段（已知是最终答案）——长
        max_tool_calls: int = 2,
        max_repair: int = 1,          # 畸形工具调用的纠正重试次数
        ctx_limit: int = 256,         # 板子硬上下文墙
        prefill_cap: int = 120,       # 板端 prefill 单趟硬上限(serve 静默夹断,见 context.py)
        keep_turns: int = 4,
        tool_result_tokens: int = 80, # 工具结果回灌前截到多少 token
        system_prompt: str = SYSTEM_PROMPT,
        log_path: Optional[str] = None,
    ) -> None:
        self.backend = backend
        self.tok = tokenizer
        self.tools = tools
        self.n_gen = n_gen
        self.n_gen_answer = n_gen_answer
        self.max_tool_calls = max_tool_calls
        self.max_repair = max_repair
        self.keep_turns = keep_turns
        self.tool_result_tokens = tool_result_tokens
        self.log_path = log_path
        self._last_call = None        # (user_text, name, args_json) —— 鹦鹉护栏状态
        # 按需工具菜单:write_file 只在写意图回合进提示词(0.5B 微扰敏感,详见 prompts.py)
        self._schemas_base = tools.schemas(exclude={"write_file"})
        self._schemas_full = tools.schemas()
        self._system_base = system_prompt
        self.ctx = ContextBuilder(
            tokenizer=tokenizer,
            system_prompt=system_prompt,
            tool_schemas=self._schemas_base,
            ctx_limit=ctx_limit,
            default_reserve=n_gen,
            prefill_cap=prefill_cap,
        )

    def chat(self, user_text: str, on_event: Optional[EventFn] = None) -> str:
        emit = on_event or _noop
        # 按需路由:写意图回合换 write_file 菜单+few-shot;其余回合与验证配方逐字节一致
        if write_intent(user_text):
            self.ctx.tool_schemas = self._schemas_full
            self.ctx.system_prompt = SYSTEM_PROMPT_WRITE
        else:
            self.ctx.tool_schemas = self._schemas_base
            self.ctx.system_prompt = self._system_base
        tool_results: list[str] = []
        rec = {"user": user_text, "steps": [], "t0": time.time()}

        # 算术直通车:纯算术问题不问模型,PC 直接 calc(0 秒 100% 稳;模型选工具在微扰下
        #   不可靠——"what is 11*21?" 曾选中 board_action)。calc 算不动则照常走模型。
        #   不进模型可见历史(直通轮进历史后,下一问直答被污染成回声
        #   ——对 0.5B,历史里的任何噪音都只有害处;这轮对模型"没发生过")。
        if not write_intent(user_text):
            expr = math_intent(user_text)
            if expr:
                result = self.tools.execute("calc", {"expr": expr})
                if not (result.startswith("[错误]") or result.startswith("[工具")):
                    emit("tool_call", name="calc(直通)", args={"expr": expr})
                    emit("tool_result", name="calc", result=result)
                    emit("answer", text=result)
                    rec["steps"].append({"tool": "calc-fastpath", "args": {"expr": expr},
                                         "result": result})
                    self._log(rec, result)
                    return result
        else:
            # 写文件直通车:标准句式 PC 直接执行(参数措辞会让 0.5B 抽风);同样不进模型历史
            cmd = write_cmd(user_text)
            if cmd:
                result = self.tools.execute("write_file", {"path": cmd[0], "text": cmd[1]})
                if not (result.startswith("[错误]") or result.startswith("[工具")):
                    emit("tool_call", name="write_file(直通)", args={"path": cmd[0], "text": cmd[1]})
                    emit("tool_result", name="write_file", result=result)
                    emit("answer", text=result)
                    rec["steps"].append({"tool": "write-fastpath",
                                         "args": {"path": cmd[0], "text": cmd[1]},
                                         "result": result})
                    self._log(rec, result)
                    return result

        self.ctx.add_user(user_text)

        for step in range(self.max_tool_calls + 1):
            synth = bool(tool_results)                 # 有工具结果 = 进入综述
            reserve = self.n_gen_answer if synth else self.n_gen

            full = self._generate(tool_results, reserve, step, emit, rec)
            call = parse_tool_call(full)

            # 畸形工具调用 → 纠正重试（一次），不消耗 tool-call 预算。
            # 写意图回合没出工具调用=必定失手(0.5B 换个措辞就吐代码围栏),也触发重试。
            repairs = self.max_repair
            while (call is None
                   and (looks_like_tool_attempt(full)
                        or (write_intent(user_text) and not tool_results))
                   and repairs > 0 and step < self.max_tool_calls):
                repairs -= 1
                emit("repair", left=repairs)
                hint = WRITE_RETRY_HINT if (write_intent(user_text)
                                            and not looks_like_tool_attempt(full)) else CORRECTION_HINT
                full = self._generate(tool_results, reserve, step, emit, rec,
                                      extra_user=hint)
                call = parse_tool_call(full)

            # 鹦鹉护栏:参数逐字相同的工具调用出现在【不同】的用户问题下 = 复读上一轮
            #   (0.5B 近因偏置赢过 few-shot)。带 PARROT_HINT 重生成一次;还复读就放行(有界)。
            if call and self._last_call is not None:
                key = (call[0], json.dumps(call[1], sort_keys=True, ensure_ascii=False))
                if user_text != self._last_call[0] and key == self._last_call[1]:
                    emit("parrot")
                    full = self._generate(tool_results, reserve, step, emit, rec,
                                          extra_user=PARROT_HINT)
                    call = parse_tool_call(full)

            if call and step < self.max_tool_calls:
                name, args = call
                self._last_call = (user_text,
                                   (name, json.dumps(call[1], sort_keys=True, ensure_ascii=False)))
                emit("tool_call", name=name, args=args)
                result = self.tools.execute(name, args)
                emit("tool_result", name=name, result=result)
                clipped = self._truncate(result, self.tool_result_tokens)
                # 确定性工具短路:calc/now 等的结果本身就是答案。
                #   0.5B 的"拿 TOOL_RESULT 综述成句"这一步不可靠(会接 few-shot 例句/乱调工具),
                #   且每轮多烧 ~80s 板时。成功结果直接交卷;失败([错误]/[工具*])才回模型综述。
                if not (clipped.startswith("[错误]") or clipped.startswith("[工具")):
                    answer = clipped
                    self.ctx.add_assistant(answer)
                    emit("answer", text=answer)
                    rec["steps"].append({"tool": name, "args": args, "result": clipped})
                    self._compact_memory()
                    self._log(rec, answer)
                    return answer
                tool_results.append(f"TOOL_RESULT[{name}] = {clipped}")
                rec["steps"].append({"tool": name, "args": args, "result": clipped})
                continue

            # 防跑偏:就算后端没提前停止(fake/local_hf/同块漏网),答案也砍掉幻觉续写尾巴
            answer = clean_answer(strip_tool_call(full)) or clean_answer(full) or full.strip()
            # 回声护栏:答案≈问题=没答上来。诚实报告,并把本轮从历史抹掉(不让废答案二次污染)
            if is_echo(answer, user_text):
                if self.ctx.history and self.ctx.history[-1].role == "user":
                    self.ctx.history.pop()
                emit("warn", msg=ECHO_FALLBACK)   # cli 的 answer 事件不打印(随流式),warn 才可见
                emit("answer", text=ECHO_FALLBACK)
                self._log(rec, ECHO_FALLBACK)
                return ECHO_FALLBACK
            self.ctx.add_assistant(answer)
            emit("answer", text=answer)
            self._compact_memory()
            self._log(rec, answer)
            return answer

        # 兜底（正常到不了）
        answer = clean_answer(strip_tool_call(full)) or full.strip()
        self.ctx.add_assistant(answer)
        self._compact_memory()
        self._log(rec, answer)
        return answer

    # ---- 一次生成：build → generate → 收集 ----
    def _generate(self, tool_results, reserve, step, emit, rec, extra_user=None) -> str:
        prompt = self.ctx.build(tool_results=tool_results or None,
                                reserve=reserve, extra_user=extra_user)
        if prompt.truncated:
            emit("warn", msg=f"工作上下文放不下 {self.ctx.ctx_limit-reserve} tok，已硬截断")
        emit("prompt_built", step=step, n_tokens=prompt.n_tokens, reserve=reserve)
        full = ""
        for chunk in self.backend.generate(prompt, reserve):
            full += chunk
            emit("chunk", text=chunk)
        stats = getattr(self.backend, "last_stats", None)
        emit("gen_done", stats=stats)
        rec["steps"].append({
            "n_prompt": prompt.n_tokens, "reserve": reserve,
            "gen": getattr(stats, "n_gen", None),
            "sec": round(getattr(stats, "seconds", 0.0), 2),
            "truncated": prompt.truncated,
        })
        return full

    # ---- 工具结果截断，防塞爆 256 窗口 ----
    def _truncate(self, text: str, max_tokens: int) -> str:
        text = text.strip()
        ids = self.tok.encode(text)
        if ids:
            if len(ids) <= max_tokens:
                return text
            return self.tok.decode(ids[:max_tokens]).rstrip() + "…"
        # 无真 tokenizer：按 ~4 字符/token 估
        max_chars = max_tokens * 4
        return text if len(text) <= max_chars else text[:max_chars].rstrip() + "…"

    # ---- 长对话 memory：把超出保留窗口的老轮次折进滚动摘要 ----
    def _compact_memory(self) -> None:
        """★Phase-1 用便宜的抽取式折叠占位；Phase-2 换成 PC-CPU 小模型摘要。

        绝不用 FPGA 做摘要（太慢）——这是本工程的核心取舍。
        """
        hist = self.ctx.history
        if len(hist) <= self.keep_turns * 2:
            return
        old = hist[: -self.keep_turns * 2]
        del hist[: -self.keep_turns * 2]
        folded = "; ".join(f"{t.role[0]}:{t.content}" for t in old)[:300]
        self.ctx.summary = (self.ctx.summary + " " + folded).strip()[-400:]

    # ---- transcript 落盘（可选，永不发板子）----
    def _log(self, rec: dict, answer: str) -> None:
        if not self.log_path:
            return
        rec["answer"] = answer
        rec["sec_total"] = round(time.time() - rec.pop("t0"), 2)
        try:
            with open(self.log_path, "a", encoding="utf-8") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
        except Exception as e:  # 日志失败不能拖垮对话
            pass
