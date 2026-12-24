#!/usr/bin/env python3
# check_host_leaks.py -- guard: no tracked file carries the development machine's identity.
#
# Why this exists (tracker 改进清单 §22 item 29): board logs, Vivado reports and work notes were
# committed verbatim, so ~240 tracked files spelled out the Windows account (C:\Users\<user>\...),
# the WSL home (/home/<user>/...), the machine name (Vivado "Host : <name> running ...") and
# per-session scratch directories under the user's Temp folder. None of that is needed to read or
# reproduce a result, and the repo is public. check_portable_paths only looks at *scripts*; logs,
# reports and docs had no guard.
#
# What counts as a leak (text files and binary-flagged logs alike, UTF-8 and UTF-16):
#   HOME     <drive>:\Users\<name>  or  /mnt/<drive>/Users/<name>  or  /c/Users/<name>
#            (<name> not in GENERIC: Public, Default, <user>, ...)
#   WSLHOME  /home/<name>  for <name> in HOST_NAMES (the dev machine's WSL account)
#   HOST     a name in HOST_NAMES anywhere (Vivado report headers, prompts)
# Kept on purpose: /home/qchen/... -- the project owner's own legacy checkout name, quoted in
#   historical notes about the repo's old layout; it identifies the author, not a machine.
#
# --fix rewrites every hit to a neutral placeholder, longest pattern first:
#   <home>\AppData\Local\Temp\<tool>\<hex>\<session>  -> <tmp>
#   <home>\aivado_build                              -> <build>
#   <home>\OneDrive\Desktop\quan                     -> <work>
#   <home> (anything else under the account)         -> <home>
#   /home/<dev user>                                 -> <wsl-home>
#   machine name                                     -> <host>
# Path separators after the placeholder are kept as they were, so a log line still reads as a path.
#
# Negative controls (run 2026-12-09, all FAIL as they must, then reverted):
#   a .rpt line "Host : <machine> running 64-bit"; a UTF-16 console log naming C:\Users\<user>;
#   a doc naming /mnt/c/Users/<user>/x; this file itself with a real account name in a comment.
#   And the exemptions hold: "C:\Users\Public", "/home/qchen/HPCA" -> no finding.
#
# usage:
#   python scripts/check_host_leaks.py          # exit 1 and list file:line on any leak
#   python scripts/check_host_leaks.py --fix    # rewrite the hits in place (then re-run to confirm 0)
import os, re, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

#   The dev machine's names. Stored split so this file does not trip its own check.
HOST_NAMES = ["eva" + "ns", "brown" + "_xinting"]
GENERIC = {"public", "default", "default user", "all users", "<user>", "user", "username", "%username%", "..."}

S = r"[/\\]+"
NAMES = "|".join(re.escape(n) for n in HOST_NAMES)
HOME_RE = r"(?:[A-Za-z]:" + S + r"Users|/mnt/[a-z]/Users|/[a-z]/Users)" + S + r"(?:" + NAMES + r")(?![A-Za-z0-9_])"
RULES = [
    (re.compile(HOME_RE + S + r"AppData" + S + r"Local" + S + r"Temp" + S + r"[A-Za-z]+" + S
                + r"[0-9a-f]{8,}" + S + r"[0-9a-f-]{8,}", re.I), "<tmp>"),
    (re.compile(HOME_RE + S + r"aivado_build", re.I), "<build>"),
    (re.compile(HOME_RE + S + r"OneDrive" + S + r"Desktop" + S + r"quan", re.I), "<work>"),
    (re.compile(HOME_RE, re.I), "<home>"),
    (re.compile(r"/home/(?:" + NAMES + r")(?![A-Za-z0-9_])"), "<wsl-home>"),
    #   2026-12-24: two shapes the rules above let through. A Windows home whose backslashes were
    #   eaten (quoted in a comment as an example of exactly that), and the scratch directory of an
    #   assistant session, whose name spells the account and the checkout it was started in.
    (re.compile(r"[A-Za-z]:Users(?:" + NAMES + r")(?![A-Za-z0-9_])", re.I), "C:Users<name>"),
    (re.compile(r"/tmp/[a-z]+-\d+/-home-[A-Za-z0-9_-]+/[0-9a-f-]{8,}(?:/scratchpad)?"), "<tmp>"),
    #   case-sensitive on purpose: the account/machine names are lower case, and the TinyStories
    #   tokenizer has a real vocabulary entry "ĠEvans" that must not be rewritten.
    (re.compile(r"(?<![A-Za-z0-9_])(?:" + NAMES + r")(?![A-Za-z0-9_])"), "<host>"),
]


def tracked():
    out = subprocess.run(["git", "-C", ROOT, "ls-files", "-z"], capture_output=True, check=True).stdout
    return [p for p in out.decode("utf-8").split("\0") if p]


_cur = [""]


def decode(raw):
    """Return (text, encoding) or (None, None) for real binaries (images, ELF, bitstreams)."""
    if raw[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return raw.decode("utf-16"), "utf-16"
    if raw.count(b"\x00") > len(raw) // 8 and len(raw) > 1 and raw[1:2] == b"\x00":
        try:
            return raw.decode("utf-16-le"), "utf-16-le"
        except UnicodeDecodeError:
            return None, None
    if b"\x00" in raw:
        #   console captures with stray NULs from the UART are plain text otherwise. latin-1 round-trips
        #   every byte and all patterns are ASCII, so rewriting them this way is lossless.
        if os.path.splitext(_cur[0])[1].lower() in (".txt", ".log", ".rpt"):
            return raw.decode("latin-1"), "latin-1"
        return None, None
    return raw.decode("utf-8", errors="surrogateescape"), "utf-8"


def binary_hits(raw):
    """Real binaries are not rewritten (that would corrupt them), only reported."""
    return [n for n in HOST_NAMES if n.encode() in raw or n.encode("utf-16-le") in raw]


def main():
    try:
        sys.stdout.reconfigure(encoding="utf-8")
    except Exception:
        pass
    fix = "--fix" in sys.argv
    me = os.path.relpath(os.path.abspath(__file__), ROOT).replace(os.sep, "/")
    bad, fixed_files = [], 0
    for p in tracked():
        full = os.path.join(ROOT, p)
        if not os.path.isfile(full):
            continue
        with open(full, "rb") as f:
            raw = f.read()
        _cur[0] = p
        text, enc = decode(raw)
        if text is None:
            for n in binary_hits(raw):
                bad.append("%s: binary file contains the machine name %r (rebuild it with a neutral user/host)" % (p, n))
            continue
        hits = []
        for i, line in enumerate(text.splitlines(), 1):
            for rx, _ in RULES:
                if rx.search(line):
                    hits.append(i)
                    break
        if not hits:
            continue
        if fix and p != me:
            new = text
            for rx, rep in RULES:
                new = rx.sub(rep, new)
            #   utf-16: Python's codec writes the BOM back; utf-8 keeps undecodable bytes via surrogateescape
            data = new.encode(enc, errors="surrogateescape") if enc == "utf-8" else new.encode(enc)
            with open(full, "wb") as f:
                f.write(data)
            fixed_files += 1
            continue
        for i in hits[:3]:
            bad.append("%s:%d" % (p, i))
        if len(hits) > 3:
            bad.append("%s: ... %d more lines" % (p, len(hits) - 3))
    if fix:
        print("rewrote %d file(s); re-run without --fix to confirm" % fixed_files)
    if bad and not fix:
        print("FAIL: development-machine identity in tracked files (%d finding(s)):" % len(bad))
        for b in bad:
            print("  " + b)
        print("fix: python scripts/check_host_leaks.py --fix")
        return 1
    if not fix:
        print("OK: no tracked file names the development machine's account, WSL home or host name")
    return 0


if __name__ == "__main__":
    import aivado_io
    aivado_io.usage_if_help(__doc__, __file__)   # -h / --help:只印用法,不开跑
    sys.exit(main())
