"""aivado_agent —— FPGA 上 Qwen 的 PC 侧 agent。

设计原则：把 FPGA 当"慢而昂贵的神谕"——少问、问得短、答得短；重活全在 PC 侧。
详见 agent/README.md。
"""
from .agent import Agent
from .config import Config
from .backends import make_backend
from .tokenizer import Tokenizer
from .tools import build_registry

__all__ = ["Agent", "Config", "make_backend", "Tokenizer", "build_registry"]
__version__ = "0.1.0"
