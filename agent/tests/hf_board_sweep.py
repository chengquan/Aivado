# hf_board_sweep.py -- 板 vs HF 纯贪心逐 token 回归(金标准审计的板侧;refs 由 hf_sweep_refs.py 生成)
# 用法: python tests\hf_board_sweep.py [--load]  (--load = 先 BYE+灌 build/acc_qwen_serve.bin)
import json, os, subprocess, sys, time
#   仓库路径全部从本文件位置推出来,换机器 / 换 clone 位置都能跑。
_HERE = os.path.dirname(os.path.abspath(__file__))          # agent/tests
_AGENT = os.path.dirname(_HERE)                             # agent
_ROOT = os.path.dirname(_AGENT)                             # 仓库根
sys.path.insert(0, _AGENT)
import serial

cases = json.load(open(os.path.join(_HERE, "sweep_refs.json")))

if "--load" in sys.argv:
    try:
        sp = serial.Serial("COM12", 1000000, timeout=2)
        sp.write(bytes([0xA5, 0x5A, 0xFF, 0xFF, 0x00, 0x00])); time.sleep(1.2); sp.close()
    except Exception as e:
        print("[bye]", e)
    r = subprocess.run(["powershell", "-ExecutionPolicy", "Bypass", "-File",
        os.path.join(_ROOT, "fpga", "zcu102_psddr", "board", "runcap_qwen.ps1"),
        "-Prog", os.path.join(_ROOT, "sdk", "baremetal", "build", "acc_qwen_serve.bin"),
        "-SkipWeights", "-Until", "<<READY>>", "-CapSec", "60"],
        capture_output=True, text=True, timeout=180)
    print("[load] READY =", "<<READY>>" in r.stdout)
    if "<<READY>>" not in r.stdout:
        print(r.stdout[-400:]); sys.exit(2)

from aivado_agent.backends.fpga_serial import FpgaSerialBackend
from aivado_agent.backends.base import Prompt
be = FpgaSerialBackend(port="COM12", detok=None)
for c in cases:
    out = "".join(be.generate(Prompt(text="", ids=c["ids"]), n_gen=8))
    got = [int(x) for x in out.split()]
    ref = [r for r in c["ref"] if r not in (151643, 151645)]
    ok = got[:len(ref)] == ref
    print(f"{c['tag']:<8} n={c['n']:>3} {'MATCH' if ok else 'DIFF '}  board={got}  ref={ref}")
be.close()

