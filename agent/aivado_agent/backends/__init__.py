"""Backend 实现：唯一接口 LLMBackend，三种实现按 config 选一。"""
from .base import BaseBackend, GenStats, LLMBackend, Prompt

__all__ = ["BaseBackend", "GenStats", "LLMBackend", "Prompt", "make_backend"]


def make_backend(cfg, detok=None) -> LLMBackend:
    """按配置构造 backend。延迟 import，避免没装 torch/pyserial 也能跑 fake。
    detok: ids→text 回调(tokenizer.decode);serve 固件吐 id 流,fpga 后端用它解词。"""
    kind = cfg.backend
    if kind == "fake":
        from .fake import FakeBackend
        return FakeBackend(delay_per_chunk=cfg.fake_delay)
    if kind == "fpga":
        from .fpga_serial import FpgaSerialBackend
        from ..prompts import stop_scan
        return FpgaSerialBackend(
            port=cfg.port, baud=cfg.baud,
            ctx_limit=cfg.ctx_limit, idle_timeout=cfg.idle_timeout,
            detok=detok,
            stop_fn=(stop_scan if cfg.early_stop else None),   # 提前停止(serve v2 host-stop)
        )
    if kind == "local_hf":
        from .local_hf import LocalHFBackend
        return LocalHFBackend(model_path=cfg.model_path, device=cfg.device)
    raise ValueError(f"未知 backend: {kind!r}（fake / fpga / local_hf）")
