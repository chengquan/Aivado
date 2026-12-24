`timescale 1ns/1ps
//=================================================================
// lean_arb_monitor —— SoC 的宽位仲裁器 src/soc/axi_arb_wide.v 的监视器(formal/README.md §2.18)。只读,只看端口上的握手(单笔档和多笔在途档都能用)。
//   文件末尾用 bind 挂到每一个 axi_arb_wide 实例上;哪个台编了这个模块,就把本文件加进文件列表
//   (tb_mvm_lean.v 的 LEAN_SOC_FABRIC:放进 FABRIC_SRCS;tb_pool_lean.v 的 POOL_ARB:run_pool.sh 的 ARB=1|2 时自动带上)。
//   对应 formal/AivadoFormal/Arb.lean。
//
//     A1  DRAM 口上「AW 握手数 − B 握手数」超过 1(arbw_one_outstanding:一次只有一笔写在途);
//     A2  给上游 AWREADY 的那一拍还有写在途(arbw_awready_idle);
//     A3  收下上游的 W 时没有写在途(它的 AW 还没握手;arbw_wready_after_aw);
//     A4  一拍读数据送给的那一侧,不是最早那一笔在途的读的发起方(影子队列;arbr_switch_drained);A5 没有读在途时收了读数据;
//     A6  B 送给的那一侧不是那一笔写的发起方。
//   另报:两侧各几笔写 / 读、加速器一侧和 CPU 一侧读在途最多几笔、换了几次读的 owner。结束时打一行 LEAN-MON arb,判据 A1~A6 全 0。
//=================================================================
module lean_arb_monitor (
    input clk, input rst,
    input in0_awvalid, input in0_awready, input in0_wvalid, input in0_wready, input in0_bvalid, input in0_bready,
    input in0_arvalid, input in0_arready, input in0_rvalid, input in0_rready,
    input in1_awvalid, input in1_awready, input in1_wvalid, input in1_wready, input in1_bvalid, input in1_bready,
    input in1_arvalid, input in1_arready, input in1_rvalid, input in1_rready,
    input out_awvalid, input out_awready, input out_bvalid, input out_bready,
    input out_arvalid, input out_arready, input out_rvalid, input out_rready, input out_rlast
);
    localparam QN = 64;
    reg     rq_src [0:QN-1]; integer rq_wp = 0, rq_rp = 0, rq_n = 0;
    integer w_out = 0;            // 在途的写
    reg     w_src = 0;
    integer A1 = 0, A2 = 0, A3 = 0, A4 = 0, A5 = 0, A6 = 0;
    integer n_aw0 = 0, n_aw1 = 0, n_ar0 = 0, n_ar1 = 0, max_r0 = 0, max_r1 = 0, n_switch = 0, cnt0, cnt1, i;
    reg     last_src = 0, have_last = 0;
    always @(posedge clk) begin
        if (rst) begin rq_wp = 0; rq_rp = 0; rq_n = 0; w_out = 0; have_last = 0; end
        else begin
            // ---- 写 ----
            if ((in0_awvalid && in0_awready) || (in1_awvalid && in1_awready)) begin
                if (w_out != 0) A2 = A2 + 1;
            end
            if ((in0_wvalid && in0_wready) || (in1_wvalid && in1_wready)) begin
                if (w_out == 0 && !(out_awvalid && out_awready)) A3 = A3 + 1;
            end
            if (in0_bvalid && in0_bready && (w_out == 0 || w_src != 1'b0)) A6 = A6 + 1;
            if (in1_bvalid && in1_bready && (w_out == 0 || w_src != 1'b1)) A6 = A6 + 1;
            if (out_bvalid && out_bready) w_out = w_out - 1;
            if (out_awvalid && out_awready) begin
                w_out = w_out + 1; w_src = (in1_awvalid && in1_awready);
                if (in1_awvalid && in1_awready) n_aw1 = n_aw1 + 1; else n_aw0 = n_aw0 + 1;
            end
            if (w_out > 1) A1 = A1 + 1;
            // ---- 读 ----
            if (in0_rvalid && in0_rready) begin if (rq_n == 0) A5 = A5 + 1; else if (rq_src[rq_rp] != 1'b0) A4 = A4 + 1; end
            if (in1_rvalid && in1_rready) begin if (rq_n == 0) A5 = A5 + 1; else if (rq_src[rq_rp] != 1'b1) A4 = A4 + 1; end
            if (out_rvalid && out_rready && out_rlast && rq_n > 0) begin rq_rp = (rq_rp + 1) % QN; rq_n = rq_n - 1; end
            if (out_arvalid && out_arready) begin
                rq_src[rq_wp] = (in1_arvalid && in1_arready); rq_wp = (rq_wp + 1) % QN; rq_n = rq_n + 1;
                if (in1_arvalid && in1_arready) n_ar1 = n_ar1 + 1; else n_ar0 = n_ar0 + 1;
                if (have_last && last_src != (in1_arvalid && in1_arready)) n_switch = n_switch + 1;
                last_src = (in1_arvalid && in1_arready); have_last = 1;
            end
            cnt0 = 0; cnt1 = 0;
            for (i = 0; i < rq_n; i = i + 1) if (rq_src[(rq_rp + i) % QN]) cnt1 = cnt1 + 1; else cnt0 = cnt0 + 1;
            if (cnt0 > max_r0) max_r0 = cnt0;
            if (cnt1 > max_r1) max_r1 = cnt1;
        end
    end
    final if (n_aw0 + n_aw1 + n_ar0 + n_ar1 > 0) begin
        $display("LEAN-MON arb %m: writes cpu/acc %0d/%0d, reads cpu/acc %0d/%0d | most reads outstanding cpu %0d, acc %0d | read owner switches %0d | A1=%0d A2=%0d A3=%0d A4=%0d A5=%0d A6=%0d",
                 n_aw0, n_aw1, n_ar0, n_ar1, max_r0, max_r1, n_switch, A1, A2, A3, A4, A5, A6);
        if (A1 == 0 && A2 == 0 && A3 == 0 && A4 == 0 && A5 == 0 && A6 == 0) $display("LEAN-MON arb %m: PASS");
        else $display("LEAN-MON arb %m: FAIL");
    end
endmodule

bind axi_arb_wide lean_arb_monitor u_lean_arb (
    .clk(clk_i), .rst(rst_i),
    .in0_awvalid(in0_awvalid_i), .in0_awready(in0_awready_o), .in0_wvalid(in0_wvalid_i), .in0_wready(in0_wready_o), .in0_bvalid(in0_bvalid_o), .in0_bready(in0_bready_i),
    .in0_arvalid(in0_arvalid_i), .in0_arready(in0_arready_o), .in0_rvalid(in0_rvalid_o), .in0_rready(in0_rready_i),
    .in1_awvalid(in1_awvalid_i), .in1_awready(in1_awready_o), .in1_wvalid(in1_wvalid_i), .in1_wready(in1_wready_o), .in1_bvalid(in1_bvalid_o), .in1_bready(in1_bready_i),
    .in1_arvalid(in1_arvalid_i), .in1_arready(in1_arready_o), .in1_rvalid(in1_rvalid_o), .in1_rready(in1_rready_i),
    .out_awvalid(out_awvalid_o), .out_awready(out_awready_i), .out_bvalid(out_bvalid_i), .out_bready(out_bready_o),
    .out_arvalid(out_arvalid_o), .out_arready(out_arready_i), .out_rvalid(out_rvalid_i), .out_rready(out_rready_o), .out_rlast(out_rlast_i));
