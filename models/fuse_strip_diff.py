"""C(照固件手抄)vs Python(离线判据)的条带表逐字段比对。
不一致就说明抄错了表达式 —— 那在板上是「接缝那几行不对」的数值 bug。"""
import io, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))   # 与 fuse_strip_ref.py 同目录
from fuse_strip_ref import strip_plan, pad, BUF

#   Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

CASES = {
    'L3->L4': (dict(cin=16, cout=96, k=1, s=1, p=0, hin=112, hout=112),
               dict(cin=96, cout=96, k=3, s=2, p=1, hin=112, hout=56)),
    'L0->L1': (dict(cin=3, cout=32, k=3, s=2, p=1, hin=224, hout=112),
               dict(cin=32, cout=32, k=3, s=1, p=1, hin=112, hout=112)),
    'L6->L7': (dict(cin=24, cout=144, k=1, s=1, p=0, hin=56, hout=56),
               dict(cin=144, cout=144, k=3, s=1, p=1, hin=56, hout=56)),
}

out = io.open(sys.argv[1], encoding='utf-8').read()   # C 端输出已存成文本(C 跑在 WSL 里)
c_tab, cur = {}, None
for line in out.strip().split('\n'):
    line = line.strip()
    if line.startswith('#'):
        cur = line.split()[1]
        c_tab[cur] = []
    elif line and cur:
        c_tab[cur].append(tuple(int(x) for x in line.split()))

bad = 0
for name, (l, d) in CASES.items():
    rows_fit = BUF // (l['hin'] * pad(l['cin']))
    py = strip_plan(l, d, rows_fit)
    IBRD = 1
    py_rows = []
    for st in py:
        iyf = st['conv_first'] * l['s'] + (0 if (l['p'] or not IBRD) else 1)
        py_rows.append((st['oy'], st['oh'], st['dw_py'], st['dw_hin'],
                        st['conv_first'], st['cin_rows'], iyf))
    cr = c_tab.get(name, [])
    if py_rows == cr:
        print('%-8s %2d 条带  C 与 Python 逐字段相同 ✓' % (name, len(cr)))
    else:
        bad += 1
        print('%-8s ✗ 不一致  C=%d 条带 / Python=%d 条带' % (name, len(cr), len(py_rows)))
        for k, (a, b) in enumerate(zip(cr, py_rows)):
            if a != b:
                print('    条带 %d: C=%s  Python=%s' % (k, a, b))
                break
print()
print('C↔Python 交叉校验:' + ('一致' if not bad else '★有不一致,先修抄错的表达式'))
sys.exit(1 if bad else 0)
