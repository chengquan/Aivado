"""内置工具（A 层：确定性、容错）：calc / now / read_file / list_dir。

这些是"对小模型友好"的工具——模型填对工具名和一两个参数就行，真活 PC 干。
"""
from __future__ import annotations

import ast
import operator
import os
from datetime import datetime

from .base import ToolError, ToolRegistry

# ---- calc：安全算术求值（不是 eval，防注入）----
_OPS = {
    ast.Add: operator.add, ast.Sub: operator.sub, ast.Mult: operator.mul,
    ast.Div: operator.truediv, ast.FloorDiv: operator.floordiv,
    ast.Mod: operator.mod, ast.Pow: operator.pow, ast.USub: operator.neg,
    ast.UAdd: operator.pos,
}


def _safe_eval(node):
    if isinstance(node, ast.Constant) and isinstance(node.value, (int, float)):
        return node.value
    if isinstance(node, ast.BinOp) and type(node.op) in _OPS:
        return _OPS[type(node.op)](_safe_eval(node.left), _safe_eval(node.right))
    if isinstance(node, ast.UnaryOp) and type(node.op) in _OPS:
        return _OPS[type(node.op)](_safe_eval(node.operand))
    raise ToolError("表达式只支持 + - * / // % ** 和数字")


def calc(args: dict) -> str:
    expr = str(args.get("expr", "")).strip()
    if not expr:
        raise ToolError("缺 expr")
    tree = ast.parse(expr, mode="eval")
    return str(_safe_eval(tree.body))


def now(args: dict) -> str:
    return datetime.now().strftime("%Y-%m-%d %H:%M:%S %A")


def make_file_tools(root: str):
    """read_file / list_dir，限制在 root 下（防越权读盘）。"""
    root_abs = os.path.abspath(root)

    def _resolve(rel: str) -> str:
        p = os.path.abspath(os.path.join(root_abs, rel))
        if os.path.commonpath([p, root_abs]) != root_abs:
            raise ToolError(f"路径越界（只能读 {root_abs} 下）")
        return p

    def read_file(args: dict) -> str:
        rel = str(args.get("path", "")).strip()
        if not rel:
            raise ToolError("缺 path")
        p = _resolve(rel)
        if not os.path.isfile(p):
            raise ToolError(f"不是文件：{rel}")
        data = open(p, "r", encoding="utf-8", errors="replace").read()
        return data[:2000]  # 截断：省 token，别把大文件塞进 256 窗口

    def list_dir(args: dict) -> str:
        rel = str(args.get("path", ".")).strip() or "."
        p = _resolve(rel)
        if not os.path.isdir(p):
            raise ToolError(f"不是目录：{rel}")
        return "\n".join(sorted(os.listdir(p))[:50])

    return read_file, list_dir


def make_write_tool(workspace: str):
    """write_file —— ★唯一有破坏力的内置工具,沙箱死锁在 workspace 下(越界/超长拒绝)。"""
    ws = os.path.abspath(workspace)

    def write_file(args: dict) -> str:
        rel = str(args.get("path", "")).strip()
        text = str(args.get("text", args.get("content", "")))
        if not rel:
            raise ToolError("缺 path")
        p = os.path.abspath(os.path.join(ws, rel))
        if os.path.commonpath([p, ws]) != ws:
            raise ToolError(f"路径越界（只能写 {ws} 下）")
        if len(text) > 4000:
            raise ToolError("内容太长（>4000 字符）")
        os.makedirs(os.path.dirname(p) or ws, exist_ok=True)
        with open(p, "w", encoding="utf-8") as f:
            f.write(text)
        return f"wrote {rel} ({len(text)} chars)"

    return write_file


def register_builtins(reg: ToolRegistry, file_root: str = ".",
                      workspace: str = "workspace") -> None:
    # 描述极简英文:每个字都进 120tok prefill 预算,root 路径不进描述
    reg.add("calc", "math", calc, args_hint="expr")
    reg.add("now", "date/time", now)
    read_file, list_dir = make_file_tools(file_root)
    reg.add("read_file", "read file", read_file, args_hint="path")
    reg.add("list_dir", "list dir", list_dir, args_hint="path")
    reg.add("write_file", "write file", make_write_tool(workspace), args_hint="path,text")
