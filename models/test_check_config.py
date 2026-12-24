#!/usr/bin/env python3
"""test_check_config.py [临时目录] —— models/check_config.py 的测试:现成的规格和层表都不该报;故意改坏的每一种都该报对应的规则号;
两个入口(gen_firmware.py、dse.py)真的会拦。在仓库根下跑:python models/test_check_config.py"""
import copy
import glob
import io
import json
import os
import subprocess
import sys

import tempfile

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
scratch = sys.argv[1] if len(sys.argv) > 1 else tempfile.mkdtemp(prefix="aivado_cfgchk_")
sys.path.insert(0, os.path.join(root, "models"))
import check_config as cc

ok = True


def say(cond, msg):
    global ok
    ok = ok and cond
    sys.stdout.buffer.write(("%s %s\n" % ("PASS" if cond else "FAIL", msg)).encode("utf-8"))


load = lambda p: json.load(io.open(p, encoding="utf-8"))
for p in sorted(glob.glob(os.path.join(root, "models", "fw_specs", "*.json"))):
    f = cc.check_fw_spec(load(p))
    say(not f, "现成的固件规格 %s:%d 处发现 %s" % (os.path.basename(p), len(f), f[:1]))
for p in sorted(glob.glob(os.path.join(root, "models", "nets", "*.json"))):
    f = cc.check_net(load(p))
    say(not f, "现成的层表 %s:%d 处发现 %s" % (os.path.basename(p), len(f), f[:1]))


def rules(f):
    return sorted({r for r, _ in f})


r20 = load(os.path.join(root, "models", "fw_specs", "resnet20.json"))
m = copy.deepcopy(r20); m["blocks"][3]["stride"] = 0
say(rules(cc.check_fw_spec(m)) == ["C1"], "ResNet 第 3 块 stride = 0 -> %s" % rules(cc.check_fw_spec(m)))
m = copy.deepcopy(r20); m["stem"]["k"] = 99
say(rules(cc.check_fw_spec(m)) == ["C2"], "ResNet stem 的核 99(比图大) -> %s" % rules(cc.check_fw_spec(m)))
vgg = load(os.path.join(root, "models", "fw_specs", "vgg16.json"))
m = copy.deepcopy(vgg); m["convs"][2][0] = 0
say(rules(cc.check_fw_spec(m)) == ["C1"], "VGG 第 2 层 CHin = 0 -> %s" % rules(cc.check_fw_spec(m)))
mb = load(os.path.join(root, "models", "fw_specs", "mobilenetv2.json"))
m = copy.deepcopy(mb); m["layers"][5]["hout"] = m["layers"][5]["hout"] + 1
say(rules(cc.check_fw_spec(m)) == ["C3"], "MobileNet 第 5 层 hout 写大 1 -> %s" % rules(cc.check_fw_spec(m)))
qw = load(os.path.join(root, "models", "fw_specs", "qwen05_fw.json"))
m = copy.deepcopy(qw); m["dims"]["NH"] = 0
say(rules(cc.check_fw_spec(m)) == ["T1"], "Qwen 头数 = 0 -> %s" % rules(cc.check_fw_spec(m)))
m = copy.deepcopy(qw); m["dims"]["HD"] = 32
say(rules(cc.check_fw_spec(m)) == ["T2"], "Qwen HD 改成 32(NH × HD ≠ D) -> %s" % rules(cc.check_fw_spec(m)))
net = load(os.path.join(root, "models", "nets", "resnet20.json"))
m = copy.deepcopy(net); m["layers"][4]["cout"] = 0
say(rules(cc.check_net(m)) == ["L1"], "层表第 4 层 cout = 0 -> %s" % rules(cc.check_net(m)))

# 两个入口真的会拦:gen_firmware 不生成、dse 不出报告
os.makedirs(scratch, exist_ok=True)
bad = os.path.join(scratch, "bad_resnet.json")
m = copy.deepcopy(r20); m["blocks"][3]["stride"] = 0
json.dump(m, io.open(bad, "w", encoding="utf-8"))
outc = os.path.join(scratch, "bad_resnet.c")
if os.path.exists(outc):
    os.remove(outc)
env = dict(os.environ, PYTHONIOENCODING="utf-8", AIVADO_LANG="zh")   # 下面按中文输出判(「ZCU102 最优」)
r = subprocess.run([sys.executable, os.path.join(root, "models", "gen_firmware.py"), bad, "-o", outc], cwd=root, env=env,
                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
say(r.returncode != 0 and not os.path.exists(outc), "gen_firmware.py 对改坏的规格:退出码 %d,没有生成文件" % r.returncode)
badn = os.path.join(scratch, "bad_net.json")
m = copy.deepcopy(net); m["layers"][4]["cout"] = 0
json.dump(m, io.open(badn, "w", encoding="utf-8"))
r = subprocess.run([sys.executable, os.path.join(root, "models", "dse.py"), badn, "--brief"], cwd=root, env=env,
                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
txt = r.stdout.decode("utf-8", "replace")
say(r.returncode != 0 and "L1" in txt and "ZCU102 最优" not in txt, "dse.py 对改坏的层表:退出码 %d,报了 L1,没有出报告" % r.returncode)
sys.stdout.buffer.write(("CFGCHECK-TEST: %s\n" % ("PASS" if ok else "FAIL")).encode("utf-8"))
sys.exit(0 if ok else 1)
