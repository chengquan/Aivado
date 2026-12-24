#!/usr/bin/env bash
# 抓一段真实 CLI 会话给人看（fake backend，去 ANSI 色码）。
cd "$(dirname "$0")/.."
printf '算 23*19\n现在几点\n报一下校验字\n/tools\n' \
  | python3 run_agent.py --backend fake 2>&1 \
  | sed 's/\x1b\[[0-9;]*m//g'
