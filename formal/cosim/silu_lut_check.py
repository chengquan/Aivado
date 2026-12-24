#!/usr/bin/env python3
# silu_lut_check.py —— 逐元素运算 mode 3 用的那张 64K × 16 的表(fpga/zcu102_psddr/silu_lut.hex,烤进交付的 LLM bit)里装的是什么。
#   ① 和 models/pack_qwen.py 里生成它的公式(float32 算 x / (1 + e^-x),就近舍入到 FP16)逐项比;
#   ② 和 float64 算的 SiLU 比:最大绝对误差、最大相对误差。
#   这是数值上的核对(numpy 浮点数量的),不是证明。用法:python3 formal/cosim/silu_lut_check.py [hex 文件]
import sys, os, warnings
import numpy as np

warnings.filterwarnings("ignore")
here = os.path.dirname(os.path.abspath(__file__))
path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "..", "..", "fpga", "zcu102_psddr", "silu_lut.hex")
words = [l.strip() for l in open(path).read().split("\n") if l.strip()]
lut = np.array([int(w, 16) for w in words], dtype=np.uint16)
print("entries:", len(lut))
assert len(lut) == 65536

x32 = np.arange(65536, dtype=np.uint16).view(np.float16).astype(np.float32)
with np.errstate(all="ignore"):
    ref = np.nan_to_num(x32 / (1.0 + np.exp(-x32)), nan=0.0).astype(np.float16).view(np.uint16)
same = int((ref == lut).sum())
print("equal to the pack_qwen.py formula (float32, rounded to FP16): %d of 65536" % same)

x64 = np.arange(65536, dtype=np.uint16).view(np.float16).astype(np.float64)
with np.errstate(all="ignore"):
    true = x64 / (1.0 + np.exp(-x64))
got = lut.view(np.float16).astype(np.float64)
fin = np.isfinite(x64) & np.isfinite(got)
err = np.abs(got - true)
i = int(np.argmax(np.where(fin, err, -1)))
print("finite inputs: %d; max |table - SiLU| = %.6f at x = %g" % (int(np.isfinite(x64).sum()), err[i], x64[i]))
big = fin & (np.abs(true) > 1e-4)
print("max relative error where |SiLU| > 1e-4: %.6f%%" % (100 * float((err[big] / np.abs(true[big])).max())))
nonfin = ~np.isfinite(x64)
print("inputs with exponent field 31 (IEEE inf / NaN; the datapath treats them as ordinary numbers): %d, table values there: %s"
      % (int(nonfin.sum()), sorted(set("0x%04x" % int(v) for v in lut[nonfin]))))
print("SILU-LUT: %s" % ("PASS" if same == 65536 else "FAIL"))
