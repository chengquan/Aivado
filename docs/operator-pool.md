# Aivado Accelerator — Pool (Spatial Pooling) Operator Operation and Configuration Guide

**INT8 2-D spatial pooling: max / min / avg, K×K window, configurable stride / padding.**

> The 5th operator, ported from Chaos996/acc_hsmpa/04POOL. Meant to pair with **ConvInt8** (fully INT8 pipeline):
> `convint8 (INT8 conv) → Pool (INT8 2×2 maxpool) → convint8 …`.
> AXI shell `Pool_acc` (`src/operator/ops/pool/pool_shell.v`).
> Control window **4**, CSR @ `0x96100000` (= `0x96000000 + (4<<18)`).

---

## 1. What It Computes

```
out[co][ho][wo] = POOL_{ky,kx} feat[co][hi][wi]
   hi = Sy·ho + ky − Py,  wi = Sx·wo + kx − Px ; out of bounds feat=0 (zero padding)
   POOL = max (pooling_method=1) / min (=0) / avg (=2, multiply by 1/(Kx·Ky) then shift right)
```
- **Both feature / out are signed INT8**; comparisons and accumulation are all done as signed.
- **Per-channel independent** (no cross-channel mixing — the opposite of CHpool's "channel pooling"; this operator is **spatial** pooling).
- LeNet's 2×2 maxpool = `K=2, S=2, P=0, method=1`.

---

## 2. Data DRAM Layout (INT8, channel-group, lane = ch%Tout, Tout=16)

```
word = (ch/Tout)·H·W + h·W + w ;  byte = base + word·Pixel_Data_Bytes + (ch%Tout)·1
Pixel_Data_Bytes = Tout·MAX_DAT_DW/8 = 16·8/8 = 16    (one pixel is 16 bytes = 16 INT8 channels)
surface_stride = H·W·16 ,  line_stride = W·16
```
> Aligned with the convint8 output layout (same channel-group, same 16 B/pixel), so convint8→pool needs no re-layout.

---

## 3. Register Configuration (CSB / AXI-Lite, reg indices)

Write reg → **reg0 write 1 = start**, done = poll for **reg1 == 1**.
Most dimension registers are "split/tiling parameters", computed by software from H/W/K/S and then written (see §4 Configuration Algorithm).

| reg | Meaning | reg | Meaning |
|---|---|---|---|
| 0 | start (write 1 to launch) | 24 | P_right |
| 1 | done (read == 1 = complete) | 26 | P_left |
| 2 | pooling_method (0 min/1 max/2 avg) | 27 | P_up |
| 3/4/5 | dat_in base / surface_stride / line_stride | 30 | P_down |
| 6/7/8 | dat_out base / surface_stride / line_stride | 12 | split_w_num |
| 9 | ch_in_div_Tout = ceil(CHin/16) | 13/14/15 | first/middle/last_width_in |
| 10/28 | Hin / Win | 16/17/18 | first/middle/last_width_out |
| 11/29 | Hout / Wout | 31 | split_h_num (= Hout) |
| 19/20 | Kx / Ky | 32/33/34 | first/middle/last_height_in |
| 21/22 | Sx / Sy | 35/36 | overlap_x / overlap_y (= K−S) |
| 23 | One_div_KxKy (**avg only**) | 37/38/39 | first/middle/last_1D_rd_addr_max |
| 43 | Tin_factor (INT8 = 1) | 40/41/42 | first/middle/last_2D_rd_addr_max |

---

## 4. Configuration Algorithm (software computes the split registers; the driver writes them accordingly)

```
Wout = (Win+2Px−Kx)/Sx+1 ;  Hout = (Hin+2Py−Ky)/Sy+1
overlap_x = Kx−Sx ;  max_out_width = (POOL_1D_DAT_IN_DEP−Kx)/Sx+1   （POOL_1D_DAT_IN_DEP=16）
split_w_num = ceil(Wout/max_out_width)
  If split_w_num==1: first_width_out=Wout, first_width_in=Win (the remaining middle/last take the same values as a fallback)
middle_1D = middle_width_out·Kx ;  first_1D = first_width_out·Kx − P_left
// the height direction takes the simple branch (one tile per output row)
split_h_num = Hout ;  first/middle/last_height_out = 1
first_height_in = Ky−Py ;  middle_height_in = Ky
last_height_in  = Hin−first_height_in+Ky−Sy−(split_h_num−2)·Sy
first_2D = Ky−P_up ;  middle_2D = Ky ;  last_2D = Ky − P_down
maxpool/minpool do not write reg23; avg writes One_div_KxKy = (1<<MAX_DAT_DW)/(Kx·Ky).
```
> For the full version see Chaos996 `Perip/tasks_driver_maxpool.vh::RunPool` (the bare-metal driver translates it into C).

---

## 5. Architecture / Integration Notes

- **AXI shell `Pool_acc`**: standard external AXI-Lite slave (control) + AXI master (data).
  Internally = AXI-Lite→CSB FSM + `POOL_TOP` + `mcif_feature_3r_2w` (MCIF→AXI master).
- **No external SRAM port**: POOL has its own on-chip ping-pong buffer → `mems=[]`, so `sysmemctrl`/`wrapper` need no extra port.
- **Macro isolation**: ops/pool uses its own `POOL_defines.vh`, all macros carry the `POOL_` prefix, zero collision with `TOP_defines.vh`
  (INT8: `POOL_MAX_DAT_DW=8`, `POOL_Tout=16`, external data width = 8×16 = 128 = bus width, resizer is pass-through).
- **Tout configurable**: `pool_shell.v` has `parameter POOL_TOUT` (default `POOL_Tout`=16, external M_AXI=128).
  Passing `POOL_TOUT=8` → M_AXI=64, pixel = 8 bytes, aligned with convint8's Tout=8 DRAM layout (no pool↔conv re-layout).
  (The §2 layout table above assumes the default Tout=16; at Tout=8 the lane uses ch%8 and pixel = 8 B.)
- **Hooking into the top level**: `gen_acc_top.py` registers key `pool` (window 4, no mem). To generate the 5-operator flattened top level:
  `python3 gen_acc_top.py --keys conv,convint8,pool,elem,matrix` (produces `aivado_acc_flat.v`, a single-layer top after hierarchy flattening).

---

## 6. Verification Flow

> ★2026-07 update: the early three-level native tb (`tb/tb_pool_native/`) was removed along with the hierarchy flattening; its coverage was merged into the full-SoC tb.

| Level | tb | Result |
|---|---|---|
| Full SoC (CPU bare-metal driver + flattened top, configurable window) | `tb/tb_soc_pool/` | max/min/avg all tiers **bit-exact PASS** |

```bash
cd tb/tb_soc_pool && rm -rf build_vl* && ./build_run_pool.sh       # default max; verdict string POOL INT8 PASS (bit-exact)
POOL_METHOD=2 ./build_run_pool.sh                                   # avg mode (1=min); TOUT_DW=16/32 changes the tier
```

---

*Related: `src/operator/ops/pool/` (POOL core + shell + MCIF + POOL_defines.vh); GUI node `gui/acc_nodes.py::PoolNode`;
export mapping `gui/export_project.py`. Companion: CHpool (channel pooling, a different operator) — see docs/operator-chpool.md.*
