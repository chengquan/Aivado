"""FpgaSerialBackend —— 真板子，走你现有的 A5 5A 串口协议。

协议（照 chat_debug.py / chat_tinystories.py）：
  发：b"\\xA5\\x5A" + pack("<HH", n_prompt, n_gen) + int32 ids...
  收：板子流式吐文本，夹在 <<GEN>> … <<DONE>> 之间，含 <<...>> 协议标记。
  同步头 A5 5A 让板子跳过任何残留/错位字节 → 永不因字节错位死锁。

慢 backend 注意（照 chat_debug.py:84-95 的血泪注释）：
  * Tout16 每 token 可能十几秒 → 用"无活动超时"：有字节就重置 deadline，
    别按总时长掐（会误判挂死 → 重发 = 错位之源）。
  * 跨块找标记要留够窗口（>len("<<DONE>>\\n<<READY>>\\n")），否则标记被读窗切断漏检。

前置条件：板子已在跑 chat 版固件（阻塞在 uart_getc 等包），权重已常驻 PS-DDR。
本 backend 只负责 generate()；传程序/权重仍用你现有的 loader 脚本。
"""
from __future__ import annotations

import re
import struct
import time
from typing import Iterator

from .base import BaseBackend, GenStats, Prompt

SYNC = b"\xA5\x5A"
_MARKER_RE = re.compile(rb"<<[^>]*>>")


class FpgaSerialBackend(BaseBackend):
    name = "fpga"

    def __init__(
        self,
        port: str,
        baud: int = 1_000_000,
        ctx_limit: int = 64,        # 板子硬上下文墙 = 固件 TMAX(acc_qwen.c #define TMAX 64)
        idle_timeout: float = 120.0,  # 无活动多久算挂死
        read_size: int = 256,
        detok=None,                 # 可选:ids→text 解词回调(tokenizer.decode)。serve 固件吐 id 数字行,
                                    #   PC 侧解词;None 时按 "id " 数字文本原样吐(仍可用,只是不成文)。
        stop_fn=None,               # 可选:提前停止判官 stop_fn(text)->int|None(prompts.stop_scan)。
                                    #   命中即发中断字节掐板子(需 serve v2 host-stop 钩子;老固件收不到
                                    #   影响仅是字节被下一请求的 A5 扫描跳过,完全兼容),并停止吐字。
        abort_byte: bytes = b"\x18",# 中断字节(CAN)。绝不能用 0xA5/0x5A,会污染下一请求同步头。
        stop_ids=(151643, 151645),  # EOS 特殊 id(<|endoftext|>/<|im_end|>):板端打完该 id 行
                                    #   才 break,PC 必须滤掉——特殊 id 进 qwen_bpe.decode 会出脏字。
    ) -> None:
        super().__init__()
        try:
            import serial  # pyserial
        except ImportError as e:  # pragma: no cover
            raise RuntimeError("缺 pyserial：pip install pyserial") from e
        self._serial_mod = serial
        self.port = port
        self.baud = baud
        self.ctx_limit = ctx_limit
        self.idle_timeout = idle_timeout
        self.read_size = read_size
        self.detok = detok
        self.stop_fn = stop_fn
        self.abort_byte = abort_byte
        self.stop_ids = set(stop_ids or ())
        self.ser = serial.Serial(port, baud, timeout=0.3)
        self.ser.reset_input_buffer()

    def _pack(self, ids: list[int], n_gen: int) -> bytes:
        # 安全网：跟预算器同口径，保证 n_prompt + n_gen ≤ ctx_limit（MAXTOK）。
        # 正常情况下预算器已放下，这里不会触发；触发说明上游没预留够。
        cap = max(1, self.ctx_limit - n_gen)
        if len(ids) > cap:
            ids = ids[:cap]
        body = b"".join(struct.pack("<i", i) for i in ids)
        return SYNC + struct.pack("<HH", len(ids), n_gen) + body

    def generate(self, prompt: Prompt, n_gen: int) -> Iterator[str]:
        # serve 协议(acc_qwen_serve.bin):<<GEN>>\n 后每 token 一行十进制 id,
        #   <<DONE>>\n 结束回 READY。逐完整行解析(防跨块断数字),detok 增量解词吐文本。
        if not prompt.ids:
            raise ValueError("FpgaSerialBackend 需要真 token ids（请配置 tokenizer）")
        t0 = time.time()
        pkt = self._pack(prompt.ids, n_gen)
        n_prompt = (len(pkt) - len(SYNC) - 4) // 4
        self.ser.reset_input_buffer()  # 丢残留的 <<READY>>/<<DONE>>；板子正阻塞等包
        self.ser.write(pkt)
        self.ser.flush()

        raw = bytearray()
        seen_gen = False
        line_start = 0            # 已解析到的行起点(只在 <<GEN>> 之后有意义)
        ids: list[int] = []
        prev_text = ""
        stopped = False             # 判官已命中,后续 id 只排空不吐字
        reason = "timeout"
        t_first = t_last = 0.0      # 首/末 id 到达时刻(拆 prefill / decode 速率)
        deadline = time.time() + self.idle_timeout
        done = False
        while not done and time.time() < deadline:
            d = self.ser.read(self.read_size)
            if not d:
                continue
            deadline = time.time() + self.idle_timeout  # 有字节就续命
            raw += d

            if not seen_gen:
                gi = raw.find(b"<<GEN>>")
                if gi < 0:
                    continue
                seen_gen = True
                line_start = gi + len(b"<<GEN>>")

            # 逐完整行消费(尾部不完整的行留到下一块)
            while True:
                nl = raw.find(b"\n", line_start)
                if nl < 0:
                    break
                # 滤 NUL:settle() 的延时机制=每硬件算子后发一个 '\0'(runcap 同款过滤)
                line = bytes(raw[line_start:nl]).replace(b"\x00", b"").strip()
                line_start = nl + 1
                if not line:
                    continue
                if b"<<DONE>>" in line or b"<<READY>>" in line:
                    if reason == "timeout":   # host-stop/eos 的定性不被 DONE 覆盖
                        reason = "done"
                    done = True
                    break
                try:
                    tid = int(line)
                except ValueError:
                    continue  # 非 id 行(横幅残留等)忽略
                if tid in self.stop_ids:      # EOS:板端打完该行自会 break;别进 decode
                    stopped = True
                    reason = "eos"
                    continue
                t_last = time.time()
                if not ids:
                    t_first = t_last
                ids.append(tid)
                if self.detok is not None:
                    full = self.detok(ids)          # 增量:全前缀解词,吐 delta(BPE 多字节安全)
                    delta = full[len(prev_text):]
                    prev_text = full
                    if delta and not stopped:
                        # 提前停止:判官命中 → 掐 delta 到截断点、发中断字节让板子提前 <<DONE>>,
                        #   之后只默默排空 id 流直到 DONE(不再吐字)。老固件收不到中断也不破протокол。
                        if self.stop_fn is not None:
                            cut = self.stop_fn(prev_text)
                            if cut is not None:
                                keep = cut - (len(prev_text) - len(delta))
                                if keep > 0:
                                    yield delta[:keep]
                                stopped = True
                                reason = "host-stop"
                                try:
                                    self.ser.write(self.abort_byte)
                                    self.ser.flush()
                                except Exception:
                                    pass
                                continue
                        yield delta
                else:
                    yield f"{tid} "

        self.last_stats = GenStats(
            n_prompt=n_prompt, n_gen=len(ids),
            seconds=time.time() - t0, stopped_reason=reason,
            prefill_s=(t_first - t0) if t_first else 0.0,
            decode_tok_s=((len(ids) - 1) / (t_last - t_first)
                          if len(ids) >= 2 and t_last > t_first else 0.0),
        )

    def close(self) -> None:
        try:
            self.ser.close()
        except Exception:
            pass
