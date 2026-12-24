#!/usr/bin/env python3
"""Generate verbatim Yosys-BTOR2 Lean 4 definitions from unmodified Aivado RTL."""
import hashlib
import json
import os
import subprocess
from pathlib import Path

# Paths: the RTL and the Lean module are found relative to this file (formal/rtl/guard_bridge/).
#   YOSYS              yosys binary (default: "yosys" on PATH; the committed extracts used 0.71+243)
#   GUARD_BRIDGE_OUT   where the .btor2 files and the Lean snippet go (default: ./yosys_out)
HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
YOSYS = os.environ.get("YOSYS", "yosys")
FINAL_SRC = REPO / "src" / "operator"
OUT_DIR = Path(os.environ.get("GUARD_BRIDGE_OUT", HERE / "yosys_out"))
OUT_DIR.mkdir(parents=True, exist_ok=True)


def sha256_file(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def parse_btor2(path: Path):
    sorts, nodes, outputs, inputs, nexts = {}, {}, {}, {}, {}
    for line in path.read_text(encoding="utf-8").splitlines():
        raw = line.strip()
        if not raw or raw.startswith(";"):
            continue
        comment = ""
        if ";" in raw:
            raw, comment = raw.split(";", 1)
            raw, comment = raw.strip(), comment.strip()
        toks = raw.split()
        nid, op = int(toks[0]), toks[1]
        if op == "sort":
            sorts[nid] = int(toks[3])
        elif op == "input":
            sid = int(toks[2])
            name = toks[3] if len(toks) > 3 else f"in_{nid}"
            nodes[nid] = ("input", sid, [], name, comment)
            inputs[nid] = name
        elif op == "state":
            sid = int(toks[2])
            name = toks[3] if len(toks) > 3 else f"st_{nid}"
            nodes[nid] = ("state", sid, [], name, comment)
        elif op == "const":
            nodes[nid] = ("const", int(toks[2]), [toks[3]], "", comment)
        elif op == "output":
            outputs[toks[3] if len(toks) > 3 else f"out_{nid}"] = int(toks[2])
        elif op == "next":
            nexts[int(toks[3])] = int(toks[4])
        elif op == "init":
            pass
        elif op == "slice":
            nodes[nid] = ("slice", int(toks[2]), [int(toks[3]), int(toks[4]), int(toks[5])],
                          toks[6] if len(toks) > 6 else "", comment)
        elif op in ("uext", "sext"):
            nodes[nid] = (op, int(toks[2]), [int(toks[3]), int(toks[4])],
                          toks[5] if len(toks) > 5 else "", comment)
        elif op in ("not", "redor", "redand", "neg"):
            nodes[nid] = (op, int(toks[2]), [int(toks[3])],
                          toks[4] if len(toks) > 4 else "", comment)
        elif op in ("and", "or", "xor", "eq", "neq", "ugt", "ugte", "ult", "ulte",
                    "add", "sub", "mul", "concat", "sll", "srl"):
            nodes[nid] = (op, int(toks[2]), [int(toks[3]), int(toks[4])],
                          toks[5] if len(toks) > 5 else "", comment)
        elif op == "ite":
            nodes[nid] = ("ite", int(toks[2]), [int(toks[3]), int(toks[4]), int(toks[5])],
                          toks[6] if len(toks) > 6 else "", comment)
    return sorts, nodes, outputs, inputs, nexts


def collect_cone(roots, nodes, stop_ids=()):
    visited, order, stop_set = set(), [], set(stop_ids)

    def dfs(nid):
        if nid in visited:
            return
        visited.add(nid)
        if nid in stop_set:
            order.append(nid)
            return
        op, sid, args, _, _ = nodes[nid]
        if op in ("input", "state", "const"):
            order.append(nid)
            return
        if op in ("slice", "uext", "sext", "not", "redor", "redand", "neg"):
            dfs(args[0])
        elif op in ("and", "or", "xor", "eq", "neq", "ugt", "ugte", "ult", "ulte",
                    "add", "sub", "mul", "concat", "sll", "srl"):
            dfs(args[0])
            dfs(args[1])
        elif op == "ite":
            dfs(args[0])
            dfs(args[1])
            dfs(args[2])
        else:
            raise ValueError(f"Unhandled op {op} at {nid}")
        order.append(nid)

    for r in roots:
        dfs(r)
    return order


def lean_rhs(nid, sorts, nodes, var_map):
    op, sid, args, _, _ = nodes[nid]
    w = sorts[sid]
    ref = lambda i: var_map.get(i, f"n{i}")
    if op == "const":
        val = int(args[0], 2)
        return f"BitVec.ofNat {w} {val}"
    if op == "slice":
        src, hi, lo = args
        return f"BitVec.extractLsb' {lo} {hi - lo + 1} {ref(src)}"
    if op == "uext":
        src, _ = args
        return f"BitVec.zeroExtend {w} {ref(src)}"
    if op == "not":
        return f"~~~{ref(args[0])}"
    if op == "redor":
        sw = sorts[nodes[args[0]][1]]
        return f"(if {ref(args[0])} != BitVec.ofNat {sw} 0 then (1#1) else (0#1))"
    if op == "and":
        return f"({ref(args[0])} &&& {ref(args[1])})"
    if op == "or":
        return f"({ref(args[0])} ||| {ref(args[1])})"
    if op == "xor":
        return f"({ref(args[0])} ^^^ {ref(args[1])})"
    if op == "eq":
        return f"(if {ref(args[0])} == {ref(args[1])} then (1#1) else (0#1))"
    if op == "ugt":
        return f"(if BitVec.ult {ref(args[1])} {ref(args[0])} then (1#1) else (0#1))"
    if op == "ult":
        return f"(if BitVec.ult {ref(args[0])} {ref(args[1])} then (1#1) else (0#1))"
    if op == "ulte":
        return f"(if BitVec.ule {ref(args[0])} {ref(args[1])} then (1#1) else (0#1))"
    if op == "add":
        return f"({ref(args[0])} + {ref(args[1])})"
    if op == "sub":
        return f"({ref(args[0])} - {ref(args[1])})"
    if op == "mul":
        return f"({ref(args[0])} * {ref(args[1])})"
    if op == "concat":
        return f"BitVec.append {ref(args[0])} {ref(args[1])}"
    if op == "ite":
        return f"(if {ref(args[0])} == (1#1) then {ref(args[1])} else {ref(args[2])})"
    raise ValueError(f"Unsupported op {op} at {nid}")


def emit_cone_body(cone, sorts, nodes, var_map, indent="  "):
    lines = []
    for nid in cone:
        if nid in var_map:
            continue
        w = sorts[nodes[nid][1]]
        rhs = lean_rhs(nid, sorts, nodes, var_map)
        lines.append(f"{indent}let n{nid} : BitVec {w} := {rhs}")
    return "\n".join(lines)


def emit_mx_def(btor_path: Path, fn_name: str, has_fmt: bool):
    sorts, nodes, outputs, inputs, nexts = parse_btor2(btor_path)
    err_st = nodes[outputs["err"]][2][1]
    gosr_st = nodes[nodes[outputs["go"]][2][0]][2][1]
    busy_node = [k for k, v in nodes.items() if v[3] == "busy"][0]
    busy_st = nodes[nodes[busy_node][2][0]][2][1]
    done_st = nodes[outputs["done"]][2][1]
    roots = [outputs["cfg_bad"], outputs["cfg_bad_dw"], outputs["cfg_bad_al"],
             nexts[err_st], nexts[gosr_st], nexts[busy_st]]
    cone = collect_cone(roots, nodes, stop_ids=(err_st, gosr_st, busy_st, done_st))
    in_by_name = {v: k for k, v in inputs.items()}
    var_map = {
        in_by_name["K"]: "K",
        in_by_name["N"]: "N",
        in_by_name["act_base"]: "act_base",
        in_by_name["wt_base"]: "wt_base",
        in_by_name["out_base"]: "out_base",
        in_by_name["act_gstride"]: "act_gstride",
        in_by_name["act_tstride"]: "act_tstride",
        in_by_name["out_gstride"]: "out_gstride",
        in_by_name["out_tstride"]: "out_tstride",
        in_by_name["rst_n"]: "rst_n",
        in_by_name["start"]: "start",
        err_st: "err_q",
        gosr_st: "go_sr_q",
        busy_st: "busy_q",
        done_st: "done_q",
    }
    if has_fmt:
        var_map[in_by_name["fmt"]] = "fmt"
    params = "(K N act_base wt_base out_base act_gstride act_tstride out_gstride out_tstride : BitVec 32) "
    if has_fmt:
        params += "(fmt "
    else:
        params += "("
    params += "rst_n start busy_q err_q done_q : BitVec 1) (go_sr_q : BitVec 2)"
    ref = lambda i: var_map.get(i, f"n{i}")
    body = emit_cone_body(cone, sorts, nodes, var_map)
    ret = (f"  {{ cfg_bad := {ref(outputs['cfg_bad'])}, cfg_bad_dw := {ref(outputs['cfg_bad_dw'])}, "
           f"cfg_bad_al := {ref(outputs['cfg_bad_al'])}, err_next := {ref(nexts[err_st])}, "
           f"go_sr_next := {ref(nexts[gosr_st])}, busy_next := {ref(nexts[busy_st])} }}")
    return f"def {fn_name} {params} : MxYosysOut :=\n{body}\n{ret}\n", len(cone)


def emit_gemm_defs(btor_path: Path):
    sorts, nodes, outputs, inputs, nexts = parse_btor2(btor_path)
    stop_regs = [outputs[nm] for nm in ("m", "k", "n", "heads", "act_per_wt_minus1", "bias_en")]
    st_wt, st_mrows, st_dat = outputs["wt_rows_need"], outputs["m_rows_s"], outputs["dat_rows_need"]
    var_base = {
        outputs["heads"]: "heads",
        outputs["act_per_wt_minus1"]: "apw_m1",
        outputs["m"]: "m",
        outputs["k"]: "k",
        outputs["n"]: "n",
        outputs["bias_en"]: "bias_en",
    }
    c1 = collect_cone([nexts[st_wt], nexts[st_mrows]], nodes, stop_ids=stop_regs)
    c2 = collect_cone([nexts[st_dat]], nodes, stop_ids=stop_regs + [st_mrows])
    c3 = collect_cone([outputs["start_ok"]], nodes, stop_ids=stop_regs + [st_wt, st_dat])

    b1 = emit_cone_body(c1, sorts, nodes, var_base)
    vm2 = dict(var_base); vm2[st_mrows] = "m_rows_s"
    b2 = emit_cone_body(c2, sorts, nodes, vm2)
    vm3 = dict(var_base); vm3[st_wt] = "wt_rows_need"; vm3[st_dat] = "dat_rows_need"
    b3 = emit_cone_body(c3, sorts, nodes, vm3)

    code = (
        f"def gemmYosysStage1 (apw_m1 : BitVec 8) (m k n : BitVec 16) : BitVec 30 × BitVec 25 :=\n"
        f"{b1}\n  (n{nexts[st_wt]}, n{nexts[st_mrows]})\n\n"
        f"def gemmYosysStage2 (k : BitVec 16) (m_rows_s : BitVec 25) : BitVec 38 :=\n"
        f"{b2}\n  n{nexts[st_dat]}\n\n"
        f"def gemmYosysStartOk (heads : BitVec 8) (m k n : BitVec 16) (bias_en : BitVec 1) "
        f"(wt_rows_need : BitVec 30) (dat_rows_need : BitVec 38) : BitVec 1 :=\n"
        f"{b3}\n  n{outputs['start_ok']}\n"
    )
    return code, (len(c1), len(c2), len(c3))


def main():
    mx256, n256 = emit_mx_def(OUT_DIR / "mx_fsm_rd256.btor2", "mxFsmYosysStep256", has_fmt=False)
    mx512, n512 = emit_mx_def(OUT_DIR / "mx_fsm_rd512.btor2", "mxFsmYosysStep512", has_fmt=True)
    gemm, ng = emit_gemm_defs(OUT_DIR / "gemm_shell_t16.btor2")
    out = (
        "-- AUTO-GENERATED BY extract_yosys_btor.py FROM YOSYS 0.71+243 BTOR2\n"
        "structure MxYosysOut where\n"
        "  cfg_bad : BitVec 1\n"
        "  cfg_bad_dw : BitVec 1\n"
        "  cfg_bad_al : BitVec 1\n"
        "  err_next : BitVec 1\n"
        "  go_sr_next : BitVec 2\n"
        "  busy_next : BitVec 1\n\n"
        + mx256 + "\n" + mx512 + "\n" + gemm
    )
    (OUT_DIR / "yosys_extracts_snippet.lean").write_text(out, encoding="utf-8")
    print(f"Wrote yosys_extracts_snippet.lean (mx256={n256} nodes, mx512={n512} nodes, gemm={ng} nodes)")
    print(out[:2500])
    print("...")
    print(out[-2000:])


if __name__ == "__main__":
    main()
