#!/bin/bash
# Size-check test of acc_demo.c on the host (Linux / WSL, gcc with AddressSanitizer):
#     bash sdk/linux/examples/host_test/run.sh
# Every oversized or illegal request must be refused with a message; the default sizes must
# not be refused; no run may trip AddressSanitizer. Exit code 0 = all as expected.
cd "$(dirname "$0")" || exit 2
OUT=$(mktemp -d)
gcc -O1 -g -Wall -Werror -fsanitize=address -fno-omit-frame-pointer shim.c -lm -o "$OUT/shim" || { echo "FAIL: compile"; exit 1; }
bad=0
run(){ ASAN_OPTIONS=detect_leaks=0 timeout 300 "$OUT/shim" "$@" 2>&1; }
refused(){  # the request must be refused before any data is written
    o=$(run "$@")
    if echo "$o" | grep -q "AddressSanitizer"; then echo "FAIL (ASan)   : $*"; bad=1
    elif echo "$o" | grep -qE "too large|out of range|degenerate"; then echo "ok   refused  : $*"
    else echo "FAIL (accepted): $*"; bad=1; fi
}
accepted(){ # the size checks must let the request through, and nothing may leave the pool
    o=$(run "$@")
    if echo "$o" | grep -q "AddressSanitizer"; then echo "FAIL (ASan)   : $*"; bad=1
    elif echo "$o" | grep -qE "too large|out of range|degenerate"; then echo "FAIL (refused): $*"; bad=1
    else echo "ok   accepted : $*"; fi
}
refused elementwise --chin 524288 --win 4096      # 65536 * 65536 = 2^32: wrapped to 0 in 32 bits
refused elementwise --chin 4194304 --win 1024
refused elementwise --chin -5 --win 64
refused chpool --chin 2097152 --win 2048
refused conv --chin 65536 --chout 65536 --kx 1 --ky 1 --win 1 --hin 1
refused conv --win 65536 --hin 65536 --kx 1 --ky 1
refused conv --sx 0
refused softmax --token 65536 --head 65536
refused layernorm --token 1048576 --chin 2048
refused mvm --token 65536 --wout 524288
refused mvmtrp --token 1048576 --wi 1048576
for op in elementwise chpool mvm mvmtrp conv softmax layernorm; do accepted $op; done
rm -rf "$OUT"
[ $bad = 0 ] && echo "PASS: acc_demo size checks" || echo "FAIL: acc_demo size checks"
exit $bad
