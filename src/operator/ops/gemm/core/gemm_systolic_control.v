`include "MATRIX_defines.vh"

//=================================================================
// gemm_systolic_control —— 脉动阵列本体:暂存一个权重 tile(TOUT 行 × TOUT 个),与逐拍到来的激活行做 TOUT 路点积。
//   上级:gemm_systolic_top。
//   下级:gemm_group_col_mac ×(TOUT/S_TN)(第 0 组在模块层,其余在 generate 块 col_pe 里)、
//         common_misc_vld_shift u_wt_shift_reg(第 n 组的权重晚 n 拍换入)、common_misc_dat_shift u_dat_out_shift_reg(输出对齐)。
//   主要参数:TOUT(阵列边长)、S_TN(一组的输出通道数,TOUT/S_TN 组)。
//   对应 conv 的 ops/conv/core/conv_core_array.v;功能上只多了权重暂存时按模式转置这一处(conv 那边是 wt_reg1[i]<=wt)。
//
//   权重两级暂存:
//     wt_reg1  正在从 BUF 收的块:第 wt_row 行到来时写入。TRP 与 F2W 各有一份寄存器,写入条件和数据相同,
//              只是下标顺序相反 ——
//                TRP:wt_reg1[r][c] = BUF 第 r 行的第 c 个(BUF 一行 = 一个输出通道);
//                F2W:wt_reg1[r][c] = BUF 第 c 行的第 r 个(BUF 一行 = 一个输入通道,这里做转置)。
//              两份都会被写,按 abt_mode 选一份;选出来的 wt_reg1 一行 = 一个输出通道对 TOUT 个输入通道的权重。
//     wt_reg2  阵列正在用的 tile。wt_load_reg2 那一拍把 wt_reg1 整体搬过来。
//     wt_load_cnt(2 位)= 已开始到达、但还没有被数据启用的 tile 数:tile 第 0 行到来 +1,
//              pass_first(一遍的第一行激活到来)−1;计数为 1 且两者之一发生时搬运。
//   阵列:TOUT 个输出通道分成 TOUT/S_TN 组。激活行先寄存一拍(dat_to_mac),再逐组右移(每组一拍);
//     第 n 组的权重相应晚 n 拍换入(wt_to_mac),第 n 组的输出再补 TOUT/S_TN−n 拍,各组在同一拍对齐成 dat_o。
//   输出 dat_o:TOUT 个 FP20 点积(各 MAX_FP_DW 位),没有 vld —— vld 由上层按 S_MAC_LATENCY 的固定延迟给出。没有反压。
//   wt_load_cnt 与 gemm_buf_pace 的 wt_blk_ahead 是同一件事的两端(BUF 侧按读握手数,这里按到达数);
//     两边配合的正确性(每一遍乘的正是它那一块)见 formal/AivadoFormal/WtSwitch.lean 的 pairing_correct,cosim 监视器 B4 逐拍核对。
//
//   文件结构:1. 激活寄存  2. 权重暂存与转置  3. 阵列  4. 输出对齐
//=================================================================
module gemm_systolic_control
#(
    parameter TOUT        = 16,         // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT   = $clog2(TOUT),  // log2(TOUT),随 TOUT 算出
    parameter S_TIN       = TOUT,          // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter S_TN        = (TOUT / 2),    // 一个 gemm_group_col_mac 的输出通道数 = TOUT/2,阵列恒 2 组
    parameter MAX_DAT_DW  = `MAX_DAT_DW,   // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_FP_DW   = `MAX_FP_DW,    // 阵列点积与累加用的浮点位宽(FP20 = 20)
    parameter s_MAX_WT_DW = `s_MAX_WT_DW,  // 一个权重元素的位宽(FP16 = 16)
    parameter GEMM_WT_RD_DW = 0          // 两行(2 × Tout × 16 位):宽装载时一拍写 wt_reg1 的两行(wt_row、wt_row+1)
)
(
    input                          clk,         // 时钟
    input                          rst_n,       // 复位,低有效

    input                          abt_mode,    // 1 = TRP 模式(= abt_working)
    input                          aw_mode,    // 1 = F2W 模式(= aw_working)

    // data from BUF
    input                          dat_vld,     // 为 1 时把 dat 锁进第 0 组的输入寄存器
    input  [S_TIN*MAX_DAT_DW-1:0]  dat,         // 一个 token 的一个输入通道组:TOUT 个 FP16
    input                          pass_first,  // 这一拍进阵列的是一遍的第一行(已与 BUF2MAC_dat 对齐)

    // wt from BUF
    input                          wt_vld,      // 为 1 时把 wt 存进 wt_reg1 的第 wt_row 行(TRP 原样、F2W 转置)
    input  [S_TIN*s_MAX_WT_DW-1:0] wt,          // WT BUF 的一行:TOUT 个 FP16
    input  [LOG2_TOUT-1:0]         wt_row,      // BUF2MAC_wt 这一行是块内第几行(已与 BUF2MAC_wt 对齐)
    input  [S_TIN*s_MAX_WT_DW-1:0] wt2,         // 宽装载时同拍的下一行
    input                          wt_wide,     // 1 = 宽装载:wt2 写进第 wt_row+1 行(wt_row 是偶数)

    // dat to ACC
    output [TOUT*MAX_FP_DW-1:0]    dat_o        // TOUT 个 FP20 点积,各 MAX_FP_DW 位,输出通道 0 在低位;没有 vld
);

//=== 1. 激活寄存 ============================================================
reg [S_TIN*MAX_DAT_DW-1:0] dat_to_mac;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dat_to_mac <= 'd0;
    else
        if (dat_vld)
            dat_to_mac <= dat;


//=== 2. 权重暂存与转置:wt_reg1 → wt_reg2 → wt_to_mac ======================
wire       wt_load_new = wt_vld & (wt_row == 0);
reg  [1:0] wt_load_cnt;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wt_load_cnt <= 2'd0;
    else
        case ({wt_load_new, pass_first})
            2'b01: wt_load_cnt <= wt_load_cnt - 2'd1;
            2'b10: wt_load_cnt <= wt_load_cnt + 2'd1;
        endcase

wire wt_load_reg2 = (wt_load_cnt == 2'd1) & (wt_load_new | pass_first);

reg [s_MAX_WT_DW-1:0]            TRP_wt_reg1[TOUT-1:0][S_TIN-1:0];
reg [s_MAX_WT_DW-1:0]            F2W_wt_reg1[S_TIN-1:0][TOUT-1:0];
reg [TOUT*S_TIN*s_MAX_WT_DW-1:0] TRP_tp_wt_reg1;
reg [TOUT*S_TIN*s_MAX_WT_DW-1:0] F2W_tp_wt_reg1;
localparam WIDE_EN = (GEMM_WT_RD_DW == 2 * `s_MAX_WT_DW * TOUT);
reg [S_TIN*s_MAX_WT_DW-1:0]      wt_reg1[TOUT-1:0];
genvar i, j;
generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:wt_reg1_b
        for (j = 0; j < S_TIN; j = j + 1)
        begin:wt_reg1_c
            always @(posedge clk)
                if (wt_vld & (wt_row == i))
                begin
                    TRP_wt_reg1[i][j] <= wt[j*s_MAX_WT_DW+:s_MAX_WT_DW];
                end
                else if (WIDE_EN & wt_wide & wt_vld & ((wt_row | 1'b1) == i))  // 宽装载:奇行同拍从 wt2 来
                begin
                    TRP_wt_reg1[i][j] <= wt2[j*s_MAX_WT_DW+:s_MAX_WT_DW];
                end

            always @(posedge clk)
                if (wt_vld & (wt_row == i))
                begin
                    F2W_wt_reg1[j][i] <= wt[j*s_MAX_WT_DW+:s_MAX_WT_DW];
                end
                else if (WIDE_EN & wt_wide & wt_vld & ((wt_row | 1'b1) == i))
                begin
                    F2W_wt_reg1[j][i] <= wt2[j*s_MAX_WT_DW+:s_MAX_WT_DW];
                end

            always @(*)
                if (abt_mode)
                    TRP_tp_wt_reg1[i*(S_TIN*s_MAX_WT_DW)+j*s_MAX_WT_DW+s_MAX_WT_DW-1 : i*(S_TIN*s_MAX_WT_DW)+j*s_MAX_WT_DW] = TRP_wt_reg1[i][j];
                else
                    TRP_tp_wt_reg1[i*(S_TIN*s_MAX_WT_DW)+j*s_MAX_WT_DW+s_MAX_WT_DW-1 : i*(S_TIN*s_MAX_WT_DW)+j*s_MAX_WT_DW] = 0;

            always @(*)
                if (aw_mode)
                    F2W_tp_wt_reg1[j*(S_TIN*s_MAX_WT_DW)+i*s_MAX_WT_DW+s_MAX_WT_DW-1 : j*(S_TIN*s_MAX_WT_DW)+i*s_MAX_WT_DW] = F2W_wt_reg1[j][i];
                else
                    F2W_tp_wt_reg1[j*(S_TIN*s_MAX_WT_DW)+i*s_MAX_WT_DW+s_MAX_WT_DW-1 : j*(S_TIN*s_MAX_WT_DW)+i*s_MAX_WT_DW] = 0;

        end

        always @(*)
            if (abt_mode)
                wt_reg1[i] = TRP_tp_wt_reg1[i*(S_TIN*s_MAX_WT_DW)+:(S_TIN*s_MAX_WT_DW)];
            else
                wt_reg1[i] = F2W_tp_wt_reg1[i*(S_TIN*s_MAX_WT_DW)+:(S_TIN*s_MAX_WT_DW)];
    end
endgenerate

reg [(S_TIN*s_MAX_WT_DW)*S_TN-1:0] wt_reg2[TOUT/S_TN-1:0];
genvar n, m;
generate
    for (n = 0; n < TOUT / S_TN; n = n + 1)
    begin:wt_reg_a
        for (m = 0; m < S_TN; m = m + 1)
        begin:wt_reg_b

            always @(posedge clk)
                if (wt_load_reg2)
                    wt_reg2[n][m*(S_TIN*s_MAX_WT_DW)+:(S_TIN*s_MAX_WT_DW)] <= wt_reg1[n*S_TN+m];

        end
    end
endgenerate




reg  [(S_TIN*s_MAX_WT_DW)*S_TN-1:0] wt_to_mac[TOUT/S_TN-1:1];
wire [TOUT/S_TN-1:1]                wt_to_mac_vld;


generate
    for (n = 1; n < TOUT / S_TN; n = n + 1)
    begin:shift_reg_vld_b
         common_misc_vld_shift #
        (
            .DATA_WIDTH (1),
            .DEPTH      (n)
        ) u_wt_shift_reg
        (
            .clk      (clk),
            .rst_n    (rst_n),
            .data_in  (wt_load_reg2),
            .data_out (wt_to_mac_vld[n])
        );
    end
endgenerate

generate
    for (n = 1; n < TOUT / S_TN; n = n + 1)
    begin:wt_to_mac_b
        always @(posedge clk)
            if (wt_to_mac_vld[n])
                wt_to_mac[n] <= wt_reg2[n];
    end
endgenerate


//=== 3. 阵列:TOUT/S_TN 个 gemm_group_col_mac ===================================
wire [S_TIN*MAX_DAT_DW-1:0] right_dat_out[TOUT/S_TN-1:0];
wire [MAX_FP_DW*S_TN-1:0]   down_dat_out[TOUT/S_TN-1:0];


gemm_group_col_mac #(
    .TOUT        (TOUT),
    .MAX_DAT_DW  (MAX_DAT_DW),
    .MAX_FP_DW   (MAX_FP_DW),
    .s_MAX_WT_DW (s_MAX_WT_DW)
) u_group_col_mac
(
    .clk           (clk),
    .rst_n         (rst_n),

    .wt            (wt_reg2[0]),
    .left_dat_in   (dat_to_mac),
    .right_dat_out (right_dat_out[0]),

    .down_dat_out  (down_dat_out[0])
);

generate
    for (n = 1; n < TOUT / S_TN; n = n + 1)
    begin:col_pe

        gemm_group_col_mac #(
            .TOUT        (TOUT),
            .MAX_DAT_DW  (MAX_DAT_DW),
            .MAX_FP_DW   (MAX_FP_DW),
            .s_MAX_WT_DW (s_MAX_WT_DW)
        ) u_group_col_mac

        (
            .clk           (clk),
            .rst_n         (rst_n),

            .wt            (wt_to_mac[n]),
            .left_dat_in   (right_dat_out[n-1]),
            .right_dat_out (right_dat_out[n]),

            .down_dat_out  (down_dat_out[n])
        );
    end

endgenerate

//=== 4. 输出对齐 ============================================================
wire [TOUT*MAX_FP_DW-1:0] dat_to_cacc;
wire [MAX_FP_DW*S_TN-1:0] dat_out_shift[TOUT/S_TN-1:0];

generate
    for (n = 0; n < TOUT / S_TN; n = n + 1)
    begin:shift_reg_b
        common_misc_dat_shift #
        (
            .DATA_WIDTH (MAX_FP_DW * S_TN),
            .DEPTH      (TOUT / S_TN - n)
        ) u_dat_out_shift_reg
        (
            .clk      (clk),
            .rst_n    (rst_n),
            .data_in  (down_dat_out[n]),
            .data_out (dat_out_shift[n])
        );
        assign dat_to_cacc[(n*S_TN+S_TN)*MAX_FP_DW-1:(n*S_TN)*MAX_FP_DW] = dat_out_shift[n];
    end
endgenerate

assign dat_o = dat_to_cacc;

endmodule
