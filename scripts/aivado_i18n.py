# -*- coding: utf-8 -*-
"""aivado_i18n.py —— 命令行工具的中英文输出切换。默认中文。

    AIVADO_LANG=en python aivado.py dse models/nets/resnet20.json    # 环境变量
    python aivado.py --lang en dse models/nets/resnet20.json         # 或者 aivado.py 的全局选项(它会设上面那个环境变量,子进程跟着走)

用法:在用户看得见的地方写 T("中文", "English"),两种文字挨在一起;f-string 在调用处求值,T 只挑一个。
AIVADO_LANG 以 en 开头(不分大小写)就是英文,其余一律中文。语言在 import 时定一次。

GUI 有自己的一套(gui/i18n.py,单参数 T(),查表,默认英语),和这里无关;
scripts/check_gui_i18n.py 只把单参数的 T() 当成 GUI 的查表调用。
"""
import os


def _lang():
    """AIVADO_LANG 说了算;没设时看仓库根的 .aivado_lang(一行,可选;公开发行版里写的是 en),再没有就是中文。"""
    v = os.environ.get("AIVADO_LANG", "").strip().lower()
    if not v:
        try:
            with open(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), ".aivado_lang"),
                      encoding="utf-8") as fh:
                v = fh.read().strip().lower()
        except OSError:
            v = ""
    return "en" if v.startswith("en") else "zh"


LANG = _lang()


def T(zh, en):
    """按当前语言二选一。"""
    return en if LANG == "en" else zh
