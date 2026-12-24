#!/usr/bin/env python3
# st_load.py -- minimal safetensors reader in pure numpy (no `safetensors` lib).
#   Format: [8-byte LE u64 header_len][JSON header][raw tensor bytes].
#   Header maps name -> {dtype, shape, data_offsets:[begin,end]} (offsets relative to end of header).
#   Supports F32/F16/BF16/I64/I32 etc. BF16 -> upcast to f32 by placing the 16 bits in the high half.
import json, struct, numpy as np

_NP = {"F64":np.float64,"F32":np.float32,"F16":np.float16,"I64":np.int64,
       "I32":np.int32,"I16":np.int16,"I8":np.int8,"U8":np.uint8,"BOOL":np.bool_}

class SafeTensors:
    def __init__(self, path):
        self.path = path
        with open(path, "rb") as f:
            (hlen,) = struct.unpack("<Q", f.read(8))
            self.header = json.loads(f.read(hlen).decode("utf-8"))
        self._data_start = 8 + hlen
        self.meta = self.header.pop("__metadata__", None)

    def names(self):
        return list(self.header.keys())

    def info(self, name):
        e = self.header[name]
        return e["dtype"], tuple(e["shape"])

    def get(self, name, dtype=np.float32):
        e = self.header[name]
        b0, b1 = e["data_offsets"]
        with open(self.path, "rb") as f:
            f.seek(self._data_start + b0)
            raw = f.read(b1 - b0)
        st_dt = e["dtype"]
        shape = tuple(e["shape"])
        if st_dt == "BF16":
            u16 = np.frombuffer(raw, dtype=np.uint16)
            u32 = u16.astype(np.uint32) << 16          # bf16 bits -> high half of f32
            arr = u32.view(np.float32)
        else:
            arr = np.frombuffer(raw, dtype=_NP[st_dt])
        arr = arr.reshape(shape)
        return arr.astype(dtype) if dtype is not None else arr


if __name__ == "__main__":
    import sys
    st = SafeTensors(sys.argv[1] if len(sys.argv) > 1 else "qwen/model.safetensors")
    names = st.names()
    print(f"# tensors: {len(names)}  metadata: {st.meta}")
    # group: print layer-0 + non-layer tensors to confirm naming/shapes
    for n in names:
        if ".layers." not in n or ".layers.0." in n:
            dt, sh = st.info(n)
            print(f"  {n:55s} {dt:5s} {sh}")
