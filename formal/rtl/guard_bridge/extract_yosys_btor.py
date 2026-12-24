#!/usr/bin/env python3
"""Run Yosys (read-only) on unmodified Aivado RTL and translate exact BTOR2 guard cones to Lean 4."""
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


def run_yosys(script: str) -> str:
    res = subprocess.run([YOSYS, "-q", "-p", script], capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"Yosys failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
    return res.stdout + res.stderr


def parse_btor2(path: Path):
    sorts = {}      # id -> width
    nodes = {}      # id -> (op, sort_id, args, name, comment)
    outputs = {}    # name -> node_id (the value node)
    inputs = {}     # id -> name
    nexts = {}      # state_id -> next_val_id
    for line in path.read_text(encoding="utf-8").splitlines():
        raw = line.strip()
        if not raw or raw.startswith(";"):
            continue
        comment = ""
        if ";" in raw:
            raw, comment = raw.split(";", 1)
            raw = raw.strip()
            comment = comment.strip()
        toks = raw.split()
        nid = int(toks[0])
        op = toks[1]
        if op == "sort":
            assert toks[2] == "bitvec", f"Unsupported sort: {toks}"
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
            sid = int(toks[2])
            bits = toks[3]
            nodes[nid] = ("const", sid, [bits], "", comment)
        elif op == "output":
            val_id = int(toks[2])
            name = toks[3] if len(toks) > 3 else f"out_{nid}"
            outputs[name] = val_id
        elif op == "next":
            sid = int(toks[2])
            st_id = int(toks[3])
            val_id = int(toks[4])
            nexts[st_id] = val_id
        elif op == "init":
            pass
        elif op in ("slice",):
            sid = int(toks[2])
            src = int(toks[3])
            hi = int(toks[4])
            lo = int(toks[5])
            name = toks[6] if len(toks) > 6 else ""
            nodes[nid] = ("slice", sid, [src, hi, lo], name, comment)
        elif op in ("uext", "sext"):
            sid = int(toks[2])
            src = int(toks[3])
            ext = int(toks[4])
            name = toks[5] if len(toks) > 5 else ""
            nodes[nid] = (op, sid, [src, ext], name, comment)
        elif op in ("not", "redor", "redand", "neg"):
            sid = int(toks[2])
            src = int(toks[3])
            name = toks[4] if len(toks) > 4 else ""
            nodes[nid] = (op, sid, [src], name, comment)
        elif op in ("and", "or", "xor", "eq", "neq", "ugt", "ugte", "ult", "ulte", "add", "sub", "mul", "concat", "sll", "srl"):
            sid = int(toks[2])
            a = int(toks[3])
            b = int(toks[4])
            name = toks[5] if len(toks) > 5 else ""
            nodes[nid] = (op, sid, [a, b], name, comment)
        elif op == "ite":
            sid = int(toks[2])
            c = int(toks[3])
            t = int(toks[4])
            e = int(toks[5])
            name = toks[6] if len(toks) > 6 else ""
            nodes[nid] = ("ite", sid, [c, t, e], name, comment)
        else:
            nodes[nid] = (op, int(toks[2]), toks[3:], "", comment)
    return sorts, nodes, outputs, inputs, nexts


def collect_cone(roots, nodes, stop_ids=()):
    visited = set()
    order = []
    stop_set = set(stop_ids)

    def dfs(nid):
        if nid in visited:
            return
        visited.add(nid)
        if nid in stop_set:
            order.append(nid)
            return
        op, sid, args, name, comment = nodes[nid]
        if op in ("input", "state", "const"):
            order.append(nid)
            return
        if op == "slice":
            dfs(args[0])
        elif op in ("uext", "sext", "not", "redor", "redand", "neg"):
            dfs(args[0])
        elif op in ("and", "or", "xor", "eq", "neq", "ugt", "ugte", "ult", "ulte", "add", "sub", "mul", "concat", "sll", "srl"):
            dfs(args[0])
            dfs(args[1])
        elif op == "ite":
            dfs(args[0])
            dfs(args[1])
            dfs(args[2])
        else:
            raise ValueError(f"Unhandled op {op} at node {nid}")
        order.append(nid)

    for r in roots:
        dfs(r)
    return order


def emit_lean_expr(nid, sorts, nodes, var_map):
    if nid in var_map:
        return var_map[nid]
    op, sid, args, name, comment = nodes[nid]
    w = sorts[sid]
    ref = lambda i: var_map.get(i, f"n{i}")
    if op == "const":
        val = int(args[0], 2)
        return f"BitVec.ofNat {w} {val}"
    if op == "slice":
        src, hi, lo = args
        return f"BitVec.extractLsb' {lo} {hi - lo + 1} {ref(src)}"
    if op == "uext":
        src, ext = args
        return f"BitVec.zeroExtend {w} {ref(src)}"
    if op == "not":
        return f"~~~{ref(args[0])}"
    if op == "redor":
        sw = sorts[nodes[args[0]][1]]
        return f"(if {ref(args[0])} != BitVec.ofNat {sw} 0 then 1#1 else 0#1)"
    if op == "and":
        return f"({ref(args[0])} &&& {ref(args[1])})"
    if op == "or":
        return f"({ref(args[0])} ||| {ref(args[1])})"
    if op == "xor":
        return f"({ref(args[0])} ^^^ {ref(args[1])})"
    if op == "eq":
        return f"(if {ref(args[0])} == {ref(args[1])} then 1#1 else 0#1)"
    if op == "ugt":
        return f"(if BitVec.ult {ref(args[1])} {ref(args[0])} then 1#1 else 0#1)"
    if op == "ult":
        return f"(if BitVec.ult {ref(args[0])} {ref(args[1])} then 1#1 else 0#1)"
    if op == "ulte":
        return f"(if BitVec.ule {ref(args[0])} {ref(args[1])} then 1#1 else 0#1)"
    if op == "add":
        return f"({ref(args[0])} + {ref(args[1])})"
    if op == "sub":
        return f"({ref(args[0])} - {ref(args[1])})"
    if op == "mul":
        return f"({ref(args[0])} * {ref(args[1])})"
    if op == "concat":
        return f"BitVec.append {ref(args[0])} {ref(args[1])}"
    if op == "ite":
        return f"(if {ref(args[0])} == 1#1 then {ref(args[1])} else {ref(args[2])})"
    raise ValueError(f"Unsupported op {op} at node {nid}")


def main():
    yosys_ver = subprocess.check_output([YOSYS, "-V"], text=True).strip()
    print("Yosys:", yosys_ver)

    mx_v = FINAL_SRC / "ops/mx/mx_fsm.v"
    mx_inc = FINAL_SRC / "ops/mx"
    gemm_csr_v = FINAL_SRC / "ops/gemm/gemm_csr.v"
    gemm_shell_v = FINAL_SRC / "ops/gemm/gemm_shell.v"

    # 1A & 1B: mx_fsm.v (RD_DW=256 and RD_DW=512, KMAX_LOG2=13)
    for rd_dw in (256, 512):
        btor = OUT_DIR / f"mx_fsm_rd{rd_dw}.btor2"
        run_yosys(
            f"read_verilog -I{mx_inc} {mx_v}; "
            f"hierarchy -check -top mx_fsm -chparam RD_DW {rd_dw} -chparam KMAX_LOG2 13; "
            f"proc; opt_expr; opt_clean; "
            f"expose -shared mx_fsm/w:cfg_bad mx_fsm/w:cfg_bad_dw mx_fsm/w:cfg_bad_al; "
            f"async2sync; dffunmap; opt_clean; "
            f"write_btor -s {btor}"
        )
        sorts, nodes, outputs, inputs, nexts = parse_btor2(btor)
        # Find states for err, busy, go_sr
        go_sr_out = outputs["go"]
        err_out = outputs["err"]
        # Inspect cones of cfg_bad, cfg_bad_dw, cfg_bad_al
        roots = [outputs["cfg_bad"], outputs["cfg_bad_dw"], outputs["cfg_bad_al"]]
        cone = collect_cone(roots, nodes)
        print(f"\n=== mx_fsm RD_DW={rd_dw} ===")
        print("outputs:", {k: outputs[k] for k in ("cfg_bad", "cfg_bad_dw", "cfg_bad_al")})
        print("cone size:", len(cone))
        # Find next-state of err (state feeding err_out), go_sr, busy
        for nm, nid in nodes.items():
            if nid[3] in ("go_sr", "busy"):
                print(f"  named node {nm}: {nid}")
        # Trace err_out = ite rst_n st_err 0
        err_st = nodes[err_out][2][1]
        print(f"  err_out={err_out}, err_st={err_st}, err_next={nexts[err_st]}")
        # Trace go_sr state from go_out = slice (ite rst_n st_gosr 0) 1 1
        gosr_ite = nodes[go_sr_out][2][0]
        gosr_st = nodes[gosr_ite][2][1]
        print(f"  go_out={go_sr_out}, gosr_st={gosr_st}, gosr_next={nexts[gosr_st]}")
        # Find busy state
        busy_node = [k for k, v in nodes.items() if v[3] == "busy"][0]
        busy_ite = nodes[busy_node][2][0]
        busy_st = nodes[busy_ite][2][1]
        print(f"  busy_node={busy_node}, busy_st={busy_st}, busy_next={nexts[busy_st]}")

        # Collect cone of (cfg_bad, cfg_bad_dw, cfg_bad_al, next(err), next(go_sr), next(busy))
        # stopping at state nodes {err_st, gosr_st, busy_st, done_st}
        done_out = outputs["done"]
        done_st = nodes[done_out][2][1]
        seq_cone = collect_cone(
            [outputs["cfg_bad"], outputs["cfg_bad_dw"], outputs["cfg_bad_al"],
             nexts[err_st], nexts[gosr_st], nexts[busy_st]],
            nodes,
            stop_ids=(err_st, gosr_st, busy_st, done_st)
        )
        print("  seq_cone size:", len(seq_cone))
        print("  seq_cone leaves:", [(i, nodes[i][0], nodes[i][3], sorts[nodes[i][1]]) for i in seq_cone if nodes[i][0] in ("input", "state")])

    # 2: gemm_shell.v + gemm_csr.v (TOUT=16, S_WT_BUF_LOG2BITS=17, S_DAT_BUF_LOG2BITS=20)
    btor_g = OUT_DIR / "gemm_shell_t16.btor2"
    run_yosys(
        f"read_verilog -I{FINAL_SRC}/common -I{FINAL_SRC}/group/matrix -I{FINAL_SRC}/ops/gemm {gemm_csr_v} {gemm_shell_v}; "
        f"hierarchy -top gemm_shell -chparam TOUT 16 -chparam S_WT_BUF_LOG2BITS 17 -chparam S_DAT_BUF_LOG2BITS 20; "
        f"proc; opt_expr; opt_clean; "
        f"expose -shared gemm_shell/w:start_ok gemm_shell/w:wt_rows_need gemm_shell/w:dat_rows_need "
        f"gemm_shell/w:k_pad_s gemm_shell/w:n_groups_s gemm_shell/w:k_groups_s gemm_shell/w:m_rows_s "
        f"gemm_shell/w:m gemm_shell/w:k gemm_shell/w:n gemm_shell/w:heads gemm_shell/w:act_per_wt_minus1 gemm_shell/w:bias_en; "
        f"flatten; async2sync; dffunmap; opt_clean; "
        f"write_btor -s {btor_g}"
    )
    sorts, nodes, outputs, inputs, nexts = parse_btor2(btor_g)
    print("\n=== gemm_shell TOUT=16 ===")
    for nm in ("start_ok", "wt_rows_need", "dat_rows_need", "m_rows_s", "k_pad_s", "n_groups_s", "k_groups_s",
               "m", "k", "n", "heads", "act_per_wt_minus1", "bias_en"):
        nid = outputs[nm]
        print(f"  {nm}: node={nid} op={nodes[nid][0]} w={sorts[nodes[nid][1]]} next={nexts.get(nid)}")
    stop_regs = [outputs[nm] for nm in ("m", "k", "n", "heads", "act_per_wt_minus1", "bias_en")]
    st_wt = outputs["wt_rows_need"]
    st_mrows = outputs["m_rows_s"]
    st_dat = outputs["dat_rows_need"]
    # Stage 1: wt_rows_need_next, m_rows_s_next from CSR registers (m, k, n, act_per_wt_minus1)
    # Stage 2: dat_rows_need_next from (k, m_rows_s)
    # Stage 3: start_ok from (heads, m, k, n, bias_en, wt_rows_need, dat_rows_need)
    c1 = collect_cone([nexts[st_wt], nexts[st_mrows]], nodes, stop_ids=stop_regs)
    c2 = collect_cone([nexts[st_dat]], nodes, stop_ids=stop_regs + [st_mrows])
    c3 = collect_cone([outputs["start_ok"]], nodes, stop_ids=stop_regs + [st_wt, st_dat])
    print("  stage1 cone size:", len(c1), "leaves:", [(i, nodes[i][0], sorts[nodes[i][1]]) for i in c1 if i in stop_regs or nodes[i][0] in ("input", "state")])
    print("  stage2 cone size:", len(c2), "leaves:", [(i, nodes[i][0], sorts[nodes[i][1]]) for i in c2 if i in stop_regs + [st_mrows] or nodes[i][0] in ("input", "state")])
    print("  stage3 cone size:", len(c3), "leaves:", [(i, nodes[i][0], sorts[nodes[i][1]]) for i in c3 if i in stop_regs + [st_wt, st_dat] or nodes[i][0] in ("input", "state")])

    meta = {
        "yosys_version": yosys_ver,
        "sha256": {
            "mx_fsm.v": sha256_file(mx_v),
            "mx_fmt.vh": sha256_file(mx_inc / "mx_fmt.vh"),
            "gemm_shell.v": sha256_file(gemm_shell_v),
            "gemm_csr.v": sha256_file(gemm_csr_v),
        },
    }
    print("\nMETA:", json.dumps(meta, indent=2))


if __name__ == "__main__":
    main()
