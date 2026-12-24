#!/usr/bin/env python3
# gen_model.py -- one-command two-level firmware codegen: from a model JSON, generate the operator
#   LIBRARY (gen_ops.py <- the CSR-contract specs the model needs) AND the model .c that calls it
#   (gen_firmware.py), then print the build command. This is the single entry point over the two
#   levels (models/gen_ops.py + models/gen_firmware.py).
#
#   The model spec carries:
#     "op_specs": ["ops/convint8.json", ...]   -- CSR-contract specs -> acc_ops_*.h
#     "build":    "-DPROF -DCYC_PER_MS=100000"  -- the build defines (printed as the build command)
#
#   usage: python gen_model.py models/fw_specs/resnet20.json [--name N]   (--name: output acc_gen_<N>.c)
import json, os, sys, subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
EX = os.path.join(HERE, "..", "sdk", "baremetal", "examples")
# GUI-authored SoC address map (gui/export_project.py writes it from csr_base + per-op CSR windows);
# absent -> the shipped ZCU102 map (gen_addr_map.DEFAULT_MAP). This is the single source for the
# accelerator CSR base + per-op windows that the generated firmware's CW*/CR* macros derive from.
ADDR_MAP_CFG = os.path.join(HERE, "addr_map.json")

def run(argv):
    print("  $ " + " ".join(os.path.basename(a) if a.endswith(".py") else a for a in argv))
    subprocess.check_call([sys.executable] + argv)

def main():
    args = sys.argv[1:]
    #   可选 --name <名字>,产物叫 acc_gen_<名字>.c(`aivado new cnn` 用);不给就取规格文件名
    name = None
    if "--name" in args:
        i = args.index("--name")
        if i + 1 >= len(args):
            sys.exit("usage: gen_model.py <model.json> [--name N]")
        name = args[i + 1]
        del args[i:i + 2]
    if len(args) < 1:
        sys.exit("usage: gen_model.py <model.json> [--name N]")
    spec = args[0]
    m = json.load(open(spec, encoding="utf-8"))
    name = name or os.path.splitext(os.path.basename(spec))[0]

    # ---- schema guard: models/fw_specs/ holds TWO kinds of JSON ----
    #   firmware spec : "family" + "hw" + blocks/layers      -> this tool (codegen -> .c)
    #   DSE workload  : "name" + per-layer type/token/chin   -> models/dse.py (latency/LUT estimate)
    #   Without this guard a DSE spec first runs levels 0/1 (rewriting acc_addr_map.h and
    #   acc_ops_*.h) and only then dies inside gen_firmware.py as a raw CalledProcessError
    #   traceback, which says nothing about what actually went wrong.
    if not m.get("family"):
        _L = m.get("layers") or []
        _msg = ["%s is not a firmware spec: it has no \"family\" field." % spec]
        if _L and isinstance(_L[0], dict) and {"type", "token"} <= set(_L[0]):
            _msg.append("  It looks like a DSE workload spec (per-layer type/token/chin), which is")
            _msg.append("  the design-space explorer's input, not the codegen's. Try:")
            _msg.append("      python models/dse.py %s" % spec)
        _msg.append("  A firmware spec carries \"family\" + \"hw\"; see models/fw_specs/resnet20.json.")
        sys.exit(chr(10).join(_msg))

    print("== gen_model %s (family=%s) ==" % (m["name"], m.get("family")))

    # ---- level 0: SoC address map (GUI-sourced CSR base + per-op windows) -> acc_addr_map.h ----
    addr_cmd = [os.path.join(HERE, "gen_addr_map.py"), "-o", os.path.join(EX, "acc_addr_map.h")]
    if os.path.exists(ADDR_MAP_CFG):
        addr_cmd.insert(1, ADDR_MAP_CFG)
    run(addr_cmd)

    # ---- level 1: operator library (one acc_ops_*.h per CSR-contract spec) ----
    for ospec in m.get("op_specs", []):
        op = os.path.join(HERE, ospec)
        out = os.path.join(EX, "acc_ops_%s.h" % os.path.splitext(os.path.basename(ospec))[0])
        run([os.path.join(HERE, "gen_ops.py"), op, "-o", out])

    # ---- level 2: model firmware .c (calls the generated operator library) ----
    cfile = os.path.join(EX, "acc_gen_%s.c" % name)
    run([os.path.join(HERE, "gen_firmware.py"), spec, "-o", cfile])

    # ---- build recipe ----
    tgt = "acc_gen_%s" % name
    defs = m.get("build", "")
    print("== generated %s (op library + model .c). build (WSL):" % name)
    print("  bash sdk/baremetal/build_qwen.sh %s \"%s\"" % (tgt, defs))

if __name__ == "__main__":
    import os as _os, sys as _sys
    _sys.path.insert(0, _os.path.join(_os.path.dirname(_os.path.dirname(_os.path.abspath(__file__))), "scripts"))
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    main()
