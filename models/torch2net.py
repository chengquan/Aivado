#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""torch2net.py —— PyTorch 的 CNN -> Aivado 层表(models/nets/*.json,dse / generate 的输入)。

    python3 models/torch2net.py --tv resnet50 --input 3,224,224 -o models/nets/my_resnet50.json
    python3 models/torch2net.py --hub chenyaofo/pytorch-cifar-models cifar100_vgg16_bn --input 3,32,32 -o my_vgg.json
    python3 models/torch2net.py --py mymodel.py:build --input 3,64,64 -o my.json     (mymodel.py 里的 build() 返回 nn.Module)

只读网络结构(不要权重:--tv / --hub 都按 pretrained=False 建),要 torch(+ torchvision)。本仓库的 Windows Python 没装 torch,
在 WSL 里跑:  wsl -d Ubuntu-22.04 -- python3 models/torch2net.py …

做法:torch.fx 把网络走成一张图,ShapeProp 推出每个节点的形状,然后逐个节点翻译:
    Conv2d                     -> conv(groups == 输入通道 == 输出通道 时写成 depthwise:cin=1 + groups + depthwise:true,与 mobilenetv2.json 同一写法)
    MaxPool2d / AvgPool2d      -> pool(ky / kx / stride)
    AdaptiveAvgPool2d(1)       -> pool(核 = 输入尺寸,即全局平均池化)
    Linear                     -> fc
    加法(残差)                -> 不出层;把主路上最近的那个卷积标成 convres(残差加在这个卷积算子里做),
                                  shortcut 上的卷积挪到它前面(先算 shortcut,再算带加法的卷积 —— resnet50.json 的次序)
    BatchNorm / ReLU / Dropout / Flatten -> 不出层(BN 折进卷积的量化系数;ReLU 在卷积算子里)
认不出的模块(转置卷积、注意力、LSTM …)不出层,末尾列出来 —— 有这类层时层表不完整,不要拿去估。
层表字段的含义见 docs/层表与固件规格-格式.md。

验证:对仓库里三张手写的 CNN 层表,去掉名字后比 (类型, cin, cout, h, w, ky, kx, stride) ——
    torchvision resnet50                       vs models/nets/resnet50.json   56 层逐层相同(含次序)
    hub cifar100_vgg16_bn --no-head            vs models/nets/vgg16.json      18 层逐层相同
    hub cifar100_resnet20 --no-head            vs models/nets/resnet20.json   21 层逐层相同。4 个步长 2 的卷积
                                                 (layer2 / layer3 第一块的 3×3 和 downsample)照网络写输入尺寸 + stride 2
                                                 (h=32、stride=2);写成输出尺寸 + 步长 1(h=16)时输出像素数相同,
                                                 但 DSE 整网差 2.2%(92,489 对 94,530 拍)。
                                                 次序也有一处约定不同:手写表把 downsample 放在整个块前面,这里放在带加法的卷积前面。
手写的 vgg16.json / resnet20.json 没有分类头(全局池化 + 全连接),所以比的时候加了 --no-head。
比对脚本:models/torch2net_cmp.py <导入器出的.json> <手写的.json>。
"""
import argparse
import importlib.util
import io
import json
import operator
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts"))
try:
    from aivado_i18n import T          # 中英输出(默认中文;AIVADO_LANG=en 或 aivado.py --lang en 出英文)
except ImportError:                    # 单独拷走这个文件用时没有 scripts/:只出中文
    def T(zh, en=None):
        return zh

for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass


def die(msg, rc=1):
    sys.stderr.write(msg.rstrip() + "\n")
    sys.exit(rc)


def build_model(a):
    try:
        import torch  # noqa: F401
    except ImportError:
        die(T("torch2net: 这个解释器(%s)里没有 torch。\n"
              "  只读结构、不要权重,CPU 版就行:pip install torch torchvision\n"
              "  本仓库在 Windows 上的做法是到 WSL 里跑:wsl -d Ubuntu-22.04 -- python3 models/torch2net.py …",
              "torch2net: no torch in this interpreter (%s).\n"
              "  Only the structure is read, no weights, so the CPU build is enough: pip install torch torchvision\n"
              "  On Windows this repository runs it inside WSL: wsl -d Ubuntu-22.04 -- python3 models/torch2net.py ...") % sys.executable)
    import torch
    if a.tv:
        try:
            import torchvision
        except ImportError:
            die(T("torch2net: --tv 要 torchvision,这个解释器(%s)里没有。\n"
                  "  pip install torchvision;或者到 WSL 里跑(本仓库的做法):wsl -d Ubuntu-22.04 -- python3 models/torch2net.py …",
                  "torch2net: --tv needs torchvision, which this interpreter (%s) does not have.\n"
                  "  pip install torchvision; or run inside WSL (what this repository does): "
                  "wsl -d Ubuntu-22.04 -- python3 models/torch2net.py ...") % sys.executable)
        ctor = getattr(torchvision.models, a.tv, None)
        if ctor is None:
            names = sorted(n for n in dir(torchvision.models) if n[0].islower() and callable(getattr(torchvision.models, n)))
            die(T("torch2net: torchvision.models 里没有 %r。有的(节选):%s",
                  "torch2net: torchvision.models has no %r. Available (excerpt): %s") % (a.tv, ", ".join(names[:40])))
        try:
            return ctor(weights=None), a.tv
        except TypeError:
            return ctor(pretrained=False), a.tv
    if a.hub:
        repo, name = a.hub
        try:
            return torch.hub.load(repo, name, pretrained=False, trust_repo=True), name
        except Exception as e:                      # 没网、仓库名写错、模型名写错
            die(T("torch2net: torch.hub.load(%r, %r) 失败:%s", "torch2net: torch.hub.load(%r, %r) failed: %s") % (repo, name, e))
    path, _, fn = a.py.partition(":")
    if not os.path.isfile(path) or not fn:
        die(T("torch2net: --py 写成 文件.py:函数名(函数不带参数,返回 nn.Module);收到 %r",
              "torch2net: write --py as file.py:function (the function takes no arguments and returns an nn.Module); got %r") % a.py)
    spec = importlib.util.spec_from_file_location("_user_model", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    if not hasattr(mod, fn):
        die(T("torch2net: %s 里没有 %s()", "torch2net: %s has no %s()") % (path, fn))
    return getattr(mod, fn)(), os.path.splitext(os.path.basename(path))[0]


def two(v):
    return (v, v) if isinstance(v, int) else (int(v[0]), int(v[1]))


def convert(model, chw, with_head=True):
    import torch
    import torch.fx as fx
    import torch.nn as nn
    from torch.fx.passes.shape_prop import ShapeProp

    model.eval()
    try:
        gm = fx.symbolic_trace(model)
    except Exception as e:
        die(T("torch2net: torch.fx 走不通这个网络(前向里有依赖数据的 Python 控制流?):%s\n"
              "  这类网络得手写层表,格式见 docs/层表与固件规格-格式.md。",
              "torch2net: torch.fx cannot trace this network (data-dependent Python control flow in forward?): %s\n"
              "  Such a network needs a hand-written layer table; format in docs/层表与固件规格-格式.md (English first).") % e)
    x = torch.zeros(1, *chw)
    try:
        import contextlib
        with contextlib.redirect_stderr(io.StringIO()):      # ShapeProp 出错时自己往 stderr 打一份 traceback,不要它
            ShapeProp(gm).propagate(x)
    except Exception as e:
        why = str(e.__cause__ or e).strip().splitlines()        # ShapeProp 把原始异常包了一层,原因在 __cause__ 里
        why = next((l for l in why if "expected" in l or "mismatch" in l), why[0] if why else type(e).__name__)
        die(T("torch2net: 用输入 %s 推形状失败(--input 的通道数 / 尺寸对吗?):%s",
              "torch2net: shape inference failed with input %s (are the channel count / size in --input right?): %s")
            % ("×".join(map(str, chw)), why[:300]))
    mods = dict(gm.named_modules())

    def shape(n):
        tm = n.meta.get("tensor_meta")
        return tuple(tm.shape) if tm is not None and hasattr(tm, "shape") else None

    PASS = (nn.BatchNorm2d, nn.ReLU, nn.ReLU6, nn.Identity, nn.Dropout, nn.Dropout2d, nn.Flatten, nn.Hardtanh)
    layers, unknown, node_layer = [], [], {}

    conv_node = {}                                    # 层(按 id)-> 它的 fx 节点

    def src_conv(n, depth=0):
        """沿着「不出层」的节点往回找:这个值是哪个卷积层算出来的。
        返回 (层, 独占):独占 = 从那个卷积到这里每个值都只有一个用处(这个卷积就是为这次加法算的);
        不独占 = 那是前面某一层的输出、被别处也用着(恒等的 shortcut)。找不到返回 (None, False)。"""
        excl = True
        while n is not None and depth < 16:
            if len(n.users) != 1:
                excl = False
            if n in node_layer:
                return node_layer[n], excl
            if n.op == "call_module" and isinstance(mods[n.target], PASS):
                n = n.args[0] if n.args else None
            elif n.op in ("call_function", "call_method") and getattr(n.target, "__name__", n.target) in ("relu", "relu_", "flatten", "relu6"):
                n = n.args[0] if n.args else None
            else:
                return None, False
            depth += 1
        return None, False

    for n in gm.graph.nodes:
        if n.op == "call_module":
            m = mods[n.target]
            ish = shape(n.args[0]) if n.args else None
            osh = shape(n)
            nm = str(n.target).replace(".", "_")
            if isinstance(m, nn.Conv2d):
                ky, kx = two(m.kernel_size)
                sy, sx = two(m.stride)
                L = {"name": nm, "type": "conv", "cin": m.in_channels, "cout": m.out_channels, "h": ish[2], "w": ish[3], "ky": ky, "kx": kx}
                if m.groups > 1:
                    if m.groups == m.in_channels == m.out_channels:
                        L.update(cin=1, groups=m.groups, depthwise=True)
                    else:
                        unknown.append("%s: 分组卷积 groups=%d(不是 depthwise),算子库没有" % (n.target, m.groups))
                        continue
                if sy != sx:
                    unknown.append("%s: 两个方向步长不同 %s" % (n.target, (sy, sx)))
                if sy > 1:
                    L["stride"] = sy
                layers.append(L)
                node_layer[n] = L
                conv_node[id(L)] = n
            elif isinstance(m, (nn.MaxPool2d, nn.AvgPool2d)):
                ky, kx = two(m.kernel_size)
                sy, _ = two(m.stride if m.stride is not None else m.kernel_size)
                L = {"name": nm, "type": "pool", "cin": ish[1], "cout": ish[1], "h": ish[2], "w": ish[3], "ky": ky, "kx": kx}
                if sy > 1:
                    L["stride"] = sy
                layers.append(L)
            elif isinstance(m, nn.AdaptiveAvgPool2d):
                if osh is not None and tuple(osh[2:]) != (1, 1):
                    unknown.append("%s: AdaptiveAvgPool2d 输出 %s 不是 1×1" % (n.target, tuple(osh[2:])))
                    continue
                if ish[2] == 1 and ish[3] == 1:
                    continue                          # 输入已经是 1×1(CIFAR 的 VGG):什么都不做
                if with_head:
                    layers.append({"name": "gap", "type": "pool", "cin": ish[1], "cout": ish[1], "h": ish[2], "w": ish[3], "ky": ish[2], "kx": ish[3]})
            elif isinstance(m, nn.Linear):
                if with_head:
                    layers.append({"name": nm, "type": "fc", "cin": m.in_features, "cout": m.out_features})
            elif isinstance(m, PASS):
                pass
            else:
                unknown.append("%s: %s" % (n.target, type(m).__name__))
        elif n.op in ("call_function", "call_method"):
            tname = getattr(n.target, "__name__", str(n.target))
            if n.target in (operator.add, operator.iadd) or tname in ("add", "add_", "iadd"):
                if len(n.args) >= 2 and all(hasattr(a, "op") for a in n.args[:2]):
                    (la, ea), (lb, eb) = src_conv(n.args[0]), src_conv(n.args[1])
                    #   两个加数里:为这次加法单独算出来的卷积(独占)是主路或 downsample;被别处也用着的是恒等的 shortcut。
                    cands = [l for l, e in ((la, ea), (lb, eb)) if l is not None and e]
                    main = short = None
                    if len(cands) == 2 and cands[0] is not cands[1]:
                        #   两个都是:downsample 读的是块的输入(那个值至少还有主路第一层在用),主路最后一个卷积读的是上一层(只此一用)
                        def in_users(L):
                            cn = conv_node[id(L)]
                            return len(cn.args[0].users) if cn.args and hasattr(cn.args[0], "users") else 1
                        main, short = (cands[0], cands[1]) if in_users(cands[0]) <= in_users(cands[1]) else (cands[1], cands[0])
                    elif cands:
                        main = cands[0]
                    if main is not None:
                        main["type"] = "convres"
                        #   shortcut 上有卷积(downsample)时,把它挪到带加法的那个卷积前面:先算 shortcut,再算带加法的卷积
                        if short is not None and layers.index(short) > layers.index(main):
                            layers.remove(short)
                            layers.insert(layers.index(main), short)
                    else:
                        unknown.append("加法 %s: 找不到为它算出来的卷积(残差加没有归到哪个卷积上)" % n.name)
            elif tname in ("adaptive_avg_pool2d", "avg_pool2d", "max_pool2d", "mean"):
                ish = shape(n.args[0])
                if tname == "max_pool2d" or tname == "avg_pool2d":
                    unknown.append("函数式的 %s(%s):请在网络里换成 nn 模块,或手工补这一层" % (tname, n.name))
                elif ish and (ish[2], ish[3]) != (1, 1) and with_head:
                    layers.append({"name": "gap", "type": "pool", "cin": ish[1], "cout": ish[1], "h": ish[2], "w": ish[3], "ky": ish[2], "kx": ish[3]})
            elif tname in ("relu", "relu_", "relu6", "flatten", "dropout", "view", "reshape", "size", "getattr", "getitem"):
                pass
            else:
                unknown.append("%s: %s" % (n.name, tname))
    return layers, unknown


def main():
    ap = argparse.ArgumentParser(prog="python aivado.py import-torch", description=T("PyTorch 的卷积网络 → Aivado 层表(models/nets/*.json)。只读结构,不要权重。",
                                               "PyTorch CNN -> Aivado layer table (models/nets/*.json). Structure only, no weights."),
                                 epilog=T("层表字段见 docs/层表与固件规格-格式.md。要 torch(--tv 还要 torchvision);Windows 上本仓库的做法是在 WSL 里跑:\n"
                                          "  wsl -d Ubuntu-22.04 -- python3 models/torch2net.py --tv resnet50 --input 3,224,224 -o work/resnet50.json",
                                          "Layer-table fields: docs/层表与固件规格-格式.md (bilingual). Needs torch (and torchvision for --tv); on Windows this "
                                          "repository runs it inside WSL:\n"
                                          "  wsl -d Ubuntu-22.04 -- python3 models/torch2net.py --tv resnet50 --input 3,224,224 -o work/resnet50.json"),
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--tv", metavar="NAME", help=T("torchvision.models 里的名字,如 resnet50、mobilenet_v2", "a name from torchvision.models, e.g. resnet50, mobilenet_v2"))
    g.add_argument("--hub", nargs=2, metavar=("REPO", "NAME"), help=T("torch.hub 的仓库和模型名,如 chenyaofo/pytorch-cifar-models cifar100_resnet20", "a torch.hub repository and model name, e.g. chenyaofo/pytorch-cifar-models cifar100_resnet20"))
    g.add_argument("--py", metavar="FILE.py:FUNC", help=T("自己的模型:FILE.py 里不带参数的 FUNC() 返回 nn.Module", "your own model: FUNC() in FILE.py takes no argument and returns an nn.Module"))
    ap.add_argument("--input", required=True, metavar="C,H,W", help=T("输入张量的形状,如 3,224,224", "shape of the input tensor, e.g. 3,224,224"))
    ap.add_argument("-o", "--out", help=T("写到哪个文件(不给就打印到标准输出)", "output file (default: print to stdout)"))
    ap.add_argument("--name", help=T("层表的 name 字段(默认用模型名)", "the layer table's name field (default: the model name)"))
    ap.add_argument("--no-head", action="store_true", help=T("不出分类头(全局平均池化和全连接)", "leave out the classifier head (global average pooling and the fully connected layer)"))
    ap.add_argument("--partial", action="store_true", help=T("有翻译不了的模块时也把(不完整的)层表写出来;默认不写", "write the (incomplete) table even if some modules cannot be translated; default: write nothing"))
    a = ap.parse_args()
    try:
        chw = tuple(int(v) for v in a.input.split(","))
        assert len(chw) == 3 and all(v > 0 for v in chw)
    except (ValueError, AssertionError):
        die(T("torch2net: --input 写成 通道,高,宽 三个正整数,如 3,224,224(收到 %r)",
              "torch2net: write --input as three positive integers channels,height,width, e.g. 3,224,224 (got %r)") % a.input, 2)
    model, default_name = build_model(a)
    layers, unknown = convert(model, chw, with_head=not a.no_head)
    if not layers:
        die(T("torch2net: 一层都没认出来(这不是卷积网络?)。认不出的:\n  ",
              "torch2net: not a single layer was recognised (is this a convolutional network?). Unrecognised:\n  ") + "\n  ".join(unknown[:20]))
    net = {"name": a.name or default_name,
           "source": "torch2net.py %s, input %s" % ("--tv " + a.tv if a.tv else ("--hub " + " ".join(a.hub) if a.hub else "--py " + a.py), a.input),
           "layers": layers}
    text = json.dumps(net, ensure_ascii=False, indent=1)
    kinds = {}
    for L in layers:
        kinds[L["type"]] = kinds.get(L["type"], 0) + 1
    summary = T("%d 层(%s)", "%d layers (%s)") % (len(layers), ", ".join("%s %d" % kv for kv in sorted(kinds.items())))
    if unknown and not a.partial:
        #   层表不完整时默认不写文件:写出来就会被拿去估,而估出来的数少了这些层。
        die(T("torch2net: 认出 %s,但有 %d 处翻译不了,层表不完整,没有写文件:\n  %s%s\n"
              "  网络里有卷积之外的结构(注意力、转置卷积、函数式的算子 …)时:transformer 用 `python aivado.py import-hf`,"
              "别的手写层表(docs/层表与固件规格-格式.md)。\n  确实要这份不完整的层表,加 --partial。",
              "torch2net: recognised %s, but %d places could not be translated; the layer table is incomplete and no file was written:\n  %s%s\n"
              "  When the network has structures other than convolutions (attention, transposed convolution, functional operators ...): "
              "use `python aivado.py import-hf` for a transformer, otherwise write the layer table by hand "
              "(docs/层表与固件规格-格式.md).\n  If you do want this incomplete table, add --partial.")
            % (summary, len(unknown), "\n  ".join(unknown[:12]),
               T("\n  …(共 %d 处)", "\n  ... (%d in total)") % len(unknown) if len(unknown) > 12 else ""), 3)
    if a.out:
        d = os.path.dirname(os.path.abspath(a.out))
        if not os.path.isdir(d):
            die(T("torch2net: 输出目录不存在:%s", "torch2net: the output directory does not exist: %s") % d)
        with open(a.out, "w", encoding="utf-8") as f:
            f.write(text + "\n")
    else:
        print(text)
    sys.stderr.write("torch2net: %s%s\n" % (summary, " -> " + a.out if a.out else ""))
    if unknown:
        sys.stderr.write(T("torch2net: ★有 %d 处没有翻译(--partial),层表不完整,先补上再拿去估:\n  %s\n",
                           "torch2net: ★%d places were not translated (--partial); the layer table is incomplete, complete it before estimating:\n  %s\n")
                         % (len(unknown), "\n  ".join(unknown[:30])))
        sys.exit(3)
    if a.out:
        sys.stderr.write(T("  接着:python aivado.py dse %s --brief\n", "  next: python aivado.py dse %s --brief\n") % a.out)


if __name__ == "__main__":
    main()
