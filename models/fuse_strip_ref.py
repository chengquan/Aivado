#!/usr/bin/env python3
"""fuse_strip_ref.py -- 融合的【重叠条带】分解:先在离线把算术验对,再写进固件。

为什么单独写这个:不切重叠条带时,融合只能在「conv 单条带」时做,于是 L0→L1 和 L3→L4 两对被排除
(它们的上游 conv 装不下整幅输入)。要把它们也融合,就得反过来切 ——
**按 dw 的输出条带反推 conv 要产哪些输出行**,相邻条带重叠 k_dw − s_dw 行。

这段算术容易静默写错:条带边界的 Py/Hin 若写成整层的值,只有条带接缝那几行不对,
采样式 dump 根本看不见。所以这里先离线证三件事:

  1. 覆盖:所有条带的 dw 输出行拼起来 == [0, Hout) 且**不重不漏**;
  2. Py/Hin:每个条带的 (dw_py, dw_hin) 与「整层一次算」时每一行的窗口取到的
     输入行**完全一致** —— 逐行逐 tap 比对行号,越界的必须都判成 padding;
  3. 容量:每个条带要求 conv 缓冲的输入行数 <= rows_fit。

判据是**独立的**:不拿固件的实现去对固件,而是拿「整层一次算」的窗口行号当真值
(见 memory 的 independent-oracle-rule)。

用法: python models/fuse_strip_ref.py

还有一层交叉校验:固件里那段 C 是照本文件手抄的,抄错一个表达式在板上就是
「接缝那几行不对」的数值 bug。所以另有:
    models/fuse_strip_check.c   把固件那段循环原样搬到主机(只抄算术,不碰硬件)
    models/fuse_strip_diff.py   把 C 的表和本文件的表【逐字段】diff
跑法(WSL):
    gcc -O0 -o /tmp/sc models/fuse_strip_check.c && /tmp/sc > /tmp/c_tab.txt
    python models/fuse_strip_diff.py /tmp/c_tab.txt
结果:L3→L4(4 带)/ L0→L1(19 带)/ L6→L7(1 带)七个字段全相同。
"""

BUF = 131072          # convint8 激活缓冲 128KB
T = 32                # C8_TIN / C8_POUT


def pad(c, t=T):
    return (c + t - 1) // t * t


def whole_layer_windows(Hout_d, s_d, k_d, p_d, Hin_d):
    """整层一次算时,dw 每个输出行用到的输入行号(越界 -> None = padding)。这是真值。"""
    out = []
    for oy in range(Hout_d):
        rows = []
        for ky in range(k_d):
            r = oy * s_d + ky - p_d
            rows.append(r if 0 <= r < Hin_d else None)
        out.append(rows)
    return out


def strip_plan(l, d, rows_fit):
    """按 dw 输出条带切。返回 [(oy_dw, oh_dw, dw_py, dw_hin, conv_first, conv_rows, cin_rows)]。

    conv_first/conv_rows = 这一趟 conv 要产的输出行区间(= dw 的输入行区间,已按图像裁剪);
    cin_rows = conv 为了产这些行需要读的输入行数(用来卡缓冲容量)。
    """
    k_d, s_d, p_d, Hin_d, Hout_d = d['k'], d['s'], d['p'], d['hin'], d['hout']
    k_c, s_c = l['k'], l['s']
    # 一条带能产多少 dw 输出行:受 conv 缓冲限制
    #   conv 输出 oc 行需要 (oc-1)*s_c + k_c 行输入 <= rows_fit
    oc_max = (rows_fit - k_c) // s_c + 1
    if oc_max < k_d:
        return None                      # 连一个 dw 窗口都凑不出来
    oh_max = (oc_max - k_d) // s_d + 1
    plan = []
    oy = 0
    while oy < Hout_d:
        oh = min(oh_max, Hout_d - oy)
        first = oy * s_d - p_d                      # 本条带第一个窗口行(可能为负)
        ptr = max(first, 0)
        dw_py = -first if first < 0 else 0
        last = (oy + oh - 1) * s_d + k_d - 1 - p_d  # 最后一个窗口行
        end = min(last + 1, Hin_d)                  # 裁到图像内
        conv_rows = end - ptr
        dw_hin = conv_rows                          # 算子据此判定「往下哪些行是 padding」
        cin_rows = (conv_rows - 1) * s_c + k_c
        plan.append(dict(oy=oy, oh=oh, dw_py=dw_py, dw_hin=dw_hin,
                         conv_first=ptr, conv_rows=conv_rows, cin_rows=cin_rows))
        oy += oh
    return plan


def check(name, l, d):
    rows_fit = BUF // (l['hin'] * pad(l['cin']))
    plan = strip_plan(l, d, rows_fit)
    print("== %s ==  conv %dx%d s%d  hin=%d cin=%d -> rows_fit=%d | dw %dx%d s%d p%d %d->%d"
          % (name, l['k'], l['k'], l['s'], l['hin'], l['cin'], rows_fit,
             d['k'], d['k'], d['s'], d['p'], d['hin'], d['hout']))
    if plan is None:
        print("   缓冲连一个 dw 窗口都凑不出来 -> 这一对没法用重叠条带融合")
        return False
    truth = whole_layer_windows(d['hout'], d['s'], d['k'], d['p'], d['hin'])
    ok = True

    # (1) 覆盖:不重不漏
    covered = []
    for st in plan:
        covered += list(range(st['oy'], st['oy'] + st['oh']))
    if covered != list(range(d['hout'])):
        print("   ✗ 覆盖错:%d 行,期望 %d 行且不重不漏" % (len(covered), d['hout']))
        ok = False

    # (2) 每个条带每一行的窗口取到的输入行,必须与整层真值逐个相同
    bad = 0
    for st in plan:
        for j in range(st['oh']):
            oy = st['oy'] + j
            for ky in range(d['k']):
                # 条带内的局部行号:算子从 ptr 那一行当作「行 0」,再按 dw_py 在上面补零
                loc = j * d['s'] + ky - st['dw_py']
                got = (st['conv_first'] + loc) if (0 <= loc < st['dw_hin']) else None
                exp = truth[oy][ky]
                if got != exp:
                    if bad < 6:
                        print("   ✗ oy=%d ky=%d 条带行=%s 真值=%s" % (oy, ky, got, exp))
                    bad += 1
    if bad:
        print("   ✗ 窗口行号不一致 %d 处" % bad)
        ok = False

    # (3) 容量
    over = [st for st in plan if st['cin_rows'] > rows_fit]
    if over:
        print("   ✗ %d 个条带超出 conv 缓冲(最大 %d > %d 行)"
              % (len(over), max(s['cin_rows'] for s in over), rows_fit))
        ok = False

    # 代价:conv 多算的输出行
    total_conv_rows = sum(st['conv_rows'] for st in plan)
    extra = total_conv_rows - d['hin']
    print("   条带数=%d  每带 dw 输出行<=%d  conv 共产 %d 行(整层 %d 行) -> 多算 %d 行 = +%.1f%%"
          % (len(plan), max(st['oh'] for st in plan), total_conv_rows, d['hin'],
             extra, 100.0 * extra / d['hin']))
    print("   %s" % ("✓ 覆盖/Py-Hin/容量 三项全对" if ok else "✗ 有问题,别照这个写固件"))
    return ok


def table(name, l, d):
    """打印每条带的参数表 —— 和固件里那段循环的变量同名,板上对不上时可以逐条带定位。"""
    rows_fit = BUF // (l['hin'] * pad(l['cin']))
    plan = strip_plan(l, d, rows_fit)
    if plan is None:
        print('%s: 装不下' % name); return
    print('-- %s 每条带参数(变量名与固件同名) --' % name)
    print('  oyd  ohd  dpy  crows(=dw_Hin)  conv_first  ihf  cin_rows<=%d' % rows_fit)
    for st in plan:
        print('  %3d  %3d  %3d  %13d  %10d  %3d  %d'
              % (st['oy'], st['oh'], st['dw_py'], st['dw_hin'],
                 st['conv_first'], st['cin_rows'], st['cin_rows']))


if __name__ == '__main__':
    # 来自 acc_gen_mobilenetv2.c 的 L[] 表
    L0 = dict(cin=3,  cout=32, k=3, s=2, p=1, hin=224, hout=112)
    L1 = dict(cin=32, cout=32, k=3, s=1, p=1, hin=112, hout=112)
    L3 = dict(cin=16, cout=96, k=1, s=1, p=0, hin=112, hout=112)
    L4 = dict(cin=96, cout=96, k=3, s=2, p=1, hin=112, hout=56)
    r = []
    r.append(check('L3->L4', L3, L4))
    print()
    r.append(check('L0->L1 (stem)', L0, L1))
    print()
    # 顺带:已经在融合的那 15 对,用同一套分解应当退化成「单条带」
    L6 = dict(cin=24, cout=144, k=1, s=1, p=0, hin=56, hout=56)
    L7 = dict(cin=144, cout=144, k=3, s=1, p=1, hin=56, hout=56)
    r.append(check('L6->L7 (本来就单条带,应退化成 1 带)', L6, L7))
    print()
    print()
    table('L3->L4', L3, L4)
    print()
    table('L0->L1', L0, L1)
    print()
    print("全部通过" if all(r) else "有失败项")
