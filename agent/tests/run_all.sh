#!/usr/bin/env bash
# 一键:编译检查 + import 检查 + 两套测试。zero-dep(不需要 torch / 板子 / tokenizer)。
#
# 解释器按 `$PY` → python3 → python 的顺序找:原生 Windows(Git Bash)上没有 `python3`,只有 `python`,
#   且 Git Bash 可能把 `python3` 解析成 Microsoft Store 的占位程序(打一句"Python was not found"就退出)。
#   两个测试脚本本身跨平台,Linux / WSL / Git Bash 都能跑。
set -e
cd "$(dirname "$0")/.."

if [ -z "${PY:-}" ]; then
    for _c in python3 python; do
        if command -v "$_c" >/dev/null 2>&1 && "$_c" -c 'import sys; sys.exit(0 if sys.version_info[0]==3 else 1)' 2>/dev/null; then
            PY="$_c"; break
        fi
    done
fi
if [ -z "${PY:-}" ]; then
    echo "✗ 找不到 Python 3(试过 python3 / python)。指过去:PY=/path/to/python bash $0" >&2
    exit 1
fi
echo "PY=$PY ($("$PY" --version 2>&1))"

echo "--- compile all ---"
"$PY" -m compileall -q aivado_agent tests run_agent.py
echo "compile OK"
echo "--- import check (含 fpga/local,lazy import 外部依赖) ---"
"$PY" -c "import aivado_agent, aivado_agent.cli, aivado_agent.backends.fpga_serial, aivado_agent.backends.local_hf; print('imports OK')"
echo "--- test_agent ---"
"$PY" tests/test_agent.py
echo "--- smoke_fake ---"
"$PY" tests/smoke_fake.py
