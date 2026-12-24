#!/usr/bin/env python3
# gen_ops.py -- generate the Aivado operator-driver library (C) from a declarative CSR-contract spec.
#   This is the first of the two codegen levels: the operator library (mvm_tile / hw_softmax / run_ln /
#   hw_elem / run_ci8 / run_pool ...) is generated from each operator's CSR register map + a standard
#   driver profile; models/gen_firmware.py then generates the model .c that CALLS this library.
#
#   An op spec captures the *hardware contract*: which operator (register file scripts/csr/specs/<op>.json),
#   which named register gets which value (a C expression over the driver args + derived locals), the
#   START (sub-function) and the done-poll. The driver boilerplate (PROF timing, done-poll loop,
#   cache/settle barriers) is standardized by the generator via one of four profiles:
#     matrix  : <regs> START -> PB(poll) done-poll PE -> settle -> return to>0?0:1
#     conv    : PB(setup) dcache_flush <regs> START PE | PB(run) poll PE | PB(fini) dcache_invalidate PE
#     conv_pc : PB(all) flush | <regs> | PB(hw) START poll | invalidate
#     pool    : PB(all) dcache_flush <regs> START poll dcache_invalidate PE(all)
#   Register access is <OP>_WR(REG, v) / <OP>_START(sf) / <OP>_DONE() from acc_csr.h + <op>_csr.h (B4).
#   Optional "fmt": {"act": .., "wt": .., "out": ..} (format names of src/operator/common/fmt/acc_fmt.vh) makes the
#   driver write the FMT register before the other registers -- needed only for operators with more than one format
#   (gemm: FP16 / INT4 weights; mx: MXINT8 / MXFP4 / ...). Without it FMT keeps its reset value (the only format of a
#   single-format operator, or the CSR spec's fmt_reset).
#
#   usage: python gen_ops.py models/ops/cnn_ops.json -o sdk/baremetal/examples/acc_ops_gen.h
import re, json, os, argparse

_SPECS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "csr", "specs")
_ROLES = ("act", "wt", "out")


def _fmt_write(op):
    """FMT 写:{"act", "wt", "out"} 三个格式名 → <OP>_WR(FMT, ACC_FMT_WORD(...))。名字要是 acc_fmt.vh 里的格式。"""
    import sys
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "mx"))
    from mx_formats import ACC_FMT
    f, me = op["fmt"], op["op"].upper()
    bad = [r for r in _ROLES if f.get(r) not in ACC_FMT] + [k for k in f if k not in _ROLES]
    if bad:
        raise SystemExit("op %s: fmt 要给 act / wt / out 三个 acc_fmt.vh 里的格式名(有问题的:%s)" % (op["name"], ", ".join(bad)))
    return "    %s_WR(FMT, ACC_FMT_WORD(%s));" % (me, ", ".join("%s_FMT_%s" % (me, f[r]) for r in _ROLES))


def _sf(op, sf):
    """子功能:是该算子寄存器表里的子功能名(scripts/csr/specs/<op>.json 的 subfuncs)就写成 <OP>_SUBFUNC_<名>,
    否则原样当 C 表达式(例如 pool 的 method 参数)。"""
    spec = json.load(open(os.path.join(_SPECS, op + ".json"), encoding="utf-8"))
    names = {x["name"].upper() for x in spec.get("subfuncs", [])}
    return "%s_SUBFUNC_%s" % (op.upper(), sf) if sf in names else sf


def emit_op(op):
    me = op["op"]                     # 本驱动的主算子(寄存器表名,scripts/csr/specs/<名>.json)
    # csr 表项:[寄存器名, 表达式] 写主算子;[寄存器名, 表达式, 算子] 写别的算子(融合算子要写 convi8 和 dw 两个窗口);
    #   寄存器名写 "START" 表示起跑,表达式是子功能名(或 C 表达式)。
    def _wr(entry):
        reg, e = entry[0], entry[1]
        who = entry[2] if len(entry) == 3 else me
        if reg == "START":
            return "    %s_START(%s);" % (who.upper(), _sf(who, e))
        return "    %s_WR(%s, %s);" % (who.upper(), reg, e)
    L = []
    L.append("static %s %s(%s){" % (op.get("ret", "int"), op["name"], op["args"]))
    for s in op.get("prologue", []):        # e.g. g_nb++ (batch counter), emitted before derived
        L.append("    " + s)
    for d in op.get("derived", []):
        L.append("    " + d)
    # csr_first_only:同一层的多次调用之间【不变】的寄存器,只在首次调用写。
    #   融合算子一次调用只算一个输出通道组,一层要调用 NG 次,而 50 个 CSR 里有 43 个
    #   在组间是常量 —— 后续调用只写变化的 7 个 + 两个 start,从 51 次降到 8 次。
    #   ⚠ 与当年判负的 CSR_SHADOW 不是一回事:那个是每次写都做一次比较(实测反而慢
    #     1.8ms,因为 CSR 是 posted write 本来就便宜);这个是【静态分两条路径】,没有比较。
    #   写成生成器特性而不是在 JSON 里复制一份寄存器表 —— 复制会漂。
    first_writes = [_wr(x) for x in op.get("csr_first_only", [])]
    writes = [_fmt_write(op)] if "fmt" in op else []
    if first_writes:
        writes.append("    if(%s){" % op["first_cond"])
        writes += ["    " + w for w in first_writes]
        writes.append("    }")
    writes += [_wr(x) for x in op["csr"]]
    prof = op.get("prof"); to = op.get("timeout", "TO_POLL")
    onto = op.get("on_timeout")
    poll_op = op.get("poll_op", me)   # 等谁的 done(融合算子等 dw:它最后写回)
    poll = "int to=%s; uint32_t rd=0; while(rd!=1&&--to>0) rd=%s_DONE();" % (to, poll_op.upper())
    if op.get("poll_err"):
        #   起跑检查不过时寄存器文件置 err、不 busy、done 永远不来:看到这个就别再等满 timeout(dw 的配置检查接进了起跑检查)。
        #   退出时 to 置 0,走 on_timeout 那一支打 STATUS。
        poll = ("int to=%s; uint32_t rd=0; while(rd!=1&&--to>0){ uint32_t st=%s_RD(STATUS); "
                "if((st&ACC_ST_ERR)&&!(st&ACC_ST_BUSY)){ to=0; break; } rd=st&ACC_ST_DONE; }" % (to, poll_op.upper()))
    # ---- cache_guard:把默认的 cache 维护语句包进条件里 ----
    # 固件把 cache 维护提到【每层一次】时(g_cache_hoisted=1),算子驱动就不该每次调用都刷。
    # 板上实测过代价:depthwise 漏了这个字段,224 次组调用各刷一遍整块 dcache
    #   ≈ 4.5ms,占该算子全部 5.73ms 的八成 —— 比行流水本身贵四倍。
    def _cg(o, stmt):
        g = o.get("cache_guard")
        return ("if(%s) %s" % (g, stmt)) if g else stmt

    # 设了 cache_guard 却落在不发 cache 语句的 profile 上 = 静默无效,必须报错而不是忽略。
    #   (写 depthwise.json 时我就是这么被坑的:字段设了、生成的驱动照旧无条件 flush。)
    if op.get("cache_guard") and op["profile"] not in ("conv", "conv_pc", "pool"):
        raise SystemExit("op %s: cache_guard 在 profile=%s 下不生效(该 profile 不发 cache 语句)"
                         % (op["name"], op["profile"]))

    if op["profile"] == "matrix":
        L += writes
        L.append("    PB(%s); %s PE(%s,%s);" % (op["poll_label"], poll, prof, op["poll_label"]))
        for s in op.get("post", ["settle();"]):
            L.append("    " + s)
        if op.get("ret", "int") != "void":
            L.append("    return %s;" % op.get("retexpr", "to>0?0:1"))
    elif op["profile"] == "conv":
        L.append("    PB(_s);")
        for s in op.get("pre", [_cg(op, "dcache_flush();")]):
            L.append("    " + s)
        L += writes
        L.append("    PE(%s,_s);" % op["setup_prof"])
        L.append("    PB(_c); %s PE(%s,_c);" % (poll, prof))
        if onto:
            L.append("    if(to<=0){ %s }" % onto)
        L.append("    PB(_f);")
        for s in op.get("post", [_cg(op, "dcache_invalidate();")]):
            L.append("    " + s)
        L.append("    PE(%s,_f);" % op["fence_prof"])
    elif op["profile"] == "conv_pc":
        # per-channel convint8 (VGG): g_nb++ prologue; whole-op PB(_c) with sub-timed
        #   flush(g_tflush)/hw(g_thw, start reg inside)/inval(g_tinval); PE(p_conv,_c).
        L.append("    PB(_c);")
        _g = op.get("cache_guard")
        L.append("    PB(_f); %sdcache_flush(); PE(g_tflush,_f);"
                 % (("if(%s) " % _g) if _g else ""))
        L += writes
        st = op["start"]                       # [子功能] 或 [子功能, 算子]
        who = st[1] if len(st) == 2 else me
        L.append("    PB(_h); %s_START(%s);" % (who.upper(), _sf(who, st[0])))
        L.append("    " + poll)
        L.append("    PE(g_thw,_h);")
        if onto:
            L.append("    if(to<=0){ %s }" % onto)
        L.append("    PB(_i); %sdcache_invalidate(); PE(g_tinval,_i); PE(%s,_c);"
                 % ((("if(%s) " % _g) if _g else ""), prof))
    elif op["profile"] == "pool":
        L.append("    PB(_p);")
        for s in op.get("pre", [_cg(op, "dcache_flush();")]):
            L.append("    " + s)
        L += writes
        L.append("    " + poll)
        if onto:
            L.append("    if(to<=0){ %s }" % onto)
        for s in op.get("post", [_cg(op, "dcache_invalidate();")]):
            L.append("    " + s)
        L.append("    PE(%s,_p);" % prof)
    else:
        raise SystemExit("unknown profile %r for op %s" % (op["profile"], op["name"]))
    L.append("}")
    return "\n".join(L)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("spec")
    ap.add_argument("-o", "--out", required=True)
    a = ap.parse_args()
    S = json.load(open(a.spec, encoding="utf-8"))
    # 每个算子库自己的 include guard:早先都写死 ACC_OPS_GEN_H,
    #   同时 include 两个库时第二个会被整个跳过(表现为 run_dw 未声明)。
    guard = "ACC_OPS_" + re.sub(r"[^A-Za-z0-9]", "_",
                                os.path.splitext(os.path.basename(a.out))[0]).upper() + "_H"
    out = ["// GENERATED by models/gen_ops.py from %s -- DO NOT hand-edit." % os.path.basename(a.spec),
           "//   Aivado operator-driver library. Include AFTER bm.h + <model>_layout.h (needs TOUT/PIX/",
           "//   acc_csr.h (<OP>_WR / <OP>_START / <OP>_DONE) + PB/PE/settle/dcache from the model .c or a preamble header).",
           "#ifndef %s" % guard, "#define %s" % guard, ""]
    for op in S["ops"]:
        out.append(emit_op(op))
        out.append("")
    out.append("#endif // %s" % guard)
    open(a.out, "w", encoding="utf-8", newline="\n").write("\n".join(out) + "\n")
    print("generated %s: %d ops (%s) from %s" %
          (a.out, len(S["ops"]), ", ".join(o["name"] for o in S["ops"]), a.spec))

if __name__ == "__main__":
    main()
