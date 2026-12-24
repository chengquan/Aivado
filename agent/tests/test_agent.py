"""硬化测试：预算保证 / 解析边界 / 工具注入防护 / 工具结果截断。

零依赖，用确定性 StubTokenizer（1 字符 = 1 token）严格验证不变量。
    python tests/test_agent.py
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

from aivado_agent.context import ContextBuilder, Turn
from aivado_agent.prompts import (
    looks_like_tool_attempt, parse_tool_call, strip_tool_call,
)
from aivado_agent.config import Config
from aivado_agent.tools import build_registry


class StubTokenizer:
    """确定性 tokenizer：1 字符 = 1 token，可 round-trip。让预算不变量可断言。"""
    real = True

    def encode(self, text):
        return [ord(c) for c in text]

    def count(self, text):
        return len(text)

    def decode(self, ids):
        return "".join(chr(i) for i in ids)

    def apply_chat_template(self, messages, add_generation_prompt=True):
        s = "".join(f"<{m['role']}>{m['content']}" for m in messages)
        return [ord(c) for c in s]


_fail = []


def check(cond, msg):
    if cond:
        print(f"  ✅ {msg}")
    else:
        print(f"  ❌ {msg}")
        _fail.append(msg)


def test_budget_guarantee():
    print("[budget] n_prompt ≤ ctx_limit - reserve 恒成立")
    tok = StubTokenizer()
    cb = ContextBuilder(tok, system_prompt="你是助手。" * 3,
                        tool_schemas="- calc(expr)\n- now()", ctx_limit=100)
    # 灌很多历史，逼预算器裁剪
    for i in range(40):
        cb.add_user(f"用户第 {i} 句很长很长很长的话啊啊啊啊")
        cb.add_assistant(f"助手第 {i} 句回复也不短哦哦哦哦哦")
    for reserve in (16, 32, 64):
        p = cb.build(reserve=reserve)
        target = 100 - reserve
        check(len(p.ids) <= target, f"reserve={reserve}: {len(p.ids)} ≤ {target}")

    # system 本身就超 target → 硬截 + truncated 置位
    cb2 = ContextBuilder(tok, system_prompt="X" * 500, ctx_limit=100)
    cb2.add_user("hi")
    p2 = cb2.build(reserve=20)
    check(len(p2.ids) <= 80 and p2.truncated, "超大 system: 硬截到 target 且 truncated=True")


def test_parser():
    print("[parser] 工具调用解析容错")
    check(parse_tool_call('<tool>{"t":"calc","a":{"expr":"1+2"}}') == ("calc", {"expr": "1+2"}),
          "标准格式")
    check(parse_tool_call('{"t":"now","a":{}}') == ("now", {}), "漏 <tool> 也认")
    check(parse_tool_call('好的 <tool>{"t":"calc","a":{"expr":"2*3"}} 完成')[0] == "calc",
          "前后夹带文本")
    check(parse_tool_call("你好，今天天气不错") is None, "纯文本 → None")
    check(parse_tool_call("<tool>{t:calc}") is None, "畸形 JSON → None")
    check(looks_like_tool_attempt("<tool>{t:cal") is True, "畸形但像工具 → 触发纠正")
    check(looks_like_tool_attempt("你好") is False, "纯文本不触发纠正")
    check(strip_tool_call('答案是 5 <tool>{"t":"x"}') == "答案是 5", "strip 去掉工具片段")


def test_tool_safety():
    print("[safety] 工具注入 / 越权防护")
    cfg = Config()
    cfg.file_root = os.path.dirname(os.path.abspath(__file__))
    reg = build_registry(cfg)

    # calc 只认算术，不执行任意代码
    r = reg.execute("calc", {"expr": "__import__('os').system('echo hi')"})
    check(r.startswith("[工具"), f"calc 拒绝非算术: {r[:30]}")
    check(reg.execute("calc", {"expr": "6*7"}) == "42", "calc 正常算术")

    # read_file 路径越界拒绝
    r = reg.execute("read_file", {"path": "../../../../etc/passwd"})
    check(r.startswith("[工具"), f"read_file 拒绝越界: {r[:30]}")

    # board_action 参数注入拒绝（即便 dry_run 也先校验）
    r = reg.execute("board_action", {"action": "mrd", "addr": "0x8000;rm -rf /"})
    check(r.startswith("[工具"), f"board 拒绝注入参数: {r[:30]}")
    # 合法参数 → dry-run 回显（默认不真跑）
    r = reg.execute("board_action", {"action": "mrd", "addr": "0x80000000"})
    check("dry-run" in r and "0x80000000" in r, "board 合法参数 dry-run 回显")


def test_early_stop_and_clean():
    print("[stop] 提前停止判官 stop_scan / 防跑偏 clean_answer")
    from aivado_agent.prompts import stop_scan, clean_answer

    # 完整工具 JSON → 立即停(len 处)
    t = ' {"t":"calc","a":{"expr":"1+2"}} garbage'
    check(stop_scan(t) == len(t), "工具 JSON 齐 → 立即停")
    # 首句完整 → 句末停止
    t = " Paris. It is nice.\nuser: blah blah"
    check(stop_scan(t) == t.find(".") + 1, "首句完整 → 句末即停")
    # 只有前导空白/没换行 → 继续
    check(stop_scan("  \n ") is None, "纯空白 → 继续")
    check(stop_scan(" Paris") is None, "无换行 → 继续")
    # 首行像未闭合工具调用 → 不砍,继续等
    check(stop_scan(' <tool>{"t":"calc"\nmore') is None, "未闭合 JSON → 不砍")

    check(clean_answer("Beijing.\nuser: 请为&&") == "Beijing.", "clean: 砍 user 尾巴")
    check(clean_answer("Paris.\nA: extra\nQ: more") == "Paris.", "clean: 砍 A:/Q: 尾巴")
    check(clean_answer("3.14 is pi") == "3.14 is pi", "clean: 正常答案不动")
    check(clean_answer(": What is x?") == "What is x?", "clean: 剥头部冒号")
    check(clean_answer("A: Paris.") == "Paris.", "clean: 剥头部 A:")
    # 句末停止:直答第一句说完就掐
    t = " Paris. Empire: The Empire of France was"
    check(stop_scan(t) == t.find(".") + 1, "句末停止: 首句号收卷")
    check(stop_scan(" 3293") is None, "无句号无换行 → 继续")

    # 算术直通车
    from aivado_agent.prompts import math_intent
    check(math_intent("what is 11*21?") == "11*21", "math: 抽出 11*21")
    check(math_intent("58*71是多少？") == "58*71", "math: 中文问法")
    check(math_intent("100 - 58?") == "100 - 58", "math: 减法带空格")
    check(math_intent("What is the capital of France?") is None, "math: 非算术 → None")
    check(math_intent("what happened on 2026-08-05?") is None, "math: 日期豁免")

    # 回声护栏
    from aivado_agent.prompts import is_echo
    check(is_echo(" is the capital of France?", "What is the capital of France?"),
          "echo: 回声命中")
    check(not is_echo("Paris.", "What is the capital of France?"), "echo: 正常答案不误伤")
    check(not is_echo("2 + 2 is 4", "What is 2+2?"), "echo: 含式子的答案不误伤")


def test_prefill_cap():
    print("[cap] 板端 prefill 120 硬上限:预算 target=min(ctx_limit-reserve, cap)")
    tok = StubTokenizer()
    cb = ContextBuilder(tok, system_prompt="S" * 30, ctx_limit=256, prefill_cap=120)
    for i in range(20):
        cb.add_user("很长的问题" * 8)
        cb.add_assistant("很长的回答" * 8)
    p = cb.build(reserve=48)
    check(len(p.ids) <= 120, f"n_prompt {len(p.ids)} ≤ 120(不再超 prefill 夹断线)")


def test_write_cmd():
    print("[wcmd] 写文件直通车句式解析")
    from aivado_agent.prompts import write_cmd
    check(write_cmd("Create a file test.txt with the text desktop works")
          == ("test.txt", "desktop works"), "英文标准句式")
    check(write_cmd("make a new file called a.md containing the content hi")
          == ("a.md", "hi"), "英文变体")
    check(write_cmd("新建文件 b.txt 内容:你好世界") == ("b.txt", "你好世界"), "中文句式")
    check(write_cmd("Read the file test.txt") is None, "读文件不误触")
    check(write_cmd("save our chat") is None, "存聊天不误触")


def test_save_chat():
    print("[save] 聊天记录存盘")
    import tempfile, time
    from aivado_agent.cli import save_transcript, _SAVE_CHAT_RE
    ws = tempfile.mkdtemp(prefix="ya_sv_")
    ents = [(time.time(), "user", "What is 2+2?"), (time.time(), "assistant", "4")]
    p = save_transcript(ents, ws, "")
    body = open(p, encoding="utf-8").read()
    check("What is 2+2?" in body and "4" in body, "内容完整落盘")
    p2 = save_transcript(ents, ws, "../escape.txt")
    check(os.path.dirname(p2) == ws, "文件名只取 basename(防越界)")
    check(bool(_SAVE_CHAT_RE.search("把我们的聊天记录保存一下")), "直通车: 中文命中")
    check(bool(_SAVE_CHAT_RE.search("Save our chat to a file")), "直通车: 英文命中")
    check(not _SAVE_CHAT_RE.search("Read the file chat.txt"), "直通车: 只读 chat.txt 不误触")
    check(not _SAVE_CHAT_RE.search("What is the capital of China?"), "直通车: 普通问题不误触")


def test_write_file_sandbox():
    print("[write] write_file 沙箱")
    import tempfile
    ws = tempfile.mkdtemp(prefix="ya_ws_")
    cfg = Config()
    cfg.workspace = ws
    reg = build_registry(cfg)
    r = reg.execute("write_file", {"path": "note.txt", "text": "hello"})
    check(r == "wrote note.txt (5 chars)", f"正常写: {r}")
    check(open(os.path.join(ws, "note.txt"), encoding="utf-8").read() == "hello",
          "内容落盘正确")
    r = reg.execute("write_file", {"path": "../escape.txt", "text": "x"})
    check(r.startswith("[工具"), f"越界拒绝: {r[:30]}")
    r = reg.execute("write_file", {"path": "big.txt", "text": "x" * 5000})
    check(r.startswith("[工具"), f"超长拒绝: {r[:30]}")


def main():
    test_budget_guarantee()
    test_parser()
    test_tool_safety()
    test_early_stop_and_clean()
    test_write_cmd()
    test_save_chat()
    test_write_file_sandbox()
    test_prefill_cap()
    print("\n全部通过 ✅" if not _fail else f"\n{len(_fail)} 项失败 ❌: {_fail}")
    return 1 if _fail else 0


if __name__ == "__main__":
    raise SystemExit(main())
