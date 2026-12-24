#!/usr/bin/env python3
"""gpt2_dump_capture.py <out.txt> [--port COM12] [--baud 1000000] [--cap 300] [--until "GPT2 done"]

Second half of the LOGITDUMP board run (acc_gpt2 -DLOGITDUMP, see the ldump() note in
models/templates/llm/gpt2_decoder.c.tmpl): `aivado deploy ... --cap 3` loads and starts the firmware, which stops
LOGITDUMP_WAIT_S seconds before its first dump; this script opens the port in that window and keeps every byte
until the --until line (or --cap seconds). runcap.ps1 cannot take a dump this size: it rescans the whole captured
text for the until-line after every byte, so 1.2 MB takes hours.
"""
import argparse
import time

import serial

ap = argparse.ArgumentParser()
ap.add_argument("out")
ap.add_argument("--port", default="COM12")
ap.add_argument("--baud", type=int, default=1000000)
ap.add_argument("--cap", type=float, default=300)
ap.add_argument("--until", default="GPT2 done")
a = ap.parse_args()
sp = serial.Serial(a.port, a.baud, timeout=0.5)
sp.set_buffer_size(rx_size=8 << 20)
buf = bytearray()
t0 = time.time()
key = a.until.encode()
while time.time() - t0 < a.cap:
    b = sp.read(65536)
    if b:
        buf += b
        if key in buf:                       # one search per chunk, not per byte
            time.sleep(0.5)
            buf += sp.read(65536)
            break
sp.close()
open(a.out, "wb").write(bytes(buf))
print("%d bytes in %.1f s, until-line %s" % (len(buf), time.time() - t0, "seen" if key in buf else "NOT seen"))
