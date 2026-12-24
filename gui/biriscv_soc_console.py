#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Aivado 串口控制台 —— biRISC-V SoC,tb_soc(全 RTL 外设)版

和 biriscv_console.py(tb_top / SystemC 版)长得一样,区别只在输入路径:
tb_soc 的 UART 是真 RTL,输入要经一条真实串行线。GUI 把你键入的命令**追加到一个
输入文件**,tb 里的串行发送器(reopen+fseek)把它按 8N1/BIT_DIV 一位位移进
uart_lite 的 RX 引脚 -> SBI console_getchar -> hvc0 -> busybox sh;内核/shell 的输出
从真实 uart_tx 串行线移出、被 tb 反序列化,经 stdout 回到这里。

依赖:  python3-tk
显示:  Windows 11 的 WSLg 自带图形;直接 `python3 biriscv_soc_console.py` 弹窗。
"""
import os
import re
import time
import codecs
import queue
import shutil
import socket
import threading
import subprocess
import tkinter as tk

# 剥掉 ANSI 转义码(busybox ls 等的颜色码),Tkinter 不解析它们,否则显示成乱码
_ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
from tkinter import scrolledtext

HERE = os.path.dirname(os.path.abspath(__file__))
BACKEND = os.path.join(HERE, "run_soc_backend.sh")
ROOT = os.path.dirname(HERE)
INPUT_FILE = os.path.join(ROOT, "tb", "tb_soc", ".gui_input.txt")
VCD_FILE = os.path.join(ROOT, "tb", "tb_soc", "tb_soc.fst")
OPENOCD_CFG = os.path.join(ROOT, "tools", "openocd", "aivado.cfg")
JTAG_PORT = 9999          # 仿真 remote_bitbang 监听端口(与 .cfg 一致)
OCD_TELNET = 4444         # OpenOCD telnet 命令端口

# 波形深度(verilator --trace-depth):录的层次越深 VCD 越大越慢。切换会重编对应深度的二进制(缓存)。
DEPTHS = {"顶层": "1", "+SoC接口": "2", "全部(大)": "0"}

# 可选镜像(下拉框):hvc0 = SBI 控制台(快);ttyUL0 = 内核 uartlite 驱动(真驱动,慢)
IMAGES = {
    "hvc0  (快)":          os.path.join(ROOT, "image", "biriscv-linux-5.4-hvc0.elf"),
    "ttyUL0  (真驱动·慢)": os.path.join(ROOT, "image", "biriscv-linux-5.4-ttyul0.elf"),
}

BM_EX_DIR = os.path.join(ROOT, "sdk", "baremetal", "examples")

def list_baremetal():
    """扫 sdk/baremetal/examples/*.c,返回 {程序名: 程序名}"""
    out = {}
    try:
        for f in sorted(os.listdir(BM_EX_DIR)):
            if f.endswith(".c"):
                out[f[:-2]] = f[:-2]
    except OSError:
        pass
    return out or {"(无示例)": ""}

BG, FG, BG2 = "#1e1e1e", "#d4d4d4", "#252526"
ACCENT, DIM, ERRCOL = "#4ec9b0", "#6a9955", "#f48771"


class Console(tk.Tk):
    def __init__(self):
        super().__init__()
        # 标题用纯 ASCII:WSLg 的窗口管理器字体没中文字形,中文标题会变方块
        self.title("Aivado Console  (biRISC-V SoC, full-RTL peripherals / real serial UART)")
        self.geometry("960x620")
        self.configure(bg=BG)
        self.proc = None
        self.q = queue.Queue()
        self._hist, self._hist_i = [], 0
        self._ansi_pending = ""        # 跨批次剥离 ANSI 码时,暂存末尾半截的转义序列
        # 增量 UTF-8 解码器:跨 drain 批次缓存半个多字节字符(否则汉字被拆 -> 乱码/?)
        self._dec = codecs.getincrementaldecoder("utf-8")("replace")
        self._build_ui()
        self.after(40, self._drain)
        self.protocol("WM_DELETE_WINDOW", self._on_close)

    def _build_ui(self):
        """整个窗口,自上而下:工具栏、串口输出;底部(先 pack 的在最下)是调试面板,其上是输入行。"""
        self._build_toolbar()
        self._build_output()
        self._build_debug_panel()
        self._build_input_row()

    def _build_toolbar(self):
        """顶部工具栏:启动 / 停止 / Ctrl-C / 清屏、模式和镜像(或程序)下拉、虚拟磁盘 / JTAG / 录波形、状态。"""
        bar = tk.Frame(self, bg=BG2); bar.pack(side="top", fill="x")
        self.btn_start = tk.Button(bar, text="▶ 启动 Linux", command=self.start,
                                   bg="#0e639c", fg="white", relief="flat", padx=10, pady=4)
        self.btn_start.pack(side="left", padx=(8, 4), pady=6)
        self.btn_stop = tk.Button(bar, text="■ 停止", command=self.stop, state="disabled",
                                  bg="#5a1d1d", fg="white", relief="flat", padx=10, pady=4)
        self.btn_stop.pack(side="left", padx=4, pady=6)
        self.btn_ctrlc = tk.Button(bar, text="Ctrl-C", command=lambda: self._send_raw("\x03"),
                                   state="disabled", bg="#3a3d41", fg="white", relief="flat",
                                   padx=8, pady=4)
        self.btn_ctrlc.pack(side="left", padx=4, pady=6)
        tk.Button(bar, text="清屏", command=self.clear, bg="#3a3d41", fg="white",
                  relief="flat", padx=8, pady=4).pack(side="left", padx=4, pady=6)
        # 模式下拉(Linux / 裸机 / QSPI拷贝启动 / QSPI XIP启动)
        tk.Label(bar, text="模式:", bg=BG2, fg="#999").pack(side="left", padx=(12, 2))
        self.mode_var = tk.StringVar(value="Linux")
        self.mode_menu = tk.OptionMenu(bar, self.mode_var, "Linux", "裸机",
                                       "QSPI拷贝启动", "QSPI XIP启动", "JTAG拷贝启动",
                                       "QSPI控制器自测",
                                       command=self._on_mode)
        self.mode_menu.configure(bg="#3a3d41", fg="white", relief="flat",
                                 highlightthickness=0, activebackground="#0e639c")
        self.mode_menu["menu"].configure(bg="#3a3d41", fg="white")
        self.mode_menu.pack(side="left", padx=2, pady=6)
        # 选择下拉(随模式变:Linux=镜像, 裸机=程序)
        self.sel_var = tk.StringVar(value=list(IMAGES.keys())[0])
        self.sel_menu = tk.OptionMenu(bar, self.sel_var, *IMAGES.keys())
        self.sel_menu.configure(bg="#3a3d41", fg="white", relief="flat",
                                highlightthickness=0, activebackground="#0e639c")
        self.sel_menu["menu"].configure(bg="#3a3d41", fg="white")
        self.sel_menu.pack(side="left", padx=2, pady=6)
        # 虚拟磁盘(仅 Linux):勾上则挂载 disk.hex,程序出现在 /opt(不用重建内核)
        self.disk_var = tk.BooleanVar(value=True)
        self.chk_disk = tk.Checkbutton(bar, text="虚拟磁盘", variable=self.disk_var,
                                       bg=BG2, fg=FG, selectcolor=BG, activebackground=BG2,
                                       activeforeground=FG, relief="flat")
        self.chk_disk.pack(side="left", padx=(10, 0))
        # JTAG 调试:勾上启动时仿真带 +JTAG,可用下方 OpenOCD 控制台连接
        self.jtag_var = tk.BooleanVar(value=False)
        self.chk_jtag = tk.Checkbutton(bar, text="JTAG调试", variable=self.jtag_var,
                                       bg=BG2, fg=FG, selectcolor=BG, activebackground=BG2,
                                       activeforeground=FG, relief="flat")
        self.chk_jtag.pack(side="left", padx=(10, 0))
        # 录波形 + 查看波形
        self.trace_var = tk.BooleanVar(value=False)
        self.chk_trace = tk.Checkbutton(bar, text="录波形", variable=self.trace_var,
                                        bg=BG2, fg=FG, selectcolor=BG, activebackground=BG2,
                                        activeforeground=FG, relief="flat")
        self.chk_trace.pack(side="left", padx=(12, 0))
        tk.Label(bar, text="周期", bg=BG2, fg="#999").pack(side="left")
        self.cyc_entry = tk.Entry(bar, width=8, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.cyc_entry.insert(0, "1000000")
        self.cyc_entry.pack(side="left", padx=2, pady=6)
        tk.Label(bar, text="深度", bg=BG2, fg="#999").pack(side="left")
        self.depth_var = tk.StringVar(value=list(DEPTHS.keys())[0])
        self.depth_menu = tk.OptionMenu(bar, self.depth_var, *DEPTHS.keys())
        self.depth_menu.configure(bg="#3a3d41", fg="white", relief="flat", highlightthickness=0)
        self.depth_menu["menu"].configure(bg="#3a3d41", fg="white")
        self.depth_menu.pack(side="left", padx=2, pady=6)
        self.btn_wave = tk.Button(bar, text="📊 查看波形", command=self.view_wave,
                                  bg="#3a3d41", fg="white", relief="flat", padx=8, pady=4)
        self.btn_wave.pack(side="left", padx=4, pady=6)
        self.status = tk.Label(bar, text="○ 未启动", bg=BG2, fg="#999")
        self.status.pack(side="right", padx=10)

    def _build_output(self):
        """中间的串口输出区(sys / err 两种着色)。"""
        self.out = scrolledtext.ScrolledText(self, bg=BG, fg=FG, insertbackground=FG,
                                             font=("Monospace", 10), wrap="char",
                                             relief="flat", padx=8, pady=6, state="disabled")
        self.out.pack(side="top", fill="both", expand=True)
        self.out.tag_config("sys", foreground=ACCENT)
        self.out.tag_config("err", foreground=ERRCOL)

    def _build_debug_panel(self):
        """底部的 OpenOCD 调试控制台:第 1 ~ 2 行(连接、内存读写、核调试)常显;QSPI flash 的第 3 ~ 6 行收在折叠区里。"""
        # ---- OpenOCD 调试控制台(底部,默认折叠成一行;连接后展开输出窗)----
        dbg = tk.Frame(self, bg=BG2); dbg.pack(side="bottom", fill="x")
        self._build_debug_rows(dbg)
        self._build_flash_rows(dbg)
        self.ocd_out = scrolledtext.ScrolledText(dbg, bg="#15170f", fg="#cfe0b0", height=6,
                                                 font=("Monospace", 9), wrap="char",
                                                 relief="flat", padx=8, pady=4, state="disabled")
        # ocd_out 默认不 pack(连接后才显示)
        self.ocd_proc = None        # openocd 子进程
        self.ocd_sock = None        # 到 openocd telnet 的 socket

    def _build_debug_rows(self, dbg):
        """调试面板第 1 ~ 2 行:连接 OpenOCD、命令输入、内存读写;核调试(暂停 / 继续 / 单步 / 寄存器 / 断点 / GDB)。"""
        # 第 1 行:连接 + 命令输入 + 内存读写(SBA,不暂停核)
        dbgbar = tk.Frame(dbg, bg=BG2); dbgbar.pack(side="top", fill="x")
        self.btn_ocd = tk.Button(dbgbar, text="连接 OpenOCD", command=self.ocd_toggle,
                                 bg="#3a3d41", fg="white", relief="flat", padx=8, pady=2)
        self.btn_ocd.pack(side="left", padx=(8, 4), pady=4)
        tk.Label(dbgbar, text="OpenOCD>", bg=BG2, fg="#999").pack(side="left", padx=(6, 2))
        self.ocd_entry = tk.Entry(dbgbar, bg="#3c3c3c", fg=FG, insertbackground=FG,
                                  relief="flat", font=("Monospace", 10), state="disabled")
        self.ocd_entry.pack(side="left", fill="x", expand=True, pady=4)
        self.ocd_entry.bind("<Return>", lambda e: self.ocd_send())
        # 快捷:内存/外设读写(SBA,不暂停核)
        tk.Label(dbgbar, text="内存", bg=BG2, fg="#999").pack(side="left", padx=(8, 2))
        self.ocd_addr = tk.Entry(dbgbar, width=12, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.ocd_addr.insert(0, "0x94000008"); self.ocd_addr.pack(side="left", pady=4)
        self.btn_rd = tk.Button(dbgbar, text="读", command=self.ocd_read, state="disabled",
                                bg="#3a3d41", fg="white", relief="flat", padx=8, pady=2)
        self.btn_rd.pack(side="left", padx=2, pady=4)
        self.ocd_wval = tk.Entry(dbgbar, width=12, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.ocd_wval.insert(0, "0xCAFE0000"); self.ocd_wval.pack(side="left", pady=4)
        self.btn_wr = tk.Button(dbgbar, text="写", command=self.ocd_write, state="disabled",
                                bg="#3a3d41", fg="white", relief="flat", padx=8, pady=2)
        self.btn_wr.pack(side="left", padx=2, pady=4)

        # 第 2 行:核调试(halt/单步/断点/寄存器/GDB)—— 连接后才启用
        dbgbar2 = tk.Frame(dbg, bg=BG2); dbgbar2.pack(side="top", fill="x")
        tk.Label(dbgbar2, text="核调试:", bg=BG2, fg="#999").pack(side="left", padx=(8, 2))
        self.btn_halt = tk.Button(dbgbar2, text="暂停", command=self.ocd_halt, state="disabled",
                                  bg="#3a3d41", fg="white", relief="flat", padx=8, pady=2)
        self.btn_halt.pack(side="left", padx=2, pady=4)
        self.btn_resume = tk.Button(dbgbar2, text="继续", command=self.ocd_resume, state="disabled",
                                    bg="#3a3d41", fg="white", relief="flat", padx=8, pady=2)
        self.btn_resume.pack(side="left", padx=2, pady=4)
        self.btn_step = tk.Button(dbgbar2, text="单步", command=self.ocd_step, state="disabled",
                                  bg="#3a3d41", fg="white", relief="flat", padx=8, pady=2)
        self.btn_step.pack(side="left", padx=2, pady=4)
        self.btn_regs = tk.Button(dbgbar2, text="寄存器", command=self.ocd_regs, state="disabled",
                                  bg="#3a3d41", fg="white", relief="flat", padx=8, pady=2)
        self.btn_regs.pack(side="left", padx=2, pady=4)
        # 软件断点:地址 + 设置
        tk.Label(dbgbar2, text="断点@", bg=BG2, fg="#999").pack(side="left", padx=(10, 2))
        self.ocd_bpaddr = tk.Entry(dbgbar2, width=12, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.ocd_bpaddr.insert(0, "0x80200004"); self.ocd_bpaddr.pack(side="left", pady=4)
        self.btn_bp = tk.Button(dbgbar2, text="设断点", command=self.ocd_bp_set, state="disabled",
                                bg="#3a3d41", fg="white", relief="flat", padx=8, pady=2)
        self.btn_bp.pack(side="left", padx=2, pady=4)
        # 启动 GDB(开新终端连 :3333)
        self.btn_gdb = tk.Button(dbgbar2, text="启动 GDB", command=self.ocd_launch_gdb, state="disabled",
                                 bg="#3a3d41", fg="white", relief="flat", padx=8, pady=2)
        self.btn_gdb.pack(side="left", padx=(10, 2), pady=4)

    def _build_flash_rows(self, dbg):
        """QSPI flash 高级(默认折叠):第 3 行烧录 / 读回,第 4 行直读写,第 5 行 XIP 更新后运行,第 6 行 JTAG 拷贝启动。"""
        # ---- QSPI flash 高级(默认折叠):烧录/直读写/XIP更新/JTAG拷贝启动 都收在这里 ----
        # 平时只用第 1~2 行(连接 + 核调试);要操作 flash 才点开。
        flash_toggle_bar = tk.Frame(dbg, bg=BG2); flash_toggle_bar.pack(side="top", fill="x")
        self.flash_adv_open = False
        self.btn_flash_adv = tk.Button(flash_toggle_bar, text="▶ QSPI flash 高级(烧录/读写/XIP更新/拷贝启动)",
                                       command=self._toggle_flash_adv, bg="#2d2f33", fg="#9cc",
                                       relief="flat", padx=8, pady=2, anchor="w")
        self.btn_flash_adv.pack(side="left", padx=(8, 4), pady=2)
        # 折叠容器:第 3~6 行都放进它;默认不 pack(收起)。
        self.flash_adv = tk.Frame(dbg, bg=BG2)

        # 第 3 行:QSPI flash(jtagspi 旁路,标准 flash 命令)—— 探测 / 烧录 / 读回
        dbgbar3 = tk.Frame(self.flash_adv, bg=BG2); dbgbar3.pack(side="top", fill="x")
        tk.Label(dbgbar3, text="QSPI flash:", bg=BG2, fg="#7fb").pack(side="left", padx=(8, 4), pady=4)
        self.btn_fprobe = tk.Button(dbgbar3, text="探测flash", command=self.flash_probe, state="disabled",
                                    bg="#2d4d2d", fg="white", relief="flat", padx=8, pady=2)
        self.btn_fprobe.pack(side="left", padx=2, pady=4)
        # 烧录:文件 + 偏移
        tk.Label(dbgbar3, text="文件", bg=BG2, fg="#999").pack(side="left", padx=(10, 2))
        self.flash_file = tk.Entry(dbgbar3, width=22, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.flash_file.pack(side="left", pady=4)
        tk.Button(dbgbar3, text="…", command=self.flash_browse, bg="#3a3d41", fg="white",
                  relief="flat", padx=4, pady=2).pack(side="left", padx=2)
        tk.Label(dbgbar3, text="@", bg=BG2, fg="#999").pack(side="left", padx=(6, 1))
        self.flash_off = tk.Entry(dbgbar3, width=10, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.flash_off.insert(0, "0x0"); self.flash_off.pack(side="left", pady=4)
        self.btn_fwrite = tk.Button(dbgbar3, text="烧录", command=self.flash_write, state="disabled",
                                    bg="#2d4d2d", fg="white", relief="flat", padx=8, pady=2)
        self.btn_fwrite.pack(side="left", padx=2, pady=4)
        self.btn_fverify = tk.Button(dbgbar3, text="校验", command=self.flash_verify, state="disabled",
                                     bg="#2d4d2d", fg="white", relief="flat", padx=8, pady=2)
        self.btn_fverify.pack(side="left", padx=2, pady=4)
        # 读回:读 N 字节到文件(用上面的「文件」「@偏移」+ 字节数)
        tk.Label(dbgbar3, text="读", bg=BG2, fg="#999").pack(side="left", padx=(10, 1))
        self.flash_rdlen = tk.Entry(dbgbar3, width=7, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.flash_rdlen.insert(0, "256"); self.flash_rdlen.pack(side="left", pady=4)
        tk.Label(dbgbar3, text="字节", bg=BG2, fg="#999").pack(side="left", padx=(1, 2))
        self.btn_fread = tk.Button(dbgbar3, text="读回", command=self.flash_read, state="disabled",
                                   bg="#2d4d2d", fg="white", relief="flat", padx=8, pady=2)
        self.btn_fread.pack(side="left", padx=2, pady=4)

        # 第 4 行:flash 直读写(填地址/数据,GUI 自动驱动 qspi_lite 控制器,不碰寄存器细节)
        dbgbar4 = tk.Frame(self.flash_adv, bg=BG2); dbgbar4.pack(side="top", fill="x")
        tk.Label(dbgbar4, text="flash 直读写:", bg=BG2, fg="#7fb").pack(side="left", padx=(8, 4), pady=4)
        self.btn_qid = tk.Button(dbgbar4, text="读JEDEC ID", command=self.qflash_id, state="disabled",
                                 bg="#314a5e", fg="white", relief="flat", padx=8, pady=2)
        self.btn_qid.pack(side="left", padx=2, pady=4)
        # 读:地址 + 字节数
        tk.Label(dbgbar4, text="地址", bg=BG2, fg="#999").pack(side="left", padx=(10, 1))
        self.qf_raddr = tk.Entry(dbgbar4, width=9, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.qf_raddr.insert(0, "0x0"); self.qf_raddr.pack(side="left", pady=4)
        tk.Label(dbgbar4, text="读", bg=BG2, fg="#999").pack(side="left", padx=(4, 1))
        self.qf_rn = tk.Entry(dbgbar4, width=4, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.qf_rn.insert(0, "4"); self.qf_rn.pack(side="left", pady=4)
        tk.Label(dbgbar4, text="字节", bg=BG2, fg="#999").pack(side="left", padx=(1, 2))
        self.btn_qrd = tk.Button(dbgbar4, text="读flash", command=self.qflash_read, state="disabled",
                                 bg="#314a5e", fg="white", relief="flat", padx=8, pady=2)
        self.btn_qrd.pack(side="left", padx=2, pady=4)
        # 写:地址 + 数据(空格分隔的十六进制字节)
        tk.Label(dbgbar4, text="| 写@", bg=BG2, fg="#999").pack(side="left", padx=(8, 1))
        self.qf_waddr = tk.Entry(dbgbar4, width=9, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.qf_waddr.insert(0, "0x0"); self.qf_waddr.pack(side="left", pady=4)
        tk.Label(dbgbar4, text="数据", bg=BG2, fg="#999").pack(side="left", padx=(4, 1))
        self.qf_wdata = tk.Entry(dbgbar4, width=16, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.qf_wdata.insert(0, "DE AD BE EF"); self.qf_wdata.pack(side="left", pady=4)
        self.btn_qwr = tk.Button(dbgbar4, text="写flash", command=self.qflash_write, state="disabled",
                                 bg="#314a5e", fg="white", relief="flat", padx=8, pady=2)
        self.btn_qwr.pack(side="left", padx=2, pady=4)

        # 第 5 行:XIP 更新→运行(改了 flash 后,清 I-cache 再 resume 到 0xA0000000 跑【新】程序)
        #   关键:程序已在 XIP 跑过 -> I-cache 有旧指令;直接 resume 会跑旧的,必须先 fence.i 清 cache。
        dbgbar5 = tk.Frame(self.flash_adv, bg=BG2); dbgbar5.pack(side="top", fill="x")
        tk.Label(dbgbar5, text="XIP 更新→运行:", bg=BG2, fg="#fb7").pack(side="left", padx=(8, 4), pady=4)
        # 一键:用上面「文件@偏移」框选的新 .bin -> halt -> 烧 flash -> fence.i 清 I-cache -> resume 0xA0000000
        # 须以「QSPI XIP启动」模式起仿真(CPU 干净复位态跑 XIP);Linux/裸机 模式下用会跑飞
        #   (CPU 在内核态/开着 MMU 被截停,resume 到裸机程序权限/地址都不对)。
        self.btn_xipupd = tk.Button(dbgbar5, text="更新flash+清cache+跑(XIP)", command=self.xip_update_run,
                                    state="disabled", bg="#5e4a31", fg="white", relief="flat", padx=8, pady=2)
        self.btn_xipupd.pack(side="left", padx=2, pady=4)
        # 单独:经 qspi_lite 软件命令擦一个扇区(真 NOR 写前必须擦),地址用 flash 直读写的「写@」框
        tk.Label(dbgbar5, text="| 擦扇区@", bg=BG2, fg="#999").pack(side="left", padx=(8, 1))
        self.qf_eaddr = tk.Entry(dbgbar5, width=9, bg="#3c3c3c", fg=FG, insertbackground=FG, relief="flat")
        self.qf_eaddr.insert(0, "0x0"); self.qf_eaddr.pack(side="left", pady=4)
        self.btn_qerase = tk.Button(dbgbar5, text="擦扇区", command=self.qflash_erase, state="disabled",
                                    bg="#314a5e", fg="white", relief="flat", padx=8, pady=2)
        self.btn_qerase.pack(side="left", padx=2, pady=4)
        # 单独:只清 I-cache 并 resume 到 XIP 入口(已手动改完 flash 后用)
        self.btn_icflush = tk.Button(dbgbar5, text="清I-cache+跑XIP", command=self.icache_flush_run,
                                     state="disabled", bg="#5e4a31", fg="white", relief="flat", padx=8, pady=2)
        self.btn_icflush.pack(side="left", padx=8, pady=4)

        # 第 6 行:JTAG 拷贝启动(更新 flash → ndmreset 软复位 → 引导器从 flash 拷到 DRAM → 跑)
        #   仅当仿真用「JTAG拷贝启动」模式起(boot_mode=0)复位后引导器才会从 flash 拷。
        dbgbar6 = tk.Frame(self.flash_adv, bg=BG2); dbgbar6.pack(side="top", fill="x")
        tk.Label(dbgbar6, text="JTAG 拷贝启动:", bg=BG2, fg="#fb7").pack(side="left", padx=(8, 4), pady=4)
        self.btn_dbboot = tk.Button(dbgbar6, text="烧flash+ndmreset→拷到DRAM跑", command=self.jtag_copy_boot,
                                    state="disabled", bg="#5e4a31", fg="white", relief="flat", padx=8, pady=2)
        self.btn_dbboot.pack(side="left", padx=2, pady=4)
        tk.Label(dbgbar6, text="(用第3行「文件@偏移」选 0x80000000 链接的 .bin;须以「JTAG拷贝启动」模式起仿真)",
                 bg=BG2, fg="#888").pack(side="left", padx=(6, 4))

    def _build_input_row(self):
        """底部调试面板之上的输入行(回车发送、上下键翻历史)和启动说明。"""
        row = tk.Frame(self, bg=BG2); row.pack(side="bottom", fill="x")
        tk.Label(row, text="输入:", bg=BG2, fg="#999").pack(side="left", padx=(8, 4), pady=6)
        self.entry = tk.Entry(row, bg="#3c3c3c", fg=FG, insertbackground=FG,
                              relief="flat", font=("Monospace", 10))
        self.entry.pack(side="left", fill="x", expand=True, pady=6)
        self.entry.bind("<Return>", lambda e: self.send_line())
        self.entry.bind("<Up>", self._hist_up)
        self.entry.bind("<Down>", self._hist_down)
        self.btn_send = tk.Button(row, text="发送 ⏎", command=self.send_line, state="disabled",
                                  bg="#0e639c", fg="white", relief="flat", padx=10, pady=2)
        self.btn_send.pack(side="left", padx=6, pady=6)

        self._write("Aivado 串口控制台 —— biRISC-V SoC,tb_soc(全RTL外设,真串行UART)\n", "sys")
        self._write("点「▶ 启动 Linux」开始。周期级 RTL 仿真:到 shell (~ #) 约 4-5 分钟。\n"
                    "到提示符后在「输入」框敲命令(uname -a、cat /proc/cpuinfo、ls /)回车发送。\n"
                    "命令经真实串行线送入,约 15 字符/秒,回车后等一两秒回显属正常。\n\n", "sys")

    def _on_mode(self, *_):
        # 切模式 → 重填「选择」下拉:
        #   Linux=镜像;裸机/QSPI拷贝启动=所有裸机程序;QSPI XIP启动=链接在 0xA0000000 的 XIP 程序;
        #   QSPI控制器自测=不需要选程序(跑 +QSPITEST)。
        mode = self.mode_var.get()
        if mode == "QSPI控制器自测":
            m = self.sel_menu["menu"]; m.delete(0, "end")
            m.add_command(label="(无需选择)", command=lambda: self.sel_var.set("(无需选择)"))
            self.sel_var.set("(无需选择)")
            return
        if mode == "Linux":
            items = IMAGES
        elif mode == "QSPI XIP启动":
            # XIP 程序必须用 link_xip.ld 链接到 0xA0000000(栈在 DRAM)。约定名含 "xip"。
            allbm = list_baremetal()
            items = {k: v for k, v in allbm.items() if "xip" in k.lower()} or allbm
        else:   # 裸机 / QSPI拷贝启动
            items = list_baremetal()
        m = self.sel_menu["menu"]; m.delete(0, "end")
        for k in items:
            m.add_command(label=k, command=lambda v=k: self.sel_var.set(v))
        self.sel_var.set(list(items.keys())[0])

    def start(self):
        if self.proc:
            return
        if not os.access(BACKEND, os.X_OK):
            try: os.chmod(BACKEND, 0o755)
            except OSError: pass
        try:
            open(INPUT_FILE, "w").close()
        except OSError:
            pass
        env = dict(os.environ, SOC_INPUT=INPUT_FILE)
        mode = self.mode_var.get()
        if mode == "裸机":
            sel = self.sel_var.get()
            env["MODE"] = "baremetal"; env["SEL"] = sel
            self._write(f"[裸机] 编译并运行 sdk/baremetal/examples/{sel}.c(无 OS,直接在核上)\n", "sys")
        elif mode == "QSPI拷贝启动":
            sel = self.sel_var.get()
            env["MODE"] = "qspiboot"; env["SEL"] = sel
            self._write(f"[QSPI 拷贝启动] {sel}.c 装进 flash;硬件引导器(boot_mode=0)把它从 flash 拷到 DRAM 0x80000000 再放行 CPU。DRAM 初始为空,证明确实从 flash 引导。\n", "sys")
        elif mode == "QSPI XIP启动":
            sel = self.sel_var.get()
            env["MODE"] = "xipboot"; env["SEL"] = sel
            self._write(f"[QSPI XIP 启动] {sel}.c 链接在 0xA0000000;CPU 复位即从 flash 窗口经 0xEB 四线(Quad I/O)原地取指执行,不拷到 RAM。\n", "sys")
        elif mode == "JTAG拷贝启动":
            env["MODE"] = "jtagflashboot"; env["JTAG"] = str(JTAG_PORT)   # 必须带 JTAG
            self.jtag_var.set(True)
            self._write("[JTAG 拷贝启动] flash/DRAM 初始空,boot_mode=0。起仿真后:连 OpenOCD → 调试面板「烧flash+ndmreset→拷到DRAM跑」:烧 .bin 进 flash + 发标准 ndmreset 软复位 → 引导器从 flash 拷到 DRAM 0x80000000 → CPU 跑。(ndmreset 是真机 DM 标准能力,取代旧仿真门铃)\n", "sys")
        elif mode == "QSPI控制器自测":
            env["MODE"] = "qspitest"
            self._write("[QSPI 控制器自测] 经 SBA 直驱 qspi_lite 控制器:读 JEDEC ID(期望 EF 40 18)+ 写使能 + 页编程 + 读回核对。几秒出结果。\n", "sys")
        else:
            elf = IMAGES[self.sel_var.get()]
            env["MODE"] = "linux"; env["ELF"] = elf
            self._write(f"[Linux] {self.sel_var.get()}  ({os.path.basename(elf)})\n", "sys")
            if self.disk_var.get():
                env["USE_DISK"] = "1"
                self._write("[虚拟磁盘] 挂载 disk.hex —— 程序会出现在 /opt(开机后 ls /opt 看；改程序跑 sdk/linux/mkdisk.sh,不用重建内核)\n", "sys")
        if self.jtag_var.get():
            env["JTAG"] = str(JTAG_PORT)
            self.jtag_running = True
            self._write(f"[JTAG] 调试模式:仿真带 +JTAG={JTAG_PORT}。到下方 OpenOCD 控制台点「连接 OpenOCD」即可 halt/单步/断点/寄存器 + mdw 读写内存\n", "sys")
        else:
            self.jtag_running = False
        if self.trace_var.get():
            cyc = (self.cyc_entry.get().strip() or "1000000")
            depth = DEPTHS[self.depth_var.get()]
            env["TRACE"] = "1"; env["TRACE_CYCLES"] = cyc; env["TRACE_DEPTH"] = depth
            self._write(f"[波形] 录制开启:深度「{self.depth_var.get()}」,跑 {cyc} 周期后自动停 -> tb_soc.fst"
                        f"(该深度首次会先编译带 --trace 的版本,慢)\n", "sys")
            self._write("[波形] 点「停止」或等到周期上限,都会生成波形(到结束那一刻为止),"
                        "再点「📊 查看波形」打开。\n", "sys")
        self._dec.reset(); self._ansi_pending = ""   # 新一轮:清掉上次残留的半字符/转义
        try:
            self.proc = subprocess.Popen(["bash", BACKEND], stdout=subprocess.PIPE,
                                         stderr=subprocess.STDOUT, bufsize=0, env=env)
        except Exception as e:
            self._write(f"\n[无法启动仿真] {e}\n", "err"); self.proc = None; return
        threading.Thread(target=self._read_worker, daemon=True).start()
        self._set_running(True)
        self._write("[启动仿真中…首次会先构建,稍候]\n", "sys")
        self.entry.focus_set()

    def stop(self):
        if not self.proc:
            return
        try: self.proc.terminate()
        except Exception: pass   # 进程已经退出
        try: subprocess.Popen(["pkill", "-TERM", "-f", "build_vl.*tb_soc"])
        except Exception: pass   # 没有 pkill(Windows)或没有残留进程
        self.proc = None
        self._set_running(False)
        self._write("\n[仿真已停止]\n", "sys")

    def _read_worker(self):
        f = self.proc.stdout
        try:
            while True:
                b = f.read(1)
                if not b:
                    break
                self.q.put(b)
        except Exception:
            pass   # 读管道的线程:管道关了就结束
        self.q.put(None)

    def _drain(self):
        buf = []
        try:
            while True:
                item = self.q.get_nowait()
                if item is None:
                    if buf:
                        self._feed_bytes(b"".join(buf)); buf = []
                    self._feed_sim(self._dec.decode(b"", final=True))   # 冲掉残留半字符
                    self._write("\n[仿真进程已退出]\n", "sys")
                    self.proc = None; self._set_running(False); continue
                buf.append(item)
        except queue.Empty:
            pass
        if buf:
            self._feed_bytes(b"".join(buf))
        self.after(40, self._drain)

    def _feed_bytes(self, data):
        # 增量解码(半个汉字留到下批)+ 去掉 \r(否则行尾留个字体画不出的 口)
        text = self._dec.decode(data).replace("\r", "")
        if text:
            self._feed_sim(text)

    def send_line(self):
        text = self.entry.get()
        self._send_raw(text + "\n")
        if text.strip():
            self._hist.append(text)
        self._hist_i = len(self._hist)
        self.entry.delete(0, "end")

    def _send_raw(self, s):
        # tb_soc 的输入走文件追加:串行发送器(reopen+fseek)会读到新内容并移进串口
        if not self.proc:
            self._write("[未运行,无法发送]\n", "err"); return
        try:
            with open(INPUT_FILE, "a") as f:
                f.write(s); f.flush()
        except Exception as e:
            self._write(f"[发送失败] {e}\n", "err")

    def _hist_up(self, _e):
        if self._hist and self._hist_i > 0:
            self._hist_i -= 1
            self.entry.delete(0, "end"); self.entry.insert(0, self._hist[self._hist_i])
        return "break"

    def _hist_down(self, _e):
        if self._hist_i < len(self._hist) - 1:
            self._hist_i += 1
            self.entry.delete(0, "end"); self.entry.insert(0, self._hist[self._hist_i])
        else:
            self._hist_i = len(self._hist); self.entry.delete(0, "end")
        return "break"

    def _feed_sim(self, text):
        # 仿真输出:流式剥离 ANSI 颜色码。转义码可能被串口逐字节读取拆散在多批里,
        # 所以把末尾"半截还没结束的转义序列"暂存,和下一批拼起来再剥。
        text = self._ansi_pending + text
        self._ansi_pending = ""
        m = re.search(r"\x1b\[?[0-9;?]*$", text)   # 末尾不完整的 CSI 序列
        if m:
            self._ansi_pending = text[m.start():]
            text = text[:m.start()]
        self._write(_ANSI_RE.sub("", text))

    def _write(self, text, tag=None):
        self.out.configure(state="normal")
        self.out.insert("end", text, (tag,) if tag else ())
        self.out.see("end"); self.out.configure(state="disabled")

    def view_wave(self):
        if not os.path.exists(VCD_FILE) or os.path.getsize(VCD_FILE) == 0:
            self._write("[波形] 还没有波形文件 —— 勾选「录波形」跑一次(到设定周期会自动停)后再看\n", "err")
            return
        try:
            subprocess.Popen(["gtkwave", VCD_FILE], stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL)
            self._write(f"[波形] gtkwave 打开 {VCD_FILE}\n", "sys")
        except FileNotFoundError:
            self._write("[波形] 没装 gtkwave:sudo apt install -y gtkwave\n", "err")
        except Exception as e:
            self._write(f"[波形] 打开失败:{e}\n", "err")

    def clear(self):
        self.out.configure(state="normal"); self.out.delete("1.0", "end")
        self.out.configure(state="disabled")

    # ---------------- OpenOCD 调试控制台 ----------------
    def _ocd_write(self, text):
        self.ocd_out.configure(state="normal")
        self.ocd_out.insert("end", text)
        self.ocd_out.see("end"); self.ocd_out.configure(state="disabled")

    def ocd_toggle(self):
        if self.ocd_sock:
            self.ocd_disconnect()
        else:
            self.ocd_connect()

    def ocd_connect(self):
        if not getattr(self, "jtag_running", False) or not self.proc:
            self._ocd_show()
            self._ocd_write("✗ 请先勾选「JTAG调试」并点▶启动仿真,再连接 OpenOCD。\n")
            return
        if not os.path.exists(OPENOCD_CFG):
            self._ocd_show(); self._ocd_write(f"✗ 找不到配置 {OPENOCD_CFG}\n"); return
        self._ocd_show()
        self._ocd_write("启动 openocd,连接仿真 JTAG…\n")
        self.ocd_ready = False
        self.ocd_log_ready = False        # 每次连接重置就绪标志(支持重连)
        try:
            self.ocd_proc = subprocess.Popen(
                ["openocd", "-f", OPENOCD_CFG],
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                cwd=ROOT, bufsize=1, universal_newlines=True)
        except FileNotFoundError:
            self._ocd_write("✗ 没装 openocd:sudo apt install -y openocd\n"); return
        except Exception as e:
            self._ocd_write(f"✗ openocd 启动失败:{e}\n"); return
        threading.Thread(target=self._ocd_log_reader, daemon=True).start()
        # 等 openocd 起 telnet,再连 4444
        threading.Thread(target=self._ocd_open_telnet, daemon=True).start()

    def _ocd_log_reader(self):
        # 监测 OpenOCD 日志:examine 完成(出现 "Listening on port 4444" /
        # gdb server / XLEN=)后才算"真正就绪",此前敲命令 OpenOCD 在忙 examine 不处理。
        try:
            for line in self.ocd_proc.stdout:
                self.after(0, self._ocd_write, "  [ocd] " + line)
                if (("Listening on port %d" % OCD_TELNET) in line
                        or "Examined RISC-V core" in line
                        or "starting gdb server" in line):
                    self.ocd_log_ready = True       # 持久标志:日志已确认 examine 完成
                    self.after(0, self._ocd_ready)  # socket 若已就绪则立刻放行,否则由 _ocd_connected 补
        except Exception:
            pass   # 读日志的线程:进程退出或窗口关闭时管道会断

    def _ocd_open_telnet(self):
        for _ in range(60):                      # 最多等 ~12s(examine 慢)
            try:
                s = socket.create_connection(("localhost", OCD_TELNET), timeout=1)
                # 关键:create_connection 的 timeout 会留在 socket 上,导致 _ocd_recv 的
                #   recv() 在 1 秒无数据时抛 socket.timeout、接收线程静默死掉 ->
                #   之后命令结果到了也没人收 -> GUI"敲命令无反应"。连上后改回永久阻塞。
                s.settimeout(None)
                self.ocd_sock = s
                self.after(0, self._ocd_connected)
                threading.Thread(target=self._ocd_recv, daemon=True).start()
                return
            except OSError:
                time.sleep(0.2)
        self.after(0, self._ocd_write, "✗ 连不上 openocd telnet(4444)。看上面 openocd 日志排错。\n")

    def _ocd_connected(self):
        # telnet 的 TCP 连上了,但 OpenOCD 可能还在 examine(仿真里 bit-bang JTAG 慢)。
        # 先只改按钮文案,输入框/按钮等 examine 完成再启用,避免过早敲命令没反馈。
        self.btn_ocd.configure(text="断开 OpenOCD")
        self.ocd_ready = False
        self._ocd_write("... 已连上 OpenOCD,正在 examine 核,请等「[就绪]」再操作 ...\n")
        # 兜底:即使没在日志里匹配到就绪标志,25s 后也启用(避免卡住无法操作)
        self.after(25000, self._ocd_ready)
        # 竞态:examine 极快时,_ocd_log_reader 可能在 telnet socket 连上【之前】就
        #   匹配到就绪行、调过 _ocd_ready(那时被 not ocd_sock 挡掉丢弃)。这里 socket 已就绪,
        #   若日志早已确认 examine 完成,立刻补一次放行,不必干等 25s 兜底。
        if getattr(self, "ocd_log_ready", False):
            self._ocd_ready()

    def _ocd_ready(self):
        # 放行条件:telnet socket 已连上(否则发命令没处发)。日志就绪/25s 兜底任一触发即可。
        if getattr(self, "ocd_ready", False):
            return                                # 只放行一次
        if not self.ocd_sock:
            return                                # socket 还没连上 -> 由 _ocd_connected 再补触发
        self.ocd_ready = True
        for w in (self.ocd_entry, self.btn_rd, self.btn_wr,
                  self.btn_halt, self.btn_resume, self.btn_step, self.btn_regs,
                  self.btn_bp, self.btn_gdb,
                  self.btn_fprobe, self.btn_fwrite, self.btn_fverify, self.btn_fread,
                  self.btn_qid, self.btn_qrd, self.btn_qwr,
                  self.btn_xipupd, self.btn_qerase, self.btn_icflush, self.btn_dbboot):
            w.configure(state="normal")
        self._ocd_write("[就绪] examine 通过,XLEN=32,核支持完整调试:\n"
                        "   核调试:暂停 / 继续 / 单步 / 寄存器 / 设软件断点 / 启动GDB\n"
                        "   内存/外设:地址框 + 读/写(经 SBA,不暂停核),或敲 mdw/sba_read、halt、reg pc 等\n"
                        "   QSPI flash:探测flash / 烧录(文件+偏移)/ 校验(jtagspi 标准 flash 命令)\n"
                        "   XIP 更新→运行:改了 flash 后『更新flash+清cache+跑(XIP)』一键跑新程序\n"
                        "       (XIP 取指会进 I-cache,更新后不清 cache 会跑旧指令 —— 故先 fence.i)\n")

    def _ocd_recv(self):
        while self.ocd_sock:
            try:
                data = self.ocd_sock.recv(4096)
            except socket.timeout:
                continue                 # 万一仍有 timeout,别让线程死,接着收
            except OSError:
                break                    # 真连接错误(关闭/RST)才退出
            if not data:
                break
            data = self._strip_telnet_iac(data)   # 剥掉 telnet IAC 协商序列(否则显示成方块)
            txt = data.decode("utf-8", "replace").replace("\r", "").replace("\x00", "")
            if txt:
                self.after(0, self._ocd_write, txt)

    @staticmethod
    def _strip_telnet_iac(data):
        # telnet IAC(0xFF):0xFF + 命令字节;WILL/WONT/DO/DONT(0xFB-0xFE)再带 1 个选项字节。
        out = bytearray(); i = 0; n = len(data)
        while i < n:
            b = data[i]
            if b == 0xFF and i + 1 < n:
                cmd = data[i+1]
                i += 3 if 0xFB <= cmd <= 0xFE else 2   # WILL/WONT/DO/DONT 吃 3 字节,其余 2
            else:
                out.append(b); i += 1
        return bytes(out)

    def ocd_send(self, cmd=None):
        if not self.ocd_sock:
            return
        if cmd is None:
            cmd = self.ocd_entry.get().strip()
            self.ocd_entry.delete(0, "end")
        if not cmd:
            return
        self._ocd_write(f"> {cmd}\n")
        try:
            self.ocd_sock.sendall((cmd + "\n").encode())
        except OSError as e:
            self._ocd_write(f"✗ 发送失败:{e}\n")

    def ocd_read(self):
        # 「读」按钮用 sba_read:经 SBA 读,不暂停核(mdw 会先 halt 核;手敲 mdw 也行)
        a = self.ocd_addr.get().strip()
        if a: self.ocd_send(f"sba_read {a}")

    def ocd_write(self):
        a = self.ocd_addr.get().strip(); v = self.ocd_wval.get().strip()
        if a and v: self.ocd_send(f"sba_write {a} {v}")

    # ---- 核调试(走 .cfg 里的 dbg_* TCL 过程)----
    def ocd_halt(self):
        self.ocd_send("dbg_halt")               # 暂停 CPU(看 allhalted)

    def ocd_resume(self):
        self.ocd_send("dbg_resume")             # 恢复运行

    def ocd_step(self):
        self.ocd_send("dbg_step")               # 单步一条,回报新 pc

    def ocd_regs(self):
        self.ocd_send("dbg_regs")               # 打印 x0..x31 + pc(dpc)

    def ocd_bp_set(self):
        a = self.ocd_bpaddr.get().strip()
        if a:
            self.ocd_send("dbg_bp_enable")      # 开 dcsr.ebreakm
            self.ocd_send(f"dbg_bp_set {a}")    # 在地址写 ebreak 当软件断点

    def ocd_launch_gdb(self):
        # 开一个新终端跑 gdb-multiarch 连 OpenOCD 的 gdb server(:3333)
        gdb = None
        for cand in ("gdb-multiarch", "riscv32-unknown-elf-gdb", "riscv-none-elf-gdb"):
            if shutil.which(cand):
                gdb = cand; break
        if not gdb:
            self._ocd_write("✗ 没装 RISC-V gdb:sudo apt install -y gdb-multiarch\n"); return
        gdb_cmds = (f"{gdb} "
                    "-ex 'set arch riscv:rv32' "
                    "-ex 'set remotetimeout 300' "
                    "-ex 'target extended-remote :3333'")
        # 找一个可用的终端模拟器,开窗跑 gdb
        for term, args in (("x-terminal-emulator", ["-e", "bash", "-c"]),
                           ("gnome-terminal", ["--", "bash", "-c"]),
                           ("xterm", ["-e", "bash", "-c"])):
            if shutil.which(term):
                try:
                    subprocess.Popen([term] + args + [f"{gdb_cmds}; exec bash"], cwd=ROOT)
                    self._ocd_write(f"[GDB] 已在新终端启动 {gdb},连 :3333。\n"
                                    "   试:info reg pc sp a0  /  x/2xw 0x80000000  /  monitor step\n")
                    return
                except Exception as e:
                    self._ocd_write(f"✗ 启动终端失败:{e}\n")
        # 没有图形终端(如纯 WSL):给出手动命令
        self._ocd_write("✗ 没找到图形终端。请手动在另一个终端运行:\n"
                        f"   {gdb_cmds}\n")

    # ---- QSPI flash(jtagspi 旁路,标准 flash 命令;flash bank = qspi0)----
    def flash_probe(self):
        # 探测片外 flash:读 JEDEC ID,识别型号(实测 win w25q128fv/jv)
        self.ocd_send("flash probe qspi0")
        self.ocd_send("flash info qspi0")

    def flash_browse(self):
        from tkinter import filedialog
        # 默认打开 sdk/baremetal/build(裸机/XIP 程序编出来的 .bin/.elf 在这);没有就回项目根。
        build_dir = os.path.join(ROOT, "sdk", "baremetal", "build")
        init_dir = build_dir if os.path.isdir(build_dir) else ROOT
        f = filedialog.askopenfilename(
            title="选择要烧录进 flash 的文件(.bin / .hex / .elf;XIP 程序用 build_xip_bin.sh 编出 .bin)",
            initialdir=init_dir,
            filetypes=[("镜像/二进制", "*.bin *.hex *.elf *.img"), ("所有文件", "*.*")])
        if f:
            self.flash_file.delete(0, "end"); self.flash_file.insert(0, f)

    def _check_flash_off(self, off):
        # 「@偏移」是 flash 芯片内偏移(0x0=芯片头),不是 CPU 映射地址。常见误填:
        # XIP 链接地址 0xA0000000 / DRAM 0x80000000。这些一看就不对,提示纠正。
        try:
            v = int(off, 0)
        except ValueError:
            self._ocd_write(f"✗ 偏移「{off}」不是合法数字(填如 0x0)。\n"); return None
        if v >= 0x10000000:   # flash 才 16MB,偏移不可能这么大 —— 多半填成了映射地址
            self._ocd_write(f"✗ 「@」偏移填成了映射地址 0x{v:08x}?它是 flash 芯片内偏移(0x0=芯片头),"
                            f"不是 CPU 地址。XIP 程序填 0x0 即可(0xA0000000 是取指映射地址,不是烧录偏移)。\n")
            return None
        return off

    def flash_write(self):
        f = self.flash_file.get().strip()
        off = self.flash_off.get().strip() or "0x0"
        if not f:
            self._ocd_write("✗ 先选要烧录的文件(点「…」)。\n"); return
        if not os.path.exists(f):
            self._ocd_write(f"✗ 文件不存在:{f}\n"); return
        if self._check_flash_off(off) is None: return
        # 用 flash write_bank qspi0(显式 bank 名 + bank 内偏移),不看文件里的链接地址 ——
        # .bin/.hex/.elf 都能烧,链接 0x8xxxxxxx(copy)还是 0xA0000000(XIP)都无所谓。
        # (不用 write_image:它按文件/ELF 段地址找 bank,而本 flash bank base=0,XIP 的 .elf
        #  段地址 0xA0000000 找不到 bank -> "no flash bank found for address 0xa0000000"。)
        self._ocd_write(f"[flash] 烧录 {os.path.basename(f)} -> flash 偏移 {off}(write_bank,自动用引号容空格)…\n")
        self.ocd_send("flash probe qspi0")
        self.ocd_send(f'flash write_bank qspi0 "{f}" {off}')

    def flash_verify(self):
        f = self.flash_file.get().strip()
        off = self.flash_off.get().strip() or "0x0"
        if not f or not os.path.exists(f):
            self._ocd_write("✗ 先选有效文件再校验。\n"); return
        self._ocd_write(f"[flash] 校验 flash @{off} 是否与 {os.path.basename(f)} 一致…\n")
        self.ocd_send(f'flash verify_bank qspi0 "{f}" {off}')

    def flash_read(self):
        # 从 flash 读 N 字节到「文件」框指定的路径(没填则给个默认名)。
        f = self.flash_file.get().strip()
        off = self.flash_off.get().strip() or "0x0"
        n = self.flash_rdlen.get().strip() or "256"
        if not f:
            f = os.path.join(ROOT, "flash_readback.bin")
            self.flash_file.delete(0, "end"); self.flash_file.insert(0, f)
            self._ocd_write(f"[flash] 未填文件,读到默认 {f}\n")
        self._ocd_write(f"[flash] 读回 flash @{off} 的 {n} 字节 -> {os.path.basename(f)}…\n")
        self.ocd_send(f'flash read_bank qspi0 "{f}" {off} {n}')

    # ---- flash 直读写(填地址/数据,GUI 调 cfg 里的 qflash_* 过程驱动控制器)----
    def qflash_id(self):
        self.ocd_send("qflash_id")                       # -> [qflash] JEDEC ID = EF 40 18

    def qflash_read(self):
        a = self.qf_raddr.get().strip() or "0x0"
        n = self.qf_rn.get().strip() or "4"
        self.ocd_send(f"qflash_read {a} {n}")            # -> [qflash] read @addr: XX XX ...

    def qflash_write(self):
        a = self.qf_waddr.get().strip() or "0x0"
        # 数据框:空格/逗号分隔的十六进制字节,如 "DE AD BE EF" 或 "de,ad,be,ef"
        data = self.qf_wdata.get().strip().replace(",", " ")
        bytes_ = [b for b in data.split() if b]
        if not bytes_:
            self._ocd_write("✗ 写 flash:数据框填空格分隔的十六进制字节,如 DE AD BE EF\n"); return
        self.ocd_send(f"qflash_write {a} {' '.join(bytes_)}")  # 自动 WREN+页编程

    # ---- XIP 更新→运行(改了 flash 后清 I-cache 再 resume 到 0xA0000000 跑【新】程序)----
    def _fence_i_stub_resume(self):
        # 往 DRAM 0x80001000 摆一段 stub:fence.i(清 I-cache); lui t0,0xa0000; jr t0(跳 XIP 入口)。
        # 再把 dpc 指到 stub 并 resume —— CPU 跑过 fence.i 清掉旧 cache 行,跳 0xA0000000 从 flash 取【新】指令。
        # (本核 DM progbufsize=0,OpenOCD 不能直接让核执行 fence.i,只能摆 stub 让核自己跑。)
        self.ocd_send("sba_write 0x80001000 0x0000100f")   # fence.i
        self.ocd_send("sba_write 0x80001004 0xa00002b7")   # lui t0,0xa0000
        self.ocd_send("sba_write 0x80001008 0x00028067")   # jr  t0 -> 0xA0000000
        self.ocd_send("dbg_csr_write 0x07b1 0x80001000")   # dpc = stub
        self.ocd_send("dbg_resume")                        # 跑 fence.i 清 cache -> 跳 XIP

    def xip_update_run(self):
        # 一键:用「QSPI flash」行的「文件@偏移」选的【XIP 程序 .bin】(链接 0xA0000000)->
        #   halt -> 烧 flash -> fence.i 清 I-cache -> resume 0xA0000000 跑【新】程序。
        # 偏移一般 0x0(XIP 程序从 flash 头开始)。
        f = self.flash_file.get().strip()
        off = self.flash_off.get().strip() or "0x0"
        if not f or not os.path.exists(f):
            self._ocd_write("✗ XIP 更新:先在「QSPI flash」行的「文件…」选 XIP 程序 .bin(链接 0xA0000000)。\n"); return
        if self._check_flash_off(off) is None: return   # 防把映射地址 0xA0000000 填进偏移
        self._ocd_write("⚠ 须以「QSPI XIP启动」模式起的仿真才行 —— 它从干净复位态跑 XIP。若现在跑的是\n"
                        "   Linux/裸机,CPU 在内核态(开着 MMU)被截停,resume 到裸机程序会跑飞(权限/地址不对)。\n")
        self._ocd_write(f"[XIP更新] halt -> 烧 {os.path.basename(f)} @{off} -> fence.i 清 I-cache -> resume 0xA0000000(跑新程序)…\n")
        self.ocd_send("dbg_halt")
        # 用显式 bank 名烧(write_bank,避开 write_image 对地址 0 找 bank 失败);与已验证脚本一致。
        self.ocd_send("flash probe qspi0")
        self.ocd_send(f'flash write_bank qspi0 "{f}" {off}')    # 显式 bank,烧进片外 flash
        self._fence_i_stub_resume()

    def qflash_erase(self):
        # 经 qspi_lite 软件命令擦一个扇区(WREN+SE 0x20)。真 NOR flash 写前必须擦。
        a = self.qf_eaddr.get().strip() or "0x0"
        self._ocd_write(f"[qflash] 擦扇区 @{a}(WREN+SE 0x20,4KB)…\n")
        self.ocd_send(f"qflash_erase {a}")

    def icache_flush_run(self):
        # 已手动改完 flash 后:只清 I-cache(fence.i)并 resume 到 XIP 入口跑新程序。
        self._ocd_write("⚠ 同「XIP 更新」:须是「QSPI XIP启动」模式起的仿真;Linux/裸机 下 resume 到 0xA0000000 会跑飞。\n")
        self._ocd_write("[I-cache] halt -> fence.i 清 I-cache -> resume 0xA0000000(跑 flash 上的最新指令)…\n")
        self.ocd_send("dbg_halt")
        self._fence_i_stub_resume()

    # ---- JTAG 拷贝启动:烧 flash -> ndmreset 软复位 -> 引导器从 flash 拷到 DRAM -> 跑 ----
    def jtag_copy_boot(self):
        # 用「QSPI flash」行的「文件@偏移」选的 .bin(链接 0x80000000)烧进 flash,再发标准
        #   ndmreset(dmcontrol.ndmreset)触发系统软复位 -> 引导器从【刚烧的】flash 拷到 DRAM。
        # ndmreset 是 RISC-V Debug Spec 的标准能力(真实芯片 DM 就有):不占 I/O、不靠魔法地址。
        # 仿真须用「JTAG拷贝启动」模式起(boot_mode=0),复位后引导器才会从 flash 拷。
        f = self.flash_file.get().strip()
        off = self.flash_off.get().strip() or "0x0"
        if not f or not os.path.exists(f):
            self._ocd_write("✗ JTAG 拷贝启动:先在「QSPI flash」行选要烧的 .bin(链接 0x80000000,点「…」)。\n"); return
        self._ocd_write(f"[JTAG拷贝] 烧 {os.path.basename(f)} @{off} -> ndmreset 系统软复位 -> 引导器从 flash 拷到 DRAM 0x80000000 -> CPU 跑。\n"
                        "   ⚠ 须以「JTAG拷贝启动」模式起仿真(boot_mode=0 才会拷);Linux/裸机/XIP 模式下点这个没用。\n")
        # 用显式 bank 名烧(write_bank,避开 write_image 对地址 0 找 bank 失败);.hex/.elf 同样可。
        self.ocd_send(f'flash probe qspi0')
        self.ocd_send(f'flash write_bank qspi0 "{f}" {off}')    # 显式 bank,烧进片外 flash
        self.ocd_send("ndm_reset")                              # 标准 ndmreset -> QE+引导器+CPU 重跑 -> 从 flash 重拷

    def ocd_disconnect(self):
        try:
            if self.ocd_sock:
                try: self.ocd_sock.sendall(b"shutdown\n")
                except OSError: pass
                self.ocd_sock.close()
        finally:
            self.ocd_sock = None
        if self.ocd_proc:
            try: self.ocd_proc.terminate()
            except Exception: pass   # 进程已经退出
            self.ocd_proc = None
        self.ocd_ready = False
        self.btn_ocd.configure(text="连接 OpenOCD")
        for w in (self.ocd_entry, self.btn_rd, self.btn_wr,
                  self.btn_halt, self.btn_resume, self.btn_step, self.btn_regs,
                  self.btn_bp, self.btn_gdb,
                  self.btn_fprobe, self.btn_fwrite, self.btn_fverify, self.btn_fread,
                  self.btn_qid, self.btn_qrd, self.btn_qwr,
                  self.btn_xipupd, self.btn_qerase, self.btn_icflush, self.btn_dbboot):
            w.configure(state="disabled")
        self._ocd_write("— 已断开 —\n")

    def _toggle_flash_adv(self):
        # 展开/收起「QSPI flash 高级」区(第 3~6 行)。紧跟折叠按钮那一行之下展开;
        # 若 ocd_out 输出窗已显示,则插到它上面(保持 flash 行在输出窗之上)。
        self.flash_adv_open = not self.flash_adv_open
        if self.flash_adv_open:
            if self.ocd_out.winfo_ismapped():
                self.flash_adv.pack(side="top", fill="x", before=self.ocd_out)
            else:
                self.flash_adv.pack(side="top", fill="x")
            self.btn_flash_adv.configure(text="▼ QSPI flash 高级(烧录/读写/XIP更新/拷贝启动)")
        else:
            self.flash_adv.pack_forget()
            self.btn_flash_adv.configure(text="▶ QSPI flash 高级(烧录/读写/XIP更新/拷贝启动)")

    def _ocd_show(self):
        if not self.ocd_out.winfo_ismapped():
            self.ocd_out.pack(side="top", fill="both", expand=False)

    def _set_running(self, on):
        self.btn_start.configure(state="disabled" if on else "normal")
        self.btn_stop.configure(state="normal" if on else "disabled")
        self.btn_ctrlc.configure(state="normal" if on else "disabled")
        self.btn_send.configure(state="normal" if on else "disabled")
        self.mode_menu.configure(state="disabled" if on else "normal")
        self.sel_menu.configure(state="disabled" if on else "normal")
        self.chk_disk.configure(state="disabled" if on else "normal")
        self.chk_jtag.configure(state="disabled" if on else "normal")
        self.chk_trace.configure(state="disabled" if on else "normal")
        self.cyc_entry.configure(state="disabled" if on else "normal")
        self.depth_menu.configure(state="disabled" if on else "normal")
        self.status.configure(text="● 运行中" if on else "○ 已停止",
                              fg=ACCENT if on else "#999")
        if not on and self.ocd_sock:        # 仿真停 -> 自动断开 OpenOCD
            self.ocd_disconnect()

    def _on_close(self):
        try: self.stop()
        finally: self.destroy()


if __name__ == "__main__":
    Console().mainloop()
