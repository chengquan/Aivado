#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""aivado_io.py —— 各子命令共用的「读用户给的文件 / 建用户给的输出位置」入口。

为什么要有它:各个子命令各自 `json.load(open(path))`、各自 `os.makedirs(dest)` 时,文件是空的、JSON 写坏了、
带 BOM、存成了 UTF-16、路径是目录、盘不存在、目录不可写 …… 每个入口漏掉的情形不一样,用户看到的是 Python 异常栈。
这里把这些情形收到一处,每种一两句话说清「哪里不对、怎么改」,不抛异常栈。

接口(都只用标准库;在 scripts/ 下,models/ 里的脚本把 scripts/ 加进 sys.path 再 import):

    utf8_stdio()                          把 stdout / stderr 设成 UTF-8(输出被管道 / 重定向时 Windows 默认是 cp1252)
    read_json(path, what, expect=dict)    读一个 JSON 文件,返回对象;出错抛 UserError(消息已按当前语言写好)
    load_json_or_exit(path, what, ...)    同上,出错时把消息印到 stderr 并 sys.exit(code)(默认 1)
    ensure_out_dir(path, what)            输出目录:不存在就建,确认可写;返回绝对路径;出错抛 UserError
    ensure_out_file(path, what)           输出文件:父目录不存在就建,确认 path 不是目录、父目录可写;返回绝对路径
    resolve_named(arg, subdir)            「路径或裸名」:arg 是存在的路径就用它,否则到 models/<subdir>/ 里找 arg / arg.json;
                                          返回 (路径或 None, 找过的位置列表)
    net_names() / manifest_names()        models/nets、models/deploy 里现成的名字(不带 .json)
    die(msg, code=1)                      印到 stderr 并退出
    UserError                             message 属性是给用户看的话;code 属性是建议的退出码

约定:消息第一行说哪个文件 / 目录怎么了,第二行(缩进两格)说怎么改;退出码 1 = 输入的内容不对,2 = 用法不对。
"""
import io
import json
import os
import sys


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
try:
    from aivado_i18n import T
except ImportError:                                   # 被 models/ 下的脚本以别的方式加载时
    sys.path.insert(0, os.path.join(ROOT, "scripts"))
    from aivado_i18n import T


class UserError(Exception):
    """用户给的东西不对(不是程序的错)。str(e) 就是给用户看的话。"""

    def __init__(self, message, code=1):
        Exception.__init__(self, message)
        self.message = message
        self.code = code


def utf8_stdio():
    for s in (sys.stdout, sys.stderr):
        try:
            s.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):          # 被换成了非 TextIO 的对象
            pass


def die(msg, code=1):
    sys.stderr.write(msg.rstrip("\n") + "\n")
    sys.exit(code)


def usage_if_help(doc, path=None, argv=None):
    """命令行里有 -h / --help 就印用法然后退出 0,不开跑。
    给没用 argparse 的脚本用:它们一启动就干活(有的要跑几分钟的 Lean 构建),--help 不应该触发。
    用法文字取脚本的文档串 doc;没有文档串时取文件 path 开头的注释块。"""
    argv = sys.argv[1:] if argv is None else argv
    if "-h" not in argv and "--help" not in argv:
        return
    utf8_stdio()
    text = (doc or "").strip()
    if not text and path:
        lines = []
        with io.open(path, encoding="utf-8", errors="replace") as f:
            for ln in f:
                if ln.startswith("#!") or ln.startswith("# -*-"):
                    continue
                if not ln.startswith("#"):
                    break
                lines.append(ln[2:].rstrip("\n") if ln.startswith("# ") else ln[1:].rstrip("\n"))
        text = "\n".join(lines).strip()
    print(text or "(no usage text in this script)")
    sys.exit(0)


def _kind(v):
    return {dict: T("对象 { … }", "an object { ... }"), list: T("数组 [ … ]", "an array [ ... ]"), str: T("字符串", "a string"),
            int: T("数字", "a number"), float: T("数字", "a number"), bool: T("布尔值", "a boolean"),
            type(None): "null"}.get(type(v), type(v).__name__)


def msys_path_hint(path):
    """Windows 的 Python 里写了 Git Bash / WSL 风格的路径(/c/Users/…、/mnt/c/…):它不指向 C 盘,而是指向「当前盘根下的 c 目录」。
    是这种写法就返回该怎么写的一句话,否则返回空串。(Git Bash 只替裸参数转换路径,引号里的 —— 比如 shell -x "…" —— 不转。)"""
    if os.name != "nt" or not isinstance(path, str):
        return ""
    p = path.replace("\\", "/")
    parts = p.split("/")
    if p.startswith("/mnt/") and len(parts) > 2 and len(parts[2]) == 1 and parts[2].isalpha():
        win = "%s:/%s" % (parts[2].upper(), "/".join(parts[3:]))
    elif p.startswith("/") and len(parts) > 1 and len(parts[1]) == 1 and parts[1].isalpha():
        win = "%s:/%s" % (parts[1].upper(), "/".join(parts[2:]))
    else:
        return ""
    return T("\n  %r 是 Git Bash / WSL 的写法,Windows 的 Python 不认(会被当成当前盘根目录下的子目录);这里要写成 %s",
             "\n  %r is a Git Bash / WSL style path that the Windows Python does not understand (it is taken as a subdirectory "
             "of the current drive's root); write it as %s") % (path, win)


def read_json(path, what=None, expect=dict):
    """读 JSON。what = 这是什么文件(「层表」「部署清单」…),只用在消息里。expect = 顶层应当是什么类型(None = 不查)。"""
    what = what or T("JSON 文件", "JSON file")
    if not isinstance(path, str) or not path:
        raise UserError(T("%s:没有给路径", "%s: no path given") % what, 2)
    if not os.path.exists(path):
        raise UserError(T("找不到%s:%r(按当前目录 %s 解析)", "%s not found: %r (resolved against the current directory %s)")
                        % (what, path, os.getcwd()) + msys_path_hint(path))
    if os.path.isdir(path):
        inside = sorted(f for f in os.listdir(path) if f.endswith(".json"))[:12]
        raise UserError(T("%s要的是一个 JSON 文件,%r 是目录\n  里面的 .json:%s",
                          "%s must be a JSON file, %r is a directory\n  .json files inside: %s")
                        % (what, path, ", ".join(inside) or T("(没有)", "(none)")))
    try:
        raw = io.open(path, "rb").read()
    except OSError as e:
        raise UserError(T("读不了%s %r:%s", "cannot read %s %r: %s") % (what, path, e.strerror or e))
    if not raw.strip():
        raise UserError(T("%s %r 是空文件(%d 字节)\n  它应当是一个 JSON 文件;样子可以照同类的现成文件写",
                          "%s %r is an empty file (%d bytes)\n  it must be a JSON file; copy the shape of an existing one of the same kind")
                        % (what, path, len(raw)))
    if raw[:2] in (b"\xff\xfe", b"\xfe\xff") or (len(raw) > 3 and raw[1:2] == b"\x00" and raw[3:4] == b"\x00"):
        raise UserError(T("%s %r 是 UTF-16 编码的,这里只认 UTF-8\n  在编辑器里「另存为 → 编码 UTF-8」;PowerShell 5.1 里用 "
                          "Out-File -Encoding utf8(`>` 重定向出来的就是 UTF-16)",
                          "%s %r is UTF-16 encoded; only UTF-8 is accepted\n  re-save it as UTF-8 in your editor; in PowerShell 5.1 use "
                          "Out-File -Encoding utf8 (a `>` redirect produces UTF-16)") % (what, path))
    try:
        text = raw.decode("utf-8-sig")                # -sig:记事本 / PowerShell 存的 UTF-8 带 BOM,照样认
    except UnicodeDecodeError as e:
        raise UserError(T("%s %r 不是 UTF-8 编码(第 %d 个字节起解不出来)\n  在编辑器里「另存为 → 编码 UTF-8」再试",
                          "%s %r is not UTF-8 encoded (cannot decode from byte %d)\n  re-save it as UTF-8 in your editor and retry")
                        % (what, path, e.start))
    try:
        obj = json.loads(text)
    except ValueError as e:                           # JSONDecodeError 是 ValueError 的子类
        where = ""
        if hasattr(e, "lineno"):
            lines = text.splitlines()
            src = lines[e.lineno - 1] if 0 < e.lineno <= len(lines) else ""
            lo = max(0, e.colno - 31)
            where = T("\n  第 %d 行第 %d 列附近:%s", "\n  near line %d column %d: %s") % (e.lineno, e.colno, src[lo:e.colno + 30].strip())
        raise UserError(T("%s %r 不是合法的 JSON:%s%s\n  (常见原因:少了逗号或引号、最后一项后面多了逗号、用了单引号)",
                          "%s %r is not valid JSON: %s%s\n  (usual causes: a missing comma or quote, a trailing comma, single quotes)")
                        % (what, path, getattr(e, "msg", e), where))
    if expect is not None and not isinstance(obj, expect):
        raise UserError(T("%s %r 的最外层应当是%s,现在是%s", "the top level of %s %r must be %s, got %s")
                        % (what, path, _kind(expect()), _kind(obj)))
    return obj


def load_json_or_exit(path, what=None, expect=dict, code=None, prefix=""):
    try:
        return read_json(path, what, expect)
    except UserError as e:
        die(prefix + e.message, code if code is not None else e.code)


def _first_existing(p):
    """p 往上数第一个存在的祖先目录;一个都没有(盘不存在)返回 None。"""
    cur = os.path.abspath(p)
    while True:
        if os.path.exists(cur):
            return cur
        up = os.path.dirname(cur)
        if up == cur:
            return None
        cur = up


def _writable(d):
    #   不用 tempfile.mkstemp:Windows 上目录不可写时它把 PermissionError 当成「重名」,要重试一万次才放弃(会卡几分钟)。
    tmp = os.path.join(d, ".aivado_w_%d_%d" % (os.getpid(), int.from_bytes(os.urandom(4), "little")))
    try:
        fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
    except OSError:
        return False
    os.close(fd)
    try:
        os.remove(tmp)
    except OSError:
        pass
    return True


def ensure_out_dir(path, what=None, create=True):
    """输出目录。返回绝对路径。create=False 时只检查能不能建(不真的建)。"""
    what = what or T("输出目录", "output directory")
    if not isinstance(path, str) or not path.strip():
        raise UserError(T("%s:没有给路径", "%s: no path given") % what, 2)
    hint = msys_path_hint(path)
    if hint:
        #   输出位置写成 /c/Users/… 时一律不收:照字面去建会在当前盘的根下造出一个 \c\Users\… 目录树。
        #   真要用根目录下的单字母目录,带上盘符写(C:/c/…)。
        raise UserError(T("%s %r 不能这么写:", "%s %r cannot be written like this:") % (what, path) + hint)
    ap = os.path.abspath(path)
    if os.path.exists(ap) and not os.path.isdir(ap):
        raise UserError(T("%s %r 已经存在,而且是个文件;这里要一个目录(不存在会新建)",
                          "%s %r exists and is a file; a directory is needed here (created if missing)") % (what, path))
    base = _first_existing(ap)
    if base is None:
        drv = os.path.splitdrive(ap)[0] or ap
        raise UserError(T("%s %r 建不了:盘 %s 不存在(或没有挂上)\n  换一个存在的位置", "cannot create %s %r: drive %s does not exist "
                          "(or is not mounted)\n  pick a location that exists") % (what, path, drv))
    if not os.path.isdir(base):
        raise UserError(T("%s %r 建不了:路径中的 %r 是个文件,不是目录", "cannot create %s %r: %r on the way is a file, not a directory")
                        % (what, path, base))
    if not _writable(base):
        raise UserError(T("%s %r 建不了:%r 不可写(没有权限)\n  换一个自己有写权限的位置,比如用户目录下",
                          "cannot create %s %r: %r is not writable (no permission)\n  pick a location you can write to, e.g. under "
                          "your home directory") % (what, path, base))
    if create and not os.path.isdir(ap):
        try:
            os.makedirs(ap, exist_ok=True)
        except OSError as e:
            raise UserError(T("%s %r 建不了:%s", "cannot create %s %r: %s") % (what, path, e.strerror or e))
    return ap


def ensure_out_file(path, what=None):
    """输出文件。父目录不存在就建;path 自己不能是目录。返回绝对路径。"""
    what = what or T("输出文件", "output file")
    if not isinstance(path, str) or not path.strip():
        raise UserError(T("%s:没有给路径", "%s: no path given") % what, 2)
    hint = msys_path_hint(path)
    if hint:
        raise UserError(T("%s %r 不能这么写:", "%s %r cannot be written like this:") % (what, path) + hint)
    ap = os.path.abspath(path)
    if os.path.isdir(ap):
        raise UserError(T("%s %r 是一个已经存在的目录;这里要一个文件名,比如 %s",
                          "%s %r is an existing directory; a file name is needed here, e.g. %s")
                        % (what, path, os.path.join(path, "out.json")))
    ensure_out_dir(os.path.dirname(ap), T("%s所在的目录", "the directory of the %s") % what)
    return ap


def _names(subdir):
    d = os.path.join(ROOT, "models", subdir)
    return sorted(f[:-5] for f in os.listdir(d) if f.endswith(".json")) if os.path.isdir(d) else []


def net_names():
    return _names("nets")


def manifest_names():
    return _names("deploy")


def resolve_named(arg, subdir="nets"):
    """「路径或裸名」。返回 (路径或 None, 找过的位置)。存在的路径优先;否则 models/<subdir>/<arg>[.json]。"""
    tried = [arg]
    if arg and os.path.exists(arg):
        return arg, tried
    if arg and not (os.path.isabs(arg) or os.sep in arg or "/" in arg or "\\" in arg):
        for cand in (arg, arg + ".json"):
            p = os.path.join(ROOT, "models", subdir, cand)
            tried.append(os.path.join("models", subdir, cand).replace("\\", "/"))
            if os.path.isfile(p):
                return p, tried
    return None, tried
