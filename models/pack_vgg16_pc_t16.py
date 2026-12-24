#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# pack_vgg16_pc_t16.py —— 兼容壳,档位 Tout=16 / Tin=16。
#   真正的实现在同目录的 pack_vgg16_pc.py(带 --tout/--tin,四个档位共用一份);
#   本壳与直接调用它输出的 blob 逐字节相同。
#   保留这个文件名,是因为 models/deploy/vgg16.json 的 blob_build、build tcl 的前置说明
#   和多篇历史文档都按名字引用它 —— 删名字等于让那些指令失效。
import os
import runpy
import sys

sys.argv = [sys.argv[0], "--tout", "16", "--tin", "16"] + sys.argv[1:]
runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(__file__)), "pack_vgg16_pc.py"),
               run_name="__main__")
