#!/usr/bin/env python3
"""board_console.py —— ISA28 Genesys2 板载 Linux 串口控制台(Tkinter GUI)。
COM4 @1M;输出滤 ANSI 转义(不再有 ←[1;34m 乱码);输入按字符限速(uartlite RX 1 深)。
"""
import re, threading, time, tkinter as tk
from tkinter import scrolledtext
import serial

PORT, BAUD = "COM4", 1000000
ANSI = re.compile(rb'\x1b\[[0-9;]*[A-Za-z]|\x1b\][^\x07]*\x07|\r')

class Console(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title(f"ISA28 自愈 Linux — Genesys2 ({PORT} @1M)")
        self.geometry("900x560")
        self.out = scrolledtext.ScrolledText(
            self, state="disabled", bg="#101413", fg="#d6e2dc",
            insertbackground="#d6e2dc", font=("Consolas", 11))
        self.out.pack(fill="both", expand=True, padx=6, pady=(6, 3))
        row = tk.Frame(self); row.pack(fill="x", padx=6, pady=(0, 6))
        tk.Label(row, text="~ #").pack(side="left")
        self.entry = tk.Entry(row, font=("Consolas", 11))
        self.entry.pack(side="left", fill="x", expand=True, padx=4)
        self.entry.bind("<Return>", self.send)
        self.entry.bind("<Up>", self.hist_up)
        self.entry.bind("<Down>", self.hist_dn)
        tk.Button(row, text="发送", command=self.send).pack(side="left")
        self.hist, self.hi = [], 0
        try:
            self.ser = serial.Serial(PORT, BAUD, timeout=0.05)
        except Exception as e:
            self.append(f"[打不开 {PORT}: {e}]\n[关掉占用串口的窗口后重开本程序]\n")
            self.ser = None
        if self.ser:
            self.append(f"[已连接 {PORT} @{BAUD}——回车一下出提示符]\n")
            threading.Thread(target=self.reader, daemon=True).start()
        self.entry.focus()

    def append(self, s):
        self.out.configure(state="normal")
        self.out.insert("end", s)
        self.out.see("end")
        self.out.configure(state="disabled")

    def reader(self):
        while True:
            try:
                d = self.ser.read(4096)
            except Exception:
                break
            if d:
                txt = ANSI.sub(b"", d).decode("utf-8", "replace")
                self.after(0, self.append, txt)

    def send(self, *_):
        if not self.ser: return
        cmd = self.entry.get()
        self.entry.delete(0, "end")
        if cmd.strip():
            self.hist.append(cmd); self.hi = len(self.hist)
        def tx():
            for ch in (cmd + "\r").encode():   # uartlite RX 1 深,限速发
                self.ser.write(bytes([ch])); time.sleep(0.008)
        threading.Thread(target=tx, daemon=True).start()

    def hist_up(self, _):
        if self.hist and self.hi > 0:
            self.hi -= 1
            self.entry.delete(0, "end"); self.entry.insert(0, self.hist[self.hi])
    def hist_dn(self, _):
        if self.hi < len(self.hist) - 1:
            self.hi += 1
            self.entry.delete(0, "end"); self.entry.insert(0, self.hist[self.hi])
        else:
            self.hi = len(self.hist); self.entry.delete(0, "end")

Console().mainloop()
