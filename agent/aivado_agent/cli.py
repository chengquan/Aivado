"""CLI REPL —— 板控助手交互入口。

流式打印生成，把工具调用/结果/耗时也显示出来（慢 backend 下这些指标很关键）。
"""
from __future__ import annotations

import argparse
import os
import re
import sys
import time

from .agent import Agent
from .backends import make_backend
from .config import Config
from .tokenizer import Tokenizer
from .tools import build_registry

# 颜色（Windows 新终端支持 ANSI；不支持也不影响功能）
DIM, CYAN, YEL, GRN, RST = "\033[2m", "\033[36m", "\033[33m", "\033[32m", "\033[0m"


# ---- 聊天记录存盘 ----
# 内容由 PC 直接落盘,模型零参与——让 0.5B 把整段对话塞进工具参数=必翻车;
#   它连"文件名"都不用出(时间戳默认名)。两个入口:/save 命令 + 自然语言直通车。
_SAVE_CHAT_RE = re.compile(
    r"(?=.*(save|export|write|存|保存|记录到|导出))(?=.*(chat|conversation|history|聊天|对话))",
    re.IGNORECASE | re.DOTALL)


def render_transcript(entries: list) -> str:
    """entries: (epoch, kind, text); kind: user|assistant|tool|note"""
    lines = ["# Aivado FPGA Agent 对话记录",
             f"# saved {time.strftime('%Y-%m-%d %H:%M:%S')}", ""]
    tag = {"user": "你 >", "assistant": "助手 >", "tool": "[tool]", "note": "[note]"}
    for ts, kind, text in entries:
        lines.append(f"[{time.strftime('%H:%M:%S', time.localtime(ts))}] "
                     f"{tag.get(kind, kind)} {text}")
    return "\n".join(lines) + "\n"


def save_transcript(entries: list, workspace: str, name: str = "") -> str:
    """写进 workspace 沙箱,返回绝对路径。name 只取 basename(防越界)。"""
    ws = os.path.abspath(workspace)
    os.makedirs(ws, exist_ok=True)
    base = os.path.basename(name.strip()) if name.strip() else ""
    if not base:
        base = time.strftime("chat-%Y%m%d-%H%M%S.txt")
    p = os.path.join(ws, base)
    with open(p, "w", encoding="utf-8") as f:
        f.write(render_transcript(entries))
    return p


def _make_printer(transcript=None):
    state = {"in_stream": False}
    rec = (lambda k, t: transcript.append((time.time(), k, t))) if transcript is not None \
          else (lambda k, t: None)

    def on_event(kind, **d):
        if kind == "tool_call":
            rec("tool", f"{d['name']}({d['args']})")
        elif kind == "tool_result":
            rec("tool", f"-> {d['result']}")
        elif kind == "answer":
            rec("assistant", d["text"])
        if kind == "prompt_built":
            print(f"{DIM}[ctx] step={d['step']} 工作上下文≈{d['n_tokens']} tok{RST}")
        elif kind == "chunk":
            if not state["in_stream"]:
                print(f"{GRN}助手 > {RST}", end="", flush=True)
                state["in_stream"] = True
            sys.stdout.write(d["text"]); sys.stdout.flush()
        elif kind == "gen_done":
            state["in_stream"] = False
            s = d.get("stats")
            if s:
                # decode 速率当主指标:整回合均摊会被 prefill 税稀释,答案越短越难看
                if getattr(s, "decode_tok_s", 0) > 0:
                    print(f"\n{DIM}[gen] {s.n_gen} tok / {s.seconds:.1f}s "
                          f"(prefill {s.prefill_s:.1f}s | decode {s.decode_tok_s:.2f} tok/s) "
                          f"({s.stopped_reason}){RST}")
                else:
                    print(f"\n{DIM}[gen] {s.n_gen} tok / {s.seconds:.1f}s "
                          f"= {s.tok_per_s:.2f} tok/s ({s.stopped_reason}){RST}")
            else:
                print()
        elif kind == "tool_call":
            print(f"{CYAN}[tool→] {d['name']}({d['args']}){RST}")
        elif kind == "tool_result":
            print(f"{CYAN}[tool←] {d['result']}{RST}")
        elif kind == "repair":
            print(f"{YEL}[repair] 工具格式不对，纠正重试（剩 {d['left']}）{RST}")
        elif kind == "parrot":
            print(f"{YEL}[parrot] 疑似复读上一轮工具调用，带提示重试{RST}")
        elif kind == "warn":
            print(f"{YEL}[warn] {d['msg']}{RST}")
        elif kind == "answer":
            pass  # 已随 chunk 流式打印

    return on_event


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Aivado 板控助手（PC 侧 agent）")
    ap.add_argument("--config", help="JSON 配置文件")
    ap.add_argument("--backend", choices=["fake", "fpga", "local_hf"])
    ap.add_argument("--port", help="串口（fpga backend）")
    ap.add_argument("--model", help="本地模型目录（local_hf backend）")
    ap.add_argument("--gen", type=int, help="每轮生成 token 数")
    a = ap.parse_args(argv)

    cfg = Config.load(a.config)
    if a.backend:
        cfg.backend = a.backend
    if a.port:
        cfg.port = a.port
    if a.model:
        cfg.model_path = a.model
        cfg.tokenizer_dir = a.model
    if a.gen:
        cfg.n_gen = a.gen

    print(f"{DIM}backend={cfg.backend}  n_gen={cfg.n_gen}/{cfg.n_gen_answer}  "
          f"ctx≤{cfg.ctx_limit}tok{RST}")

    tok = Tokenizer(cfg.tokenizer_dir)
    if cfg.backend == "fpga" and not tok.real:
        print("★fpga backend 需要真 tokenizer，但没加载成功。"
              "请确认 tokenizer_dir 指向 models/qwen 且装了 transformers。")
        return 2

    backend = make_backend(cfg, detok=(tok.decode if tok.real else None))
    tools = build_registry(cfg)
    agent = Agent(
        backend, tok, tools,
        n_gen=cfg.n_gen, n_gen_answer=cfg.n_gen_answer,
        max_tool_calls=cfg.max_tool_calls, max_repair=cfg.max_repair,
        ctx_limit=cfg.ctx_limit, prefill_cap=cfg.prefill_cap, keep_turns=cfg.keep_turns,
        tool_result_tokens=cfg.tool_result_tokens,
        log_path=cfg.log_path or None,
    )

    print(f"工具：{', '.join(tools.names())}")
    print("输入聊天；/tools 看工具，/reset 清历史，/save [文件名] 存聊天记录，Ctrl-C 退出。\n")
    transcript: list = []
    printer = _make_printer(transcript)

    while True:
        try:
            text = input(f"{YEL}你 > {RST}").strip().lstrip("﻿").strip()
        except (EOFError, KeyboardInterrupt):
            print("\n再见"); break
        if not text:
            continue
        if text == "/tools":
            print(tools.schemas()); continue
        if text == "/reset":
            agent.ctx.history.clear(); agent.ctx.summary = ""
            print("[已清空历史]"); continue
        if text.startswith("/save"):
            p = save_transcript(transcript, cfg.workspace, text[5:])
            print(f"[已存 {len(transcript)} 条 → {p}]"); continue
        transcript.append((time.time(), "user", text))
        # 聊天记录直通车:内容 PC 直接落盘,模型零参与(同算术直通车哲学)
        if _SAVE_CHAT_RE.search(text):
            p = save_transcript(transcript[:-1], cfg.workspace)
            msg = f"已存 {len(transcript)-1} 条聊天记录 → {p}"
            transcript.append((time.time(), "assistant", msg))
            print(f"{GRN}助手 > {RST}{msg}")
            continue
        try:
            agent.chat(text, on_event=printer)
        except Exception as e:
            print(f"\n[agent 出错] {type(e).__name__}: {e}")
    if hasattr(backend, "close"):
        backend.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
