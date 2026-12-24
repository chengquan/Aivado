#!/usr/bin/env python3
"""板控助手启动器。

    python run_agent.py --backend fake                 # 零依赖，立刻能跑
    python run_agent.py --backend local_hf --model ../models/qwen   # 本地全速开发
    python run_agent.py --backend fpga --port COM4     # 真板子（需 pyserial + tokenizer）
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from aivado_agent.cli import main  # noqa: E402

if __name__ == "__main__":
    raise SystemExit(main())
