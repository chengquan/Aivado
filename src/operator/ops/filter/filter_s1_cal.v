`include "ELEM_defines.vh"
//=================================================================
// filter_s1_cal.v —— Filter 阶段 1 的运算:21-tap FP16 点积 → 按权重组累加成一个输出点 → 打包输出,并给出平方。
//
//   谁例化它:filter_s1_top(实例 u_s1_cal)。
//   它例化:  common_fp_fp16fp16_mac_21acc_top u0_21ACC       21 对 FP16 相乘求和,输出 FP20
//            common_misc_vld_shift u_shift_reg          把 dat_in_vld 延 FP16FP16_MAC_21ACC_DELAY(7)拍,当作 MAC 输出的 vld
//            common_fp_appx_fp20addfp20_out_fp20_comb u_add1  组间累加(组合)
//            common_fp_fp20_to_fp16_comb u_trans              输出转 FP16(组合)
//            common_fp_appx_fp20multfp20_out_fp20_comb u_mult1 平方(组合)
//
//   输入:每拍一个权重组 —— rd_wt_in(21 个权重,wt_in_vld)和 rd_dat_in(21 个样本,dat_in_vld)同一拍到达
//         (两个 fsm 同拍发读,两个缓冲都是下一拍出数)。没有反压,没有 start:全靠 vld 驱动。
//   流水:
//     MAC(mac_out_vld = dat_in_vld 晚 7 拍;MAC 自己的 vld_o 没有接,这里假定它的数据延迟与那条 vld 链相同。
//          仿真监视器 formal/cosim/lean_filter_monitor.v 逐拍比过这两个 valid,相同;输出与模型逐位一致)
//     → 累加:每来一组把 mac_out 加到 tp_memory(每个输出点的第一组从 0 加起),数满 wt_group_num 组时
//        把和存进 FP20_acc_out,acc_out_vld 高一拍          (比该点最后一组的 mac_out_vld 晚 1 拍)
//     → 输出 ①:FP20_acc_out 组合转成 FP16;前 TOUT-1 个点依次存进 lane_hold,第 TOUT 个点到达的那一拍
//        cal_dat_out = {这个点, lane_hold},cal_dat_out_vld = 1(与 acc_out_vld 同拍,只持续一拍)
//     → 输出 ②:square_dat_out = FP20_acc_out 的平方,square_out_vld 比 acc_out_vld 晚 1 拍,每个输出点一次
//
// 一片的输出点数不是 TOUT 的整数倍时:最后一个点到了就发出没攒满的那一拍(其余 lane 填 0),和写回 u_s1_wdma按
//   ceil(Dat_Out_Num / TOUT) 拍等数据对上(见第 4 段)。Tout_cnt 每片 start 清零:否则多出来的点留在
//   lane_hold 里和下一片的点拼成一拍,wdma 等不到最后一拍,这一片不结束(对拍:formal/cosim/run_filter.sh 6,
//   reg14 = 100、TOUT = 16)。固件(acc_filter_driver_hs.c)把每片的输出点数向上取到 TOUT 的整数倍。
// ⚠ 宏 CONV1D_Tin42 那一段(两个 21-tap MAC 再相加)与 CONV1D_Tin21 那一段各自声明了 mac_out、u0_21ACC、
//   u_shift_reg、mac_out_vld;两个宏同时定义就是重复声明。默认只定义 CONV1D_Tin21(见 ELEM_defines.vh)。
//
//   目录:
//     1. MAC(CONV1D_Tin42 分支 / CONV1D_Tin21 分支)
//     2. 组间累加
//     3. 平方输出
//     4. 打包成 TOUT 个 lane 输出
//=================================================================

module filter_s1_cal
#(
    parameter TOUT                     = 16,                      // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    parameter LOG2_TOUT                = $clog2(TOUT),               // log2(TOUT);除以 TOUT 都写成右移它
    parameter CONV1D_Tin               = `CONV1D_Tin,                // 一次点积的 tap 数(21)
    parameter FP16FP16_MAC_21ACC_DELAY = `FP16FP16_MAC_21ACC_DELAY,  // MAC 延迟(7 拍):dat_in_vld 延这么多拍当 mac_out_vld
    parameter MAX_DAT_DW               = `MAX_DAT_DW,                // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_FP_DW                = `MAX_FP_DW,                 // Filter 内部 FP20 的位宽(20)
    parameter log2_CONV1D_MAX_WT_NUM   = `log2_CONV1D_MAX_WT_NUM     // 8;wt_group_num 和 acc_cnt 的位宽
)
(
    input                                   clk,              // 时钟
    input                                   rst_n,            // 复位,低有效
    input      [log2_CONV1D_MAX_WT_NUM-1:0] wt_group_num,     // 一个输出点累加几组
    input                                   start,            // 每片一个脉冲(同 filter_s1_top 的 start):点数和打包计数清零
    input      [32-1:0]                     Dat_Out_Num,      // 本片输出点数(CSR out_len):最后一个点到了就发出没攒满的那一拍

    input                                   wt_in_vld,        // 权重有效;只接 MAC 的 vld_i,本模块的节拍由 dat_in_vld 定
    input      [CONV1D_Tin*MAX_DAT_DW-1:0]  rd_wt_in,         // 一组 21 个 FP16 权重,tap k 在 [16k+:16]
    input                                   dat_in_vld,       // 一拍一组;延 FP16FP16_MAC_21ACC_DELAY 拍成 mac_out_vld
    input      [CONV1D_Tin*MAX_DAT_DW-1:0]  rd_dat_in,        // 一组 21 个 FP16 样本,与 rd_wt_in 同拍、逐 tap 对应

    output reg [MAX_FP_DW-1:0]              square_dat_out,   // FP20_acc_out 的平方(FP20),寄存输出
    output reg                              square_out_vld,   // 每个输出点一拍,比 acc_out_vld 晚 1 拍

    output                                  cal_dat_out_vld,  // 第 TOUT 个点算出那拍为 1(与 acc_out_vld 同拍),单拍
    output reg [MAX_DAT_DW*TOUT-1:0]        cal_dat_out       // TOUT 个点的 FP16,先算出的在低位;组合,vld 那拍有效
);

//=== 1. MAC ====================================================================
/////////////////////////////// vec42 MAC ///////////////////////////////////
// 42 个 tap 拆成两个 21-tap MAC,结果再过一级带寄存器的加法器(所以 vld 多延一拍:DEPTH = DELAY + 1)。
`ifdef CONV1D_Tin42
    wire [CONV1D_Tin/2*MAX_DAT_DW-1:0] rd_wt_in0, rd_wt_in1;
    wire [CONV1D_Tin/2*MAX_DAT_DW-1:0] rd_dat_in0, rd_dat_in1;
    assign rd_wt_in0 = rd_wt_in  [(CONV1D_Tin/2*MAX_DAT_DW)*1-1:(CONV1D_Tin/2*MAX_DAT_DW)*0];
    assign rd_wt_in1 = rd_wt_in  [(CONV1D_Tin/2*MAX_DAT_DW)*2-1:(CONV1D_Tin/2*MAX_DAT_DW)*1];

    assign rd_dat_in0 = rd_dat_in [(CONV1D_Tin/2*MAX_DAT_DW)*1-1:(CONV1D_Tin/2*MAX_DAT_DW)*0];
    assign rd_dat_in1 = rd_dat_in [(CONV1D_Tin/2*MAX_DAT_DW)*2-1:(CONV1D_Tin/2*MAX_DAT_DW)*1];

    wire [MAX_FP_DW-1:0] mac_dat_out0, mac_dat_out1, mac_out;
    common_fp_fp16fp16_mac_21acc_top u0_21ACC
    (
        .clk         (clk),
        .rst_n       (rst_n),

        .a_i         (rd_wt_in0),
        .b_i         (rd_dat_in0),
        .vld_i       (wt_in_vld),
        .vld_o       (),
        .out_o       (mac_dat_out0),

        .overflow_o  (),
        .underflow_o ()
    );

    common_fp_fp16fp16_mac_21acc_top u1_21ACC
    (
        .clk         (clk),
        .rst_n       (rst_n),

        .a_i         (rd_wt_in1),
        .b_i         (rd_dat_in1),
        .vld_i       (wt_in_vld),
        .vld_o       (),
        .out_o       (mac_dat_out1),

        .overflow_o  (),
        .underflow_o ()
    );
`ifdef FP16FP16_MAC_21ACC_Out_Width_FP16
    common_fp_appx_fp16addfp16_out_fp16 u_add0
    (
        .clk (clk),
        .A   (mac_dat_out0),
        .B   (mac_dat_out1),
        .out (mac_out)
    );
`endif

`ifdef FP16FP16_MAC_21ACC_Out_Width_FP20
    common_fp_appx_fp20addfp20_out_fp20 u_add0
    (
        .clk (clk),
        .A   (mac_dat_out0),
        .B   (mac_dat_out1),
        .out (mac_out)
    );
`endif

    wire mac_out_vld;
    common_misc_vld_shift #
    (
        .DATA_WIDTH (1),
        .DEPTH      (FP16FP16_MAC_21ACC_DELAY + 1)
    )u_shift_reg
    (
        .clk      (clk),
        .rst_n    (rst_n),
        .data_in  (dat_in_vld),
        .data_out (mac_out_vld)
    );
`endif

/////////////////////////////// vec21 MAC ///////////////////////////////////
`ifdef CONV1D_Tin21
    wire [MAX_FP_DW-1:0] mac_out;
    common_fp_fp16fp16_mac_21acc_top u0_21ACC
    (
        .clk         (clk),
        .rst_n       (rst_n),

        .a_i         (rd_wt_in),
        .b_i         (rd_dat_in),
        .vld_i       (wt_in_vld),
        .vld_o       (),
        .out_o       (mac_out),

        .overflow_o  (),
        .underflow_o ()
    );

    wire mac_out_vld;
    common_misc_vld_shift #
    (
        .DATA_WIDTH (1),
        .DEPTH      (FP16FP16_MAC_21ACC_DELAY)
    )u_shift_reg
    (
        .clk      (clk),
        .rst_n    (rst_n),
        .data_in  (dat_in_vld),
        .data_out (mac_out_vld)
    );
`endif

//=== 2. 组间累加 ===============================================================
// acc_cnt = 当前输出点已经累加了几组;load_new_data = 1 表示下一组是新输出点的第一组(从 0 加起)。
reg  [log2_CONV1D_MAX_WT_NUM-1:0] acc_cnt;
wire                              acc_cnt_will_update_now = mac_out_vld;
wire                              acc_cnt_is_max_now = (acc_cnt == wt_group_num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        acc_cnt <= 0;
    else
        if (acc_cnt_will_update_now)
        begin
            if (acc_cnt_is_max_now)
                acc_cnt <= 0;
            else
                acc_cnt <= acc_cnt + 1;
        end

reg load_new_data;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        load_new_data <= 1'b1;
    else
        if (acc_cnt_is_max_now & mac_out_vld)
            load_new_data <= 1'b1;
        else
            if (mac_out_vld)
                load_new_data <= 1'b0;


reg  [MAX_FP_DW-1:0] tp_memory;
reg  [MAX_FP_DW-1:0] adder_in_0;
reg  [MAX_FP_DW-1:0] adder_in_1;
wire [MAX_FP_DW-1:0] adder_out;
always @(*)
    adder_in_1 = mac_out;

always @(*)
    adder_in_0 = load_new_data ? 0 : tp_memory;

always @(posedge clk)
    if (mac_out_vld)
        tp_memory <= adder_out;

common_fp_appx_fp20addfp20_out_fp20_comb u_add1
(
    .A   (adder_in_0),
    .B   (adder_in_1),
    .out (adder_out)
);

reg                   acc_out_vld;
reg  [MAX_FP_DW-1:0]  FP20_acc_out;
wire [MAX_DAT_DW-1:0] FP16_acc_out;
common_fp_fp20_to_fp16_comb u_trans
(
    .FP20_i (FP20_acc_out),
    .FP16_o (FP16_acc_out)
);

always @(posedge clk)
    if (acc_cnt_is_max_now & mac_out_vld)
        FP20_acc_out <= adder_out;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        acc_out_vld <= 1'b0;
    else
        acc_out_vld <= acc_cnt_is_max_now & mac_out_vld;

//=== 3. 平方输出 ===============================================================

wire [MAX_FP_DW-1:0] square_dat_comb;
common_fp_appx_fp20multfp20_out_fp20_comb u_mult1
(
    .A   (FP20_acc_out),
    .B   (FP20_acc_out),
    .out (square_dat_comb)
);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        square_out_vld <= 1'b0;
    else
        square_out_vld <= acc_out_vld;

always @(posedge clk)
    if (acc_out_vld)
        square_dat_out <= square_dat_comb;

//=== 4. 打包成 TOUT 个 lane 输出 ===============================================
// 一片的最后一个点到了就把这一拍发出去(没攒满的 lane 填 0),计数清零 —— 和写回 u_s1_wdma 按
//   ceil(Dat_Out_Num / TOUT) 拍等数据对上。只在攒满 TOUT 个点时才发的话,一片的输出点数不是 TOUT 的整数倍时
//   最后半拍不发、wdma 一直等(这一片不结束,后面的 op 全超时)。Tout 32 下 S2 要的 10000 个点切不成 32 的整数倍,
//   末片一定是半拍(Filter 换档对拍覆盖)。start(每片一个脉冲)同时把计数清零,上一片剩下的点不会拼进下一片。
reg  [LOG2_TOUT-1:0] Tout_cnt;
reg  [31:0]          pt_cnt;                                        // 这一片已经出了几个点
wire                 pt_last = (pt_cnt == Dat_Out_Num - 32'd1);     // 这一片的最后一个点
wire                 Tout_cnt_will_update_now = acc_out_vld;
wire                 Tout_cnt_is_max_now = (Tout_cnt == TOUT - 1);
wire                 beat_out_now = Tout_cnt_is_max_now | pt_last;  // 攒满一拍,或者这一片到头了
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pt_cnt <= 32'd0;
    else
        if (start)
            pt_cnt <= 32'd0;
        else
            if (acc_out_vld)
                pt_cnt <= pt_cnt + 32'd1;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        Tout_cnt <= 0;
    else
        if (start)
            Tout_cnt <= 0;
        else
            if (Tout_cnt_will_update_now)
            begin
                if (beat_out_now)
                    Tout_cnt <= 0;
                else
                    Tout_cnt <= Tout_cnt + 1;
            end


reg [MAX_DAT_DW*(TOUT-1)-1:0] lane_hold;
genvar i;
generate
    for (i = 0; i < TOUT - 1; i = i + 1)
    begin:out_dat
        always @(posedge clk)
            if (acc_out_vld & (i == Tout_cnt))
                lane_hold[MAX_DAT_DW*i+:MAX_DAT_DW] <= FP16_acc_out;
        // 第 i 路:还在攒的(i < Tout_cnt)取 lane_hold;这一拍的点(i == Tout_cnt,只在没攒满就发的那一拍出现)取当前点;其余填 0
        always @(*)
            cal_dat_out[MAX_DAT_DW*i+:MAX_DAT_DW] = (i < Tout_cnt)  ? lane_hold[MAX_DAT_DW*i+:MAX_DAT_DW] :
                                                    (i == Tout_cnt) ? FP16_acc_out : {MAX_DAT_DW{1'b0}};
    end
endgenerate

// 最高一路:攒满时是当前点;没攒满就发的那一拍是填充的 0
always @(*) cal_dat_out[MAX_DAT_DW*(TOUT-1)+:MAX_DAT_DW] = Tout_cnt_is_max_now ? FP16_acc_out : {MAX_DAT_DW{1'b0}};
assign cal_dat_out_vld = Tout_cnt_will_update_now & beat_out_now;


endmodule
