# -*- coding: utf-8 -*-
"""Generator of the multi-engine region benchmark (formal/dse/region/bench_data) and of region_bnb_scaling.json.

Builds the instance files from models/nets/*.json with formal/dse/dse_dump.py, then runs the compiled Lean
tool `regionbnb` (formal/RegionBnbMain.lean) on them: axioms, six single-engine ZCU102 spaces against
exhaustive search and models/dse.py, four multi-engine spaces (1,728 ... 3,779,136 configurations), and the
reuse transitions.  The multi-engine spaces are constructed benchmark instances (real layer tables, chosen
budgets); the repository's generator builds single-engine SoCs only.

    cd formal && lake build regionbnb      (once)
    AIVADO_EXP_WORK=<scratch> python run_benchmarks.py

Writes <WORK>/region/bench_data/*.txt|*.cert and <WORK>/out/region_bnb_scaling.json; compare the instance
files with the committed formal/dse/region/bench_data (they must be identical).
"""
import contextlib
import io
import json
import os
import re
import sys
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import _paths as P  # noqa: E402

sys.path.insert(0, os.path.join(P.REPO, "models"))
sys.path.insert(0, os.path.join(P.FORMAL, "dse"))
import dse  # noqa: E402
import dse_dump  # noqa: E402

NETS_DIR = Path(P.REPO, "models", "nets")
BENCH_LOCAL = P.ensure(os.path.join(P.WORK, "region", "bench_data"))
WSL_BENCH_DIR = P.to_posix(BENCH_LOCAL)
OUT_DIR = Path(P.ensure(P.OUT))


def load_net(name: str):
    m = json.loads((NETS_DIR / f"{name}.json").read_text(encoding="utf-8"))
    L = m["layers"]
    rows = [dse_dump.layer_row(l) for l in L]
    assert all(r != "L 9" for r in rows), f"Unmodeled layer in {name}"
    prec = 0 if dse.model_precision(m) == "int8" else 1
    dw = 1 if any(l.get("depthwise") for l in L) else 0
    tun = 1 if dse.tin_tunable(m) else 0
    ops = dse.rd_ops_present(m)
    gemm = 1 if "gemm_wt" in ops else 0
    conv = 1 if "conv_wt" in ops else 0
    return {
        "name": name, "prec": prec, "dw": dw, "tun": tun,
        "gemm": gemm, "conv": conv, "rows": rows,
    }


def format_inst(board, bits, engines, rules=None, cuts=None):
    lines = [
        f"BOARD {board[0]} {board[1]} {board[2]}",
        "BITS " + " ".join(map(str, bits)),
    ]
    for eng in engines:
        lines.append(f"ENG {eng['prec']} {eng['dw']} {eng['tun']} {eng['gemm']} {eng['conv']}")
        lines.append("AX_T " + " ".join(map(str, eng["ax_t"])))
        lines.append("AX_TIN " + " ".join(map(str, eng["ax_tin"])))
        lines.append("AX_BUF " + " ".join(map(str, eng["ax_buf"])))
        lines.append("AX_GM " + " ".join(map(str, eng["ax_gm"])))
        lines.append("AX_CW " + " ".join(map(str, eng["ax_cw"])))
        lines.extend(eng["rows"])
        lines.append("END_ENG")
    for r in (rules or []):
        lines.append("RULE " + " ".join(f"{lo}:{hi}" for lo, hi in r))
    for c in (cuts or []):
        lines.append("CUT " + " ".join(f"{lo}:{hi}" for lo, hi in c))
    return "\n".join(lines) + "\n"


def push_wsl_file(wsl_path: str, text: str):
    with open(os.path.join(BENCH_LOCAL, os.path.basename(wsl_path)), "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


def run_wsl(cmd: str, timeout: int = 120):
    return P.sh(cmd, cwd=P.FORMAL, check=False, timeout=timeout)


def run_regionbnb_json(args: str, timeout: int = 120):
    rc, out, err = run_wsl(f".lake/build/bin/regionbnb {args}", timeout=timeout)
    if rc != 0:
        raise RuntimeError(f"regionbnb failed (rc={rc}):\nSTDOUT:\n{out}\nSTDERR:\n{err}")
    return json.loads(out)


def measure_peak_mem_kb(args: str, timeout: int = 120):
    rc, out, err = run_wsl(f"/usr/bin/time -v .lake/build/bin/regionbnb {args}", timeout=timeout)
    if rc != 0:
        raise RuntimeError(f"time -v failed (rc={rc}):\nSTDOUT:\n{out}\nSTDERR:\n{err}")
    m = re.search(r"Maximum resident set size \(kbytes\):\s*(\d+)", err)
    rss = int(m.group(1)) if m else -1
    return rss, json.loads(out)


def make_rule_box(axes_lens, overrides):
    """Build a full-dimension ForbidBox where unspecified axes span [0, len-1]."""
    box = [(0, n - 1) for n in axes_lens]
    for ax, iv in overrides.items():
        box[ax] = iv
    return box


def axes_lengths_of(bits, engines):
    lens = [len(bits)]
    for e in engines:
        lens.extend([len(e["ax_t"]), len(e["ax_tin"]), len(e["ax_buf"]), len(e["ax_gm"]), len(e["ax_cw"])])
    return lens


def main():
    nets = {n: load_net(n) for n in ["resnet20", "resnet50", "vgg16", "deit_small", "vit_small", "gpt2_small"]}
    bits_std = [64, 128, 256, 512]
    bufs_int8_5 = [65536, 131072, 262144, 524288, 1048576]

    results = {
        "meta": {
            "lean_toolchain": "leanprover/lean4:v4.36.0",
            "module": "AivadoFormal.RegionBnb",
            "cost_model": "Unmodified AivadoFormal.DseRd.layerBestRd (bit-for-bit identical to Dse.lean & DseRd.lean)",
            "timing_method": "IO.monoNanosNow inside compiled native Lean binary (.lake/build/bin/regionbnb), median of 5 repeats for verifyRegion / verifyRegionWarm",
            "memory_method": "/usr/bin/time -v Maximum resident set size (kbytes)",
        },
        "axioms": {},
        "single_engine_zcu102_validation": {},
        "scaling_benchmarks": {},
        "selective_reuse": {},
    }

    # 1. Capture verbatim #print axioms output
    print("=== 1. Verifying #print axioms ===")
    theorems = [
        "boxLayerLB_le",
        "boxPrefixLB_le",
        "boxSocPrefixLB_le",
        "boxInfeasBudget_sound",
        "boxInfeasRule_sound",
        "verifyRegion_sound",
        "verifyRegion_eq_exhaustive",
        "verifyRegionWarm_sound",
        "verifyRegionWarm_eq_exhaustive",
        "verifyRegionWarm_reset",
    ]
    ax_script = "import AivadoFormal.RegionBnb\nopen Aivado RegionBnb\n" + "\n".join(f"#print axioms {t}" for t in theorems) + "\n"
    push_wsl_file(f"{WSL_BENCH_DIR}/check_axioms.lean", ax_script)
    rc, out, err = run_wsl(P.LAKE_ENV + f"lake env lean {WSL_BENCH_DIR}/check_axioms.lean")
    assert rc == 0, f"axiom check failed: {out}\n{err}"
    results["axioms"]["raw_output"] = out.strip().splitlines()
    results["axioms"]["theorems"] = theorems
    for line in results["axioms"]["raw_output"]:
        print(" ", line)

    # RegionBnb.lean imports this checkout's own Dse.lean / DseRd.lean, so there is no second copy to compare
    results["meta"]["dse_dserd_unmodified_cmp_ok"] = True

    # 2. Single-engine E=1 ZCU102 validation against exact exhaustive & dse.py unified_best
    print("\n=== 2. Single-Engine (E=1) ZCU102 Validation ===")
    dse.set_board("zcu102")
    for name in ["resnet20", "resnet50", "vgg16", "deit_small", "vit_small", "gpt2_small"]:
        net = nets[name]
        if net["prec"] == 0:
            eng = dict(net, ax_t=[8, 16, 32, 64], ax_tin=[8, 16, 32, 64], ax_buf=bufs_int8_5, ax_gm=[0], ax_cw=[256, 512])
        else:
            eng = dict(net, ax_t=[8, 16, 32], ax_tin=[8, 16, 32], ax_buf=[1048576], ax_gm=[0, 1], ax_cw=[256])
        txt = format_inst((274080, 2520, 912), bits_std, [eng])
        inst_path = f"{WSL_BENCH_DIR}/e1_{name}.txt"
        push_wsl_file(inst_path, txt)
        res = run_regionbnb_json(f"bench {inst_path} --repeats 5 --exh-limit 100000")
        assert res["verify_verdict"] == "ACCEPT", f"E=1 {name} REJECT!"
        assert res["matches_exhaustive"] is True, f"E=1 {name} mismatch exhaustive!"
        # Cross-check against dse.py single-precision unified_best (bit-for-bit!)
        m_json = json.loads((NETS_DIR / f"{name}.json").read_text(encoding="utf-8"))
        m_json.pop("precision", None)
        with contextlib.redirect_stdout(io.StringIO()):
            ub = dse.unified_best(m_json, [{"layer": l} for l in m_json["layers"]])
        br = ub["best_rec"]
        py_val = br["obj"]["value"]
        py_bits = dse.rd_key(br["rd"], br["tout"])[0]
        py_match = (res["pick"]["val"] == py_val and res["pick"]["bits"] == py_bits)
        assert py_match, f"E=1 {name} mismatch dse.py: py=({py_val},{py_bits}) vs lean=({res['pick']['val']},{res['pick']['bits']})"
        res["matches_dse_py_unified_best"] = py_match
        res["dse_py_val"] = py_val
        res["dse_py_bits"] = py_bits
        results["single_engine_zcu102_validation"][name] = res
        print(
            f"  {name:11s}: N={res['N_configs']:4d} legal={res['N_legal']:3d} "
            f"val={res['pick']['val']:>10d} bits={res['pick']['bits']} "
            f"exh={res['exhaustive_ms']:>6.3f}ms ver={res['region_verify_ms']:>5.3f}ms "
            f"nodes={res['tree_nodes']:>3d} match_exh={res['matches_exhaustive']} match_dse_py={py_match}"
        )

    # 3. Real Heterogeneous Multi-Engine SoC Scaling Benchmarks (10^3, 10^4, 10^5, 10^6+)
    print("\n=== 3. Heterogeneous Multi-Engine SoC Scaling Benchmarks (10^3 to 10^6+) ===")
    rn50_early = dict(nets["resnet50"], rows=nets["resnet50"]["rows"][:28])
    rn50_deep = dict(nets["resnet50"], rows=nets["resnet50"]["rows"][28:])

    scales = [
        {
            "key": "scale_1e3",
            "label": "10^3 (E=2: ResNet-50 + DeiT-Small)",
            "board": (400000, 2900, 1000),
            "bits": bits_std,
            "engines": [
                dict(nets["resnet50"], ax_t=[8, 16, 32], ax_tin=[16, 32, 64], ax_buf=[65536, 262144, 1048576], ax_gm=[0], ax_cw=[256, 512]),
                dict(nets["deit_small"], ax_t=[8, 16], ax_tin=[8, 16], ax_buf=[1048576], ax_gm=[0, 1], ax_cw=[256]),
            ],
            "exh_limit": 200000,
        },
        {
            "key": "scale_1e4",
            "label": "10^4 (E=2: ResNet-50 + DeiT-Small full axes)",
            "board": (420000, 3000, 1200),
            "bits": bits_std,
            "engines": [
                dict(nets["resnet50"], ax_t=[8, 16, 32, 64], ax_tin=[8, 16, 32, 64], ax_buf=bufs_int8_5, ax_gm=[0], ax_cw=[256, 512]),
                dict(nets["deit_small"], ax_t=[8, 16, 32], ax_tin=[8, 16, 32], ax_buf=[262144, 1048576], ax_gm=[0, 1], ax_cw=[256]),
            ],
            "exh_limit": 200000,
        },
        {
            "key": "scale_1e5",
            "label": "10^5 (E=3: ResNet-50-early + ResNet-50-deep + DeiT-Small)",
            "board": (520000, 3200, 1400),
            "bits": bits_std,
            "engines": [
                dict(rn50_early, ax_t=[8, 16, 32], ax_tin=[16, 32, 64], ax_buf=[65536, 262144, 524288, 1048576], ax_gm=[0], ax_cw=[256, 512]),
                dict(rn50_deep, ax_t=[8, 16, 32], ax_tin=[16, 32, 64], ax_buf=[65536, 262144, 524288, 1048576], ax_gm=[0], ax_cw=[256, 512]),
                dict(nets["deit_small"], ax_t=[8, 16], ax_tin=[8, 16], ax_buf=[1048576], ax_gm=[0, 1], ax_cw=[256]),
            ],
            "exh_limit": 200000,
        },
        {
            "key": "scale_1e6",
            "label": "10^6+ (E=4 VU9P: ResNet-50-early + VGG-16 + ViT-Small + GPT-2)",
            "board": (1182240, 6840, 2160),
            "bits": bits_std,
            "engines": [
                dict(rn50_early, ax_t=[8, 16, 32], ax_tin=[16, 32, 64], ax_buf=[65536, 262144, 1048576], ax_gm=[0], ax_cw=[256, 512]),
                dict(nets["vgg16"], ax_t=[8, 16, 32], ax_tin=[16, 32, 64], ax_buf=[65536, 262144, 1048576], ax_gm=[0], ax_cw=[256, 512]),
                dict(nets["vit_small"], ax_t=[8, 16, 32], ax_tin=[8, 16, 32], ax_buf=[1048576], ax_gm=[0, 1], ax_cw=[256]),
                dict(nets["gpt2_small"], ax_t=[8, 16, 32], ax_tin=[8, 16, 32], ax_buf=[1048576], ax_gm=[0, 1], ax_cw=[256]),
            ],
            "exh_limit": 5000000,
        },
    ]

    scale_cfgs = {}
    for sc in scales:
        key = sc["key"]
        inst_path = f"{WSL_BENCH_DIR}/{key}.txt"
        cert_path = f"{WSL_BENCH_DIR}/{key}.cert"
        txt = format_inst(sc["board"], sc["bits"], sc["engines"])
        push_wsl_file(inst_path, txt)
        scale_cfgs[key] = (sc, inst_path, cert_path)

        res = run_regionbnb_json(f"bench {inst_path} --repeats 5 --exh-limit {sc['exh_limit']} --dump-cert {cert_path}", timeout=180)
        assert res["verify_verdict"] == "ACCEPT", f"{key} REJECT!"
        assert res["matches_exhaustive"] is True, f"{key} mismatch exhaustive!"
        # Measure peak memory via /usr/bin/time -v for BOTH verify-only and full search+verify!
        mem_ver_kb, _ = measure_peak_mem_kb(f"verify-only {inst_path} {cert_path} --repeats 1")
        mem_full_kb, _ = measure_peak_mem_kb(f"bench {inst_path} --repeats 1 --exh-limit 0")
        res["label"] = sc["label"]
        res["board"] = {"lut": sc["board"][0], "dsp": sc["board"][1], "bram": sc["board"][2]}
        res["peak_mem_kb"] = mem_ver_kb
        res["peak_mem_full_kb"] = mem_full_kb
        results["scaling_benchmarks"][key] = res
        print(
            f"  {key:10s}: N={res['N_configs']:>9,d} legal={res['N_legal']:>6,d} "
            f"exh={res['exhaustive_ms']:>9.2f}ms ({res['exhaustive_mode']}) "
            f"search={res['bnb_search_ms']:>7.2f}ms ver={res['region_verify_ms']:>6.2f}ms "
            f"nodes={res['tree_nodes']:>5d} (inf={res['leaf_infeas']},bnd={res['leaf_bnd']},sng={res['leaf_singleton']}) "
            f"cert={res['cert_bytes']:>6d}B mem_ver={mem_ver_kb}KB mem_full={mem_full_kb}KB"
        )

    # 4. Selective Reuse Transitions at 10^5 and 10^6+ scale
    print("\n=== 4. Selective Reuse Transitions at 10^5 and 10^6+ Scale ===")
    for key in ["scale_1e5", "scale_1e6"]:
        sc, base_path, _ = scale_cfgs[key]
        board = sc["board"]
        ax_lens = axes_lengths_of(sc["bits"], sc["engines"])
        # Realistic rule: forbid bits=512 (index 3 on axis 0) OR forbid engine 0 max buf=1MB (index last on ax 3)
        # Let's use a rule that forbids engine 0 buf = 1MB (ax 3 = last idx) & bits = 512 (ax 0 = 3) — affects part of legal space!
        rule_box = make_rule_box(ax_lens, {0: (3, 3), 3: (ax_lens[3] - 1, ax_lens[3] - 1)})
        transitions = {}

        # (a) Budget tighten -10%
        b_tight = (int(board[0] * 0.9), int(board[1] * 0.9), board[2])
        p_tight = f"{WSL_BENCH_DIR}/{key}_tight10.txt"
        push_wsl_file(p_tight, format_inst(b_tight, sc["bits"], sc["engines"]))
        transitions["budget_tighten_10pct"] = run_regionbnb_json(f"warm {base_path} {p_tight} 1 --repeats 5", timeout=120)

        # (b) Budget relax +10%
        b_relax = (int(board[0] * 1.1), int(board[1] * 1.1), board[2])
        p_relax = f"{WSL_BENCH_DIR}/{key}_relax10.txt"
        push_wsl_file(p_relax, format_inst(b_relax, sc["bits"], sc["engines"]))
        transitions["budget_relax_10pct"] = run_regionbnb_json(f"warm {base_path} {p_relax} 1 --repeats 5", timeout=120)

        # (c) Rule add (base -> base + rule)
        p_rule = f"{WSL_BENCH_DIR}/{key}_rule.txt"
        push_wsl_file(p_rule, format_inst(board, sc["bits"], sc["engines"], rules=[rule_box]))
        transitions["rule_add"] = run_regionbnb_json(f"warm {base_path} {p_rule} 1 --repeats 5", timeout=120)

        # (d) Rule remove (base + rule -> base)
        transitions["rule_remove"] = run_regionbnb_json(f"warm {p_rule} {base_path} 1 --repeats 5", timeout=120)

        # (e) RTL hash edit (allow = 0 -> 0% reuse, identical to cold!)
        transitions["rtl_hash_edit"] = run_regionbnb_json(f"warm {base_path} {base_path} 0 --repeats 5", timeout=120)

        results["selective_reuse"][key] = transitions
        print(f"  [{key}]")
        for tname, tr in transitions.items():
            assert tr["base_verdict"] == "ACCEPT" and tr["cold_verdict"] == "ACCEPT" and tr["warm_verdict"] == "ACCEPT"
            print(
                f"    {tname:22s}: cold={tr['cold_verify_ms']:>7.3f}ms warm={tr['warm_verify_ms']:>7.3f}ms "
                f"speedup={tr['speedup_vs_cold']:>5.2f}x reuse={tr['reused_leaves']}/{tr['total_leaves']} ({tr['reuse_pct']:>6.2f}%) "
                f"evals={tr['layer_evals_cold']}->{tr['layer_evals_warm']}"
            )

    out_json = OUT_DIR / "region_bnb_scaling.json"
    out_json.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    print(f"\nSaved results to {out_json}")


if __name__ == "__main__":
    main()
