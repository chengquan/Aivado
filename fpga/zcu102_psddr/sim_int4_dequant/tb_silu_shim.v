`timescale 1ns/1ps
//=================================================================
// tb_silu_shim —— elem_silu_shim 的单元测试。
//   ① en = 1:65536 个输入全部过一遍(按位型顺序排成 65536 / lane 数 拍),每个 lane 的输出 = 表[输入],输出拍次序与输入相同,
//      每拍的 out_vld 正好在收拍后 PHASES + 3 个周期。先连续送(in_vld 一直为 1,量吞吐:应每 PHASES 个周期收一拍),
//      再每拍前随机空 0..3 个周期送一遍。
//   ② en = 0:组合直通,out = in、out_vld = in_vld、in_rdy = 1。
//   宏:TB_AXI_DW(默认 256;128 / 512 测另两档)、ELEM_GELU / ELEM_GELU_NEW(换表,与 RTL 同一套宏)。
//   跑法(在 fpga/zcu102_psddr 下跑,$readmemh 的相对路径才找得到表):
//     iverilog -g2012 [-DTB_AXI_DW=512] [-DELEM_GELU [-DELEM_GELU_NEW]] -o /tmp/tb_shim \
//       sim_int4_dequant/tb_silu_shim.v ../../src/operator/ops/elem/elem_silu_shim.v && vvp /tmp/tb_shim
//   判据行:ALL PASS。
//=================================================================
module tb_silu_shim;
`ifdef TB_AXI_DW
localparam AXI_DW = `TB_AXI_DW;
`else
localparam AXI_DW = 256;
`endif
localparam LANES  = AXI_DW / 16;    // 一拍的 lane 数
localparam NBEAT  = 65536 / LANES;  // 全部输入排成的拍数
localparam PHASES = LANES / 8;      // 默认 4 份表、每周期 8 个 lane
localparam LAT    = PHASES + 3;     // 收拍 → out_vld 的周期数

reg               clk = 1'b0;
reg               rst_n = 1'b0;
reg               en;
reg               in_vld;
reg  [AXI_DW-1:0] in_pkt;
wire              in_rdy;
wire              out_vld;
wire [AXI_DW-1:0] out_pkt;

always #5 clk = ~clk;

elem_silu_shim #
(
    .AXI_DW (AXI_DW)
)u_dut
(
    .clk     (clk),
    .rst_n   (rst_n),
    .en      (en),
    .in_vld  (in_vld),
    .in_rdy  (in_rdy),
    .in_pkt  (in_pkt),
    .out_vld (out_vld),
    .out_pkt (out_pkt)
);

reg [15:0] ref_lut [0:65535];
`ifdef ELEM_GELU_NEW
initial $readmemh("gelu_new_lut.hex", ref_lut);
`elsif ELEM_GELU
initial $readmemh("gelu_lut.hex", ref_lut);
`else
initial $readmemh("silu_lut.hex", ref_lut);
`endif

// 第 b 拍:lane k 的输入是位型 b·LANES + k
function [AXI_DW-1:0] beat_in(input integer b);
    integer k;
    for (k = 0; k < LANES; k = k + 1)
        beat_in[16 * k +: 16] = b * LANES + k;
endfunction

//=== 输出检查:按次序数输出拍,逐 lane 比表;out_vld 要在收拍后正好 LAT 个周期 ===
integer cyc = 0;
integer nacc, nout, errs, lat_errs;
integer acc_cyc [0:NBEAT-1];  // 每拍被收下的周期
integer k;

always @(posedge clk) begin
    cyc <= cyc + 1;
    if (en & in_vld & in_rdy) begin
        acc_cyc[nacc] = cyc;
        nacc          = nacc + 1;
    end
    if (en & out_vld) begin
        for (k = 0; k < LANES; k = k + 1)
            if (out_pkt[16 * k +: 16] !== ref_lut[nout * LANES + k]) begin
                if (errs < 4)
                    $display("LUT MISMATCH beat %0d lane %0d in=%04h got=%04h exp=%04h",
                             nout, k, nout * LANES + k, out_pkt[16 * k +: 16], ref_lut[nout * LANES + k]);
                errs = errs + 1;
            end
        if (nout >= nacc || cyc - acc_cyc[nout] != LAT)
            lat_errs = lat_errs + 1;
        nout = nout + 1;
    end
end

// 送全部 NBEAT 拍;gap = 1 时每拍前随机空 0..3 个周期。in_rdy 只取决于寄存器,在下降沿看它
task send_all(input integer gap);
    integer b;
    begin
        nacc = 0;
        nout = 0;
        for (b = 0; b < NBEAT; b = b + 1) begin
            if (gap) begin
                in_vld = 1'b0;
                repeat ($urandom % 4) @(negedge clk);
            end
            in_vld = 1'b1;
            in_pkt = beat_in(b);
            while (!in_rdy) @(negedge clk);
            @(negedge clk);
        end
        in_vld = 1'b0;
        repeat (LAT + 2) @(negedge clk);
    end
endtask

integer i, j;
initial begin
    errs     = 0;
    lat_errs = 0;
    en       = 1'b1;
    in_vld   = 1'b0;
    in_pkt   = {AXI_DW{1'b0}};
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ① en = 1,连续送:量吞吐
    send_all(0);
    $display("PHASE-A back-to-back: %0d beats accepted over %0d cycles (expected %0d), outputs %0d, mismatches %0d, latency errors %0d",
             nacc, acc_cyc[NBEAT-1] - acc_cyc[0] + 1, (NBEAT - 1) * PHASES + 1, nout, errs, lat_errs);
    if (acc_cyc[NBEAT-1] - acc_cyc[0] != (NBEAT - 1) * PHASES || nout != NBEAT)
        errs = errs + 1;

    // ① en = 1,随机空周期
    send_all(1);
    $display("PHASE-A random gaps: outputs %0d, mismatches %0d, latency errors %0d", nout, errs, lat_errs);
    if (nout != NBEAT)
        errs = errs + 1;

    // ② en = 0:组合直通
    en = 1'b0;
    for (i = 0; i < 64; i = i + 1) begin
        in_vld = i[0];
        for (j = 0; j < AXI_DW / 32; j = j + 1)
            in_pkt[32 * j +: 32] = $random;
        #1;
        if (out_pkt !== in_pkt || out_vld !== in_vld || in_rdy !== 1'b1) begin
            $display("PASSTHRU MISMATCH %0d", i);
            errs = errs + 1;
        end
        @(negedge clk);
    end
    $display("PHASE-B passthru: errs=%0d", errs);
    if (errs == 0 && lat_errs == 0)
        $display("ALL PASS");
    else
        $display("FAILED");
    $finish;
end

endmodule
