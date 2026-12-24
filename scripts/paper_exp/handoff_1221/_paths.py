# -*- coding: utf-8 -*-
"""Shared locations for the drivers handed over by the paper-revision window on 2026-12-21.

Nothing here names a machine.  Everything a driver reads comes from this checkout; everything it
writes goes under WORK (default: a directory in the system temp folder), so a re-run
never overwrites a committed result file.  Compare the new JSON with the committed one by hand.

Environment:
  AIVADO_EXP_WORK   scratch directory (builds, generated instances, result JSON)
  VERILATOR / SBY   tool binaries, when they are not on PATH
  AIVADO_FORMAL_BIN directory with the compiled Lean tools (default: formal/.lake/build/bin)
"""
import os
import subprocess
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
DATA19 = os.path.join(REPO, "docs", "paper-data-2026-12-19")
DATA20 = os.path.join(REPO, "docs", "paper-data-2026-12-20")
DATA21 = os.path.join(REPO, "docs", "paper-data-2026-12-21")
WORK = os.path.abspath(os.environ.get("AIVADO_EXP_WORK", os.path.join(tempfile.gettempdir(), "aivado_paper_exp_1221")))
OUT = os.path.join(WORK, "out")
FORMAL = os.path.join(REPO, "formal")
FORMAL_BIN = os.environ.get("AIVADO_FORMAL_BIN", os.path.join(FORMAL, ".lake", "build", "bin"))
VERILATOR = os.environ.get("VERILATOR", "verilator")
SBY = os.environ.get("SBY", "sby")


def ensure(*dirs):
    for d in dirs:
        os.makedirs(d, exist_ok=True)
    return dirs[0] if dirs else None


def to_posix(p):
    """Path as the Linux tools see it.  On Windows the Lean / Verilator / Yosys tools run in WSL."""
    p = os.path.abspath(p)
    if os.name != "nt":
        return p
    return "/mnt/" + p[0].lower() + p[2:].replace("\\", "/")


def sh(cmd, cwd=None, check=True, timeout=None):
    """Run one bash command line where the Linux tools live (WSL on Windows, the shell itself elsewhere).
    Returns (rc, stdout, stderr); raises on a non-zero exit when check is set."""
    if cwd:
        cmd = "cd '%s' && %s" % (to_posix(cwd), cmd)
    argv = ["wsl", "-e", "bash", "-lc", cmd] if os.name == "nt" else ["bash", "-lc", cmd]
    r = subprocess.run(argv, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout)
    if check and r.returncode != 0:
        raise RuntimeError("command failed (%d): %s\nSTDOUT:\n%s\nSTDERR:\n%s" % (r.returncode, cmd, r.stdout, r.stderr))
    return r.returncode, r.stdout, r.stderr


LAKE_ENV = "export PATH=$HOME/.elan/bin:$PATH; flock /tmp/aivado_lake.lock "
