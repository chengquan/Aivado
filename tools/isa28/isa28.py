#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
isa28 —— RV32IM(+Zicsr/Zifencei/priv/A) 28-bit 重编码 + 取指字(64-bit) SECDED
================================================================================
原理:RV32 每条指令的真实信息量 ≤25 bit(最重的 LUI/JAL/分支类)。
按"变长类别标签(前缀码) + 字段搬运"重编码后,每条指令只占 [31:4] 的 28 bit,
低 4 位腾出为校验位容器。一个取指字(64 bit = 2 条指令)有 8 个容器位,
其中 7 位构成 SECDED(纠 1 位、检 2 位,数据 56 bit 只需 6+1 位),1 位恒 0 备用。

零增位:每条指令仍占 32-bit 槽,地址/跳转目标/代码布局完全不变。
零改编译器:标准 gcc 产物 → 本工具链接后转码;硬件在 fetch 出口逆映射还原。

用法:
  python3 isa28.py verify <elf...|目录>       # 转码→逆转码 round-trip 位精确验证
  python3 isa28.py inject <elf>               # 故障注入:单位翻转全纠、双位翻转全检
  python3 isa28.py transcode <elf> <out.elf>  # 写回模式:CODE 段原位转码(供 ISA28 硬件)
  python3 isa28.py untranscode <elf> <out.elf># 逆向:转码 ELF 还原标准编码(供 objdump 调试)
"""
import struct, subprocess, sys, os, random, collections

def _find_objcopy():
    """定位 riscv objcopy —— **两套三元组都认**,顺序:$RV 前缀 → PATH → xPack 常见安装位置。

    ★为什么不能写死 `OBJCOPY = "riscv64-unknown-elf-objcopy"`:
      仓库里【两套三元组并存】—— 装 xPack(`riscv-none-elf-`)的机器上,
      `tb/tb_isa28/build_run_isa28.sh` 会直接 FileNotFoundError,整个 ISA28 仿真台跑不起来。
      `sdk/baremetal/riscv_env.sh` 早就按这个顺序找了(它的文件头写着 35 个脚本用前者、
      6 个用后者),这里只是没跟上。$RV 是那个脚本导出的带路径前缀,优先认它。
    """
    import glob as _glob
    import os as _os
    import shutil as _shutil
    rv = _os.environ.get("RV")
    if rv:
        c = rv + "objcopy"
        if _os.path.exists(c) or _shutil.which(c):
            return c
    for t in ("riscv64-unknown-elf", "riscv-none-elf", "riscv64-elf", "riscv32-unknown-elf"):
        if _shutil.which(t + "-objcopy"):
            return t + "-objcopy"
    for pat in ("~/opt/xpack-riscv-none-elf-gcc-*/bin/riscv-none-elf-objcopy",
                "/opt/xpack-riscv-none-elf-gcc-*/bin/riscv-none-elf-objcopy"):
        g = sorted(_glob.glob(_os.path.expanduser(pat)))
        if g:
            return g[-1]
    #   找不到就仍返回主流惯例名,让报错信息里出现一个人认得的名字
    return "riscv64-unknown-elf-objcopy"


OBJCOPY = _find_objcopy()
NOP = 0x00000013          # 奇数条指令时的补齐

# ---------------------------------------------------------------- 类别表 --
# (名字, tag, tag位宽, 还原模板, 信息位位置表[MSB在前], 匹配谓词)
# 不变式:tag位宽 + len(位置表) ≤ 28;模板位 ∪ 信息位 == 原指令(可逆的充要条件)
B25 = list(range(31, 6, -1))                      # [31:7] 共 25 位

def _f3(w):  return (w >> 12) & 7
def _f7(w):  return (w >> 25) & 0x7f
def _rd(w):  return (w >> 7) & 0x1f

CLASSES = [
  ("LUI",    0b000,      3, 0x00000037, B25,
     lambda w: w & 0x7f == 0x37),
  ("AUIPC",  0b001,      3, 0x00000017, B25,
     lambda w: w & 0x7f == 0x17),
  ("JAL",    0b010,      3, 0x0000006f, B25,
     lambda w: w & 0x7f == 0x6f),
  ("BRANCH", 0b011,      3, 0x00000063, B25,
     lambda w: w & 0x7f == 0x63 and _f3(w) in (0, 1, 4, 5, 6, 7)),
  ("LOAD",   0b100,      3, 0x00000003, B25,
     lambda w: w & 0x7f == 0x03 and _f3(w) in (0, 1, 2, 4, 5)),
  ("OPIMM",  0b101,      3, 0x00000013, B25,
     lambda w: w & 0x7f == 0x13 and _f3(w) not in (1, 5)),
  ("CSR",    0b110,      3, 0x00000073, B25,
     lambda w: w & 0x7f == 0x73 and _f3(w) != 0),
  ("STORE",  0b1110,     4, 0x00000023,
     list(range(31, 14, -1)) + [13, 12] + list(range(11, 6, -1)),   # 24 位
     lambda w: w & 0x7f == 0x23 and _f3(w) <= 2),
  ("JALR",   0b111100,   6, 0x00000067,
     list(range(31, 14, -1)) + list(range(11, 6, -1)),              # 22 位
     lambda w: w & 0x7f == 0x67 and _f3(w) == 0),
  ("AMO",    0b111101,   6, 0x0000202f,
     list(range(31, 14, -1)) + list(range(11, 6, -1)),              # 22 位
     lambda w: w & 0x7f == 0x2f and _f3(w) == 2),
  ("OP",     0b111110,   6, 0x00000033,
     [30, 25] + list(range(24, 6, -1)),                             # 20 位
     lambda w: w & 0x7f == 0x33 and _f7(w) in (0x00, 0x20, 0x01)),
  ("SHIFTI", 0b1111110,  7, 0x00001013,
     [30] + list(range(24, 14, -1)) + [14] + list(range(11, 6, -1)),# 17 位
     lambda w: w & 0x7f == 0x13 and (
         (_f3(w) == 1 and _f7(w) == 0) or (_f3(w) == 5 and _f7(w) in (0, 0x20)))),
  ("SYS",    0b11111110, 8, 0x00000073,
     list(range(31, 14, -1)),                                       # 17 位
     lambda w: w & 0x7f == 0x73 and _f3(w) == 0 and _rd(w) == 0),
  ("FENCE",  0b11111111, 8, 0x0000000f,
     list(range(31, 19, -1)) + [12],                                # 13 位
     lambda w: w & 0x7f == 0x0f and _f3(w) in (0, 1)
               and (w & 0x000fef80) == 0),   # rs1[19:15]=rd[11:7]=0, f3高2位[14:13]=0
]
for _n, _t, _tl, _tp, _bits, _m in CLASSES:            # 结构自检
    assert _tl + len(_bits) <= 28, _n
    assert len(set(_bits)) == len(_bits), _n

# ------------------------------------------------------------ 28-bit 编解码 --
def encode28(w):
    """标准 32-bit 指令 → (28-bit 新编码, 类名);不可编码返回 (None, 原因)"""
    for name, tag, tl, tpl, bits, match in CLASSES:
        if match(w):
            code = 0
            for p in bits:
                code = (code << 1) | ((w >> p) & 1)
            n = len(bits)
            return (tag << (28 - tl)) | (code << (28 - tl - n)), name
    return None, "0x%08x" % w

def decode28(v):
    """28-bit 新编码 → 标准 32-bit 指令(逆映射,对应 RTL 组合逻辑)"""
    for name, tag, tl, tpl, bits, match in CLASSES:
        if v >> (28 - tl) == tag:
            n = len(bits)
            pad = v & ((1 << (28 - tl - n)) - 1)
            if pad:
                raise ValueError("pad!=0 in %s: %07x" % (name, v))
            code = (v >> (28 - tl - n)) & ((1 << n) - 1)
            w = tpl
            for i, p in enumerate(bits):
                w |= ((code >> (n - 1 - i)) & 1) << p
            return w
    raise ValueError("bad tag: %07x" % v)

# ------------------------------------------- 64-bit 取指字 SECDED(56 数据位) --
# 逻辑码字位 0..63:0=总奇偶,{1,2,4,8,16,32}=Hamming 校验,63=恒0备用,其余 56=数据。
# 物理映射:两条指令的 [3:0] 共 8 位放 奇偶+6校验+备用,数据顺次填入两个 [31:4]。
_CHK = (1, 2, 4, 8, 16, 32)
_DATA_SLOTS = [j for j in range(1, 63) if j not in _CHK]            # 56 个
_PHYS = {0: 0}                                                      # 奇偶→inst0[0]
for _i, _c in enumerate(_CHK):
    _PHYS[_c] = (1, 2, 3, 32, 33, 34)[_i]                           # 校验位容器
_PHYS[63] = 35                                                      # 备用位→inst1[3]
_dp = [p for p in list(range(4, 32)) + list(range(36, 64))]         # 数据容器
for _i, _s in enumerate(_DATA_SLOTS):
    _PHYS[_s] = _dp[_i]

def secded_encode(a28, b28):
    """两条 28-bit 编码 → 含 SECDED 的物理 64-bit 取指字 (低字, 高字)"""
    d = a28 | (b28 << 28)
    log = [0] * 64
    for i, s in enumerate(_DATA_SLOTS):
        log[s] = (d >> i) & 1
    for c in _CHK:
        log[c] = 0
        x = 0
        for j in range(1, 64):
            if j & c and j != c:
                x ^= log[j]
        log[c] = x
    p = 0
    for j in range(1, 64):
        p ^= log[j]
    log[0] = p
    phys = 0
    for j in range(64):
        phys |= log[j] << _PHYS[j]
    return phys & 0xffffffff, phys >> 32

def secded_decode(p0, p1):
    """物理取指字 → (a28, b28, 状态) 状态: ok/corrected/uncorrectable"""
    phys = p0 | (p1 << 32)
    log = [(phys >> _PHYS[j]) & 1 for j in range(64)]
    syn = 0
    for j in range(1, 64):
        if log[j]:
            syn ^= j
    par = 0
    for j in range(64):
        par ^= log[j]
    status = "ok"
    if syn == 0 and par == 0:
        pass
    elif par == 1:                      # 单位错(syn=0 时错在奇偶位本身)
        log[syn] ^= 1
        status = "corrected"
    else:
        return None, None, "uncorrectable"
    if log[63]:
        return None, None, "uncorrectable"      # 备用位恒 0 被破坏且未被纠
    d = 0
    for i, s in enumerate(_DATA_SLOTS):
        d |= log[s] << i
    return d & ((1 << 28) - 1), d >> 28, status

# ------------------------------------------------------------------ 工具流 --
def text_words(elf):
    """取 ELF 的 .text 为 32-bit 字表。拿不到时**明确报错**,不返回 None。

    ★拿不到就抛异常,不 `return None`:否则调用方(tb/tb_isa28/gen_vectors.py)直接
      `len(ws)` → 深处一个 `TypeError: object of type 'NoneType' has no len()`,
      完全看不出真因是"那个 ELF 不存在"。静默的 None 比异常难查得多。
    """
    if not os.path.exists(elf):
        raise FileNotFoundError(
            "ISA28 取向量需要这个 ELF,但它不在:%s\n"
            "  它是构建产物、按仓库政策不入库。先编出来,或改用 build/ 里现有的 ELF "
            "(tb/tb_isa28/gen_vectors.py 会自动回退)。" % elf)
    r = subprocess.run([OBJCOPY, "-O", "binary", "-j.text", elf, "/dev/stdout"],
                       capture_output=True)
    raw = r.stdout
    if not raw:
        raise RuntimeError(
            "%s 里取不到 .text(objcopy=%s,stderr=%s)"
            % (elf, OBJCOPY, (r.stderr or b"").decode("utf-8", "replace")[:200]))
    if len(raw) % 4:
        raw = raw[: len(raw) - len(raw) % 4]
    ws = list(struct.unpack("<%dI" % (len(raw) // 4), raw))
    if len(ws) % 2:
        ws.append(NOP)
    return ws

def verify(paths):
    elfs = []
    for p in paths:
        if os.path.isdir(p):
            elfs += sorted(os.path.join(p, f) for f in os.listdir(p) if f.endswith(".elf"))
        else:
            elfs.append(p)
    mix = collections.Counter()
    tot_pair = tot_ok = 0
    dirty = []
    for elf in elfs:
        ws = text_words(elf)
        if ws is None:
            continue
        bad = None
        pairs = 0
        for i in range(0, len(ws), 2):
            a, ca = encode28(ws[i])
            b, cb = encode28(ws[i + 1])
            if a is None or b is None:
                bad = (i * 4, ca if a is None else cb)
                break
            p0, p1 = secded_encode(a, b)
            a2, b2, st = secded_decode(p0, p1)
            assert st == "ok" and a2 == a and b2 == b
            assert decode28(a2) == ws[i] and decode28(b2) == ws[i + 1], \
                "round-trip FAIL @%s+0x%x" % (elf, i * 4)
            mix[ca] += 1
            mix[cb] += 1
            pairs += 1
        if bad:
            dirty.append((os.path.basename(elf), bad[0], bad[1]))
        else:
            tot_ok += 1
            tot_pair += pairs
    print("ELF 全通过 %d/%d  取指字 %d  指令 %d  (位精确 round-trip + SECDED 编解码)"
          % (tot_ok, len(elfs), tot_pair, tot_pair * 2))
    print("类别分布:", ", ".join("%s:%d" % kv for kv in mix.most_common()))
    if dirty:
        print("\n含不可编码字的 ELF(%d 个,.text 混有数据,需代码/数据边界表):" % len(dirty))
        for name, off, word in dirty[:10]:
            print("  %-32s .text+0x%-6x %s" % (name, off, word))

def inject(elf, n_pairs=200, n_double=2000):
    ws = text_words(elf)
    pairs = [(ws[i], ws[i + 1]) for i in range(0, min(len(ws), n_pairs * 2), 2)]
    rng = random.Random(996)
    ok1 = ok2 = 0
    for w0, w1 in pairs:
        a, _ = encode28(w0)
        b, _ = encode28(w1)
        if a is None or b is None:
            continue
        p0, p1 = secded_encode(a, b)
        phys = p0 | (p1 << 32)
        for bit in range(64):                     # 单位翻转:64 位置全扫
            f = phys ^ (1 << bit)
            a2, b2, st = secded_decode(f & 0xffffffff, f >> 32)
            assert st == "corrected" and a2 == a and b2 == b, \
                "单位纠错 FAIL bit=%d" % bit
            ok1 += 1
        for _ in range(n_double // len(pairs) + 1):  # 双位翻转:随机抽样
            i, j = rng.sample(range(64), 2)
            f = phys ^ (1 << i) ^ (1 << j)
            _, _, st = secded_decode(f & 0xffffffff, f >> 32)
            assert st == "uncorrectable", "双位检测 FAIL %d,%d" % (i, j)
            ok2 += 1
    print("故障注入: 单位翻转 %d 例全部纠正还原,双位翻转 %d 例全部检出" % (ok1, ok2))

def transcode(elf_in, elf_out, skips=None, lenient=False):
    """CODE 段原位转码写回:每 64-bit 取指字重排为 2×28bit 编码 + SECDED。
    约束:段 VMA 与大小均须 8B 对齐(link.ld 已加 ALIGN(8));段内须纯指令,
    唯一例外是对齐产生的 0x00000000 填充字,替换为 NOP 后编码。
    skips={段名:[(起,止)字节偏移]}:段内已知数据洞(如内核镜像头),8B 对齐,
    洞内保持原始字节不转码——前提:洞内容永不被取指(预取扫过仅计数噪声)。"""
    out = subprocess.run([OBJCOPY.replace("objcopy", "objdump"), "-h", elf_in],
                         capture_output=True, text=True).stdout
    secs, lines = [], out.splitlines()
    for i, ln in enumerate(lines):
        parts = ln.split()
        if len(parts) >= 7 and parts[0].isdigit() and "CODE" in lines[i + 1]:
            secs.append((parts[1], int(parts[2], 16), int(parts[3], 16),
                         int(parts[5], 16)))          # (名, 大小, VMA, 文件偏移)
    blob = bytearray(open(elf_in, "rb").read())
    tot = pad = 0
    lenient_pairs = []
    for name, size, vma, foff in secs:
        assert vma % 8 == 0, "%s VMA 未 8B 对齐" % name
        if size % 8 == 4 and lenient:
            # 宽容:孤尾半对(默认链接脚本无 ALIGN(8) 的用户 ELF)——尾字留原不转,
            # 若真被取指执行 = fatal 报警(fail-safe);整对部分正常保护。
            print("★宽容:%s 尾部 4B 留原(size%%8==4)" % name)
            size -= 4
        assert size % 8 == 0, "%s 大小未 8B 对齐(link.ld 需 ALIGN(8))" % name
        sk = (skips or {}).get(name, [])
        for s0, e0 in sk:
            assert s0 % 8 == 0 and e0 % 8 == 0, "%s skip [%x,%x) 未 8B 对齐" % (name, s0, e0)
        nskip = 0
        for off in range(foff, foff + size, 8):
            rel = off - foff
            if any(s0 <= rel < e0 for s0, e0 in sk):
                nskip += 1
                continue
            w0, w1 = struct.unpack_from("<II", blob, off)
            if w0 == 0: w0, pad = NOP, pad + 1
            if w1 == 0: w1, pad = NOP, pad + 1
            a, ca = encode28(w0)
            b, cb = encode28(w1)
            if lenient and (a is None or b is None):
                # 宽容模式:整对留原始字节(如 glibc 的 RVV mem* 变体——hwcap 分发
                # 死代码,永不取指)。留原对若真被执行=fatal 兜底,fail-safe 不破。
                lenient_pairs.append((name, off - foff, ca if a is None else cb))
                continue
            assert a is not None and b is not None, \
                "%s+0x%x 不可编码: %s" % (name, off - foff, ca if a is None else cb)
            p0, p1 = secded_encode(a, b)
            struct.pack_into("<II", blob, off, p0, p1)
            tot += 2
    open(elf_out, "wb").write(blob)
    print("转码 %s → %s: %d 条指令(零填充→NOP %d 字), CODE 段 %s"
          % (elf_in, elf_out, tot, pad, "/".join(s[0] for s in secs)))
    if lenient_pairs:
        print("★宽容跳过 %d 对(不可编码,留原):" % len(lenient_pairs)
              + " ".join("%s+0x%x(%s)" % t for t in lenient_pairs[:8]))

def untranscode(elf_in, elf_out):
    """逆向:把转码 ELF 的 CODE 段还原为标准 RV32 编码,产物可用 objdump 反汇编。
    顺带校验 SECDED(有单位错会纠正并报告;双位错报址退出)。"""
    out = subprocess.run([OBJCOPY.replace("objcopy", "objdump"), "-h", elf_in],
                         capture_output=True, text=True).stdout
    secs, lines = [], out.splitlines()
    for i, ln in enumerate(lines):
        parts = ln.split()
        if len(parts) >= 7 and parts[0].isdigit() and "CODE" in lines[i + 1]:
            secs.append((parts[1], int(parts[2], 16), int(parts[3], 16),
                         int(parts[5], 16)))
    blob = bytearray(open(elf_in, "rb").read())
    tot = fixed = 0
    for name, size, vma, foff in secs:
        for off in range(foff, foff + size, 8):
            p0, p1 = struct.unpack_from("<II", blob, off)
            a, b, st = secded_decode(p0, p1)
            assert st != "uncorrectable", "%s+0x%x 双位错,无法还原" % (name, off - foff)
            if st == "corrected":
                fixed += 1
            struct.pack_into("<II", blob, off, decode28(a), decode28(b))
            tot += 2
    open(elf_out, "wb").write(blob)
    print("还原 %s → %s: %d 条指令(途中纠正单位错 %d 处)" % (elf_in, elf_out, tot, fixed))

if __name__ == "__main__":
    if len(sys.argv) < 3 or sys.argv[1] not in ("verify", "inject", "transcode", "untranscode"):
        print(__doc__)
        sys.exit(1)
    if sys.argv[1] == "verify":
        verify(sys.argv[2:])
    elif sys.argv[1] == "transcode":
        skips = {}
        lenient = False
        for a in sys.argv[4:]:
            if a == "--lenient":
                lenient = True
            elif a.startswith("--skip"):
                sec, s0, e0 = a.split("=", 1)[1].split(":") if "=" in a else (None, None, None)
                assert sec, "--skip=段名:起:止(十六进制)"
                skips.setdefault(sec, []).append((int(s0, 0), int(e0, 0)))
        transcode(sys.argv[2], sys.argv[3], skips or None, lenient)
    elif sys.argv[1] == "untranscode":
        untranscode(sys.argv[2], sys.argv[3])
    else:
        inject(sys.argv[2])
