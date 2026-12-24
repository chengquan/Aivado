"""rtl_equiv.py -- 用 Yosys 证明「改过的几个 RTL 文件,改前改后行为相同」(时序等价)。用于删死代码、去重成公共库这类改动。

为什么要它:删死代码(接常数 0 的端口、没人读的寄存器)之后,Vivado 的 LUT 映射会换一种,
`rtl_netlist_sig.tcl` 的 `_optsig` 就不再逐字节相同 —— 网表指纹只能证明「没变」,证明不了「变了但等价」。这个脚本补上后一半。
去重成公共库更进一步:模块换成另一份文件、几个私有件并成一个参数化的公共件,网表一定变,只能靠它证。

用法:
    python scripts/rtl_equiv.py <名字> <顶层模块> <宏集> <改过的文件> [<改过的文件> ...]
                                [--base <提交>] [--work <目录>] [--pdr] [--wrap <文件> <顶层>] [--def <宏[=值]> ...]
  宏集:cnn_t32 / cnn_t64 / llm_t16 / flat_all / llm_mx_t16(同 rtl_netlist_baseline.py 的配置);改过的文件用仓库相对路径,.vh 也列上。
  <改过的文件> = 「两边都展开、不当黑盒」的文件。某一边没有这个文件(删掉的私有件、新加的公共件)就只在另一边读,
    所以「私有件换成公共件」要把旧文件和新文件都列上:旧的只在改前那边展开,新的只在改后那边展开。
    被换掉的件如果有不同的例化名或端口,一定要展开(不能留成黑盒):黑盒的端口按「例化路径.端口名」两边配对。
  例:python scripts/rtl_equiv.py ci8 conv_shell cnn_t32 src/operator/ops/conv/conv_shell.v \
          src/operator/ops/conv/conv_top.v src/operator/ops/conv/convi8_csr.v \
          src/operator/ops/conv/CONV_defines.vh
  自检(必须失败):环境变量 MUT="<改过的文件>|||<原文>|||<新文>" 在改后那一份里埋一个 bug。
  退出码:0 = 证明了;非 0 = 没证明(看 <work>/<名字>/<名字>.log.full;--pdr 时看 <名字>.abc.txt)。

做法:改前(--base,默认 HEAD)= gold,工作区 = gate;两边都把<改过的文件>展开到<顶层>下,src/operator 里其余文件一律
  -lib 读成黑盒(只有端口),所以证的正好是改过的那几个模块。然后:
  - `expose -evert c:*`:每个黑盒实例拆掉,它的输入变成模块输出(要比),输出变成模块输入(两边共用)。
    不拆的话黑盒输出是 undef,Yosys 会把它下游的 $equiv「证明」成相等 —— 埋 bug 照样全过。
  - `opt_expr`:两边各自先把常数折掉。改前「接 0 的选择器」和改后「直接连线」才对得上;不折,equiv_struct 会绕出组合环。
  默认(结构等价):
  - `equiv_struct -fwd -icells`:先把两边结构相同的单元(地址运算里的乘法器)配成对;不配,ezsat 要一位一位证 mul(x)==mul(x),一位几分钟。
  - `equiv_simple -seq 2` + `equiv_induct -seq 2`,最后 `equiv_status -assert`。
  `equiv_make` 要求两边端口一一对上,所以外壳的端口和所有黑盒的输入都在比的范围里。
  --pdr(用在「一边有、另一边没有的状态」上):equiv_induct 只拿「名字配得上的两个信号相等」当归纳假设,
    一边独有的状态(例如被删掉的仲裁器的 cur_arb_id、接 0 的口的 FIFO 指针)在归纳里是任意值,哪怕走不到也会让证明失败。
    这时改用 ABC 的 PDR(IC3)在整个状态空间上证「从复位出发,两边所有输出永远相等」,它自己找归纳不变式:
    - 两边各自 `memory`(存储体拆成触发器)、`flatten`、`async2sync`;`miter -equiv -flatten` 拼成一个,输出 trigger = 有输出不相等;
    - 初值:所有触发器(包括没有复位的 FIFO / 缓冲存储体)`setundef -init -zero`,两边一样都是 0;
      --pdr 必须带 --wrap,而且包装模块要在第 0 拍把复位压住(见下面 --wrap),PDR 从「刚复位」出发。
      (yowasp-yosys 没有 `sim` 命令,不能直接把复位之后的状态写成初值,所以用包装模块。)
      等价结论因此是「复位之后、没有复位的存储体初值相同」的前提下成立;默认的结构等价按名字把两边同名存储体也当成相等,口径相同。
    - 其余输入每拍任意(包括复位本身,之后任何一拍都可以再复位);各个时钟按同一个时钟算(AIGER 只有一个时钟;平铺顶层就是这么接的)。
      `async2sync` 把异步复位换成「复位有效时输出就是复位值」的同步模型。
    - `write_aiger` 之后用 Yosys 自带的 ABC:`pdr`;写回 `<名字>.abc.txt`:snl_UNSAT = 证明了,snl_SAT = 有反例(反例在同一行)。
  --wrap <文件> <顶层>:两边都多读一个包装模块,并把它当顶层。用来给输入加约束(例如寄存器号只取映射内的值),
    包装模块里例化被比的那个顶层,输出原样引出。约束只能这样「限制输入」,不能假设内部信号。
    --pdr 时包装模块还要有一个初值为 0 的 `started` 寄存器(每拍 <= 1),给被比顶层的复位接 `rst_n & started`,
    即第 0 拍一定在复位里(例:docs/rtl-cleanup/2026-12-05-B3.md 里 pool_wrap.v 的写法)。

--def <宏[=值]>(可重复):在宏集后面再加一个宏,同名的以它为准(Yosys 取最后一个 -D)。
  用法例:整片的 MX 档 8 行(llm_mx_t16)在 yowasp 里展开后超出 WebAssembly 的 4 GB 内存,用 --def MX_ROWS=2 / 4 证同一份写法的小一点的展开。
--subst-re <正则> <替换>(可重复):两边展开的文件都做同一个替换,再交给 Yosys。只用于「Yosys 读不了、两边逐字相同」的写法:
  例如池化 ping-pong 缓冲里「异步复位分支只清 mem[waddr]」—— Yosys 报 Async reset causes memory write;两边这一段逐字相同,
  替换成不带复位的写口之后,这一句的等价靠「两边逐字相同」,其余照常由 Yosys 证。记录里要写明替换了什么。
  被比的顶层自己所在的文件也要列进<改过的文件>(哪怕没改),否则它按 -lib 读成黑盒,Yosys 报 Can't find gold module。
不能证的:用层次引用读子模块内部的文件(Yosys 不支持,例如外壳直接读 u_dw_reg.csr_q),只能另外论证。
工具:Yosys 用 PyPI 上的 yowasp-yosys(`pip install yowasp-yosys`,WebAssembly 版,不用装别的,ABC 编在里面);也可以用环境变量 YOSYS
  指给本机的 yosys。yowasp 跑在 WASI 沙箱里,只看得见工作目录,所以源码先整个拷进 <work>/<名字>/。
  一次 5 ~ 15 分钟,大头是读 1,200 多个黑盒文件。
"""
import os, sys, subprocess, glob, shutil

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ACC = 'src/operator'

MACROS = {  # 与 fpga/ooc/ooc_acc_top.tcl、scripts/rtl_netlist_baseline.py 同一套
    'cnn_t32': 'DRAM_WIDE TS_WIDE CI8_NARROW_ACC TOUT_T32 POOL_T32 CI8_TIN_T32 TIN_T32 DISABLE_CONV DISABLE_ELEM DISABLE_MATRIX '
               'DISABLE_DEPTHWISE SOC_100MHZ UART_BIT_DIV=99 SPLIT_POW2_SHIFT I8_PC_GRP_FROM_DAT I8_PC_PARAM_INTERLOCK I8_DAT_ADDR',
    'cnn_t64': 'DRAM_WIDE TS_WIDE CI8_NARROW_ACC TOUT_T32 POOL_T32 CI8_TIN_T64 TIN_T64 CI8_ARR_TIN=64 CI8_ARR_TOUT=32 '
               'WT_BUF_LOG2_OVR=23 DISABLE_CONV DISABLE_ELEM DISABLE_MATRIX DISABLE_DEPTHWISE SOC_100MHZ UART_BIT_DIV=99 SPLIT_POW2_SHIFT',
    'llm_t16': 'DRAM_WIDE TS_WIDE TOUT_T16 ACC_MAXI_DW=256 MATRIX_TOUT_T16 EL_TOUT_T16 DISABLE_CONV DISABLE_CONVINT8 POOL_T8 '
               's_WT_BUF_LOG2BITS=17 MCIF_CREDIT_2X ARB_MULTI_OUTSTANDING SPLIT_MULTI_OUTSTANDING XBAR_INORDER_ID RSZ_OUT_RD_PIPE=1 '
               'SOC_100MHZ UART_BIT_DIV=99',
    'flat_all': 'DRAM_WIDE',
    #   交付 bit llm_mx_pso 的宏集(fpga/zcu102_psddr/build_llm_mx_pso.tcl;8 行,含 MX_ROWS=8)
    'llm_mx_t16': 'DRAM_WIDE TS_WIDE TOUT_T16 ACC_MAXI_DW=256 MATRIX_TOUT_T16 EL_TOUT_T16 DISABLE_CONV DISABLE_CONVINT8 POOL_T8 '
                  's_WT_BUF_LOG2BITS=17 MCIF_CREDIT_2X ACC_MX_OP MX_ROWS=8 MX_RD_DW=512 ACC_MX_RD512 ARB_MULTI_OUTSTANDING SPLIT_MULTI_OUTSTANDING '
                  'XBAR_INORDER_ID RSZ_OUT_RD_PIPE=1 SOC_100MHZ UART_BIT_DIV=99 GELU_PIPE7',
}


def main():
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    args, base, work, pdr, wrap, subst, xdefs = [], 'HEAD', None, False, None, [], []
    it = iter(sys.argv[1:])
    for a in it:
        if a == '--base':
            base = next(it)
        elif a == '--work':
            work = next(it)
        elif a == '--pdr':
            pdr = True
        elif a == '--wrap':
            wrap = (os.path.abspath(next(it)), next(it))
        elif a == '--subst-re':
            subst.append((next(it), next(it)))
        elif a == '--def':
            xdefs.append(next(it))
        else:
            args.append(a)
    if pdr and not wrap:
        sys.exit('--pdr 要和 --wrap 一起用(包装模块在第 0 拍压住复位,见文件头)')
    if len(args) < 4 or args[2] not in MACROS:
        sys.exit(__doc__)
    name, top, mset, changed = args[0], args[1], args[2], [c.replace('\\', '/') for c in args[3:]]
    work = os.path.abspath(work or os.path.join(os.environ.get('TMP', '/tmp'), 'rtl_equiv'))
    wd = os.path.join(work, name)
    shutil.rmtree(wd, ignore_errors=True)
    shutil.copytree(os.path.join(ROOT, ACC), os.path.join(wd, 'acc'),
                    ignore=shutil.ignore_patterns('tb', 'build', 'sim', '__pycache__', '*.py', '*.md', 'build_vl*'))
    if wrap:
        shutil.copy(wrap[0], os.path.join(wd, 'wrap.v'))
    os.chdir(wd)
    for hx in ('silu_lut.hex', 'gelu_lut.hex', 'gelu_new_lut.hex'):  # elem_silu_shim 的 $readmemh 在 -lib 下也会执行
        open(hx, 'w').write('0\n')
    defs = ' '.join('-D' + m for m in MACROS[mset].split() + xdefs)
    incs = ' '.join('-I' + d for d in sorted({os.path.dirname(p).replace('\\', '/') for p in glob.glob('acc/**/*.vh', recursive=True)}))

    def keep(p):
        b = os.path.basename(p)
        if b.startswith('tb_') or b.endswith('_tb.v') or b.startswith('aivado_acc_flat'):
            return False
        return not any(s in p for s in ('/tb/', '/sim/', '/build/', '/04_Perip/', 'flash_model', '/tb_common/'))

    lib = sorted(p.replace('\\', '/') for p in glob.glob('acc/**/*.v', recursive=True) + glob.glob('acc/**/*.sv', recursive=True))
    lib = [p for p in lib if keep(p) and ACC + '/' + p[4:] not in changed]

    os.makedirs('gold', exist_ok=True)
    gold, gate = [], []
    for c in changed:
        r = subprocess.run(['git', '-C', ROOT, 'show', '%s:%s' % (base, c)], capture_output=True)
        if r.returncode == 0:      # 改前那边有这个文件(新加的公共件改前没有)
            g = 'gold/' + os.path.basename(c)
            open(g, 'wb').write(r.stdout)
            gold.append(g)
        if os.path.exists(os.path.join(ROOT, c)):   # 改后那边有这个文件(B3 删掉的私有件改后没有)
            gate.append('acc/' + c[len(ACC) + 1:])
    if not gold or not gate:
        sys.exit('改过的文件在某一边一个也没有,检查路径和 --base')

    if subst:   # 两边展开的文件做同一个正则替换(只给 Yosys 读不了、两边逐字相同的写法用;见文件头)
        import re
        hit = 0
        for f in gold + gate:
            if f.endswith('.vh'):
                continue
            s = open(f, encoding='utf-8').read()
            for pat, new in subst:
                s, n = re.subn(pat, new, s)
                hit += n
            open(f, 'w', encoding='utf-8').write(s)
        print('--subst-re: %d 处' % hit)
        if not hit:
            sys.exit('--subst-re 一处也没替换到')

    if os.environ.get('MUT'):
        mf, mo, mn = os.environ['MUT'].split('|||')
        mp = 'acc/' + mf[len(ACC) + 1:]
        t = open(mp, encoding='utf-8').read()
        assert t.count(mo) == 1, 'MUT 的原文在文件里不是正好一处'
        open(mp, 'w', encoding='utf-8').write(t.replace(mo, mn))

    rtop = wrap[1] if wrap else top

    def side(files, label):
        inc = ('-Igold ' if label == 'gold' else '') + incs  # 改前的 .vh 放在 gold/ 里,优先找到
        s = ['design -reset-vlog']
        s += ['read_verilog -sv -lib %s %s %s' % (defs, inc, p) for p in lib]
        s += ['read_verilog -sv %s %s %s' % (defs, inc, p) for p in files if not p.endswith('.vh')]
        if wrap:
            s += ['read_verilog -sv %s %s wrap.v' % (defs, inc)]
        # memory:存储体拆成触发器(equiv_* 和 PDR 都不收 $mem);两边同名的存储体按名字配对,没有存储体时这一步什么也不做
        s += ['hierarchy -top %s' % rtop, 'proc', 'memory']
        s += ['flatten', 'async2sync', 'opt_expr', 'opt_clean', 'expose -evert c:*', 'opt_clean',
              'rename %s %s' % (rtop, label), 'design -stash %s' % label]
        return s

    ys = side(gold, 'gold') + side(gate, 'gate') + [
        'design -copy-from gold -as gold gold', 'design -copy-from gate -as gate gate']
    if not pdr:
        ys += ['equiv_make gold gate equiv', 'hierarchy -top equiv', 'opt_clean',
               'equiv_struct -fwd -icells', 'equiv_simple -seq 2', 'equiv_struct -fwd -icells', 'equiv_induct -seq 2',
               'equiv_status', 'equiv_status -assert']
    else:
        ys += ['setundef -undriven -zero', 'miter -equiv -flatten gold gate miter', 'hierarchy -top miter',
               'opt_expr', 'opt_clean']
        ys += ['setundef -init -zero', 'dffunmap', 'opt_clean', 'techmap', 'opt_clean', 'aigmap', 'opt_clean',
               'stat', 'write_aiger -zinit -map miter.map miter.aig',
               'design -reset', 'read_verilog -sv abc_dummy.v', 'hierarchy -top abc_dummy', 'proc', 'techmap',
               'abc -script +read_aiger,miter.aig;strash;print_stats;pdr,-v;write_status,%s.abc.txt' % name]
        open('abc_dummy.v', 'w').write('module abc_dummy(input a, input b, output y); assign y = a ^ b; endmodule\n')
    open(name + '.ys', 'w', encoding='utf-8').write('\n'.join(ys) + '\n')
    yosys = os.environ.get('YOSYS') or shutil.which('yowasp-yosys') or shutil.which('yosys')
    if not yosys:
        sys.exit('找不到 yosys:pip install yowasp-yosys,或用环境变量 YOSYS 指给它')
    with open(name + '.log', 'w', encoding='utf-8', errors='replace') as lf:
        rc = subprocess.call([yosys, '-q', '-l', name + '.log.full', '-s', name + '.ys'], stdout=lf, stderr=subprocess.STDOUT)
    full = open(name + '.log.full', encoding='utf-8', errors='replace').read() if os.path.exists(name + '.log.full') else ''
    status = ''
    if not pdr:
        for line in full.splitlines():
            if 'are proven and' in line:
                status = line.strip()
    else:
        st = open(name + '.abc.txt').read().split('\n') if os.path.exists(name + '.abc.txt') else ['']
        latches = [l.strip() for l in full.splitlines() if 'Number of cells' in l or '$_DFF' in l or '$_FF_' in l][-2:]
        status = 'ABC: %s | %s' % (st[0].strip() or '(没有结果)', ' / '.join(latches))
        # 「ABC output file does not contain a module」是借 abc 命令跑 PDR 的副作用(脚本没写回网表),不算失败
        rc = 0 if st[0].startswith('snl_UNSAT') else 1
    print('%s: rc=%d %s(%s)' % (name, rc, status, wd))
    return rc


if __name__ == '__main__':
    sys.exit(main())
