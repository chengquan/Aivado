#!/usr/bin/env python3
# synth_resnet20_bias.py -- synthetic (random) resnet20_bias npz to validate the R20C bias
#   pipeline (packer + baremetal + res_add-bias dispatch) bit-exact on silicon, before the real
#   fine-tune finishes. Random weights/biases/images; accuracy meaningless, bit-exactness is the point.
import os, sys
import numpy as np
out=sys.argv[1] if len(sys.argv)>1 else os.path.join(os.path.dirname(os.path.abspath(__file__)),"resnet20_bias_int8.npz")
rng=np.random.default_rng(21); N=6
BLK=[("l1b0",16,16,1,False),("l1b1",16,16,1,False),("l1b2",16,16,1,False),
     ("l2b0",16,32,2,True ),("l2b1",32,32,1,False),("l2b2",32,32,1,False),
     ("l3b0",32,64,2,True ),("l3b1",64,64,1,False),("l3b2",64,64,1,False)]
D={}
def w(co,ci,k): return rng.integers(-8,9,size=(co,ci,k,k)).astype(np.int8)
def b(c): return rng.integers(-20,21,size=(c,)).astype(np.int8)
D["W_stem"]=w(16,3,3); D["B_stem"]=b(16); D["S_stem"]=np.array(5); D["S_GSH"]=np.array(6)
for nm,cin,cout,st,hd in BLK:
    D[f"W_{nm}_c1"]=w(cout,cin,3); D[f"W_{nm}_c2"]=w(cout,cout,3); D[f"B_{nm}_c1"]=b(cout)
    if hd: D[f"W_{nm}_dn"]=w(cout,cin,1); D[f"B_{nm}_dn"]=b(cout)
    D[f"S_{nm}"]=np.array([6,6,6])
D["Wfc"]=rng.integers(-127,128,size=(100,64)).astype(np.int8)
D["Xq"]=rng.integers(0,65,size=(N,3,32,32)).astype(np.int8)
D["Y"]=rng.integers(0,100,size=(N,)).astype(np.int32)
D["acc"]=np.array(0.0); D["GSH"]=np.array(6)
np.savez(out,**D)
print(f"wrote {out} (synthetic bias, N={N})")
