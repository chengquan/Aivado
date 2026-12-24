import math
# ---- Qwen2.5-0.5B decode, one token, F2W weight matrices ----
D=896; NL=24; FFN=4864; VOCAB=151936; KVD=128
TOUT=16; STIN=16; RED_MAX=512
CLK=100e6                      # 100 MHz bit
AR_LAT=16                      # ILA-measured AR->first-R round trip (cyc)
BURST=128                      # weight burst = 128 beats (s_dma_wt F2W_wt_cmd_len)
BEAT_BYTES=32                  # 256-bit
# matrices: (cin, cout) per token
per_layer=[(D,D),(D,KVD),(D,KVD),(D,D),(D,FFN),(D,FFN),(FFN,D)]   # q,k,v,o,gate,up,down
mats=per_layer*NL + [(D,VOCAB)]                                   # + lm_head

tot_beats=0; tot_bursts=0; tot_tiles=0; tot_macs=0
for cin,cout in mats:
    ntile=cout//TOUT                      # each tile = 16 output ch
    beats_per_tile=cin                    # cin*16 FP16 = cin*32B = cin beats
    bursts_per_tile=math.ceil(cin/BURST)
    tot_beats  += ntile*beats_per_tile
    tot_bursts += ntile*bursts_per_tile
    tot_tiles  += ntile
    tot_macs   += cin*cout                # 1 token
weight_MB=tot_beats*BEAT_BYTES/1e6
print(f"weight beats/token = {tot_beats:,}  ({weight_MB:.0f} MB)   [sanity: should be ~988MB]")
print(f"weight bursts      = {tot_bursts:,}   tiles(16-ch heads) = {tot_tiles:,}")
print(f"compute MACs/token = {tot_macs/1e6:.0f}M -> @256MAC/cyc = {tot_macs/256/1e6:.2f}M cyc = {tot_macs/256/CLK*1000:.1f} ms")

# ---- FETCH FLOOR: port runs continuously, each burst pays AR_LAT once ----
fetch_cyc = tot_beats + tot_bursts*AR_LAT      # data beats + unhidable AR latency (single-outstanding)
print(f"\n=== FETCH FLOOR (port 100% busy, single-outstanding) ===")
print(f"fetch = {tot_beats:,} data + {tot_bursts*AR_LAT:,} AR-latency = {fetch_cyc:,} cyc = {fetch_cyc/CLK*1000:.0f} ms")
print(f"  within-stream duty = {100*tot_beats/fetch_cyc:.0f}%  (this is the ceiling; can't beat w/o multi-outstanding)")

# ---- measured anchors ----
decode_s=1.88                                   # wall-clock @100MHz (reliable)
decode_cyc=decode_s*CLK
mvm_frac=0.73                                    # from PROF split (UNRELIABLE - flagged)
mvm_cyc=mvm_frac*decode_cyc
print(f"\n=== MEASURED (anchor) ===")
print(f"decode = {decode_s}s = {decode_cyc/1e6:.0f}M cyc (wall-clock, reliable)")
print(f"mvm ~= {mvm_frac*100:.0f}% = {mvm_cyc/1e6:.0f}M cyc = {mvm_cyc/CLK*1000:.0f} ms  (PROF split - UNRELIABLE)")

# ---- what per-tile boundary stall B would reproduce measured mvm? ----
# single-buffer mvm = fetch_cyc + tiles*B   (double-buffer hides B)
B_needed=(mvm_cyc-fetch_cyc)/tot_tiles
print(f"\n=== can a physical per-tile boundary reproduce mvm? ===")
print(f"B_needed = (mvm {mvm_cyc/1e6:.0f}M - fetch {fetch_cyc/1e6:.0f}M) / {tot_tiles:,} tiles = {B_needed:.0f} cyc/tile")
print(f"  (a 16-output Tt=1 writeback + drain is physically ~50-300 cyc, NOT {B_needed:.0f})")

# ---- double-buffer gain vs assumed physical boundary B ----
print(f"\n=== double-buffer gain vs assumed boundary B (physical range) ===")
for B in (50,150,300,600,1200):
    single=fetch_cyc+tot_tiles*B
    dbl=max(fetch_cyc, tot_tiles*B*0)+fetch_cyc*0 + fetch_cyc   # dbl hides B: mvm~=fetch
    dbl=fetch_cyc + tot_tiles*max(0,B-0)*0                       # boundary fully hidden
    dbl=fetch_cyc
    mvm_single=single; mvm_dbl=dbl
    dec_single=decode_s - (mvm_cyc-mvm_single)/CLK              # replace mvm portion
    # decode with double = decode - (mvm_single - mvm_dbl)
    dec_dbl_from_single = (mvm_single-mvm_dbl)/CLK
    # relative to CURRENT decode (1.88): assume current mvm == single-buffer at this B
    dec_now=decode_s
    dec_after=decode_s-(mvm_single-mvm_dbl)/CLK
    spd=dec_now/dec_after if dec_after>0 else float('inf')
    print(f"  B={B:5d} cyc: single-mvm={mvm_single/CLK*1000:5.0f}ms dbl-mvm={mvm_dbl/CLK*1000:5.0f}ms -> decode {dec_now:.2f}->{dec_after:.2f}s = {spd:.2f}x")
