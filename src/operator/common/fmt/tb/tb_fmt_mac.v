`timescale 1ns/1ps
//=================================================================
// tb_fmt_mac -- 共享格式库乘加阵列 fmt_mac_array 的单元台:按 models/mx/mx_tb_mac.py 生成的逐拍激励驱动阵列,
//   把每行的 TOUT 个 FP16 结果写进 <dir>/out.hex,由同一个脚本的 check 与 models/mx/mx_mac_ref.py 的期望逐位比对。
//   上级:无(仿真顶层,由 run_fmt_mac.sh 编译)。下级:fmt_mac_array(dut)。
//
// 参数:TOUT(-GTOUT=…)、WT_FMT_SET(-GWT_FMT_SET=…)。plusarg:+dir=<用例目录>。
// 输入文件(每行一拍):ctl.hex {last, first, vld};act.hex {sa, act};wt.hex;sw.hex;tm.hex;osc.hex;
//   cfg.hex = {fmt, 拍数, 行数}。
//=================================================================
module tb_fmt_mac;
    parameter        TOUT       = 2;         // 输出通道列数
    parameter [15:0] WT_FMT_SET = 16'h3FB0;  // 编进来的权重格式(acc_fmt.vh)
    localparam       MAXB       = 4096;      // 激励最大拍数

    reg clk = 1'b0;
    reg rst_n = 1'b0;
    always #5 clk = ~clk;

    reg [31:0]          cfg     [0:2];
    reg [2:0]           ctl_m   [0:MAXB-1];
    reg [263:0]         act_m   [0:MAXB-1];
    reg [TOUT*256-1:0]  wt_m    [0:MAXB-1];
    reg [TOUT*16-1:0]   sw_m    [0:MAXB-1];
    reg [TOUT*10-1:0]   tm_m    [0:MAXB-1];
    reg [TOUT*32-1:0]   osc_m   [0:MAXB-1];
    reg [1023:0]        dir;

    reg                 in_vld, first, last;
    reg [255:0]         act;
    reg [7:0]           sa;
    reg [TOUT*256-1:0]  wt;
    reg [TOUT*16-1:0]   sw;
    reg [TOUT*10-1:0]   tmax;
    reg [TOUT*32-1:0]   osc;
    wire                out_vld;
    wire [TOUT*16-1:0]  out_h;
    wire                ierr;

    fmt_mac_array #(
        .TOUT       (TOUT),
        .WT_FMT_SET (WT_FMT_SET)
    ) dut (
        .clk        (clk),
        .rst_n      (rst_n),
        .fmt        (cfg[0][3:0]),
        .in_vld     (in_vld),
        .first      (first),
        .last       (last),
        .act        (act),
        .sa         (sa),
        .wt         (wt),
        .sw         (sw),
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
        $readmemh({dir, "/act.hex"}, act_m);
        $readmemh({dir, "/wt.hex"},  wt_m);
        $readmemh({dir, "/sw.hex"},  sw_m);
        $readmemh({dir, "/tm.hex"},  tm_m);
        $readmemh({dir, "/osc.hex"}, osc_m);
        fo = $fopen({dir, "/out.hex"}, "w");
        nout = 0;
        {in_vld, first, last} = 3'b000;
        repeat (3) @(posedge clk);
        rst_n = 1'b1;
        for (b = 0; b < cfg[1]; b = b + 1) begin
            @(negedge clk);
            {last, first, in_vld} = ctl_m[b];
            {sa, act} = act_m[b];
            wt = wt_m[b]; sw = sw_m[b]; tmax = tm_m[b]; osc = osc_m[b];
        end
        @(negedge clk);
        in_vld = 1'b0;
        repeat (40) @(posedge clk);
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
