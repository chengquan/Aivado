#!/bin/bash
# lb.sh <Lean 模块>... —— 在 WSL 里只编这几个模块(和它们 import 的),每条错误只印位置和目标(⊢ 那几行);全文在 /tmp/lbg.log。改模板时用。
source "$HOME/.elan/env" 2>/dev/null
cd "$(dirname "$0")/.." || exit 1
lake build "$@" > /tmp/lbg.log 2>&1
awk '/^error:|^warning:.*sorry/{print; show=0} /⊢/{show=1} show&&!/^error/{print} /^$/{show=0} /Build completed|^✖/{print}' /tmp/lbg.log | grep -v "^trace" | head -${TAILN:-120}
