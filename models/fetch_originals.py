#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""fetch_originals.py —— 把生成权重要用的「原始模型 / 数据集」取到脚本默认去找的位置,并核对大小和 SHA-256。

仓库里生成权重的脚本(pack_*.py、*_pc_ptq.py)是转换脚本:它们读事先放好的公开模型文件,不负责下载。
这个脚本补上「取」这一步。每一项都钉住了版本(Hugging Face 用提交号,其余是带指纹的文件名),
下载完按下面表里的 SHA-256 核对;核对不过的文件不留在盘上。只用标准库,不需要 torch / huggingface_hub。

  python models/fetch_originals.py                  # 列表:每一项在不在、放在哪、多大(不联网)
  python models/fetch_originals.py --all            # 全部取齐(约 3.7 GB)
  python models/fetch_originals.py resnet50 qwen    # 只取某几项;可以写项名,也可以写部署清单名(models/deploy/<名>.json)
  python models/fetch_originals.py --verify         # 把盘上已有的逐个重算 SHA-256(不联网)
  python models/fetch_originals.py --md             # 打印 docs/original-models.md 里那张表

  --dir D    模型根目录(默认 models/;ResNet-50 的脚本另认环境变量 AIVADO_MODEL_DIR,两处要一致)
  --home H   CIFAR-100 和 torch.hub 缓存放在 H 下(默认是用户家目录,脚本就是去那里找)
  --force    已经在盘上、核对也过的文件也重新下载
  --keep-archives   解包之后保留压缩包(默认 Imagenette 的 .tgz 解完就删;CIFAR-100 的包总是留着)

Gemma 要先在 Hugging Face 上用自己的账号同意许可,再把访问令牌放进环境变量 HF_TOKEN
(或者先 `huggingface-cli login`)。令牌只发给 huggingface.co,不会跟着跳转发到别的主机。
TinyStories 不在这里:models/export_tinystories.py 自己会下载。
"""
import argparse
import glob
import hashlib
import os
import shutil
import sys
import tarfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(ROOT, "scripts"))
from aivado_i18n import T  # noqa: E402  中英输出(默认中文;AIVADO_LANG=en 出英文)

for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

HF = "https://huggingface.co/%s/resolve/%s/%s"
QWEN_I = ("Qwen/Qwen2.5-0.5B-Instruct", "7ae557604adf67be50417f59c2c2f167def9a775")
QWEN_B = ("Qwen/Qwen2.5-0.5B", "060db6499f32faf8b98477b0a26969ef7d8b9987")
GEMMA = ("google/gemma-3-270m", "9b0cfec892e2bc2afd938c98eabe4e4a7b1e0ca1")
GPT2 = ("openai-community/gpt2", "607a30d783dfa663caf39e06633721c8d4cfcd7e")
VIT = ("timm/vit_small_patch16_224.augreg_in21k_ft_in1k", "7e2c55630205e1266030f18370f4c6ed1a514b52")
ZOO_REV = "786c16252c0fc58ee9adac063f8337cc4a7a497a"
ZOO_REL = "https://github.com/chenyaofo/pytorch-cifar-models/releases/download/"


def hf(repo, name):
    return HF % (repo[0], repo[1], name)


# 一项 = 一组文件。dst 的第一段是根:M = 模型根目录(--dir),H = 家目录(--home)。
# 文件的可选键:unpack = 解到哪个目录(相对同一个根),made = 解完应该有的目录,count = 那个目录下的文件数,
#   strip = 压缩包里的顶层目录名(解完改名成 made),need = 解出来必须有的文件,
#   md5 = 解出来的文件各自的 MD5(torchvision 认这个),drop = 解完删掉压缩包。
ITEMS = [
    dict(key="qwen", title="Qwen2.5-0.5B-Instruct", src="Hugging Face %s @ %s" % (QWEN_I[0], QWEN_I[1][:8]),
         page="https://huggingface.co/" + QWEN_I[0], used="qwen05b, qwen05b_mx, qwen05b_mx_nv4, qwen05b_rd512",
         files=[
             dict(dst="M/qwen/model.safetensors", url=hf(QWEN_I, "model.safetensors"), size=988097824,
                  sha="fdf756fa7fcbe7404d5c60e26bff1a0c8b8aa1f72ced49e7dd0210fe288fb7fe"),
             dict(dst="M/qwen/config.json", url=hf(QWEN_I, "config.json"), size=659,
                  sha="18e18afcaccafade98daf13a54092927904649e1dd4eba8299ab717d5d94ff45"),
             dict(dst="M/qwen/vocab.json", url=hf(QWEN_I, "vocab.json"), size=2776833,
                  sha="ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
             dict(dst="M/qwen/merges.txt", url=hf(QWEN_I, "merges.txt"), size=1671839,
                  sha="599bab54075088774b1733fde865d5bd747cbcc7a547c5bc12610e874e26f5e3"),
             dict(dst="M/qwen/tokenizer.json", url=hf(QWEN_I, "tokenizer.json"), size=7031645,
                  sha="c0382117ea329cdf097041132f6d735924b697924d6f6fc3945713e96ce87539"),
         ]),
    dict(key="qwen-base", title="Qwen2.5-0.5B (base)", src="Hugging Face %s @ %s" % (QWEN_B[0], QWEN_B[1][:8]),
         page="https://huggingface.co/" + QWEN_B[0], used="qwen05b_base, qwen05b_base_mx",
         files=[
             dict(dst="M/hf/Qwen2.5-0.5B/model.safetensors", url=hf(QWEN_B, "model.safetensors"), size=988097824,
                  sha="88c142557820ccad55bb59756bfcfcf891de9cc6202816bd346445188a0ed342"),
             dict(dst="M/hf/Qwen2.5-0.5B/config.json", url=hf(QWEN_B, "config.json"), size=681,
                  sha="479dcf0c5286339e41ad3992cd08ae88a467c4187587936248e2b7c96283484b"),
         ]),
    dict(key="gemma", title="Gemma-3-270m", src="Hugging Face %s @ %s" % (GEMMA[0], GEMMA[1][:8]),
         page="https://huggingface.co/" + GEMMA[0], used="gemma3_270m, gemma3_270m_mx, gemma3_270m_rd512", gated=True,
         files=[
             dict(dst="M/gemma/model.safetensors", url=hf(GEMMA, "model.safetensors"), size=536223056,
                  sha="abb58eb73aece5163624090d5383c59cbcdb9e9539ec84cb864f74386c4b21d5"),
             dict(dst="M/gemma/config.json", url=hf(GEMMA, "config.json"), size=1352,
                  sha="8983343e5bfbf8e336d222a522a1d781443491e9de2d081b8856f8fd26ab6046"),
         ]),
    dict(key="gpt2", title="GPT-2 small", src="Hugging Face %s @ %s" % (GPT2[0], GPT2[1][:8]),
         page="https://huggingface.co/" + GPT2[0], used="gpt2_small*, 8 manifests",
         files=[
             dict(dst="M/gpt2/pytorch_model.bin", url=hf(GPT2, "pytorch_model.bin"), size=548118077,
                  sha="7c5d3f4b8b76583b422fcb9189ad6c89d5d97a094541ce8932dce3ecabde1421"),
             dict(dst="M/gpt2/config.json", url=hf(GPT2, "config.json"), size=665,
                  sha="0daed7749b4f02b8f76240d5444551d7b08712dab4d0adb8239c56ba823bb7b4"),
             dict(dst="M/gpt2/vocab.json", url=hf(GPT2, "vocab.json"), size=1042301,
                  sha="196139668be63f3b5d6574427317ae82f612a97c5d1cdaf36ed2256dbf636783"),
             dict(dst="M/gpt2/merges.txt", url=hf(GPT2, "merges.txt"), size=456318,
                  sha="1ce1664773c50f3e0cc8842619a93edc4624525b728b188a9e0be33b7726adc5"),
         ]),
    dict(key="deit-small", title="DeiT-small (patch 16, 224)", src="dl.fbaipublicfiles.com/deit",
         page="https://github.com/facebookresearch/deit", used="deit_small, deit_small_mx, deit_small_mx256, deit_small_t8",
         files=[
             dict(dst="M/deit_small_patch16_224.pth",
                  url="https://dl.fbaipublicfiles.com/deit/deit_small_patch16_224-cd65a155.pth", size=88251143,
                  sha="cd65a15597004d0ce19d7a9daef969903972db5b398e3a5febcd3c4df1d8f59f"),
         ]),
    dict(key="vit-small", title="ViT-small (patch 16, 224, AugReg)", src="Hugging Face %s @ %s" % (VIT[0], VIT[1][:8]),
         page="https://huggingface.co/" + VIT[0], used="vit_small, vit_small_mx",
         files=[
             dict(dst="M/vit_small_patch16_224.pth", url=hf(VIT, "pytorch_model.bin"), size=88257517,
                  sha="ce9fa8810cf4519ba5b3935853c5a22d67a5ea291e2c64f213610ac0afb5d632"),
         ]),
    dict(key="resnet50", title="ResNet-50 (torchvision, ImageNet-1k V1)", src="download.pytorch.org",
         page="https://pytorch.org/vision/stable/models/resnet.html", used="resnet50*, 6 manifests (+ imagenette)",
         needs=["imagenette"],
         files=[
             dict(dst="M/resnet50-0676ba61.pth", url="https://download.pytorch.org/models/resnet50-0676ba61.pth",
                  size=102530333, sha="0676ba61b6795bbe1773cffd859882e5e297624d384b6993f7c9e683e722fb8a"),
         ]),
    dict(key="mobilenetv2", title="MobileNetV2 (torchvision, ImageNet-1k V1)", src="download.pytorch.org",
         page="https://pytorch.org/vision/stable/models/mobilenetv2.html", used="mobilenetv2 (+ imagenette)",
         needs=["imagenette"],
         files=[
             dict(dst="M/mobilenet_v2-b0353104.pth", url="https://download.pytorch.org/models/mobilenet_v2-b0353104.pth",
                  size=14212972, sha="b03531047ffacf1e2488318dcd2aba1126cde36e3bfe1aa5cb07700aeeee9889"),
         ]),
    dict(key="imagenette", title="Imagenette (320 px)", src="s3.amazonaws.com/fast-ai-imageclas",
         page="https://github.com/fastai/imagenette", used="resnet50*, mobilenetv2 (calibration + accuracy)",
         files=[
             dict(dst="M/imagenette2-320.tgz", url="https://s3.amazonaws.com/fast-ai-imageclas/imagenette2-320.tgz",
                  size=341663724, sha="569b4497c98db6dd29f335d1f109cf315fe127053cedf69010d047f0188e158c",
                  unpack="M", made="M/imagenette2-320", count=13395, drop=True),
         ]),
    dict(key="cifar100", title="CIFAR-100 (python version)", src="www.cs.toronto.edu/~kriz",
         page="https://www.cs.toronto.edu/~kriz/cifar.html", used="vgg16*, resnet20_pc (calibration + accuracy)",
         files=[
             dict(dst="H/cifar_data/cifar-100-python.tar.gz", url="https://www.cs.toronto.edu/~kriz/cifar-100-python.tar.gz",
                  size=169001437, sha="85cd44d02ba6437773c5bbd22e183051d648de2e7d6b014e1ef29b855ba677a7",
                  unpack="H/cifar_data", made="H/cifar_data/cifar-100-python",
                  md5={"train": "16019d7e3df5f24257cddd939b257f8d", "test": "f0ef6b0ae62326f3e7ffdfab6717acfc",
                       "meta": "7973b15100ade9c7d40fb424638fde48"}),
         ]),
    dict(key="cifar-zoo", title="CIFAR-100 VGG-16-BN + ResNet-20 (chenyaofo/pytorch-cifar-models)",
         src="github.com/chenyaofo/pytorch-cifar-models @ %s" % ZOO_REV[:8],
         page="https://github.com/chenyaofo/pytorch-cifar-models", used="vgg16*, resnet20_pc (+ cifar100)",
         needs=["cifar100"],
         files=[
             dict(dst="H/.cache/torch/hub/checkpoints/cifar100_vgg16_bn-7d8c4031.pt",
                  url=ZOO_REL + "vgg/cifar100_vgg16_bn-7d8c4031.pt", size=61265176,
                  sha="7d8c4031aee657cfa20039610394e2381bc6d907e9b9a35190d51bceb172d30b"),
             dict(dst="H/.cache/torch/hub/checkpoints/cifar100_resnet20-23dac2f1.pt",
                  url=ZOO_REL + "resnet/cifar100_resnet20-23dac2f1.pt", size=1162479,
                  sha="23dac2f1bc53fd65b9fd0bd30a46f91ab39fa16505430cc7999662237598209d"),
             dict(dst="H/.cache/torch/hub/chenyaofo_pytorch-cifar-models_master.zip",
                  url="https://github.com/chenyaofo/pytorch-cifar-models/archive/%s.zip" % ZOO_REV, size=None, sha=None,
                  unpack="H/.cache/torch/hub", made="H/.cache/torch/hub/chenyaofo_pytorch-cifar-models_master",
                  strip="pytorch-cifar-models-" + ZOO_REV, need=[("hubconf.py",), ("pytorch_cifar_models", "resnet.py"), ("pytorch_cifar_models", "vgg.py")],
                  drop=True),
         ]),
]
BY_KEY = {it["key"]: it for it in ITEMS}

# 部署清单名 -> 要哪几项(按前缀,先长后短)。空 = 不需要原始模型(权重在仓库里,或者是自检)。
MODEL_RULES = [
    ("qwen05b_base", ["qwen-base"]), ("qwen05b", ["qwen"]), ("gemma3_270m", ["gemma"]), ("gpt2_small", ["gpt2"]),
    ("deit_small", ["deit-small"]), ("vit_small", ["vit-small"]), ("resnet50", ["resnet50", "imagenette"]),
    ("mobilenetv2", ["mobilenetv2", "imagenette"]), ("resnet20_pc", ["cifar100", "cifar-zoo"]), ("resnet20", []),
    ("vgg16", ["cifar100", "cifar-zoo"]), ("tinystories", []), ("mx_selftest", []),
]


def items_of_model(name):
    for pre, keys in MODEL_RULES:
        if name == pre or name.startswith(pre + "_"):
            return keys
    return None


class Paths(object):
    def __init__(self, mdir, home):
        self.m, self.h = mdir, home

    def __call__(self, dst):
        root, rel = dst.split("/", 1) if "/" in dst else (dst, "")
        base = self.m if root == "M" else self.h
        return os.path.normpath(os.path.join(base, *rel.split("/"))) if rel else base


def human(n):
    if n is None:
        return "?"
    for unit, div in (("GB", 1 << 30), ("MB", 1 << 20), ("KB", 1 << 10)):
        if n >= div:
            return "%.1f %s" % (n / float(div), unit)
    return "%d B" % n


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for blk in iter(lambda: fh.read(1 << 20), b""):
            h.update(blk)
    return h.hexdigest()


def md5_of(path):
    h = hashlib.md5()
    with open(path, "rb") as fh:
        for blk in iter(lambda: fh.read(1 << 20), b""):
            h.update(blk)
    return h.hexdigest()


def unpacked_ok(f, P, deep=False):
    """解包结果在不在。deep = 连内容一起核(MD5)。"""
    made = P(f["made"])
    if not os.path.isdir(made):
        return False
    for parts in f.get("need", []):           # 解出来必须有的文件(路径按段写)
        if not os.path.isfile(os.path.join(made, *parts)):
            return False
    for rel, want in f.get("md5", {}).items():
        p = os.path.join(made, rel)
        if not os.path.isfile(p) or (deep and md5_of(p) != want):
            return False
    if f.get("count") is not None:
        n = sum(len(fs) for _, _, fs in os.walk(made))
        if n != f["count"]:
            return False
    return True


def file_state(f, P, deep=False):
    """'ok' / 'missing' / 'bad'(大小或校验对不上)。deep = 重算校验值。要解包的项看的是解出来的目录。"""
    if f.get("made"):
        if unpacked_ok(f, P, deep):
            return "ok"
        return "bad" if os.path.isdir(P(f["made"])) else "missing"
    p = P(f["dst"])
    if not os.path.isfile(p):
        return "missing"
    if f.get("size") is not None and os.path.getsize(p) != f["size"]:
        return "bad"
    if deep and f.get("sha") and sha256_of(p) != f["sha"]:
        return "bad"
    return "ok"


def item_state(it, P, deep=False):
    st = [file_state(f, P, deep) for f in it["files"]]
    if all(s == "ok" for s in st):
        return "ok"
    if "bad" in st:
        return "bad"
    return "missing" if all(s == "missing" for s in st) else "partial"


def item_size(it):
    return sum(f["size"] or 0 for f in it["files"])


class _DropAuthOnRedirect(urllib.request.HTTPRedirectHandler):
    """跳到别的主机(CDN 的签名地址)时不带 Authorization:令牌只给 huggingface.co。"""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        new = urllib.request.HTTPRedirectHandler.redirect_request(self, req, fp, code, msg, headers, newurl)
        if new is not None and urllib.parse.urlsplit(newurl).netloc != urllib.parse.urlsplit(req.full_url).netloc:
            for k in list(new.headers):
                if k.lower() == "authorization":
                    del new.headers[k]
            for k in list(new.unredirected_hdrs):
                if k.lower() == "authorization":
                    del new.unredirected_hdrs[k]
        return new


OPENER = urllib.request.build_opener(_DropAuthOnRedirect())


def hf_token():
    for k in ("HF_TOKEN", "HUGGING_FACE_HUB_TOKEN"):
        if os.environ.get(k, "").strip():
            return os.environ[k].strip()
    home = os.environ.get("HF_HOME") or os.path.join(os.path.expanduser("~"), ".cache", "huggingface")
    try:
        with open(os.path.join(home, "token"), encoding="utf-8") as fh:
            return fh.read().strip() or None
    except OSError:
        return None


class Gated(Exception):
    pass


def download(f, dst, gated=False, tries=4):
    """断点续传到 dst + '.part',大小和 SHA-256 都对了才改名成 dst。"""
    part = dst + ".part"
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    tty = sys.stdout.isatty()
    for attempt in range(1, tries + 1):
        have = os.path.getsize(part) if os.path.exists(part) else 0
        if f.get("size") is not None and have > f["size"]:
            os.remove(part)
            have = 0
        req = urllib.request.Request(f["url"], headers={"User-Agent": "fetch-originals/1.0"})
        if have:
            req.add_header("Range", "bytes=%d-" % have)
        if gated and urllib.parse.urlsplit(f["url"]).netloc == "huggingface.co":
            tok = hf_token()
            if tok:
                req.add_header("Authorization", "Bearer " + tok)
        try:
            if f.get("size") is not None and have == f["size"]:
                break
            with OPENER.open(req, timeout=60) as r:
                if have and r.status != 206:
                    have = 0                      # 服务器不认 Range:从头来
                total = f.get("size")
                t0 = last = time.time()
                with open(part, "ab" if have else "wb") as out:
                    got = have
                    while True:
                        blk = r.read(1 << 20)
                        if not blk:
                            break
                        out.write(blk)
                        got += len(blk)
                        now = time.time()
                        if now - last >= (0.5 if tty else 15):
                            last = now
                            pct = ("%5.1f%%" % (100.0 * got / total)) if total else ""
                            line = "      %s %s  %s/s" % (pct, human(got), human(int((got - have) / max(now - t0, 1e-3))))
                            if tty:
                                sys.stdout.write("\r" + line + "   ")
                            else:
                                sys.stdout.write(line + "\n")
                            sys.stdout.flush()
                if tty:
                    sys.stdout.write("\r" + " " * 60 + "\r")
            break
        except urllib.error.HTTPError as e:
            if e.code in (401, 403) and gated:
                raise Gated()
            if e.code == 416 and os.path.exists(part):   # 续传的起点不对:丢掉重来
                os.remove(part)
                continue
            if attempt == tries or e.code in (401, 403, 404):
                raise
        except (urllib.error.URLError, OSError) as e:
            if attempt == tries:
                raise
            print(T("      中断(%s),5 秒后续传,第 %d / %d 次", "      interrupted (%s), resuming in 5 s, try %d of %d")
                  % (e, attempt + 1, tries))
        time.sleep(5)
    size = os.path.getsize(part)
    if f.get("size") is not None and size != f["size"]:
        os.remove(part)
        raise IOError(T("大小 %d,应为 %d", "size %d, expected %d") % (size, f["size"]))
    if f.get("sha"):
        got = sha256_of(part)
        if got != f["sha"]:
            os.remove(part)
            raise IOError(T("SHA-256 是 %s,应为 %s", "SHA-256 is %s, expected %s") % (got, f["sha"]))
    os.replace(part, dst)


def _safe(base, name):
    p = os.path.normpath(os.path.join(base, name))
    return p == base or p.startswith(base + os.sep)


def unpack(f, P):
    src, where, made = P(f["dst"]), P(f["unpack"]), P(f["made"])
    tmp = os.path.join(where, ".unpack")          # 名字短:Windows 上路径总长有 260 的限制
    if os.path.isdir(tmp):
        shutil.rmtree(tmp)
    os.makedirs(tmp)
    if src.endswith(".zip"):
        with zipfile.ZipFile(src) as z:
            for n in z.namelist():
                if not _safe(tmp, n):
                    raise IOError("unsafe path in archive: %s" % n)
            z.extractall(tmp)
    else:
        with tarfile.open(src) as t:
            for m in t.getmembers():
                if not _safe(tmp, m.name) or m.islnk() or m.issym() or m.isdev():
                    raise IOError("unsafe member in archive: %s" % m.name)
            if hasattr(tarfile, "data_filter"):
                t.extractall(tmp, filter="data")
            else:
                t.extractall(tmp)
    top = os.path.join(tmp, f.get("strip") or os.path.basename(made))
    if not os.path.isdir(top):
        raise IOError(T("压缩包里没有 %s", "the archive has no %s") % os.path.basename(top))
    if os.path.isdir(made):
        shutil.rmtree(made)
    os.makedirs(where, exist_ok=True)
    os.replace(top, made)
    shutil.rmtree(tmp)
    if not unpacked_ok(f, P, deep=True):
        raise IOError(T("解出来的 %s 不完整", "%s is incomplete after unpacking") % made)


def fetch_item(it, P, a):
    print("== %s  (%s)" % (it["key"], it["title"]))
    ok = True
    for f in it["files"]:
        dst = P(f["dst"])
        show = P(f["made"]) if f.get("made") else dst
        try:
            if not a.force and file_state(f, P, deep=True) == "ok":
                print(T("   已有  %s", "   have  %s") % show)
                continue
            if f.get("made") and not a.force and f.get("sha") and file_state(dict(f, made=None), P, deep=True) == "ok":
                pass                                  # 压缩包在、核对过:只差解包
            else:
                print(T("   下载  %s  (%s)", "   fetch %s  (%s)") % (f["url"], human(f.get("size"))))
                if os.path.exists(dst):
                    os.remove(dst)
                download(f, dst, gated=it.get("gated", False))
            if f.get("made"):
                print(T("   解包  -> %s", "   unpack -> %s") % P(f["made"]))
                unpack(f, P)
                if f.get("drop") and not a.keep_archives:
                    os.remove(dst)
            print(T("   好了  %s", "   done  %s") % show)
        except Gated:
            ok = False
            try:
                os.rmdir(os.path.dirname(dst))        # 刚建的空目录不留
            except OSError:
                pass
            print(T("   ★ %s 要先同意许可:用自己的 Hugging Face 账号打开 %s 点同意,\n"
                    "     再把访问令牌放进环境变量 HF_TOKEN(或者 huggingface-cli login),然后重跑这条命令。",
                    "   * %s is gated: open %s with your own Hugging Face account and accept the licence,\n"
                    "     then put an access token in the environment variable HF_TOKEN (or run huggingface-cli login) "
                    "and run this command again.") % (it["title"], it["page"]))
            break
        except (IOError, OSError, urllib.error.URLError) as e:
            ok = False
            print(T("   ★ 没取到 %s:%s", "   * could not fetch %s: %s") % (f["url"], e))
    return ok


def cmd_list(P, deep):
    word = {"ok": T("在", "present"), "missing": T("缺", "missing"), "partial": T("不全", "partial"),
            "bad": T("对不上", "MISMATCH")}
    print("%-12s %-9s %9s  %s" % (T("项", "item"), T("状态", "state"), T("大小", "size"), T("放在哪 / 谁用", "where / used by")))
    print("-" * 100)
    bad = 0
    for it in ITEMS:
        st = item_state(it, P, deep)
        bad += st == "bad"
        first = it["files"][0]
        where = os.path.dirname(P(first["dst"])) if not first.get("made") else P(first["made"])
        print("%-12s %-9s %9s  %s" % (it["key"], word[st], human(item_size(it)), where))
        print("%-12s %-9s %9s    %s%s" % ("", "", "", it["used"], T("  [要先同意许可]", "  [gated: accept the licence first]")
                                           if it.get("gated") else ""))
    print("-" * 100)
    print(T("共 %s。取:python models/fetch_originals.py --all(或者写项名 / 部署清单名)。"
            "TinyStories 由 models/export_tinystories.py 自己下载。",
            "%s in total. Fetch: python models/fetch_originals.py --all (or name items / deployment manifests). "
            "TinyStories is downloaded by models/export_tinystories.py itself.") % human(sum(item_size(i) for i in ITEMS)))
    if deep:
        print(T("已逐个重算校验值:对不上的 %d 项。", "Checksums recomputed: %d item(s) do not match.") % bad)
    return 1 if bad else 0


def cmd_md():
    def shown(f):
        d = (f["made"] + "/") if f.get("made") else f["dst"]
        return "`%s`" % d.replace("M/", "models/", 1).replace("H/", "~/", 1)

    print("| Item | What | Source (pinned) | Size | Goes to | Used by |")
    print("|---|---|---|---|---|---|")
    for it in ITEMS:
        print("| `%s` | %s%s | [%s](%s) | %s | %s | %s |" % (
            it["key"], it["title"], " (gated)" if it.get("gated") else "", it["src"], it["page"],
            human(item_size(it)), "<br>".join(shown(f) for f in it["files"]), it["used"]))
    return 0


def main():
    ap = argparse.ArgumentParser(description=T("取生成权重要用的原始模型和数据集,并核对 SHA-256",
                                               "fetch the original models and datasets the weight scripts read, "
                                               "and check their SHA-256"))
    ap.add_argument("names", nargs="*", help=T("项名或部署清单名;不写就只列表", "item or manifest names; none = list only"))
    ap.add_argument("--all", action="store_true", help=T("全部取齐", "fetch everything"))
    ap.add_argument("--verify", action="store_true", help=T("重算盘上已有文件的校验值(不联网)",
                                                            "recompute the checksums of what is on disk (no network)"))
    ap.add_argument("--md", action="store_true", help=T("打印文档里的那张表", "print the table used in the document"))
    ap.add_argument("--dir", default=HERE, help=T("模型根目录(默认 models/)", "model root (default models/)"))
    ap.add_argument("--home", default=os.path.expanduser("~"),
                    help=T("CIFAR-100 和 torch.hub 缓存的根(默认家目录)", "root for CIFAR-100 and the torch.hub cache (default: home)"))
    ap.add_argument("--force", action="store_true", help=T("已有的也重新下载", "download again even if present"))
    ap.add_argument("--keep-archives", action="store_true", help=T("解包后保留压缩包", "keep archives after unpacking"))
    a = ap.parse_args()
    P = Paths(os.path.abspath(a.dir), os.path.abspath(a.home))
    if a.md:
        return cmd_md()
    if not a.names and not a.all:
        return cmd_list(P, a.verify)

    keys = []
    manifests = sorted(os.path.basename(p)[:-5] for p in glob.glob(os.path.join(ROOT, "models", "deploy", "*.json")))
    for n in ([it["key"] for it in ITEMS] if a.all else a.names):
        if n in BY_KEY:
            want = [n]
        elif n in manifests and items_of_model(n) is not None:
            want = items_of_model(n)
            if not want:
                print(T("%s 不需要原始模型(权重在仓库里,或者由它自己的脚本下载)。",
                        "%s needs no original model (its weights are in the repository, or its own script downloads them).") % n)
        else:
            sys.exit(T("不认识 %s。项名:%s;或者写 models/deploy/ 下的清单名。",
                       "unknown name %s. Items: %s; or use a manifest name from models/deploy/.")
                     % (n, ", ".join(sorted(BY_KEY))))
        for k in want:
            for kk in BY_KEY[k].get("needs", []) + [k]:
                if kk not in keys:
                    keys.append(kk)
    failed = [k for k in keys if not fetch_item(BY_KEY[k], P, a)]
    print("-" * 100)
    if failed:
        print(T("没取齐:%s。", "Not complete: %s.") % ", ".join(failed))
        return 1
    if keys:
        print(T("取齐了:%s。下一步:python aivado.py prepare <模型> 会列出生成权重的命令。",
                "Fetched: %s. Next: python aivado.py prepare <model> lists the commands that generate the weights.")
              % ", ".join(keys))
    return 0


if __name__ == "__main__":
    sys.exit(main())
