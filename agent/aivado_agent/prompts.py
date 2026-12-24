"""精简 system prompt + 工具调用解析。

对付 256 token 墙：system prompt 越短越好。工具调用用单行极简 JSON，容错解析
（小模型输出常带杂字/漏引号，解析要稳）。
"""
from __future__ import annotations

import json
import re
from typing import Optional, Tuple

# 尽量短：每个字都要发给板子且每轮重发。英文:Qwen BPE 下中文 ~1tok/字,英文 ~0.75tok/词,
#   同样语义省 3×;prefill 硬上限 120tok,开场白必须 ≤~25tok(中文版要 ~70tok)。
SYSTEM_PROMPT = (
    'For math or files output one line like <tool>{"t":"calc","a":{"expr":"1+2"}} . '
    'For anything else, ignore the tools and answer directly.\n'
    'Q: What is the capital of Japan? A: Tokyo.'
)

# 写意图变体:few-shot 例句换成 write_file 形状——0.5B 只会模仿例句,
#   calc 例句教不会两参数 JSON。与 write_intent() 同门路由,非写回合逐字节不变。
SYSTEM_PROMPT_WRITE = (
    'To write a file output one line like '
    '<tool>{"t":"write_file","a":{"path":"a.txt","text":"hi"}} . '
    'For anything else, ignore the tools and answer directly.'
)


def parse_tool_call(text: str) -> Optional[Tuple[str, dict]]:
    """从模型输出里抠出 (工具名, 参数)。没有则 None。

    认这些形态：
      <tool>{"t":"calc","a":{"expr":"1+1"}}
      裸的 {"t":"now","a":{}}（漏 <tool> 也认）
      多带的前后缀文本一律忽略。
    """
    # 优先找 <tool> 之后的 JSON
    idx = text.find("<tool>")
    scan_from = idx + len("<tool>") if idx >= 0 else 0
    obj = _first_json_object(text, scan_from)
    if obj is None and idx < 0:
        return None
    if obj is None:
        return None
    name = obj.get("t") or obj.get("tool") or obj.get("name")
    if not name:
        return None
    args = obj.get("a") or obj.get("args") or {}
    if not isinstance(args, dict):
        args = {}
    return str(name), args


def _first_json_object(text: str, start: int = 0) -> Optional[dict]:
    """从 start 起找第一个平衡花括号 JSON 对象并解析。"""
    i = text.find("{", start)
    while i >= 0:
        depth = 0
        in_str = False
        esc = False
        for j in range(i, len(text)):
            c = text[j]
            if in_str:
                if esc:
                    esc = False
                elif c == "\\":
                    esc = True
                elif c == '"':
                    in_str = False
            else:
                if c == '"':
                    in_str = True
                elif c == "{":
                    depth += 1
                elif c == "}":
                    depth -= 1
                    if depth == 0:
                        blob = text[i : j + 1]
                        try:
                            got = json.loads(blob)
                            if isinstance(got, dict):
                                return got
                        except json.JSONDecodeError:
                            break  # 这个 { 不成对象，找下一个
        i = text.find("{", i + 1)
    return None


def strip_tool_call(text: str) -> str:
    """去掉工具调用片段，留下模型可能夹带的自然语言。"""
    return re.sub(r"<tool>\s*\{.*", "", text, flags=re.DOTALL).strip()


def looks_like_tool_attempt(text: str) -> bool:
    """像是想调工具但格式没对（<tool> / 裸 "t": / "tool: calc" 式口语）。用于纠正重试与停止宽限。

    ★"tool: xxx" 分支:提示词微扰(加 write_file)后 0.5B 首行会先吐
    `tool: calc` 再在下一行给 JSON——这形态必须算"工具意图",否则停止判官掐首行、repair 也不触发。"""
    return ("<tool>" in text or bool(re.search(r'"t"\s*:', text))
            or bool(re.search(r"\btool\b\s*[:>]", text, re.IGNORECASE)))


# 纠正提示：解析失败时临时注入，引导小模型重出规范格式(英文省 token,同上)
CORRECTION_HINT = (
    'Bad format. Either output exactly <tool>{"t":"calc","a":{"expr":"1+2"}} '
    'or answer in plain text, no JSON.'
)

# 写意图重试提示(换个文件名/内容措辞,0.5B 就输出代码围栏不调工具。
#   写意图回合没解析出工具调用 = 必定失手 → 带此提示强制重试一次)。
WRITE_RETRY_HINT = (
    'Output ONLY one line like '
    '<tool>{"t":"write_file","a":{"path":"a.txt","text":"hi"}} '
    'using the path and text from my request. No other words.'
)

# 鹦鹉护栏提示:0.5B 带历史时会把上一轮工具调用原样复读到新问题上
#   (近因偏置赢过 few-shot)。检测到"参数逐字相同的工具调用 + 用户问题变了"→ 注入此提示重生成一次。
PARROT_HINT = (
    'That repeated the previous tool call. Answer the CURRENT question; '
    'use a tool only if it needs one.'
)


# ---- 提前停止策略(配板端 host-stop 钩子) ----
# 0.5B 在裸补全模式下答完必幻觉续写("user: ..."自问自答),而板子固定生成 n_gen 个 token
# = 每回合白烧几十秒。板端 serve v2 在 decode 循环探 UART RX,PC 收到"够用"就发一个中断字节。
# 本函数是"够没够用"的判官:返回截断位置(int)则停,None 则继续。
#   规则①:完整工具 JSON 已出现 → 立即停(工具回合从 48tok 缩到 ~15tok);
#   规则②:首行答案已完整(有实字后出现换行)→ 停在换行(直答回合同理);
#          但首行像是没写完的工具调用(<tool>/"t":)时不砍,等 JSON 闭合或走 repair。
# 行中跑偏(不等换行就掐):" Q: ..." / " user: ..." / " system:" 车轱辘。A: 不算——0.5B
#   合法答案常以 "A: xxx" 开头(few-shot 形态),砍它会误伤。
_MIDDRIFT_RE = re.compile(r"[ \t﻿](?:Q\s*:|user\s*:|system\s*:|你)")

# 写意图路由:write_file 的 schema 行只在这些关键词命中时才进提示词——
#   0.5B 对提示词微扰极敏感(多一行 schema,多轮直答全局翻盘),非写回合必须与验证配方逐字节一致。
_WRITE_INTENT_RE = re.compile(r"write|creat|save|新建|创建|保存|写.{0,6}文件|存.{0,4}文件",
                              re.IGNORECASE)


def write_intent(text: str) -> bool:
    return bool(_WRITE_INTENT_RE.search(text))


# 写文件直通车:标准句式正则可解析,PC 直接执行(0.5B 对参数内容措辞抽风,
#   "desktop works" 这种词组就能让它吐代码围栏)。非标准措辞仍走模型+WRITE_RETRY 重试。
_WRITE_CMD_EN = re.compile(
    r"(?:create|write|make)\s+(?:a\s+)?(?:new\s+)?file\s+(?:named\s+|called\s+)?"
    r"([\w.\-]+)\s+(?:with|containing)\s+(?:the\s+)?(?:text|content)s?\s+(.+)",
    re.IGNORECASE)
_WRITE_CMD_ZH = re.compile(
    r"(?:新建|创建|写)\s*(?:一个)?\s*文件\s*([\w.\-]+)\s*[,，]?\s*(?:内容|写入|文本)\s*[:：是为]?\s*(.+)")


def write_cmd(text: str):
    """标准写文件句式 → (path, content);否则 None(交给模型)。"""
    m = _WRITE_CMD_EN.search(text) or _WRITE_CMD_ZH.search(text)
    if not m:
        return None
    return m.group(1), m.group(2).strip().strip('"\'“”')


# 算术直通车:0.5B 的工具【选择】在微扰下不可靠(板上实测 "what is 11*21?" 换小写/换数字就选错工具、
#   编出错参数)。纯算术问题正则可判,PC 直接算:0 秒、100% 稳,
#   模型只留给正则够不着的语言理解。日期串豁免,防止被当减法。
_DATE_RE = re.compile(r"\d{4}\s*-\s*\d{1,2}\s*-\s*\d{1,2}|\d{1,2}[:/]\d{1,2}")
_MATH_EXPR_RE = re.compile(r"\d[\d\s\.\+\-\*/%\(\)]*[\+\-\*/%][\d\s\.\+\-\*/%\(\)]*\d")


def math_intent(text: str) -> Optional[str]:
    """问题里是纯算术表达式 → 返回表达式字符串;否则 None(交给模型)。"""
    if len(text) > 80 or _DATE_RE.search(text):
        return None
    m = _MATH_EXPR_RE.search(text)
    return m.group(0).strip() if m else None


# 句末停止:非工具输出,第一句话说完就收卷(0.5B 直答的甜点=一句;后面全是车轱辘,
#   板测 " Paris. Empire: The Empire of France was..." 一行灌满 48 tok)。
_SENT_RE = re.compile(r"[.!?](?=\s)|[。！？]")


def stop_scan(text: str) -> Optional[int]:
    if parse_tool_call(text):
        return len(text)
    s = 0
    while s < len(text) and text[s] in " \t\r\n":
        s += 1
    if s >= len(text):
        return None
    cand = []
    if not looks_like_tool_attempt(text):
        m2 = _SENT_RE.search(text, s + 2)
        if m2:
            cand.append(m2.start() + 1)
    m = _MIDDRIFT_RE.search(text, s + 1)
    if m:
        cand.append(m.start())
    nl = text.find("\n", s)
    if nl >= 0:
        if not looks_like_tool_attempt(text[s:nl]):
            cand.append(nl)
        else:
            # 首行像工具但 JSON 没齐 → 宽限一行;第二个实行也结束还没齐就掐(交给 repair)
            s2 = nl + 1
            while s2 < len(text) and text[s2] in " \t\r":
                s2 += 1
            nl2 = text.find("\n", s2)
            if nl2 > s2:
                cand.append(nl2)
    return min(cand) if cand else None


# 跑偏标记:就算没被提前停止掐掉(fake/local_hf 后端、同 chunk 漏网),最终答案也要砍尾。
#   注意 Q:/A: 不能带 \b(冒号后无词边界),单列 [QA]\s*: 分支。
_DRIFT_RE = re.compile(r"\n\s*(?:(?:user|assistant|system|你)\b|[QA]\s*:).*",
                       re.DOTALL | re.IGNORECASE)


def clean_answer(text: str) -> str:
    """砍掉答案里的幻觉续写尾巴(第一处换行后跟对话角色标记起,全砍)+ 剥头部杂符(': '/'A: ')。"""
    text = _DRIFT_RE.sub("", text).strip()
    return re.sub(r"^(?:[:>\-]|A\s*:)\s*", "", text).strip()


# 回声护栏(带历史时 0.5B 会把问题原样回声当答案," is the capital of
#   France?")。答案≈问题 = 没答上来,诚实报告并把该轮从历史抹掉,别让废答案二次污染。
ECHO_FALLBACK = "(模型没答上来——0.5B 带历史直答易劣化,试 /reset 后单独问)"


def is_echo(answer: str, question: str) -> bool:
    import difflib
    a = re.sub(r"[\W_]+", " ", answer.lower()).strip()
    q = re.sub(r"[\W_]+", " ", question.lower()).strip()
    if not a or not q:
        return False
    if a in q or q in a:
        return True
    return difflib.SequenceMatcher(None, a, q).ratio() > 0.8
