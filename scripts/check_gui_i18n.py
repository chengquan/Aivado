#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_gui_i18n.py —— 守卫:GUI 里【用户看得见的】中文,两条都要满足。

    python scripts/check_gui_i18n.py          # 不满足就非零退出
    python scripts/check_gui_i18n.py --list   # 把合格的也列出来

两条判据:
  ① 用户可见的位置不许直接写中文 —— 必须包一层 `T()`,否则 EN 模式下永远是中文;
  ② 包了 `T()` 的中文必须在 `gui/i18n.py` 的英文表里有映射 —— `T()` 查不到就**回落原文**,
     于是 EN 模式下照样显示中文,而且**不报错**。
  ③ 顺带:中英两边的 `%` 占位符个数必须一致 —— 不一致会在 EN 模式下抛 TypeError,
     而中文模式一切正常,所以开发机上测不出来。

为什么有这个:`gui/i18n.py` 的约定是「漏翻则英语模式回落显示中文(不崩,提醒补翻)」,
  本脚本就是那个"提醒"。默认语言是**英语**,而开发者都看得懂中文,漏翻在开发机上不显眼。

判据怎么取:用 AST,不用正则 —— T() 的参数经常是跨行隐式拼接,正则抓不全。
  "用户可见"的判定 = 中文字面量出现在 UI_CALLS 这些调用的参数里。

负对照:把任意一条映射从 i18n 删掉 → 判据②报它;
  把任意一处 T() 去掉 → 判据①报它。
"""
import argparse
import ast
import io
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GUI = os.path.join(ROOT, "gui")

#   构件/调用:它们的字符串参数会直接出现在界面上
UI_CALLS = {
    "QLabel", "QPushButton", "QCheckBox", "QGroupBox", "QAction", "QToolButton",
    "QRadioButton", "QLineEdit", "QTextEdit", "QPlainTextEdit",
    "setText", "setToolTip", "setWindowTitle", "setPlaceholderText", "setStatusTip",
    "addAction", "addItem", "addTab", "setTitle", "showMessage",
    "information", "warning", "critical", "question", "about",
    "_tile", "_grp", "_sec", "_bar", "_chips",
}

#   故意保留中文的,写清理由 —— 空着会让这个守卫慢慢变成摆设
ALLOW = {
    "中文": "语言选择器的条目:每种语言用它自己的名字写,翻译它反而是错的",
}

CJK = re.compile(r"[一-鿿]")
PCT = re.compile(r"%(?:\(\w+\))?[-+ #0]*\d*(?:\.\d+)?[sdfxXeEgG]")


def call_name(node):
    f = node.func
    if isinstance(f, ast.Name):
        return f.id
    if isinstance(f, ast.Attribute):
        return f.attr
    return None


def scan(path):
    """返回 (没包 T() 的, 包了 T() 但没映射的) —— 都带行号。"""
    src = io.open(path, encoding="utf-8").read()
    tree = ast.parse(src)

    #   已经在 T() 里的,连同 f-string 内部的节点(那些不能单独包)
    inside_t, in_fstring = set(), set()
    for n in ast.walk(tree):
        if isinstance(n, ast.Call) and call_name(n) == "T":
            for arg in n.args:
                for sub in ast.walk(arg):
                    inside_t.add(id(sub))
        if isinstance(n, ast.JoinedStr):
            for sub in ast.walk(n):
                in_fstring.add(id(sub))

    unwrapped, untranslated = [], []
    for n in ast.walk(tree):
        if not isinstance(n, ast.Call):
            continue
        nm = call_name(n)
        #   只认**单参数**的 T():那才是 gui/i18n.py 的查表。两参数的 T(中文, English) 是
        #     scripts/aivado_i18n.py 的(gui/export_project.py 的导出日志在用),英文就写在调用处,不查表。
        if nm == "T" and len(n.args) == 1:
            a = n.args[0]
            if isinstance(a, ast.Constant) and isinstance(a.value, str) and CJK.search(a.value):
                untranslated.append((n.lineno, a.value))
        elif nm in UI_CALLS:
            for arg in n.args:
                for sub in ast.walk(arg):
                    if id(sub) in inside_t:
                        continue
                    if isinstance(sub, ast.Constant) and isinstance(sub.value, str) \
                            and CJK.search(sub.value) and id(sub) not in in_fstring:
                        unwrapped.append((n.lineno, nm, sub.value))
                    elif isinstance(sub, ast.JoinedStr):
                        txt = "".join(v.value for v in sub.values
                                      if isinstance(v, ast.Constant))
                        if CJK.search(txt):
                            unwrapped.append((sub.lineno, nm, "f-string: " + txt))
    return unwrapped, untranslated


def main():
    try:                                               # 输出编码要先设:--help 在 parse_args 里就打印,晚了在 cp1252 的管道上会报 UnicodeEncodeError
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    ap = argparse.ArgumentParser(description="GUI 中文必须可翻译(守卫)")
    ap.add_argument("--list", action="store_true", help="把合格的也列出来")
    a = ap.parse_args()
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

    sys.path.insert(0, GUI)
    try:
        import i18n
    except Exception as e:
        print("★import gui/i18n.py 失败:%s: %s" % (type(e).__name__, e))
        return 1
    EN = i18n._EN
    if len(EN) < 50:
        print("★gui/i18n.py 的英文表只有 %d 条 —— 太少,这个守卫多半在空转,先查这里。" % len(EN))
        return 1

    files = sorted(f for f in os.listdir(GUI) if f.endswith(".py") and f != "i18n.py")
    bad = 0
    n_ok = 0
    for fn in files:
        unwrapped, translated = scan(os.path.join(GUI, fn))
        for ln, nm, s in unwrapped:
            if s in ALLOW:
                continue
            bad += 1
            print("  ★没包 T()  %s:%d  [%s]  %s" % (fn, ln, nm, s.replace("\n", "\\n")[:70]))
        for ln, s in translated:
            if s in ALLOW:
                continue
            if s not in EN:
                bad += 1
                print("  ★没英文    %s:%d  %s" % (fn, ln, s.replace("\n", "\\n")[:70]))
                continue
            cz, en = len(PCT.findall(s)), len(PCT.findall(EN[s]))
            if cz != en:
                bad += 1
                print("  ★占位符不等 %s:%d  中文 %d 个 / 英文 %d 个 —— EN 模式会抛 TypeError"
                      % (fn, ln, cz, en))
                print("      zh: %s" % s.replace("\n", "\\n")[:72])
                print("      en: %s" % EN[s].replace("\n", "\\n")[:72])
                continue
            n_ok += 1
            if a.list:
                print("  OK  %s:%d  %s" % (fn, ln, s.replace("\n", "\\n")[:60]))

    print("\nGUI 可翻译性:扫了 %d 个文件,%d 条中文 UI 文字全部可翻译;"
          "另有 %d 条登记为「故意保留中文」" % (len(files), n_ok, len(ALLOW)))
    if bad:
        print("共 %d 处不合格。" % bad)
        print("  · 没包 T() → EN 模式下永远显示中文;")
        print("  · 没英文   → T() 查不到会**回落原文**,照样显示中文而且不报错。")
        print("FAIL")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
