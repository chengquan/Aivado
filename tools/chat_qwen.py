#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
chat_qwen.py —— 跟板上 FPGA Qwen2.5-0.5B(FP16,交付的 qwen05b 固件)用中文/英文聊天。

★用【原生 Windows Python】跑(要访问串口 COM12):
   & "<home>\\AppData\\Roaming\\uv\\python\\cpython-3.14.6-windows-x86_64-none\\python.exe" chat_qwen.py

原理(诚实版):
  板子固件 baremetal,prompt 编译期写死,不能串口喂 prompt。
  每条消息 = 改 prompt → 重编 11KB 固件(wsl,~30s)→ 串口下发+跑(powershell runcap,~30-60s)。
  固件的编译宏从 models/deploy/qwen05b.json 的 firmware_build 现读(和交付固件同一组宏,只多
  -DPROMPT_LEN / -DNGEN),权重 = 清单的 FP16 qwen_hw.bin,常驻 PS-DDR(-SkipWeights),不重灌;
  先 `xsct fpga/zcu102_psddr/board/load_sd_any.tcl qwen`。
  分词用 models/qwen_bpe.py(纯 stdlib,中文位精确),要 vocab.json / merges.txt / tokenizer.json
  (默认 models/qwen/,--tokenizer-dir 换;没有就 `python tools/fetch_qwen_tokenizer.py`)。

限制:
  - RAW 续写(非指令跟随):把话说成"开头",模型接着写。例:"中国的首都是" → "北京..."。
  - 长度:prompt ≤ min(TMAX-1, 120) 个 token(TMAX 从 acc_qwen.c 读,默认 64;120 = 预填充单趟的
    激活 BUF 上限),prompt + 回复 ≤ TMAX(固件到 TMAX 就停)。超了直接报错,不截断。
    长提示词本身不影响正确性:板上 5~39 id 对 HF float32 贪心 7/7 逐 token 一致
    (agent/tests/hf_board_sweep.py),docs/Qwen-上板部署-ZCU102.md Bug#5。
  - 慢:每轮 ~1-2 分钟。无多轮记忆。
  - 不再提供 INT4(-DINT4W):固件里那条路径还在,但 load_sd_any.tcl / 部署清单都没有 INT4 权重的灌法。

用法:  python chat_qwen.py            # 交互
        python chat_qwen.py --once "中国的首都是"
        python chat_qwen.py --ids 68990,105196,9370 --ngen 8   # 直接给 token 编号(不需要分词文件)
"""
import os, re, sys, subprocess, argparse
try:
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stdin.reconfigure(encoding="utf-8")
except Exception:
    pass

def _wsl_path(p):
    drive, rest = os.path.splitdrive(os.path.abspath(p))
    return "/mnt/%s%s" % (drive[0].lower(), rest.replace("\\", "/"))

ROOT    = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))   # 本文件在 tools/ 下
MODELS  = os.path.join(ROOT, "models")
BM      = os.path.join(ROOT, "sdk", "baremetal")                # Windows 路径(原生 python 文件 IO)
BM_WSL  = _wsl_path(BM)                                         # WSL 路径(build)
SRC     = os.path.join(BM, "examples", "acc_qwen.c")
CHATSRC = os.path.join(BM, "examples", "acc_qwen_chat.c")       # 工作副本,保持 acc_qwen.c 干净
BIN_OS  = os.path.join(BM, "build", "acc_qwen_chat.bin")
BIN_W   = BIN_OS
RUNCAP  = os.path.join(ROOT, "fpga", "zcu102_psddr", "board", "runcap_qwen.ps1")
MANIFEST = os.path.join(ROOT, "models", "deploy", "qwen05b.json")
BUILD_SH = os.path.join(BM, "build_qwen.sh")
HF_REPO  = "Qwen/Qwen2.5-0.5B-Instruct"
TOK_FILES = ("vocab.json", "merges.txt", "tokenizer.json")
PREFILL_MAX = 120                                               # 预填充单趟上限(激活 BUF 128KB:Tt×512×2B)
NGEN_MAX = 12                                                   # 每轮最多生成几个 token(短一点,少复读)

sys.path.insert(0, MODELS)
import qwen_bpe
TOK = None                                                      # load_tokenizer() 填

def load_tokenizer(d):
    """读 d 下的 Qwen 分词文件;缺文件时退出并说清楚去哪拿。"""
    missing = [f for f in TOK_FILES if not os.path.isfile(os.path.join(d, f))]
    if missing:
        sys.exit(f"  缺分词文件 {', '.join(missing)}(在 {d})。\n"
                 f"  它们是 Hugging Face 公开仓库 {HF_REPO} 里的 {' / '.join(TOK_FILES)}:\n"
                 f"    python tools/fetch_qwen_tokenizer.py --dir {d}\n"
                 f"  或 huggingface-cli download {HF_REPO} {' '.join(TOK_FILES)} --local-dir <目录>,再 --tokenizer-dir <目录>;\n"
                 f"  也可以不分词,直接 --ids 1,2,3 给 token 编号。")
    return qwen_bpe.QwenBPE(d)

def firmware_defs():
    """交付 qwen05b 固件的编译宏:解析清单 firmware_build 里的 `build_qwen.sh acc_qwen ['<defs>']`;
    没写 defs 的(清单写 defaults)就是 build_qwen.sh 的默认 DEFS。不在这里抄第二份。"""
    import json
    fb = json.load(open(MANIFEST, encoding="utf-8-sig")).get("firmware_build", "")
    m = re.search(r"build_qwen\.sh\s+([A-Za-z0-9_]+)\s*(?:'([^']*)')?", fb)
    if not m or m.group(1) != "acc_qwen":
        raise RuntimeError(f"{MANIFEST} 的 firmware_build 里找不到 build_qwen.sh acc_qwen:{fb!r}")
    if m.group(2) is not None:
        return m.group(2)
    with open(BUILD_SH, encoding="utf-8") as f:
        d = re.search(r"^DEFS=\$\{2:-([^}]*)\}", f.read(), re.M)
    if not d:
        raise RuntimeError("build_qwen.sh 里找不到默认 DEFS=${2:-...}")
    return d.group(1)

def firmware_tmax():
    """acc_qwen.c 的 `#define TMAX`(prompt + 生成的总长上限,KV cache 按它定尺)。"""
    with open(SRC, "r", encoding="utf-8", errors="replace") as f:
        m = re.search(r"^#define TMAX\s+(\d+)", f.read(), re.M)
    if not m:
        raise RuntimeError("acc_qwen.c 里没找到 #define TMAX")
    return int(m.group(1))

def plan_lengths(plen, tmax):
    """(prompt_len, ngen);prompt 超过固件上限时抛 ValueError,说明上限从哪来。"""
    pmax = min(tmax - 1, PREFILL_MAX)
    if plen < 1:
        raise ValueError("prompt 是空的")
    if plen > pmax:
        raise ValueError(f"prompt 有 {plen} 个 token,超过固件上限 {pmax}"
                         f" = min(TMAX-1 = {tmax - 1}, 预填充单趟 {PREFILL_MAX});请缩短")
    return plen, max(1, min(NGEN_MAX, tmax - plen))

def prep_source():
    with open(SRC, "r", encoding="utf-8", errors="replace") as f:
        txt = f.read()
    with open(CHATSRC, "w", encoding="utf-8", newline="\n") as f:
        f.write(txt)

def patch_prompt(ids):
    with open(CHATSRC, "r", encoding="utf-8", errors="replace") as f:
        txt = f.read()
    ids_str = ",".join(str(i) for i in ids)
    new = re.sub(r"(/\*PROMPT_IDS\*/)[^}]*", r"\1 " + ids_str + " ", txt, count=1)
    if new == txt:
        raise RuntimeError("没找到 /*PROMPT_IDS*/ 标记,补丁失败")
    with open(CHATSRC, "w", encoding="utf-8", newline="\n") as f:
        f.write(new)

def build(prompt_len, ngen):
    defs = f'{firmware_defs()} -DPROMPT_LEN={prompt_len} -DNGEN={ngen}'
    inner = f'cd {BM_WSL} && bash build_qwen.sh acc_qwen_chat "{defs}"'
    r = subprocess.run(["wsl", "bash", "-c", inner], capture_output=True, text=True)
    if r.returncode != 0 or not os.path.exists(BIN_OS):
        raise RuntimeError("固件编译失败:\n" + (r.stdout[-600:] or "") + (r.stderr[-600:] or ""))

def run_board(cap_sec=90):
    cmd = ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", RUNCAP,
           "-Prog", BIN_W, "-SkipWeights", "-CapSec", str(cap_sec)]
    r = subprocess.run(cmd, capture_output=True, text=True)
    out = (r.stdout or "") + (r.stderr or "")
    gen = [int(m) for m in re.findall(r"gen id=(\d+)", out)]
    return gen, out

def chat_once(text, verbose=True, ids=None, ngen_max=None):
    if ids is None:
        ids = TOK.encode(text)
    plen, ngen = plan_lengths(len(ids), firmware_tmax())
    if ngen_max:
        ngen = min(ngen, ngen_max)
    if verbose:
        print(f"  [tok] {text!r} -> {ids} (prompt_len={plen}, ngen={ngen})")
        print("  [build] 重编固件(qwen05b 清单的宏,~30s) ...", flush=True)
    patch_prompt(ids)
    build(plen, ngen)
    if verbose:
        print("  [run] 串口下发 + 板上解码 (~30-60s) ...", flush=True)
    gen, out = run_board()
    if not gen:
        print("  ⚠ 没抓到输出 token。板上尾部:")
        print("  " + "\n  ".join(out.splitlines()[-8:]))
        return ""
    if verbose:
        print(f"  [gen ids] {gen}")
    return TOK.decode(gen) if TOK else ""

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--once", help="单轮测试")
    ap.add_argument("--ids", help="直接给 prompt 的 token 编号(逗号分隔),跑一轮;不需要分词文件")
    ap.add_argument("--ngen", type=int, help="最多生成几个 token(默认 %d,且不超过 TMAX - prompt)" % NGEN_MAX)
    ap.add_argument("--tokenizer-dir", default=os.path.join(MODELS, "qwen"),
                    help="Qwen 分词文件目录(默认 models/qwen)")
    args = ap.parse_args()
    global TOK
    prep_source()
    if args.ids:
        ids = [int(x) for x in args.ids.replace(" ", "").split(",") if x]
        if os.path.isdir(args.tokenizer_dir) and all(os.path.isfile(os.path.join(args.tokenizer_dir, f)) for f in TOK_FILES):
            TOK = qwen_bpe.QwenBPE(args.tokenizer_dir)
        try:
            print("Qwen:", chat_once(args.ids, ids=ids, ngen_max=args.ngen))
        except ValueError as e:
            sys.exit(f"  出错: {e}")
        return
    TOK = load_tokenizer(args.tokenizer_dir)
    if args.once:
        try:
            print("Qwen:", args.once + chat_once(args.once, ngen_max=args.ngen))
        except ValueError as e:
            sys.exit(f"  出错: {e}")
        return
    print("=== FPGA Qwen 中文聊天 (RAW 续写 / 短句 / 每轮~1-2min) ===")
    print("把话说成开头,模型接着写。例:'中国的首都是'   (Ctrl-C 退出)\n")
    while True:
        try:
            text = input("你: ").strip()
        except (EOFError, KeyboardInterrupt):
            print("\n再见"); break
        if not text:
            continue
        try:
            reply = chat_once(text, ngen_max=args.ngen)
            print(f"Qwen: {text}{reply}\n")
        except Exception as e:
            print(f"  出错: {e}\n")

if __name__ == "__main__":
    main()
