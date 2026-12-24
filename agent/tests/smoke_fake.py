"""零依赖冒烟测试：用 fake backend 跑通整条流水线（无需 torch / 板子 / tokenizer）。

    python tests/smoke_fake.py
断言：calc 工具循环、now、board dry-run、长对话折叠都工作。
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

#   这两个测试会打 ≤ / ✅ 之类的字符。原生 Windows 的控制台默认 cp1252,直接
#     UnicodeEncodeError 崩在 print 上(`python agent/tests/test_agent.py`
#     在 Git Bash 里就是这么死的,而同一条命令加 PYTHONIOENCODING=utf-8 就好)。
#     与仓库其它脚本同一写法:自己把 stdout 切成 utf-8,别要求调用方记得设环境变量。
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except (AttributeError, ValueError):
    pass

from aivado_agent.agent import Agent
from aivado_agent.backends.fake import FakeBackend
from aivado_agent.config import Config
from aivado_agent.tokenizer import Tokenizer
from aivado_agent.tools import build_registry


def run(agent, text):
    events = []
    ans = agent.chat(text, on_event=lambda k, **d: events.append((k, d)))
    kinds = [k for k, _ in events]
    return ans, kinds


def main():
    cfg = Config()
    cfg.backend = "fake"
    cfg.tokenizer_dir = None            # 强制字符估计路径，跳过 transformers
    cfg.file_root = os.path.dirname(os.path.abspath(__file__))

    tok = Tokenizer(cfg.tokenizer_dir)
    agent = Agent(FakeBackend(), tok, build_registry(cfg),
                  n_gen=cfg.n_gen, n_gen_answer=cfg.n_gen_answer,
                  max_tool_calls=cfg.max_tool_calls, ctx_limit=cfg.ctx_limit,
                  keep_turns=2)

    ok = True

    # 1) calc：应触发工具调用 + 综述，结果含 437
    ans, kinds = run(agent, "帮我算 23*19")
    assert "tool_call" in kinds and "tool_result" in kinds, kinds
    assert "437" in ans, ans
    print(f"[1] calc  -> {ans!r}  events={kinds}")

    # 2) now：应触发 now 工具
    ans, kinds = run(agent, "现在几点")
    assert "tool_call" in kinds, kinds
    print(f"[2] now   -> {ans!r}")

    # 3) board：dry-run 应回显命令而不真跑
    ans, kinds = run(agent, "报一下校验字")
    assert "tool_call" in kinds, kinds
    print(f"[3] board -> {ans!r}")

    # 4) 长对话：多轮后历史应被折叠进 summary（keep_turns=2 → 保留 4 条）
    for i in range(6):
        run(agent, f"闲聊第 {i} 句")
    assert len(agent.ctx.history) <= 4, len(agent.ctx.history)
    assert agent.ctx.summary, "summary 应非空（老轮次已折叠）"
    print(f"[4] memory-> 历史保留 {len(agent.ctx.history)} 条，摘要 {len(agent.ctx.summary)} 字")

    # 5) 预算：工作上下文 + reserve 不得越过 ctx_limit
    p = agent.ctx.build(reserve=cfg.n_gen)
    assert p.n_tokens <= cfg.ctx_limit - cfg.n_gen, (p.n_tokens, cfg.ctx_limit)
    print(f"[5] budget-> 工作上下文≈{p.n_tokens} tok ≤ {cfg.ctx_limit}-{cfg.n_gen}")

    print("\n全部通过 ✅" if ok else "\n有失败 ❌")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
