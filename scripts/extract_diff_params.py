#!/usr/bin/env python3
"""extract_diff_params.py <verilator --json-only 的输出> —— 印平铺顶层 aivado_acc_flat 里每个例化的展开后参数(scripts/check_extract_diff.py 用)。

输出:{"cells": {例化名: {"module": 原模块名, "params": {参数: 整数}}}, "top": {顶层参数: 整数}}。
只收顶层直接例化的那一层,外加 conv_shell 下面的 conv_top / conv_buf(权重缓存的实际深度在那两层算)。
参数值是 Verilator 展开后的常量(V3Param 之后),字符串参数(PREC = "INT8")按 ASCII 还原。只用标准库(在 WSL 里跑)。"""
import json
import sys


def const_val(v):
    """Verilator 常量的名字:32'sh20 / 16'h1 / 8'h6 → 整数;不是常量返回 None。"""
    if not v or v[0].get("type") != "CONST":
        return None
    s = v[0]["name"]
    if "'" not in s:
        try:
            return int(s)
        except ValueError:
            return None
    w, rest = s.split("'", 1)
    rest = rest.lstrip("s")
    base = {"h": 16, "d": 10, "b": 2, "o": 8}.get(rest[:1])
    if base is None:
        return None
    try:
        return int(rest[1:].replace("_", ""), base)
    except ValueError:
        return None


def params(m):
    out = {}
    for s in m.get("stmtsp", []):
        if s.get("type") == "VAR" and s.get("isParam"):
            v = const_val(s.get("valuep") or [])
            if v is not None:
                out[s["name"]] = v
    return out


def cells(node, acc):
    if isinstance(node, dict):
        if node.get("type") == "CELL":
            acc.append((node["name"], node.get("modp")))
        for k, v in node.items():
            if k != "modp":
                cells(v, acc)
    elif isinstance(node, list):
        for v in node:
            cells(v, acc)
    return acc


def main(path):
    j = json.load(open(path))
    mods = j["modulesp"]
    by_addr = {m["addr"]: m for m in mods}
    top = [m for m in mods if m.get("origName") == "aivado_acc_flat"][0]
    out = {"top": params(top), "cells": {}}
    for name, addr in cells(top.get("stmtsp", []), []):
        m = by_addr.get(addr)
        if m is None:
            continue
        ent = {"module": m.get("origName"), "params": params(m)}
        if m.get("origName") in ("conv_shell", "convdw_shell"):
            #   下面一层:conv_top / conv_buf(WT_DW、SINGLE_WT_BRAM_DEPTH、WT_BRAM_NUM 在那里定)
            sub = {}
            stack = [m]
            seen = set()
            while stack:
                mm = stack.pop()
                for _, a in cells(mm.get("stmtsp", []), []):
                    c = by_addr.get(a)
                    if c is None or a in seen:
                        continue
                    seen.add(a)
                    if c.get("origName") in ("conv_top", "conv_buf"):
                        sub.setdefault(c["origName"], []).append(params(c))
                    stack.append(c)
            ent["sub"] = sub
        out["cells"][name] = ent
    json.dump(out, sys.stdout, sort_keys=True)


if __name__ == "__main__":
    main(sys.argv[1])
