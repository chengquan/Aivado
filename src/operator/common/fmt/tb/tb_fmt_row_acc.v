`timescale 1ns/1ps
//=================================================================
// tb_fmt_row_acc -- 行累加 fmt_row_acc 单独的部件台:块结果 (P, T, 旗标) 和行的 tmax / 输出缩放直接由
//   models/mx/fmt_tb_acc.py 给(稀疏位型、宽的 T 差、落在舍入平局上的缩放),把每行的 FP16 写进 <dir>/out.hex,
//   由 models/mx/mx_tb_mac.py check 与 models/mx/mx_mac_ref.py 的 accumulate / row_output 逐位比对。
//   上级:无(仿真顶层,由 run_fmt_mac.sh 编译)。下级:fmt_row_acc(dut)。
//
// 参数:WT_FMT_SET(-GWT_FMT_SET=…)。plusarg:+dir=<用例目录>。
// 输入文件(每行一拍):ctl.hex {last, first, vld};blk.hex {flg, T, P[44:0]};row.hex {osc, tmax};
//   cfg.hex = {fmt, 拍数, 行数}。
//=================================================================
module tb_fmt_row_acc;
    parameter [15:0] WT_FMT_SET = 16'h3FB0;  // 编进来的权重格式(acc_fmt.vh)
    localparam       MAXB       = 4096;      // 激励最大拍数

    reg clk   = 1'b0;
    reg rst_n = 1'b0;
    always #5 clk = ~clk;

    reg [31:0]  cfg   [0:2];
    reg [2:0]   ctl_m [0:MAXB-1];
    reg [57:0]  blk_m [0:MAXB-1];
    reg [41:0]  row_m [0:MAXB-1];
    reg [1023:0] dir;

    reg                in_vld;
    reg                first;
    reg                last;
    reg signed [44:0]  P;
    reg        [9:0]   T;
    reg        [2:0]   flg;
    reg        [9:0]   tmax;
    reg        [31:0]  osc;
    wire               out_vld;
    wire       [15:0]  out_h;
    wire               ierr;

    fmt_row_acc #(
        .WT_FMT_SET (WT_FMT_SET)
    ) dut (
        .clk        (clk),
        .rst_n      (rst_n),
        .fmt        (cfg[0][3:0]),
        .in_vld     (in_vld),
        .first      (first),
        .last       (last),
        .P          (P),
        .T          (T),
        .flg        (flg),
        .tmax       (tmax),
        .osc        (osc),
        .out_vld    (out_vld),
        .out_h      (out_h),
        .ierr       (ierr)
    );

    integer fo, nout, b;
    initial begin
        if (!$value$plusargs("dir=%s", dir)) begin $display("MACTB ERROR no +dir"); $finish; end
        $readmemh({dir, "/cfg.hex"}, cfg);
        $readmemh({dir, "/ctl.hex"}, ctl_m);
        $readmemh({dir, "/blk.hex"}, blk_m);
        $readmemh({dir, "/row.hex"}, row_m);
        fo = $fopen({dir, "/out.hex"}, "w");
        nout = 0;
        {in_vld, first, last} = 3'b000;
        repeat (3) @(posedge clk);
        rst_n = 1'b1;
        for (b = 0; b < cfg[1]; b = b + 1) begin
            @(negedge clk);
            {last, first, in_vld} = ctl_m[b];
            {flg, T, P}           = blk_m[b];
            {osc, tmax}           = row_m[b];
        end
        @(negedge clk);
        in_vld = 1'b0;
        repeat (30) @(posedge clk);
        $fclose(fo);
        if (nout != cfg[2]) $display("MACTB ERROR rows out %0d expected %0d", nout, cfg[2]);
        if (ierr) $display("MACTB ERROR ierr");
        $display("MACTB done rows=%0d", nout);
        $finish;
    end

    always @(posedge clk)
        if (out_vld) begin
            $fwrite(fo, "%h\n", out_h);
            nout = nout + 1;
        end
endmodule
