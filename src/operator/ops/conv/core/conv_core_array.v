`include "CONV_defines.vh"
//=================================================================
// conv_core_array —— TOUT 路点积阵列:权重两级寄存、列组之间错一拍、输出对齐。
//   被 conv_core_top 例化(split[b].u_systolic_control),两档共用;点积单元由 PREC 在 conv_core_col_pair 里选。
//   例化:conv_core_col_group(列组 0)、col_pe[n].u_group_col_mac(n ≥ 1)、
//         u_wt_shift_reg : common_misc_vld_shift、u_dat_out_shift_reg : common_misc_dat_shift。
//
//   权重:一拍来一行(TIN 个权重),wt_cnt 说明它属于组内第几个输出通道,存进 wt_reg1[wt_cnt](暂存级)。
//     wt_load_reg2 为 1 时整套拷进 wt_reg2(生效级;按 TN 路一个列组分成 TOUT/TN 组)。
//     wt_load_reg2 = (wt_load_cnt==1) & (wt_load_new | stripe_pix_loop_start),其中
//       wt_load_new = 新一套权重的第一行到来(wt_vld 且 wt_cnt==0),
//       stripe_pix_loop_start = 激活侧一个 tap 的条内扫描的第一个像素到来;
//     wt_load_cnt:wt_load_new 时 +1,stripe_pix_loop_start 时 -1。每个 tap 用一套权重,所以每个 tap 装载一次。
//   激活:dat 寄存一拍进列组 0,每过一个列组再寄存一拍。相应地第 n 个列组的权重晚 n 拍生效(wt_to_mac[n]),
//     输出再补 TOUT/TN-n 拍,使所有列组的结果同一拍出现在 dat_o。
//   延迟:dat 进来到 dat_o 出去固定 1 + MAC 核延迟 + TOUT/TN 拍。没有 vld 输出(上层另用延迟线对齐控制位),没有反压。
//   dat_o:TOUT 个点积,每个 PSUM_DW 位(INT8 档有符号整数,FP 档 FP20)。
//
//   ⚠ 输入 stripe_pix_loop_end 和参数 LOG2_TIN 没有人读。
//   testbench 按层次路径读 wt、wt_vld、wt_cnt、wt_reg1。
//=================================================================
module conv_core_array #
(
    parameter PREC       = "INT8",         // 档,决定点积单元(INT8 MAC 或 FP16×INT4 MAC);conv_core_top 传
    parameter TOUT      = 8,                // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT = $clog2(TOUT),     // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter TIN       = 16,               // 输入通道并行度(conv_top 传)
    parameter LOG2_TIN  = $clog2(TIN),      // log2(TIN),没有人读
    parameter TN        = TOUT / 2,         // 一个列组的路数 = TOUT/2
    parameter DAT_DW    = 8,                // 激活位宽:INT8 档 8,FP 档 16
    parameter WT_DW     = 8,                // 权重位宽:INT8 档 8,FP 档 4
    parameter PSUM_DW   = 16 + $clog2(TIN)  // 一个点积的位宽:INT8 档 16 + log2(TIN),FP 档 20
)
(
    input                     clk,                    // 时钟
    input                     rst_n,                  // 复位,低有效

    // data from BUF
    input                     dat_vld,                // 为 1 时把 dat 锁进列组 0 的输入寄存器
    input  [TIN*DAT_DW-1:0]   dat,                    // TIN 个激活,组内通道 0 在低位;padding 时全 0
    input                     stripe_pix_loop_start,  // 这一拍进 MAC 的是条内第一个像素(已与 BUF2MAC_dat 对齐)
    input                     stripe_pix_loop_end,    // 没有人读

    // wt from BUF
    input                     wt_vld,                 // 为 1 时把 wt 存进 wt_reg1[wt_cnt]
    input  [TIN*WT_DW-1:0]    wt,                     // 一行权重:某个输出通道在某个 tap 上的 TIN 个激活
    input  [LOG2_TOUT-1:0]    wt_cnt,                 // BUF2MAC_wt 这一行是组内第几个输出通道(已与 BUF2MAC_wt 对齐)

    // dat to ACC
    output [TOUT*PSUM_DW-1:0] dat_o                   // TOUT 个有符号部分和,各 PSUM_DW 位,通道 0 在低位
);

//////// start feature /////////////
reg [TIN*DAT_DW-1:0] dat_to_mac;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dat_to_mac <= 'd0;
    else
        if (dat_vld)
            dat_to_mac <= dat;


//////// start wt ///////////////
wire       wt_load_new = wt_vld & (wt_cnt == 0);
reg  [1:0] wt_load_cnt;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wt_load_cnt <= 2'd0;
    else
        case ({wt_load_new, stripe_pix_loop_start})
            2'b01: wt_load_cnt <= wt_load_cnt - 2'd1;
            2'b10: wt_load_cnt <= wt_load_cnt + 2'd1;
        endcase

wire                 wt_load_reg2 = (wt_load_cnt == 2'd1) & (wt_load_new | stripe_pix_loop_start);
reg  [TIN*WT_DW-1:0] wt_reg1[TOUT-1:0];
genvar i;
generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:wt_reg1_b
        always @(posedge clk)
            if (wt_vld & (wt_cnt == i))
                wt_reg1[i] <= wt;
    end
endgenerate


reg [(TIN*WT_DW)*TN-1:0] wt_reg2[TOUT/TN-1:0];
genvar n, m;
generate
    for (n = 0; n < TOUT / TN; n = n + 1)
    begin:wt_reg_a
        for (m = 0; m < TN; m = m + 1)
        begin:wt_reg_b
            always @(posedge clk)
                if (wt_load_reg2)
                    wt_reg2[n][m*(TIN*WT_DW)+:(TIN*WT_DW)] <= wt_reg1[n*TN+m];
        end
    end
endgenerate


reg [(TIN*WT_DW)*TN-1:0] wt_to_mac[TOUT/TN-1:1];
(* MAX_FANOUT = 128 *)wire [TOUT/TN-1:1]wt_to_mac_vld;


generate
    for (n = 1; n < TOUT / TN; n = n + 1)
    begin:shift_reg_vld_b
         common_misc_vld_shift #
        (
            .DATA_WIDTH (1),
            .DEPTH      (n)
        )u_wt_shift_reg
        (
            .clk      (clk),
            .rst_n    (rst_n),
            .data_in  (wt_load_reg2),
            .data_out (wt_to_mac_vld[n])
        );
    end
endgenerate

generate
    for (n = 1; n < TOUT / TN; n = n + 1)
    begin:wt_to_mac_b
        always @(posedge clk)
            if (wt_to_mac_vld[n])
                wt_to_mac[n] <= wt_reg2[n];
    end
endgenerate


//////// start calculation ////////
wire [TIN*DAT_DW-1:0] right_dat_out[TOUT/TN-1:0];
wire [PSUM_DW*TN-1:0] down_dat_out[TOUT/TN-1:0];


conv_core_col_group #(
    .PREC    (PREC),
    .TN      (TN),
    .TIN     (TIN),
    .DAT_DW  (DAT_DW),
    .WT_DW   (WT_DW),
    .PSUM_DW (PSUM_DW)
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
    for (n = 1; n < TOUT / TN; n = n + 1)
    begin:col_pe

        conv_core_col_group #(
            .PREC    (PREC),
            .TN      (TN),
            .TIN     (TIN),
            .DAT_DW  (DAT_DW),
            .WT_DW   (WT_DW),
            .PSUM_DW (PSUM_DW)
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

///start ouptut shift
wire [TOUT*PSUM_DW-1:0] dat_to_cacc;
wire [PSUM_DW*TN-1:0]   dat_out_shift[TOUT/TN-1:0];

generate
    for (n = 0; n < TOUT / TN; n = n + 1)
    begin:shift_reg_b
        common_misc_dat_shift #
        (
            .DATA_WIDTH (PSUM_DW * TN),
            .DEPTH      (TOUT / TN - n)
        )u_dat_out_shift_reg
        (
            .clk      (clk),
            .rst_n    (rst_n),
            .data_in  (down_dat_out[n]),
            .data_out (dat_out_shift[n])
        );
        assign dat_to_cacc[(n*TN+TN)*PSUM_DW-1:(n*TN)*PSUM_DW] = dat_out_shift[n];
    end
endgenerate

assign dat_o = dat_to_cacc;

endmodule
