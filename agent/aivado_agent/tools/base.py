"""Tool 协议 + 注册表。

设计原则（慢 backend）：模型只需"选工具 + 填俩参数"，真活 PC 干。
schema 每工具压到一行，别烧 token。
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Callable


@dataclass
class Tool:
    name: str
    desc: str                                   # 一句话说明（进 schema 行）
    run: Callable[[dict], str]                  # args dict -> 结果字符串
    args_hint: str = ""                         # 参数提示，如 'expr'
    danger: bool = False                        # 有副作用/需确认（板控、shell）

    def schema_line(self) -> str:
        args = f"({self.args_hint})" if self.args_hint else "()"
        flag = " ⚠" if self.danger else ""
        return f"- {self.name}{args}: {self.desc}{flag}"


class ToolError(Exception):
    pass


class ToolRegistry:
    def __init__(self) -> None:
        self._tools: dict[str, Tool] = {}

    def register(self, tool: Tool) -> None:
        self._tools[tool.name] = tool

    def add(self, name: str, desc: str, run, args_hint: str = "", danger: bool = False) -> None:
        self.register(Tool(name, desc, run, args_hint, danger))

    def get(self, name: str) -> Tool | None:
        return self._tools.get(name)

    def names(self) -> list[str]:
        return list(self._tools)

    def schemas(self, exclude: set[str] | None = None) -> str:
        """工具一行式 schema，拼进 system prompt。exclude:按需隐藏(★0.5B 对提示词微扰
        极敏感——多一行 write_file 就让多轮直答全局翻盘,所以非写意图
        的回合必须与验证过的老配方逐字节一致)。"""
        return "\n".join(t.schema_line() for t in self._tools.values()
                         if not exclude or t.name not in exclude)

    def resolve(self, name: str) -> Tool | None:
        """★容错解析:0.5B 常把工具【描述词】当名字(math→calc)。
        顺序:精确名 → 描述词命中(desc 里含该词) → 名字前缀。都不中才算未知。"""
        t = self._tools.get(name)
        if t is not None:
            return t
        low = name.strip().lower()
        if not low:
            return None
        for t in self._tools.values():          # 描述词命中("math" in "math")
            if low in t.desc.lower().split() or low == t.desc.lower():
                return t
        for t in self._tools.values():          # 名字前缀("calc" ~ "calculate")
            if t.name.startswith(low) or low.startswith(t.name):
                return t
        return None

    def execute(self, name: str, args: dict) -> str:
        tool = self.resolve(name)
        if tool is None:
            return f"[错误] 没有工具 {name!r}；可用：{', '.join(self._tools)}"
        try:
            out = tool.run(args or {})
            return str(out)
        except ToolError as e:
            return f"[工具错误] {e}"
        except Exception as e:  # 工具崩了不能拖垮 agent
            return f"[工具异常] {type(e).__name__}: {e}"
