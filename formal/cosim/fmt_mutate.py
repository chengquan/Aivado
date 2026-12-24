"""fmt_mutate.py -- mutation controls for the shared format library src/operator/common/fmt/.

Each mutation copies the library to a scratch directory, plants one deliberate bug, and runs the unit bench
(src/operator/common/fmt/tb/run_fmt_mac.sh quick) against the copy.  A mutation is "killed" when the bench
reports at least one failing case; every mutation must be killed, otherwise the bench is blind to that kind of bug.
Most mutations run with all formats compiled in only (TRIMS=0); the ones that can only show up in a trimmed
build (constant folding of the format checks) run the trimmed builds too.

Mutations that cannot change any output are not listed (they would "survive" without saying anything about the
bench):  clamping the alignment shift at 62 instead of 63 (|P << G| < 2^62, so both shifts give 0 or -1), and
treating a subnormal FP32 output scale as normal (with FP16 activations a row is below 2^45 in magnitude, so any
subnormal scale gives an FP16 zero either way).

usage (WSL, repository root): python3 formal/cosim/fmt_mutate.py [out_dir] [name,name,...]   (default: all)
last line: 'FMT_MUTATE: killed N / N' on success.
"""
import os
import shutil
import subprocess
import sys

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
LIB = os.path.join(REPO, 'src', 'operator', 'common', 'fmt')
BENCH = os.path.join(LIB, 'tb', 'run_fmt_mac.sh')

# (name, file, original text, mutated text, needs trimmed builds)
MUTATIONS = [
    ('e4m3_nan_code', 'fmt_elem_dec.v', "if (code[6:0] == 7'h7F) begin", "if (code[6:0] == 7'h7E) begin", False),
    ('e5m2_exp_off_by_one', 'fmt_elem_dec.v', "we  = code[6:2] - 5'd1;", "we  = code[6:2];", False),
    ('e3m2_subnormal', 'fmt_elem_dec.v', "mag = (code[4:2] == 3'd0) ? {7'd0, code[1:0]}",
     "mag = (code[4:2] == 3'd0) ? {6'd0, code[1:0], 1'b0}", False),
    ('e2m3_hidden_bit', 'fmt_elem_dec.v', "({5'd0, 1'b1, code[2:0]} << (code[4:3] - 2'd1))",
     "({5'd0, 1'b0, code[2:0]} << (code[4:3] - 2'd1))", False),
    ('fp4_table', 'fmt_elem_dec.v', "3'd5:    mag = 9'd6;", "3'd5:    mag = 9'd5;", False),
    ('int8_sign', 'fmt_elem_dec.v', "wv = {{11{code[7]}}, code};", "wv = {11'd0, code};", False),
    ('fp_sign_on_act', 'fmt_block_mac.v', "aq1[i] <= dsgn[i] ? -$signed(", "aq1[i] <= 1'b0 ? -$signed(", False),
    ('fp_sign_in_wv', 'fmt_elem_dec.v', "else                       wv = -$signed({1'b0, wvm});",
     "else                       wv =  $signed({1'b0, wvm});", True),
    ('fp8_preshift', 'fmt_elem_dec.v', "({14'd0, mag[3:0]} << we[3:0])", "({14'd0, mag[3:0]} << we[2:0])", False),
    ('e5m2_hi_shift', 'fmt_block_mac.v', "(wh2[i] ? 16 : 0)", "(wh2[i] ? 15 : 0)", False),
    ('inf_times_zero', 'fmt_block_mac.v', "nan2[i]  <= nan1[i] | (inf1[i] & (aq1[i] == 9'sd0));",
     "nan2[i]  <= nan1[i];", False),
    ('nv_scale_min', 'fmt_block_mac.v', "nv_m   = (s0[8:5] < s1[8:5]) ? s0[8:5] : s1[8:5];",
     "nv_m   = (s0[8:5] < s1[8:5]) ? s1[8:5] : s0[8:5];", False),
    ('nv_scale_sign', 'fmt_block_mac.v', "c[7] ? -{1'b0, m} : {1'b0, m}", "{1'b0, m}", False),
    ('mx_scale_nan', 'fmt_block_mac.v', "(~is_pc & (sw[7:0] == 8'hFF))", "1'b0", False),
    ('pc_scale_127', 'fmt_block_mac.v', "({2'b0, sa} + 10'd127)", "({2'b0, sa} + 10'd126)", False),
    ('e5m2_preshift', 'fmt_row_acc.v', "(p64 <<< 11)", "(p64 <<< 16)", False),
    ('nv_e2base', 'fmt_row_acc.v', "is_nv   ? 9'd159", "is_nv   ? 9'd158", False),
    ('align_clamp', 'fmt_row_acc.v', "(dd > 11'd63) ? 6'd63", "(dd > 11'd31) ? 6'd31", False),
    ('flags_not_reset', 'fmt_row_acc.v', "acc_f    <= (a2_first ? 3'd0 : acc_f) | a2_f;",
     "acc_f    <= acc_f | a2_f;", False),
    ('osc_sticky', 'fmt_out_scale.v', "| {{(KEEP-1){1'b0}}, |lost_c}", "| {KEEP{1'b0}}", False),
    ('osc_inf_sign', 'fmt_out_scale.v', "spn_c = ~(flg[1] ^ ss);", "spn_c = ~flg[1];", False),
    ('fp16_round', 'fmt_acc_to_fp16.v', "g3 & (k3 | q3[0])", "g3 & k3", False),
    ('fold_whole_set', 'acc_fmt.vh', "else if ((set & ~grp) == 16'd0) fmt_in = 1'b1;",
     "else if ((set & ~grp) == 16'd0) fmt_in = 1'b0;", True),
]


def run_one(out, name, fname, orig, mut, trims):
    """Plant one mutation in a copy of the library and run the bench; returns True when it is killed."""
    # 拷贝放在 <out>/<变异名>/fmt/:库文件 `include "fmt/acc_fmt.vh"(61231d7c 之后),台加 +incdir+<拷贝>/..,
    #   目录不叫 fmt 时 include 找不到、每个变异都编不过(2026-12-10 冻结回归 D7)
    src = os.path.join(out, name, 'fmt')
    shutil.rmtree(os.path.join(out, name), ignore_errors=True)
    shutil.copytree(LIB, src)
    p = os.path.join(src, fname)
    text = open(p, encoding='utf-8').read()
    assert text.count(orig) == 1, (name, 'anchor not unique or missing')
    open(p, 'w', encoding='utf-8').write(text.replace(orig, mut))
    env = dict(os.environ, FMT_SRC=src, TRIMS='1' if trims else '0', OUT=os.path.join(out, name + '_run'))
    r = subprocess.run(['bash', BENCH, 'quick'], env=env, capture_output=True, text=True)
    last = (r.stdout.strip().splitlines() or ['?'])[-1]
    if not last.startswith('FMT_MAC:') or 'gen failed' in r.stdout:
        raise RuntimeError('%s: bench broke instead of checking: %s' % (name, last))
    killed = 'fail 0' not in last
    print('%-22s %s   (%s)' % (name, 'killed' if killed else 'SURVIVED', last), flush=True)
    return killed


def main():
    """Run every mutation; exit status 0 only when all are killed."""
    out = sys.argv[1] if len(sys.argv) > 1 else '/tmp/fmt_mutate'
    os.makedirs(out, exist_ok=True)
    only = sys.argv[2].split(',') if len(sys.argv) > 2 else None
    todo = [m for m in MUTATIONS if only is None or m[0] in only]
    killed = sum(run_one(out, *m) for m in todo)
    print('FMT_MUTATE: killed %d / %d' % (killed, len(todo)))
    sys.exit(0 if killed == len(todo) else 1)


if __name__ == '__main__':
    main()
