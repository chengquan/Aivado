`include "CONV_defines.vh"
//=================================================================
// conv_post_bn_buf —— 把 MCIF 读回的 BN 参数拍攒成「一组」(每通道 {w, b} 共 2*MAX_BN_DW 位),
//   进 FIFO 给 conv_post_bn_calc。被 conv_post_bn 例化;内含一个 common_misc_hs_fifo。
//   上游 mcif2Activation_BN_rd_resp_*(vld/rdy),每消费一拍给一次 Activation2mcif_BN_rd_fifo_pop;
//   下游 BN_wt_and_bias_fifo_out_*(vld/rdy)。
//
//   FP 档(DAT_DW = 16)位宽是对的。⚠ INT8 档(DAT_DW = 8)下面几处互相对不上:
//     · 一组要攒 (MAX_BN_DW*2)/(DAT_DW*Tb) = 4 拍,但 beat_cnt / beat_cnt_max 只有
//       log2_MAX_BN_DW-log2_MAX_DAT_DW+1 = 1 位,beat_cnt_max 的 3 被截成 1。
//     · FIFO 宽 AXI_DW*2,塞进去的拼接是 AXI_DW*4,读出去的端口是 MAX_BN_DW*TOUT*2。
//     INT8 档从不启动 BN(见 conv_post_bn),所以没有暴露;要在 INT8 档启用得先把这些位宽重算一遍。
//=================================================================
module conv_post_bn_buf #
(
    parameter TOUT             = 8,                  // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter DAT_DW           = 8,                  // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb               = 1,                  // 并行份数,恒 1
    parameter BN_FIFO_DEP      = `BN_FIFO_DEP,       // 参数 FIFO 深度(`BN_FIFO_DEP)
    parameter MAX_BN_DW        = `MAX_BN_DW,         // 一个 BN 参数(w 或 b)的位宽(16)
    parameter log2_BN_FIFO_DEP = `log2_BN_FIFO_DEP,  // 参数 FIFO 地址位宽
    parameter log2_MAX_BN_DW   = `log2_MAX_BN_DW,    // log2(MAX_BN_DW),只用来定 beat_cnt 位宽
    parameter log2_MAX_DAT_DW  = `log2_MAX_DAT_DW,   // log2(`MAX_DAT_DW = 16),只用来定 beat_cnt 位宽
    parameter AXI_DW           = DAT_DW * TOUT * Tb  // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
)
(
    input                         clk,                             // 时钟
    input                         rst_n,                           // 复位,低有效

    input                         mcif2Activation_BN_rd_resp_vld,  // 读回 BN 参数的握手
    output                        mcif2Activation_BN_rd_resp_rdy,  // 攒第 0 拍时恒 1,其余拍 = FIFO 可写
    input  [AXI_DW-1:0]           mcif2Activation_BN_rd_resp_pkt,  // 读回的一拍 BN 参数,AXI_DW 位
    output                        Activation2mcif_BN_rd_fifo_pop,  // 每收下一拍给一拍,还 MCIF 一个信用

    output                        BN_wt_and_bias_fifo_out_vld,     // FIFO 里有一组参数
    output [MAX_BN_DW*TOUT*2-1:0] BN_wt_and_bias_fifo_out_dat,     // 一组参数:每通道 {w, b},通道 0 在低位(位宽对不上,见文件头)
    input                         BN_wt_and_bias_fifo_out_rdy      // 取走这一组(conv_post_bn_calc 数完一组像素时给一拍)
);

assign Activation2mcif_BN_rd_fifo_pop = mcif2Activation_BN_rd_resp_vld & mcif2Activation_BN_rd_resp_rdy;

wire [log2_MAX_BN_DW-log2_MAX_DAT_DW:0] beat_cnt_max = ((MAX_BN_DW * 2) / (DAT_DW * Tb)) - 1;
reg  [log2_MAX_BN_DW-log2_MAX_DAT_DW:0] beat_cnt;
wire                                    beat_cnt_will_update_now = mcif2Activation_BN_rd_resp_vld & mcif2Activation_BN_rd_resp_rdy;
wire                                    beat_cnt_is_max_now = (beat_cnt == beat_cnt_max);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        beat_cnt <= 0;
    else
        if (beat_cnt_will_update_now)
            if (beat_cnt_is_max_now)
                beat_cnt <= 0;
            else
                beat_cnt <= beat_cnt + 1;

wire              BN_wt_and_bias_fifo_in_vld;
wire              BN_wt_and_bias_fifo_in_rdy;
reg  [AXI_DW-1:0] tp_BN_wt_and_bias_fifo_in_dat[((MAX_BN_DW*2)/(DAT_DW*Tb))-2:0];
reg  [AXI_DW*((MAX_BN_DW*2)/(DAT_DW*Tb)-1)-1:0] BN_wt_and_bias_fifo_in_dat;
assign BN_wt_and_bias_fifo_in_vld = beat_cnt_will_update_now & beat_cnt_is_max_now;

assign mcif2Activation_BN_rd_resp_rdy = (beat_cnt == 0) ? 1'b1 : BN_wt_and_bias_fifo_in_rdy;

genvar n;
generate
    for (n = 0; n < ((MAX_BN_DW * 2) / (DAT_DW * Tb)) - 1; n = n + 1)
    begin:tp_BN_para

        always @(posedge clk)
            if (n == beat_cnt & beat_cnt_will_update_now)
                tp_BN_wt_and_bias_fifo_in_dat[n] <= mcif2Activation_BN_rd_resp_pkt;

        always @(*)
            BN_wt_and_bias_fifo_in_dat[AXI_DW*n+:AXI_DW] = tp_BN_wt_and_bias_fifo_in_dat[n];

    end
endgenerate

common_misc_hs_fifo #
(
    .DATA_WIDTH      (AXI_DW * 2),
    .FIFO_DEPTH      (BN_FIFO_DEP),
    .log2_FIFO_DEPTH (log2_BN_FIFO_DEP)
)u_bn_wt_and_bias_fifo_out_datbn
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (BN_wt_and_bias_fifo_in_vld),
    .data_in      ({mcif2Activation_BN_rd_resp_pkt, BN_wt_and_bias_fifo_in_dat}),
    .data_in_rdy  (BN_wt_and_bias_fifo_in_rdy),

    .data_out_vld (BN_wt_and_bias_fifo_out_vld),
    .data_out     (BN_wt_and_bias_fifo_out_dat),
    .data_out_rdy (BN_wt_and_bias_fifo_out_rdy)
);

endmodule
