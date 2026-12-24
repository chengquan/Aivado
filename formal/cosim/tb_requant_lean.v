`timescale 1ns/1ps
//=================================================================
// tb_requant_lean —— 拿 Lean 生成的向量喂真正的 common_core_requant(pc_mode = 0 / 1 两条支路)。
//
//   向量文件(运行参数 +vec=<文件>)每行 8 个十进制数:
//       acc  shift  relu  mult  bias  q_orig  q_pc0  q_pc1
//   后三个是 formal/AivadoFormal/Requant.lean 里的 RTL 模型(requantRtl / requantPcRtl)算出的期望值:
//       q_orig = 原整层右移件 convi8_requantize 的输出;q_pc0 / q_pc1 = common_core_requant 在 pc_mode = 0 / 1 时的输出。
//   这个件已不在 RTL 里(交付 bit 只用 pc 版),它的 Lean 模型 requantRtl 保留:
//   Requant.lean 证了 pc_mode = 0 支路对所有输入等于它;这里把 pc_mode = 0 的输出同时和 q_orig、q_pc0 两列比。
//   这个台守的是「Lean 里手写的 RTL 模型」和「真正的 Verilog」之间那一段:模型是人照着 .v 写的,
//   两边是否一致不在 Lean 里证,靠这里逐行比。跑法:formal/cosim/run_requant.sh。
//=================================================================
module tb_requant_lean;
    reg signed  [31:0] acc;
    reg         [4:0]  shift;
    reg                relu, pc_mode;
    reg signed  [17:0] mult;
    reg signed  [15:0] bias;
    wire signed [7:0]  q_pc;

    common_core_requant #(.IN_DW(32), .OUT_DW(8), .MULT_DW(18), .BIAS_DW(16)) u_pc (
        .acc_i(acc), .shift(shift), .relu(relu), .pc_mode(pc_mode), .mult(mult), .bias(bias), .q_o(q_pc));

    integer fd, r, n, fail_orig, fail_pc0, fail_pc1;
    integer v_acc, v_shift, v_relu, v_mult, v_bias, e_orig, e_pc0, e_pc1;
    reg [8*512-1:0] fname;

    initial begin
        n = 0; fail_orig = 0; fail_pc0 = 0; fail_pc1 = 0;
        if (!$value$plusargs("vec=%s", fname)) begin
            $display("usage: +vec=<vector file>"); $finish;
        end
        fd = $fopen(fname, "r");
        if (fd == 0) begin $display("cannot open vector file"); $finish; end
        while (!$feof(fd)) begin
            r = $fscanf(fd, "%d %d %d %d %d %d %d %d\n",
                        v_acc, v_shift, v_relu, v_mult, v_bias, e_orig, e_pc0, e_pc1);
            if (r == 8) begin
                acc = v_acc; shift = v_shift[4:0]; relu = v_relu[0]; mult = v_mult[17:0]; bias = v_bias[15:0];
                pc_mode = 0; #1;
                if ($signed(q_pc) !== e_orig) begin
                    fail_orig = fail_orig + 1;
                    if (fail_orig <= 5) $display("ORIG MISMATCH acc=%0d shift=%0d relu=%0d : rtl(pc mode0)=%0d lean(requantRtl)=%0d",
                                                 v_acc, v_shift, v_relu, q_pc, e_orig);
                end
                if ($signed(q_pc) !== e_pc0) begin
                    fail_pc0 = fail_pc0 + 1;
                    if (fail_pc0 <= 5) $display("PC0 MISMATCH acc=%0d shift=%0d relu=%0d : rtl=%0d lean=%0d",
                                                v_acc, v_shift, v_relu, q_pc, e_pc0);
                end
                pc_mode = 1; #1;
                if ($signed(q_pc) !== e_pc1) begin
                    fail_pc1 = fail_pc1 + 1;
                    if (fail_pc1 <= 5) $display("PC1 MISMATCH acc=%0d shift=%0d relu=%0d mult=%0d bias=%0d : rtl=%0d lean=%0d",
                                                v_acc, v_shift, v_relu, v_mult, v_bias, q_pc, e_pc1);
                end
                n = n + 1;
            end
        end
        $fclose(fd);
        $display("==== LEAN-COSIM requant: %0d vectors | orig model vs pc mode0 fails=%0d | pc mode0 fails=%0d | pc mode1 fails=%0d ====",
                 n, fail_orig, fail_pc0, fail_pc1);
        if (n > 0 && fail_orig == 0 && fail_pc0 == 0 && fail_pc1 == 0) $display("LEAN-COSIM requant: PASS");
        else $display("LEAN-COSIM requant: FAIL");
        $finish;
    end
endmodule
