"""用合成 trace 测 fusecmp.sh 自己:正样本必须 PASS,三种坏样本必须 FAIL。
判据脚本有 bug 的话,一次上板就白跑了(而一颗 bit 要综合几小时)。"""
import io, os, re, subprocess, sys

#   Windows 控制台默认代码页(cp1252/936)装不下中文 -> print 直接抛
#     UnicodeEncodeError。本脚本在文档里是**按命令敲**的,所以它自己负责。
for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

M = os.path.dirname(os.path.abspath(__file__)).replace(os.sep, '/')
OUTD = M + '/out'
os.makedirs(OUTD, exist_ok=True)
NL = '\n'
ref = {}
for line in io.open(M + '/py_sum52.txt', encoding='utf-8'):
    m = re.match(r'^L(\d+) sum=(0x[0-9a-f]+)', line.strip())
    if m:
        ref[int(m.group(1))] = m.group(2)

# 哪些是被融合掉的 pointwise 层(它们打 sum=FUSED):15 对里 conv 的那一侧
FUSED_CONV = [6, 9, 12, 15, 18, 21, 24, 27, 30, 33, 36, 39, 42, 45, 48]


def make_trace(corrupt=None, drop=None, extra_fused=False):
    out = []
    for i in range(52):
        if i in FUSED_CONV:
            out.append('L%d  32->32 k1 s1 h7->7 b0>1 sp32 ok sum=FUSED' % i)
            continue
        s = ref[i]
        if corrupt == i:
            s = '0xdeadbeef'
        tag = 'dw ' if (i - 1) in FUSED_CONV else ' '
        pre = '[fused-into-prev] ' if (i - 1) in FUSED_CONV else ''
        out.append('L%d%s%s 32->32 k3 s1 h7->7 b0>1 sp32 ok sum=%s' % (i, tag, pre, s))
    if extra_fused:
        out[0] = out[0].replace('sum=' + ref[0], 'sum=FUSED')
    if drop is not None:
        out.pop(drop)
    return NL.join(out) + NL


def run(tag, content, exp_fused=15):
    io.open('%s/trace_%s.layers' % (OUTD, tag), 'w',
            encoding='utf-8', newline=NL).write(content)
    r = subprocess.run(['bash', M + '/fusecmp.sh', 'x.bin', tag],
                       capture_output=True, text=True, encoding='utf-8', errors='replace',
                       env={'PATH': '/usr/bin:/bin', 'DRYPARSE': '1',
                            'EXP_FUSED': str(exp_fused), 'SYSTEMROOT': 'C:/Windows'})
    return r.returncode, (r.stdout + r.stderr)


cases = [
    ('good',        make_trace(),                 15, 0, 'PASS'),
    ('badsum',      make_trace(corrupt=7),        15, 1, '不一致'),
    ('shortlayers', make_trace(drop=51),          15, 1, '不是 52'),
    ('wrongfused',  make_trace(extra_fused=True), 15, 1, 'FUSED 层数'),
]
allok = True
for tag, content, ef, want_rc, want_txt in cases:
    rc, out = run(tag, content, ef)
    ok = (rc == want_rc) and (want_txt in out)
    allok &= ok
    first = [l for l in out.strip().split(NL) if l.strip()]
    print('%-12s rc=%d(期望 %d) %s | %s' % (tag, rc, want_rc, 'OK ' if ok else '✗失败',
                                            first[-1][:78] if first else '(无输出)'))
print()
print('判据脚本自检:' + ('全部符合预期' if allok else '★有不符合的,先修脚本再上板'))
sys.exit(0 if allok else 1)
