`include "CONV_defines.vh"
//=================================================================
// conv_post_bn_calc —— 逐通道 y = x*w + b(可选 ReLU)。被 conv_post_bn 例化(每个 Tb 一份)。
//   例化:common_fp_appx_fp16multfp16_out_fp16_comb、common_fp_appx_fp16addfp16_out_fp16_comb(各 TOUT 个)、
//         u_vld : common_misc_vld_shift、输出 FIFO : common_misc_hs_fifo(深 8)。
//
//   BN_parameters:每通道 {w[MAX_BN_DW], b[MAX_BN_DW]}。同一组参数用于 effect_pixel_out 个像素,
//     数完才给 BN_parameters_rdy 取下一组。
//   dat_in(vld/rdy)→ 乘(组合)→ 寄存 → 加(组合)+ ReLU → 寄存 → 输出 FIFO → dat_out(vld/rdy)。
//     从 dat_in 握手到写进 FIFO 是 2 拍,这 2 拍没有反压,靠信用:credit_cnt 初值 8,每收一拍减 1,
//     FIFO 每出一拍加 1,为 0 时 dat_in_rdy=0。信用上限 8 和 FIFO 深度 8 是两处各写一遍的常数,必须相等。
//   BN_mode=0 时 dat_in_rdy 恒 0(上层这时走旁路)。
//
//   乘加是 FP16 的近似运算:FP 档用它;INT8 档的槽里装的是 INT8,所以 INT8 档不启动 BN。
//=================================================================
module conv_post_bn_calc #
(
    parameter PREC      = "INT8",      // 档:决定一组参数管哪些像素(见 pixel_cnt 那一段)
    parameter TOUT      = 8,            // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter MAX_BN_DW = `MAX_BN_DW,   // 输出每通道一个槽的位宽(16),INT8 档 INT8 符号扩展在低 8 位、FP 档一个 FP16
    parameter log2_H    = `log2_H,      // 高度 / 行号的位宽
    parameter log2_W    = `log2_W,      // 宽度 / 列号的位宽
    parameter log2_CH   = `log2_CH,     // 通道数 / 通道组号的位宽
    parameter LOG2_TOUT = $clog2(TOUT)  // log2(TOUT)
)
(
    input                          clk,                // 时钟
    input                          rst_n,              // 复位,低有效
    input                          BN_mode,            // 1 = 走 BN 级;0 时 dat_in_rdy 恒 0
    input                          BN_relu,            // 1 = BN 之后负数截 0(CSR reg28 bit1)
    input  [log2_W+log2_H-1:0]     effect_pixel_out,   // 输出像素总数(CSR effect_pixel)
    input  [log2_CH-LOG2_TOUT-1:0] CHout_div_Tout,     // 输出通道组数(FP 档用:一条像素条里有几组)

    input  [MAX_BN_DW*TOUT*2-1:0]  BN_parameters,      // 一组参数:每通道 {w, b}(FP16),通道 0 在低位
    input                          BN_parameters_vld,  // 有一组参数可用
    output                         BN_parameters_rdy,  // 这组参数用完的那一拍,一拍(用满多少像素见 pixel_cnt 那一段)

    input  [MAX_BN_DW*TOUT-1:0]    dat_in,             // TOUT 个 MAX_BN_DW 位的槽,通道 0 在低位
    input                          dat_in_vld,         // dat_in 有效
    output                         dat_in_rdy,         // = BN_mode & 参数有效 & 信用不为 0

    output [MAX_BN_DW*TOUT-1:0]    dat_out,            // TOUT 个 MAX_BN_DW 位的槽,通道 0 在低位,经输出 FIFO
    output                         dat_out_vld,        // 输出 FIFO 非空
    input                          dat_out_rdy         // 下游可收,从输出 FIFO 取走一拍
);
reg  [5:0] credit_cnt;
wire       credit_vld = dat_out_vld & dat_out_rdy;
wire       FSM_go = |credit_cnt;  // credit_cnt!=0

wire credit_cnt_decrease = dat_in_vld & dat_in_rdy;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        credit_cnt <= 8;
    else
        case ({credit_cnt_decrease, credit_vld})
        2'b01: begin if (credit_cnt != 8) credit_cnt <= credit_cnt + 1; end
        2'b10: credit_cnt <= credit_cnt - 1;
        endcase

// 一组参数用到哪一拍为止,两档不同:
//   INT8 档:用满 effect_pixel_out 个像素(INT8 档不启动 BN,这一支对应「输出通道组在外」的次序,不会被用到)。
//   FP 档:像素条(≤ TOUT 个像素)在外、输出通道组在里 —— 一组参数只管这一条的 N 个像素(N = min(TOUT, 剩余像素)),
//     一条的 CHout_div_Tout 组都用完再进下一条;参数由读命令 u_bn_rdma 每条重读一遍,FIFO 里的次序与此相同。
wire [log2_H+log2_W-1:0] pixel_cnt;
wire                     pixel_cnt_will_update_now;
wire                     pixel_cnt_is_max_now;
generate
if (PREC == "INT8") begin : g_pix_layer
    reg [log2_H+log2_W-1:0] pixel_cnt_q;
    assign pixel_cnt_will_update_now = dat_in_vld & dat_in_rdy & FSM_go;
    assign pixel_cnt_is_max_now = (pixel_cnt == effect_pixel_out - 1);
    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            pixel_cnt_q <= 'd0;
        else
            if (pixel_cnt_will_update_now)
            begin
                if (pixel_cnt_is_max_now)
                    pixel_cnt_q <= 'd0;
                else
                    pixel_cnt_q <= pixel_cnt_q + 'd1;
            end
    assign pixel_cnt = pixel_cnt_q;
end else begin : g_pix_stripe
    reg  [log2_H+log2_W-1:0] pixel_cnt_q;                                  // 条内第几个像素
    reg  [log2_CH-1:0]       grp;                                          // 本条的第几个输出通道组
    reg  [log2_H+log2_W-1:0] stripe_base;                                  // 本条第一个像素的全局像素号
    wire [log2_H+log2_W:0]   remain = effect_pixel_out - stripe_base;
    wire [log2_H+log2_W:0]   stripe_n = (remain >= TOUT) ? TOUT : remain;  // 本条像素数
    wire                     grp_last = (grp == CHout_div_Tout - 1);
    assign pixel_cnt_will_update_now = dat_in_vld & dat_in_rdy & FSM_go;
    assign pixel_cnt_is_max_now = (pixel_cnt_q == stripe_n - 1);
    always @(posedge clk or negedge rst_n)
        if (~rst_n)
        begin
            pixel_cnt_q <= 'd0;
            grp         <= 'd0;
            stripe_base <= 'd0;
        end
        else
            if (pixel_cnt_will_update_now)
            begin
                if (pixel_cnt_is_max_now)
                begin
                    pixel_cnt_q <= 'd0;
                    grp         <= grp_last ? 'd0 : grp + 'd1;
                    if (grp_last)
                        stripe_base <= (stripe_base + TOUT >= effect_pixel_out) ? 'd0 : stripe_base + TOUT;
                end
                else
                    pixel_cnt_q <= pixel_cnt_q + 'd1;
            end
    assign pixel_cnt = pixel_cnt_q;
end
endgenerate

assign BN_parameters_rdy = pixel_cnt_will_update_now & pixel_cnt_is_max_now;
assign dat_in_rdy = BN_mode & BN_parameters_vld & FSM_go;


reg [MAX_BN_DW-1:0]   feature[TOUT-1:0];
reg [MAX_BN_DW*2-1:0] BN_wt_and_bias[TOUT-1:0];
reg [MAX_BN_DW-1:0]   BN_wt[TOUT-1:0];
reg [MAX_BN_DW-1:0]   BN_bias[TOUT-1:0];

wire [MAX_BN_DW-1:0] tp_feature_mul_BNwt[TOUT-1:0];
reg  [MAX_BN_DW-1:0] feature_mul_BNwt[TOUT-1:0];

wire [MAX_BN_DW-1:0]      BN_out[TOUT-1:0];
reg  [MAX_BN_DW*TOUT-1:0] final_BN_out;

genvar i;
generate
    for (i = 0; i < TOUT; i = i + 1)
    begin:cal
        always @(*)      // ⚠ 组合块里用的是非阻塞赋值
        begin
            feature[i]        <= dat_in_vld & dat_in_rdy ? dat_in[MAX_BN_DW*i+:MAX_BN_DW] : 0;
            BN_wt_and_bias[i] <= BN_parameters[MAX_BN_DW*2*i+:MAX_BN_DW*2];
            BN_wt[i]          <= BN_wt_and_bias[i][MAX_BN_DW*2-1:MAX_BN_DW*1];
        end

        common_fp_appx_fp16multfp16_out_fp16_comb u_mul
        (
            .A   (feature[i]),
            .B   (BN_wt[i]),
            .out (tp_feature_mul_BNwt[i])
        );

        always @(posedge clk)
        begin
            BN_bias[i] <= BN_wt_and_bias[i][MAX_BN_DW-1:MAX_BN_DW*0];
            feature_mul_BNwt[i] <= tp_feature_mul_BNwt[i];
        end

        common_fp_appx_fp16addfp16_out_fp16_comb u_add
        (
            .A   (feature_mul_BNwt[i]),
            .B   (BN_bias[i]),
            .out (BN_out[i])
        );

        always @(posedge clk)
        begin
            final_BN_out[MAX_BN_DW*i+:MAX_BN_DW] <= (BN_relu & (BN_out[i][MAX_BN_DW-1])) ? 0 : $signed(BN_out[i]);
        end

    end
endgenerate

wire final_BN_out_vld;
common_misc_vld_shift #
(
    .DATA_WIDTH (1),
    .DEPTH      (2)
)u_vld
(
    .clk      (clk),
    .rst_n    (rst_n),

    .data_in  (dat_in_vld & dat_in_rdy),
    .data_out (final_BN_out_vld)
);
// 输出 FIFO。⚠ 实例名 u_bn_wt_and_bias_fifo_out_datbn 与 conv_post_bn_buf 里的参数 FIFO 同名,这里装的是 BN 的结果。
common_misc_hs_fifo #
(
    .DATA_WIDTH      (MAX_BN_DW * TOUT),
    .FIFO_DEPTH      (8),  // It should be at least >=4
    .log2_FIFO_DEPTH ($clog2(8))
)u_bn_wt_and_bias_fifo_out_datbn
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (final_BN_out_vld),
    .data_in      (final_BN_out),
    .data_in_rdy  (),

    .data_out_vld (dat_out_vld),
    .data_out     (dat_out),
    .data_out_rdy (dat_out_rdy)
);
endmodule
