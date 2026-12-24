#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""cex_search.py —— Lean 证不出来的性质,拿 RTL 找反例。

    python3 formal/cosim/cex_search.py <目标> [--tree 目录 | --tar 文件] --out 私有目录 [选项]

为什么要它:证不出来不等于性质是假的 —— 可能是前提没写全、可能是证明没找到、也可能 RTL 真有错。
这个工具把性质的「可执行形式」从 Lean 模型里拿出来(i8ref 的向量生成器 + mvm-case 打出来的起跑检查前提),
在前提的边界上造定向向量、在定义域里造随机向量,逐个用现有的 cosim 台和监视器跑 RTL;
有一个不过就按参数逐个缩小(列表参数用 ddmin,整数参数先试最小值、再二分到「刚好还错」的那个值),
缩到每个参数再小一点就不错为止(1-minimal)。预算用完还没找到,就报「没找到反例 —— 要人工分析」,带覆盖统计。
算法、三个已知错误的 RTL 上的结果、用时:docs/反例搜索.md;formal/README.md §11。

目标(--tree / --tar 选被测的 RTL 树):
    gemm-wtbuf  GEMM 一批的 B 装进 WT BUF。参数 mode(1 = aw / F2W,2 = abt / TRP)、k、n、m、dmode(数据花样)。
                前提(Lean,i8ref mvm-case 每个 op 打一行 wt_fit):⌈n/16⌉ × (k 取整到 16) ≤ 512 行
                (GemmSched.wt_addr_lt_depth 的 N·K·T ≤ D)。成立 → 输出逐个等于 Mvm.lean 的 mvmOut;
                不成立 → 起跑检查拒绝、输出区一个字不写(+refuse=1)。
    zero-dims   维度为 0 进到 common_dma_nest(DmaNest.rtl_radix_zero:n − 1 绕成 2^CW − 1)。参数:算子族、
                写成 0 的受检维度寄存器的集合、取该族 Lean 集合 0 的哪几个 op。每个这样的 op 都必须被拒绝、不写。
    dw-stride   深度可分卷积输入的行步长。参数 NG、Hin、Win、S(步长)、P(padding)、pad(每行输入后面空的字节,
                一拍 32 字节的整数倍)、in_off / out_off(基址在 4 KB 页里的位置)。前提(dw 起跑检查):Win ≤ 128、
                步长按拍对齐;成立 → 输出逐字节等于 Depthwise.lean 的 dwOut。
选项:
    --tree 目录  被测的树的根(要有 src/、formal/cosim/、tb/);缺省 = 本仓库。
    --tar 文件   `git archive <提交> src formal/cosim tb scripts/gen_csr.py scripts/csr models/gen_addr_map.py gui/ops_builtin.json`
                 打的包(后四个是 csr_legacy.py 要的),每次解到 OUT/tree —— 修复之前的 RTL 用这个。
                 用的是那棵树自己的台、监视器、csr_legacy.py;向量永远出自本仓库的 Lean 模型
                 (OUT/tree/formal/.lake/build/bin/i8ref 链到本仓库的 i8ref)。
    --out 目录   私有输出目录(不要和别的会话共用:共用的仿真程序会是别人编的)。
    --budget N   最多跑多少个用例(定向 + 随机,缩小时的仿真不算;缺省 60);--time 秒 也能停。
    --max-cex K  缩出 K 个不同的最小反例就停(缺省 3)。
    --seed S     随机种子(缺省 1)。
    --replay 文件 不搜索:把另一次运行的 report.json 里的最小反例在这棵树上各跑一次(修了以后看它们过没过)。
    --maxpolls N gemm-wtbuf / zero-dims 每个 op 最多查多少次 STATUS(缺省 20000;前提成立的 op 实测远小于它,见 docs/反例搜索.md)。
输出:每个用例一行、缩小的过程、汇总;OUT/report.json;每个最小反例的向量和仿真日志在 OUT/cex_<i>/。
退出码:0 = 搜完了(找没找到都是 0);1 = 准备失败(编不过、对照用例不过)。
"""
import argparse, json, os, random, re, shutil, subprocess, sys, tarfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, '..', '..'))
I8REF = os.path.join(REPO, 'formal', '.lake', 'build', 'bin', 'i8ref')


def sh(cmd, env=None, cwd=None, timeout=1800):
    """跑一条命令,返回 (退出码, stdout + stderr);超时退出码记 -9。"""
    try:
        p = subprocess.run(cmd, env=env, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           timeout=timeout, text=True, errors='replace')
        return p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        return -9, e.stdout if isinstance(e.stdout, str) else ''


class Ctx:
    """被测的树、输出目录、编好的仿真程序。"""

    def __init__(self, a):
        self.out = os.path.abspath(a.out)
        self.sim = os.path.join(self.out, 'sim')
        self.case_dir = os.path.join(self.out, 'case')       # 当前用例的向量(每个用例覆盖一次;最小反例另存)
        for d in (self.out, self.sim, self.case_dir):
            os.makedirs(d, exist_ok=True)
        if a.tar:
            self.tree = os.path.join(self.out, 'tree')
            os.makedirs(self.tree, exist_ok=True)
            with tarfile.open(a.tar) as t:                    # 每次都解(几 MB):重打的包要把旧文件盖掉
                t.extractall(self.tree)
            # 打包的树里没有 Lean 工程:它的 run_*.sh 到这个位置找 i8ref,链到本仓库的
            bindir = os.path.join(self.tree, 'formal', '.lake', 'build', 'bin')
            os.makedirs(bindir, exist_ok=True)
            link = os.path.join(bindir, 'i8ref')
            if not os.path.lexists(link):
                os.symlink(I8REF, link)
            self.archived = True
        else:
            self.tree = os.path.abspath(a.tree or REPO)
            self.archived = False

    def env(self):
        e = dict(os.environ)
        e['OUT'] = self.sim
        if self.archived:
            # 打包的树的 run_*.sh 会在没有 lakefile 的 formal/ 里跑 `lake build i8ref`:
            #   换一个空的 HOME(不 source ~/.elan/env),PATH 前面放一个什么都不做的 lake(i8ref 已经链好)
            home = os.path.join(self.out, 'home'); shim = os.path.join(self.out, 'shim')
            os.makedirs(home, exist_ok=True); os.makedirs(shim, exist_ok=True)
            lk = os.path.join(shim, 'lake')
            if not os.path.exists(lk):
                with open(lk, 'w') as f:
                    f.write('#!/bin/sh\nexit 0\n')
                os.chmod(lk, 0o755)
            e['HOME'] = home
            e['PATH'] = shim + ':' + e.get('PATH', '')
        return e

    def b4(self, family, src, dst):
        """Lean 向量用 B4 之前的寄存器号:用被测树自己的 csr_legacy.py 翻成那棵树的窗口 + 偏移。"""
        rc, o = sh(['python3', os.path.join(self.tree, 'formal', 'cosim', 'csr_legacy.py'), family, src, dst])
        if rc != 0:
            raise RuntimeError('csr_legacy.py 失败:' + o[-400:])
        return dst

    def build_mvm(self):
        """tb_mvm_lean + 这棵树的整个加速器(矩阵组、逐元素组的算子都用它跑)。用那棵树的 run_mvm.sh COMPILE_ONLY=1 编。"""
        b = os.path.join(self.sim, 'vl_mvm_cex', 'mvm')
        if os.path.exists(b):
            return b
        e = self.env(); e['COMPILE_ONLY'] = '1'; e['TAG'] = '_cex'
        t0 = time.time()
        rc, o = sh(['bash', os.path.join(self.tree, 'formal', 'cosim', 'run_mvm.sh')], env=e, timeout=7200)
        if rc != 0 or not os.path.exists(b):
            raise RuntimeError('mvm 仿真程序没编出来:\n' + o[-1500:])
        print('built %s in %.0f s' % (b, time.time() - t0), flush=True)
        return b

    def build_dw(self):
        """tb_pool_lean + dw_shell(T = 32,CNN bit 的档)。用那棵树的 run_dw.sh 0 编,顺便跑 Lean 集合 0 当对照;
        源码指纹没变时 run_dw.sh 不重编。"""
        b = os.path.join(self.sim, 'vl_dw_t32', 'dw')
        t0 = time.time()
        rc, o = sh(['bash', os.path.join(self.tree, 'formal', 'cosim', 'run_dw.sh'), '0'], env=self.env(), timeout=7200)
        if not os.path.exists(b):
            raise RuntimeError('dw 仿真程序没编出来:\n' + o[-1500:])
        ctl = 'PASS' if 'LEAN-COSIM dw: PASS' in o else 'FAIL'
        print('built %s in %.0f s; control (Lean dw set 0 on this tree): %s' % (b, time.time() - t0, ctl), flush=True)
        return b, ctl


def i8ref(*args):
    rc, o = sh([I8REF] + [str(x) for x in args], timeout=1800)
    if rc != 0:
        raise RuntimeError('i8ref %s 失败:\n%s' % (' '.join(map(str, args)), o[-800:]))
    return o


def verdict_mvm(o, label):
    """tb_mvm_lean 的判据,返回 (过没过, 失败的种类, 细节)。种类是缩小时要保持的「同一个错」:
    not-refused(该拒没拒)、refused-in-premise(不该拒却拒了)、timeout、all-zero(错的输出全读回 0)、
    mismatch、stray-write(写到期望输出区之外)、monitor(监视器 FAIL)、no-verdict。"""
    m = re.search(r'lean_mvm: (\d+) ops, (\d+) outputs, (\d+) mismatches, (\d+) timeouts', o)
    zero = sum(int(x) for x in re.findall(r'mismatches \((\d+) of them read back as zero\)', o))
    polls = [int(x) for x in re.findall(r'mismatches \(\d+ of them read back as zero\), (\d+) polls', o)]
    det = m.group(0) if m else 'no summary line'
    if m and int(m.group(3)):
        det += ' (%d read back as zero)' % zero
    if polls:
        det += '; max polls %d' % max(polls)
    stray = re.search(r'lean_mvm: (\d+) write bursts outside', o)
    if stray:
        det += '; %s stray write bursts' % stray.group(1)
    monfail = [l for l in o.splitlines() if l.startswith('LEAN-MON') and ': FAIL' in l]
    if 'NOT refused' in o:
        return False, 'not-refused', det
    if re.search(r'LEAN-COSIM %s: PASS' % re.escape(label), o) and not monfail:
        return True, 'pass', det
    if 'REFUSED (STATUS' in o:
        return False, 'refused-in-premise', det
    if m and int(m.group(4)):
        return False, 'timeout', det
    if m and int(m.group(3)):
        return False, 'all-zero' if zero == int(m.group(3)) and zero > 0 else 'mismatch', det
    if stray:
        return False, 'stray-write', det
    if monfail:
        return False, 'monitor', det + '; ' + monfail[0][:200]
    return False, 'no-verdict', det + ' ' + o[-300:].replace('\n', ' | ')


# ---------------------------------------------------------------- 目标

class Target:
    """params:参数名 -> dict(kind = 'int'(lo、hi、step)| 'choice'(values,越靠前越「简单」)| 'set' | 'list' | 'fixed'(不缩))。
    子类给:setup()、valid(用例)、premise(用例)、directed()、random(rng)、run(用例, keep)、diagnose(用例)、coverage_bins(用例)。"""
    name = ''
    params = {}
    control = None

    def key(self, c):
        return json.dumps(c, sort_keys=True)

    def bug_key(self, c):
        """两个最小反例算不算「同一个错」:缺省是整个用例相同。"""
        return self.key(c)


class GemmWtbuf(Target):
    name = 'gemm-wtbuf'
    T = 16
    DEPTH = 512          # WT BUF 行数:2^17 位 / (16 位 × 16 路)(s_WT_BUF_LOG2BITS = 17,交付配置)

    def __init__(self, ctx, a):
        self.ctx = ctx; self.maxpolls = a.maxpolls
        self.params = {
            'mode': dict(kind='choice', values=[1, 2]),
            'k': dict(kind='int', lo=1, hi=1024, step=1),
            'n': dict(kind='int', lo=1, hi=1024, step=1),
            'm': dict(kind='int', lo=1, hi=40, step=1),
            'dmode': dict(kind='choice', values=[0, 1]),
        }

    def setup(self):
        self.bin = self.ctx.build_mvm()
        r = self.run(dict(mode=1, k=16, n=16, m=16, dmode=0))      # 对照:最普通的一次 op 必须过,不然台和树对不上
        self.control = 'PASS' if r['ok'] else 'FAIL (%s %s)' % (r['kind'], r['detail'])
        print('control (aw k=16 n=16 m=16 on this tree): %s' % self.control, flush=True)

    def valid(self, c):
        # 激活缓存(4096 行)一定装得下:⌈k/16⌉ × m ≤ 64 × 40;偏置、GELU、INT4 都不开
        return 1 <= c['k'] <= 1024 and 1 <= c['n'] <= 1024 and 1 <= c['m'] <= 40

    def premise(self, c):
        """和 i8ref mvm-case 打的是同一个式子;run() 里每次都和 Lean 的那一行对一遍。"""
        T = self.T
        return (c['n'] + T - 1) // T * ((c['k'] + T - 1) // T * T) <= self.DEPTH

    def directed(self):
        # 先一次只动一个参数(其余取 16):k、n、m 各自的边界 —— 1、Tout ± 1、2 的幂 ± 1、正好 512 行和多一组 / 多一块
        nom = dict(mode=1, k=16, n=16, m=16, dmode=0)
        bk = [1, 15, 16, 17, 64, 65, 127, 128, 129, 256, 496, 512, 513, 528, 1024]
        bn = [1, 15, 16, 17, 32, 33, 128, 256, 496, 512, 513, 528, 1024]
        bm = [1, 2, 15, 16, 17, 40]
        out = []
        for mode in (1, 2):
            for v in bk: out.append(dict(nom, mode=mode, k=v))
            for v in bn: out.append(dict(nom, mode=mode, n=v))
            for v in bm: out.append(dict(nom, mode=mode, m=v))
        # 再是容量的角:正好 D 行,和多一个输出组 / 多一块 k
        for mode in (1, 2):
            for k, n in ((16, 512), (32, 256), (128, 64), (512, 16), (256, 32), (32, 257), (528, 16), (16, 513), (64, 129)):
                out.append(dict(nom, mode=mode, k=k, n=n))
        return out

    def random(self, rng):
        def pick(lo, hi):          # 三成取边界值、三成取 2 的幂 ± 1、四成均匀
            r = rng.random()
            if r < 0.3: return rng.choice([lo, hi, 16, 32, 64, 128, 256, 512])
            if r < 0.6: return min(hi, max(lo, rng.choice([16, 32, 64, 128, 256, 512]) + rng.choice([-1, 0, 1])))
            return rng.randint(lo, hi)
        return dict(mode=rng.choice([1, 2]), k=pick(1, 1024), n=pick(1, 1024), m=rng.choice([1, 2, 16, 17, 40, rng.randint(1, 40)]),
                    dmode=rng.choice([0, 0, 1]))

    def run(self, c, refuse=None, keep=None):
        d = self.ctx.case_dir
        o = i8ref('mvm-case', d, self.T, 1, '%d,%d,%d,%d,%d' % (c['mode'], c['k'], c['n'], c['m'], c['dmode']))
        lean_prem = re.search(r'premise wt_fit=(\d)', o).group(1) == '1'
        if lean_prem != self.premise(c):
            raise RuntimeError('前提的式子和 Lean 打的不一样:%s' % c)
        rf = (not lean_prem) if refuse is None else refuse        # 前提不成立:期望被拒绝
        b4 = self.ctx.b4('matrix', os.path.join(d, 'mvm_ops.txt'), os.path.join(d, 'mvm_ops_b4.txt'))
        args = [self.bin, '+ops=' + b4, '+guard=1', '+stall=0', '+seed=1', '+maxpolls=%d' % self.maxpolls]
        if rf:
            args.append('+refuse=1')
        rc, out = sh(args, timeout=1800)
        if keep:
            os.makedirs(keep, exist_ok=True)
            shutil.copy(os.path.join(d, 'mvm_ops.txt'), keep)
            with open(os.path.join(keep, 'sim.log'), 'w') as f:
                f.write(out)
        if rc == -9:
            return dict(ok=False, kind='sim-hang', detail='仿真程序 1800 s 没结束', premise=lean_prem)
        ok, kind, det = verdict_mvm(out, 'mvm')
        r = dict(ok=ok, kind=kind, detail=det, premise=lean_prem)
        if not ok:
            g = sorted({int(x) for x in re.findall(r'MVM MISMATCH op \d+ item \d+ \(group (\d+)', out)})
            if g:
                r['bad_groups'] = '%d..%d (%d groups among the printed mismatches)' % (g[0], g[-1], len(g))
        return r

    def diagnose(self, c):
        """前提不成立却没被拒:不带 +refuse 再跑一次,看 RTL 算出来的是什么。"""
        if self.premise(c):
            return None
        r = self.run(c, refuse=False)
        return 'run without +refuse: %s; %s%s' % (r['kind'], r['detail'], ('; mismatching output groups ' + r['bad_groups']) if 'bad_groups' in r else '')

    def coverage_bins(self, c):
        T = self.T
        need = (c['n'] + T - 1) // T * ((c['k'] + T - 1) // T * T)
        return {
            'mode': 'aw' if c['mode'] == 1 else 'abt',
            'premise': 'fits' if need <= self.DEPTH else 'over',
            'rows_need': '<=64' if need <= 64 else '<=256' if need <= 256 else '<=512' if need <= 512 else '>512',
            'k%16': 'aligned' if c['k'] % 16 == 0 else 'ragged',
            'n%16': 'aligned' if c['n'] % 16 == 0 else 'ragged',
            'k>64': c['k'] > 64, 'n_groups>32': (c['n'] + 15) // 16 > 32, 'm': 'm=1' if c['m'] == 1 else 'm>1',
        }


# 每个算子族受起跑检查的维度字段(gemm_shell.v / 各 *_csr.v 的 start_ok;b8aa76ad 的提交说明)。
#   Lean 向量用 B4 之前的寄存器号,字段在哪个旧寄存器里从 scripts/csr/specs/<名>.json 的 `legacy` 现读,不手抄:
#   第一版手抄成了 ln 12(那是 m_valid)、chpool 11(那个旧寄存器不对应任何字段),在修复后的树上被报成「反例」。
ZERO_FAMILIES = {
    'gemm':    dict(file=('mvm-vectors', 'mvm_ops.txt'), csr='matrix', spec='gemm', fields=['m', 'k', 'n', 'heads']),
    'softmax': dict(file=('softmax-vectors', 'softmax_ops.txt'), csr='matrix', spec='softmax', fields=['m', 'n', 'heads']),
    'ln':      dict(file=('ln-vectors', 'ln_ops.txt'), csr='matrix', spec='ln', fields=['m', 'n']),
    'chpool':  dict(file=('chpool-vectors', 'chpool_ops.txt'), csr='matrix', spec='chpool', fields=['m', 'n']),
    'elem':    dict(file=('elem-vectors', 'elem_ops.txt'), csr='elem', spec='elem', fields=['n', 'rows', 't']),
}


def legacy_regs(spec, fields):
    """字段名 -> 旧寄存器号(只收 lsb = 0、独占整个旧寄存器的;gemm 的 k / n 按子功能分在 11 / 12 两个里,两个都收)。"""
    with open(os.path.join(REPO, 'scripts', 'csr', 'specs', spec + '.json'), encoding='utf-8') as f:
        js = json.load(f)
    found = {}

    def walk(o):
        if isinstance(o, dict):
            if o.get('name') in fields and isinstance(o.get('legacy'), dict):
                lg = o['legacy']
                subs = list(lg['by_subfunc'].values()) if 'by_subfunc' in lg else [lg]
                for sb in subs:
                    if sb.get('lsb', 0) == 0:
                        found.setdefault(o['name'], set()).add(sb['reg'])
            for v in o.values():
                walk(v)
        elif isinstance(o, list):
            for v in o:
                walk(v)
    walk(js)
    missing = [f for f in fields if f not in found]
    if missing:
        raise RuntimeError('%s.json 里找不到字段 %s 的旧寄存器号' % (spec, missing))
    return sorted({r for v in found.values() for r in v})


def read_ops(path):
    """读 Lean 的 *_ops.txt:每个 op = op 行(模式 + 寄存器)、DRAM 初值(个数 + 行)、期望输出(个数 + 行)。"""
    with open(path) as f:
        L = f.read().split('\n')
    n = int(L[0], 16); i = 1; ops = []
    for _ in range(n):
        head = L[i].split(); j = i + 1; blk = []
        for _s in range(2):
            cnt = int(L[j], 16); blk += L[j:j + 1 + cnt]; j += 1 + cnt
        ops.append((head, blk)); i = j
    return ops


class ZeroDims(Target):
    name = 'zero-dims'

    def __init__(self, ctx, a):
        self.ctx = ctx; self.maxpolls = min(a.maxpolls, 3000)    # 同 run_refuse.sh:拒绝的 op 第一次查 STATUS 就是 err
        self.params = {
            'family': dict(kind='fixed', values=list(ZERO_FAMILIES)),   # 不缩:换一个族是另一个错
            'zero': dict(kind='set'),      # 写成 0 的寄存器(非空)
            'ops': dict(kind='list'),      # 取该族 Lean 集合 0 的哪几个 op(非空)
        }
        self.base = {}

    def setup(self):
        self.bin = self.ctx.build_mvm()
        for fam, f in ZERO_FAMILIES.items():
            f['regs'] = legacy_regs(f['spec'], f['fields'])
            print('family %s: guarded fields %s = old registers %s' % (fam, ','.join(f['fields']), f['regs']), flush=True)
            d = os.path.join(self.ctx.out, 'base_' + fam); os.makedirs(d, exist_ok=True)
            gen, fn = f['file']
            if gen == 'elem-vectors':
                i8ref(gen, d, 0, os.path.join(REPO, 'fpga', 'zcu102_psddr', 'silu_lut.hex'), 16)
            else:
                i8ref(gen, d, 0, 16)
            self.base[fam] = read_ops(os.path.join(d, fn))
            print('base %s: Lean set 0, %d ops' % (fam, len(self.base[fam])), flush=True)
        # 对照:gemm 的集合 0 不改任何寄存器、不带 +refuse,必须全过
        b4 = self.ctx.b4('matrix', os.path.join(self.ctx.out, 'base_gemm', 'mvm_ops.txt'), os.path.join(self.ctx.case_dir, 'ctl_b4.txt'))
        rc, out = sh([self.bin, '+ops=' + b4, '+guard=1'], timeout=1800)
        ok, kind, det = verdict_mvm(out, 'mvm')
        self.control = 'PASS' if ok else 'FAIL (%s %s)' % (kind, det)
        print('control (Lean mvm set 0, unmodified, on this tree): %s' % self.control, flush=True)

    def valid(self, c):
        return bool(c['zero']) and bool(c['ops']) and set(c['zero']) <= set(ZERO_FAMILIES[c['family']]['regs']) \
            and all(0 <= i < len(self.base[c['family']]) for i in c['ops'])

    def premise(self, c):
        return False       # 有受检的维度是 0:每个 op 都该被拒绝

    def bug_key(self, c):
        # 同一族、同一组寄存器写成 0,缩到不同的单个 op 上也是同一个错(哪个 op 先被 ddmin 留下只看次序)
        return json.dumps([c['family'], sorted(c['zero'])])

    def directed(self):
        out = []
        for fam, f in ZERO_FAMILIES.items():
            allops = list(range(len(self.base[fam])))
            for r in f['regs']:
                out.append(dict(family=fam, zero=[r], ops=allops))
            out.append(dict(family=fam, zero=list(f['regs']), ops=allops))
        return out

    def random(self, rng):
        fam = rng.choice(list(ZERO_FAMILIES))
        regs = ZERO_FAMILIES[fam]['regs']; n = len(self.base[fam])
        z = sorted(rng.sample(regs, rng.randint(1, len(regs))))
        ops = sorted(rng.sample(range(n), rng.randint(1, n)))
        return dict(family=fam, zero=z, ops=ops)

    def run(self, c, keep=None):
        fam = c['family']; f = ZERO_FAMILIES[fam]; d = self.ctx.case_dir
        sel = []
        for i in c['ops']:
            head, blk = self.base[fam][i]
            t = list(head)
            for r in c['zero']:
                t[r - 1] = '0'
            sel.append([' '.join(t)] + blk)
        src = os.path.join(d, 'zero_ops.txt')
        with open(src, 'w') as fo:
            fo.write('\n'.join(['%x' % len(sel)] + [x for b in sel for x in b]) + '\n')
        b4 = self.ctx.b4(f['csr'], src, os.path.join(d, 'zero_ops_b4.txt'))
        cwd = os.path.join(REPO, 'fpga', 'zcu102_psddr') if fam == 'elem' else None    # 同 run_elem.sh(台从这里读 LUT)
        rc, out = sh([self.bin, '+ops=' + b4, '+name=' + fam, '+refuse=1', '+maxpolls=%d' % self.maxpolls], cwd=cwd, timeout=1800)
        if keep:
            os.makedirs(keep, exist_ok=True); shutil.copy(src, keep)
            with open(os.path.join(keep, 'sim.log'), 'w') as fo:
                fo.write(out)
        if rc == -9:
            return dict(ok=False, kind='sim-hang', detail='仿真程序 1800 s 没结束', premise=False)
        ok, kind, det = verdict_mvm(out, fam)
        nr = len(re.findall(r'NOT refused', out))
        if nr:
            det = '%d of %d ops NOT refused; ' % (nr, len(c['ops'])) + det
        return dict(ok=ok, kind=kind, detail=det, premise=False)

    def diagnose(self, c):
        return None

    def coverage_bins(self, c):
        return {'family': c['family'], 'n_zero_regs': len(c['zero']), 'reg': ','.join(map(str, c['zero'])),
                'single_op': len(c['ops']) == 1}


class DwStride(Target):
    name = 'dw-stride'
    L = 32               # 每拍通道数 = 每拍字节数(CNN bit 的档)

    def __init__(self, ctx, a):
        self.ctx = ctx
        self.params = {
            'NG': dict(kind='int', lo=1, hi=3, step=1),
            'Hin': dict(kind='int', lo=1, hi=40, step=1),
            'Win': dict(kind='int', lo=1, hi=128, step=1),
            'S': dict(kind='choice', values=[1, 2]),
            'P': dict(kind='int', lo=0, hi=2, step=1),
            'pad': dict(kind='int', lo=0, hi=256, step=32),
            'in_off': dict(kind='choice', values=[0, 3968, 4064]),
            'out_off': dict(kind='choice', values=[0, 3968, 4064]),
        }

    def setup(self):
        self.bin, self.control = self.ctx.build_dw()

    def valid(self, c):
        # dw 起跑检查的前提:Hout / Wout ≥ 1(3×3 核)、Win ≤ MAX_W、步长按拍对齐。
        #   不对齐的步长在前提之外,tb_pool_lean 又没有「应当拒绝」的判据,所以不生成
        return c['Hin'] + 2 * c['P'] >= 3 and c['Win'] + 2 * c['P'] >= 3 and 1 <= c['Win'] <= 128 and c['pad'] % self.L == 0 \
            and c['NG'] * c['Hin'] * (c['Win'] * self.L + c['pad']) <= 1 << 20

    def premise(self, c):
        return True

    def directed(self):
        nom = dict(NG=1, Hin=8, Win=8, S=1, P=1, pad=0, in_off=0, out_off=0)
        out = []
        for v in (1, 2, 3): out.append(dict(nom, NG=v))
        for v in (1, 2, 3, 4, 16, 40): out.append(dict(nom, Hin=v))
        for v in (1, 2, 3, 4, 7, 64, 112, 127, 128): out.append(dict(nom, Win=v))
        out.append(dict(nom, S=2))
        for v in (0, 2): out.append(dict(nom, P=v))
        for v in (32, 64, 128, 256): out.append(dict(nom, pad=v))
        for v in (3968, 4064): out.append(dict(nom, in_off=v)); out.append(dict(nom, out_off=v))
        return [c for c in out if self.valid(c)]

    def random(self, rng):
        return dict(NG=rng.randint(1, 3), Hin=rng.choice([rng.randint(1, 40), 3, 7, 14]), Win=rng.choice([rng.randint(1, 128), 7, 14, 28, 112]),
                    S=rng.choice([1, 2]), P=rng.randint(0, 2), pad=rng.choice([0, 0, 32, 64, 32 * rng.randint(1, 8)]),
                    in_off=rng.choice([0, 3968, 4064]), out_off=rng.choice([0, 3968, 4064]))

    def run(self, c, keep=None):
        d = self.ctx.case_dir
        spec = '%d,%d,%d,%d,%d,%d,%d,1,%d,%d' % (c['NG'], c['Hin'], c['Win'], c['S'], c['S'], c['P'], c['P'], c['in_off'], c['out_off'])
        i8ref('dw-case', d, self.L, c['pad'], 0, spec)
        b4 = self.ctx.b4('dw', os.path.join(d, 'dw_ops.txt'), os.path.join(d, 'dw_ops_b4.txt'))
        rc, out = sh([self.bin, '+ops=' + b4, '+name=dw', '+rgap=1', '+rlat=1', '+stallr=0', '+stallw=0', '+seed=1'], timeout=1800)
        if keep:
            os.makedirs(keep, exist_ok=True); shutil.copy(os.path.join(d, 'dw_ops.txt'), keep)
            with open(os.path.join(keep, 'sim.log'), 'w') as fo:
                fo.write(out)
        if rc == -9:
            return dict(ok=False, kind='sim-hang', detail='仿真程序 1800 s 没结束', premise=True)
        m = re.search(r'lean_pool: (\d+) ops, (\d+) outputs, (\d+) mismatches, (\d+) timeouts', out)
        det = m.group(0) if m else 'no summary line'
        monfail = [l for l in out.splitlines() if l.startswith('LEAN-MON') and ': FAIL' in l]
        if 'LEAN-COSIM dw: PASS' in out and not monfail:
            return dict(ok=True, kind='pass', detail=det, premise=True)
        if m and int(m.group(4)):
            kind = 'timeout'
        elif m and int(m.group(3)):
            kind = 'mismatch'
        else:
            kind = 'monitor' if monfail else 'no-verdict'
        if monfail:
            det += '; ' + monfail[0][:200]
        return dict(ok=False, kind=kind, detail=det, premise=True)

    def diagnose(self, c):
        return None

    def coverage_bins(self, c):
        return {'pad': 'packed' if c['pad'] == 0 else 'unpacked', 'NG': c['NG'], 'S': c['S'], 'P': c['P'],
                'row>=4KB': c['Win'] * self.L >= 4096, 'page_edge': bool(c['in_off'] or c['out_off']),
                'Hin<=2': c['Hin'] <= 2}


TARGETS = {'gemm-wtbuf': GemmWtbuf, 'zero-dims': ZeroDims, 'dw-stride': DwStride}


# ---------------------------------------------------------------- 搜索 + 缩小

class Search:
    def __init__(self, tgt, a):
        self.t = tgt; self.a = a
        self.cache = {}; self.nsim = 0; self.dups = []
        self.t0 = time.time()

    def run(self, c):
        """同一个用例只仿真一次(缩小时常回到跑过的点)。"""
        k = self.t.key(c)
        if k not in self.cache:
            t0 = time.time()
            r = self.t.run(c)
            r['secs'] = round(time.time() - t0, 1)
            self.cache[k] = r; self.nsim += 1
        return self.cache[k]

    def still_fails(self, c, kind):
        """缩小时只接受「同一种失败」:换成另一种失败(比如从数值错变成超时)多半是另一个错,不算。"""
        if not self.t.valid(c):
            return False
        r = self.run(c)
        return (not r['ok']) and r['kind'] == kind

    def ddmin(self, c, p, kind, trace):
        """Zeller 的 ddmin:列表 / 集合参数,先试只留一块、再试去掉一块,都不行就切细。"""
        xs = list(c[p]); n = 2
        while len(xs) >= 2:
            chunk = max(1, len(xs) // n); parts = [xs[i:i + chunk] for i in range(0, len(xs), chunk)]
            done = False
            for part in parts:
                if self.still_fails(dict(c, **{p: part}), kind):
                    xs = part; n = 2; done = True; trace.append('%s -> %s' % (p, part)); break
            if not done:
                for i in range(len(parts)):
                    comp = [x for j, q in enumerate(parts) if j != i for x in q]
                    if comp and self.still_fails(dict(c, **{p: comp}), kind):
                        xs = comp; n = max(n - 1, 2); done = True; trace.append('%s -> %s' % (p, comp)); break
            if not done:
                if n >= len(xs):
                    break
                n = min(len(xs), 2 * n)
            c = dict(c, **{p: xs})
        return dict(c, **{p: xs})

    def shrink(self, c, kind):
        """逐个参数缩,一轮里有一个变了就再来一轮,直到不动(每个参数再「简单」一步都不再失败)。
        整数:先试下界;不行就在 (下界, 当前] 里二分出还失败的最小值 —— 记下「在哪个值上过」,就是 RTL 的那条边界。"""
        trace = []; changed = True
        while changed:
            changed = False
            for p, d in self.t.params.items():
                cur = c[p]
                if d['kind'] == 'fixed':
                    continue
                if d['kind'] in ('list', 'set'):
                    nc = self.ddmin(c, p, kind, trace)
                    if nc[p] != cur:
                        c = nc; changed = True
                elif d['kind'] == 'choice':
                    for v in d['values']:
                        if v == cur:
                            break
                        cand = dict(c, **{p: v})
                        if self.still_fails(cand, kind):
                            c = cand; changed = True; trace.append('%s %s -> %s' % (p, cur, v)); break
                else:
                    lo, step = d['lo'], d['step']
                    if cur == lo:
                        continue
                    cand = dict(c, **{p: lo})
                    if self.still_fails(cand, kind):
                        c = cand; changed = True; trace.append('%s %s -> %s' % (p, cur, lo)); continue
                    good, bad = lo, cur
                    while bad - good > step:
                        mid = good + (bad - good) // 2 // step * step
                        if mid <= good:
                            mid = good + step
                        if mid >= bad:
                            break
                        if self.still_fails(dict(c, **{p: mid}), kind):
                            bad = mid
                        else:
                            good = mid
                    # 「边界」那一侧的值:过了,还是换成了另一种失败(那就不算同一个错)
                    g = self.cache.get(self.t.key(dict(c, **{p: good})))
                    gs = 'outside the domain' if g is None else 'passes' if g['ok'] else 'fails as %s' % g['kind']
                    if bad != cur:
                        c = dict(c, **{p: bad}); changed = True
                        trace.append('%s %s -> %s (%s at %s)' % (p, cur, bad, gs, good))
                    elif not any(t.startswith('%s %s kept' % (p, cur)) for t in trace):
                        trace.append('%s %s kept (%s at %s)' % (p, cur, gs, good))
        return c, trace

    def go(self):
        a = self.a; rng = random.Random(a.seed)
        cex = []; cov = {}; ncase = 0; nprem = [0, 0]; ndir = 0; nrand = 0
        minimal_keys = set()
        queue = [('directed', c) for c in self.t.directed()]
        seen = set(); tries = 0
        while ncase < a.budget and time.time() - self.t0 < a.time and len(cex) < a.max_cex and tries < 100 * a.budget:
            tries += 1
            if queue:
                src, c = queue.pop(0)
            else:
                src, c = 'random', self.t.random(rng)
            if not self.t.valid(c) or self.t.key(c) in seen:
                continue
            seen.add(self.t.key(c)); ncase += 1
            if src == 'directed':
                ndir += 1
            else:
                nrand += 1
            r = self.run(c)
            nprem[1 if r['premise'] else 0] += 1
            for b, v in self.t.coverage_bins(c).items():
                cov.setdefault(b, {}); cov[b][str(v)] = cov[b].get(str(v), 0) + 1
            print('[%3d %-8s %5.1fs] %s premise=%d -> %s %s' % (ncase, src, r['secs'], json.dumps(c), r['premise'], r['kind'], r['detail'][:170]), flush=True)
            if r['ok']:
                continue
            ts = time.time(); n0 = self.nsim
            mc, trace = self.shrink(dict(c), r['kind'])
            mk = self.t.bug_key(mc)
            dup = mk in minimal_keys
            minimal_keys.add(mk)
            keep = None if dup else os.path.join(a.out, 'cex_%d' % (len(cex) + 1))
            mr = self.t.run(mc, keep=keep) if keep else self.cache[self.t.key(mc)]
            diag = None if dup else self.t.diagnose(mc)
            ent = dict(found_at_case=ncase, source=src, original=c, original_result=r, minimal=mc, minimal_result=mr,
                       shrink_sims=self.nsim - n0, shrink_secs=round(time.time() - ts, 1), trace=trace, diagnosis=diag,
                       duplicate=dup, vectors=keep)
            print('  shrink (%d sims, %.0f s): %s' % (ent['shrink_sims'], ent['shrink_secs'], '; '.join(trace)), flush=True)
            print('  minimal: %s -> %s %s%s' % (json.dumps(mc), mr['kind'], mr['detail'][:200], ' (same bug as an earlier counterexample)' if dup else ''), flush=True)
            if diag:
                print('  ' + diag, flush=True)
            (self.dups if dup else cex).append(ent)
        return dict(target=self.t.name, tree=self.t.ctx.tree, archived=self.t.ctx.archived, control=self.t.control,
                    cases=ncase, directed=ndir, random=nrand, simulations=self.nsim,
                    premise_true=nprem[1], premise_false=nprem[0], secs=round(time.time() - self.t0, 1),
                    counterexamples=cex, duplicates=self.dups, coverage=cov,
                    verdict=('%d counterexample(s) found' % len(cex)) if cex else 'no counterexample found - needs manual analysis')


def main():
    ap = argparse.ArgumentParser(description='Lean 证不出来的性质,拿 RTL 找反例(说明见文件头)')
    ap.add_argument('target', choices=sorted(TARGETS))
    ap.add_argument('--tree'); ap.add_argument('--tar'); ap.add_argument('--out', required=True)
    ap.add_argument('--budget', type=int, default=60); ap.add_argument('--time', type=float, default=1e9)
    ap.add_argument('--max-cex', type=int, default=3); ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--maxpolls', type=int, default=20000)
    ap.add_argument('--replay')
    ap.add_argument('--no-lake', action='store_true', help='不先跑 lake build i8ref')
    a = ap.parse_args()
    if not a.no_lake:
        rc, o = sh(['bash', '-c', '[ -f "$HOME/.elan/env" ] && . "$HOME/.elan/env"; cd "%s/formal" && lake build i8ref' % REPO], timeout=7200)
        if rc != 0:
            print(o[-1500:]); return 1
    ctx = Ctx(a)
    tgt = TARGETS[a.target](ctx, a)
    try:
        tgt.setup()
    except RuntimeError as e:
        print('setup failed: %s' % e); return 1
    if tgt.control != 'PASS':
        print('control case failed on this tree: bench and tree do not fit together, nothing searched'); return 1
    if a.replay:
        with open(a.replay) as f:
            old = json.load(f)
        bad = 0
        for i, e in enumerate(old['counterexamples']):
            r = tgt.run(e['minimal'])
            bad += 0 if r['ok'] else 1
            print('REPLAY %d: %s premise=%d -> %s %s' % (i + 1, json.dumps(e['minimal']), r['premise'], r['kind'], r['detail'][:150]), flush=True)
        print('CEX-REPLAY %s: %d of %d minimal counterexamples still fail on this tree' % (a.target, bad, len(old['counterexamples'])))
        return 0
    t0 = time.time()
    rep = Search(tgt, a).go()
    with open(os.path.join(ctx.out, 'report.json'), 'w') as f:
        json.dump(rep, f, indent=1, ensure_ascii=False)
    print('== %s on %s: %d cases (%d directed, %d random; premise true %d, false %d), %d simulations, %.0f s' % (
        rep['target'], ctx.tree, rep['cases'], rep['directed'], rep['random'], rep['premise_true'], rep['premise_false'],
        rep['simulations'], time.time() - t0))
    print('coverage: ' + '; '.join('%s %s' % (b, ' '.join('%s:%d' % kv for kv in sorted(v.items()))) for b, v in rep['coverage'].items()))
    for i, e in enumerate(rep['counterexamples']):
        print('CEX %d: found at case %d (%s) %s -> %s | minimal %s -> %s %s | shrink %d sims %.0f s' % (
            i + 1, e['found_at_case'], e['source'], json.dumps(e['original']), e['original_result']['kind'], json.dumps(e['minimal']),
            e['minimal_result']['kind'], e['minimal_result']['detail'][:120], e['shrink_sims'], e['shrink_secs']))
    print('CEX-SEARCH %s: %s' % (rep['target'], rep['verdict']))
    return 0


if __name__ == '__main__':
    sys.exit(main())
