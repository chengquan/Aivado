"""工具层：注册表 + 内置工具 + 板控。"""
from .base import Tool, ToolError, ToolRegistry


def build_registry(cfg) -> ToolRegistry:
    """按 config 组装工具注册表。"""
    from .builtins import register_builtins
    from .board import register_board

    reg = ToolRegistry()
    register_builtins(reg, file_root=cfg.file_root,
                      workspace=getattr(cfg, "workspace", "workspace"))
    register_board(reg, cfg)
    return reg


__all__ = ["Tool", "ToolError", "ToolRegistry", "build_registry"]
