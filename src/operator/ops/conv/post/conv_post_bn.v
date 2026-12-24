`include "CONV_defines.vh"
//=================================================================
// conv_post_bn —— 后处理链的 BN 级。被 conv_post_top 例化(u_activation_bn_top)。
//   例化:common_dma_rd u_bn_rdma(读 BN 参数的命令)→ conv_post_bn_buf(把读回的拍攒成一组,进 FIFO)→
//         split[b].u_bn_calculation(逐通道 x*w+b,Tb 份)。
//
//   BN_mode=0:整级旁路,Conv2Activation_* 组合直连 Activation_BN_out_*(vld/rdy 直通)。
//   BN_mode=1:数据走 conv_post_bn_calc;输入输出仍是 vld/rdy。
//   数据格式:每通道一个 MAX_BN_DW 位的槽。
//
//   运算是 FP16 乘加。FP 档用它(cosim 的 BN op 对拍过);INT8 档里它作用在装着 INT8 的 16 位槽上,
//     conv_post_bn_buf 的位宽也没有按 8 位总线算对(见该文件头)—— INT8 档的固件从不起 BN(mode.launch 不含 bn),
//     而是把 addr.bn_base 和 MCIF 的 BN 读口借给逐通道参数表的装载(conv_dma_param.v)。
//=================================================================
module conv_post_bn #
(
    parameter PREC               = "INT8",                 // 档,传给 BN 参数的读取和消费(两档的次序不同)
    parameter TOUT               = 8,                    // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT          = $clog2(TOUT),         // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter DAT_DW             = 8,                    // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb                 = 1,                    // 并行份数,恒 1
    parameter AXI_DW             = DAT_DW * TOUT * Tb,   // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
    parameter MAX_BN_DW          = `MAX_BN_DW,           // 输出每通道一个槽的位宽(16),INT8 档 INT8 符号扩展在低 8 位、FP 档一个 FP16
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,  // 读写命令长度字段的位宽(128 拍 → 7)
    parameter log2_CH            = `log2_CH,             // 通道数 / 通道号的位宽
    parameter log2_H             = `log2_H,              // 高度 / 行号的位宽
    parameter log2_W             = `log2_W               // 宽度 / 列号的位宽
)
(
    input                                 clk,                             // 时钟
    input                                 rst_n,                           // 复位,低有效

    input                                 BN_mode,                         // 1 = 走 BN 级,0 = 直通;电平,BN_start 置位、写回完成清零
    input                                 BN_relu,                         // 1 = BN 之后负数截 0(CSR reg28 bit1)

    input                                 BN_start,                        // BN 参数读启动脉冲(CSR reg33 bit9)
    input  [log2_CH-LOG2_TOUT-1:0]        CHout_div_Tout,                  // 输出通道组数 = ceil(CHout / TOUT)
    input  [31:0]                         BN_base_addr,                    // BN 参数在 DRAM 的基址,字节(CSR reg26)
    input  [log2_W+log2_H-1:0]            effect_pixel_out,                // 一组 BN 参数管几个像素 = 输出像素总数(CSR reg9)

    // rd CMD to MCIF (Activation_BN)
    output                                Activation_BN2mcif_rd_req_vld,   // MCIF 读请求:有效
    input                                 Activation_BN2mcif_rd_req_rdy,   // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] Activation_BN2mcif_rd_req_pkt,   // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}

    // from AXI_BN_RD
    input                                 mcif2Activation_BN_rd_resp_vld,  // MCIF 读响应(数据):有效
    output                                mcif2Activation_BN_rd_resp_rdy,  // MCIF 读响应(数据):就绪
    input  [AXI_DW-1:0]                   mcif2Activation_BN_rd_resp_pkt,  // 读回的一拍 BN 参数,AXI_DW 位
    output                                Activation2mcif_BN_rd_fifo_pop,  // 每收下一拍给一拍,还 MCIF 一个信用

    // from Conv
    input                                 Conv2Activation_dat_vld,
    input  [(MAX_BN_DW*TOUT)*Tb-1:0]      Conv2Activation_dat,             // TOUT 个 MAX_BN_DW 位的槽,通道 0 在低位,INT8 符号扩展
    output                                Conv2Activation_dat_rdy,         // 就绪:本级能收 Conv2Activation_dat(与 _vld 同拍为 1 才算收下)

    // Activation_BN_out
    output                                Activation_BN_out_vld,
    output [(MAX_BN_DW*TOUT)*Tb-1:0]      Activation_BN_out_dat,           // TOUT 个 MAX_BN_DW 位的槽,通道 0 在低位(BN_mode=0 时即输入)
    input                                 Activation_BN_out_rdy            // 就绪:下游(ResAdd)能收 Activation_BN_out_dat

);


// BN 参数读命令:公共读 DMA,两层(内 → 外)。
//   内层(突发层):整张参数表 = CHout_div_Tout·TOUT 个通道 × 两个 MAX_BN_DW 位的参数,折成 ⌈位数 / AXI_DW⌉ 拍,按 AXI_BURST_LEN 拍切突发。
//   外层:INT8 档只读一遍;FP 档每个像素条(TOUT 个输出像素)从头再读一遍(BN 缓冲只放得下一条的用量),次数 = ⌈effect_pixel / TOUT⌉,步长 0。
wire [31:0]                   bn_bits    = CHout_div_Tout * TOUT * 2 * MAX_BN_DW;                    // 参数表的位数
wire [31:0]                   bn_beats   = (bn_bits + AXI_DW - 1) >> $clog2(AXI_DW);              // 参数表的拍数
wire [31:0]                   bn_passes  = (PREC == "INT8") ? 1 : ((effect_pixel_out + TOUT - 1) >> LOG2_TOUT);  // 读几遍
common_dma_rd #(
    .LEN_W     (log2_AXI_BURST_LEN),
    .PIX_BYTES (AXI_DW / 8),
    .NLVL      (2),
    .BLVL      (0),
    .CW        (32)
) u_bn_rdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (BN_start),
    .busy       (),
    .base       (BN_base_addr),
    .lvl_n      ({bn_passes, bn_beats}),
    .lvl_stride ({32'd0, 32'd0}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .rd_req_vld (Activation_BN2mcif_rd_req_vld),
    .rd_req_rdy (Activation_BN2mcif_rd_req_rdy),
    .rd_req_pkt (Activation_BN2mcif_rd_req_pkt),
    .done       ()
);


wire                        BN_wt_and_bias_fifo_out_vld;
wire [MAX_BN_DW*TOUT*2-1:0] BN_wt_and_bias_fifo_out_dat;
wire [Tb-1:0]               BN_wt_and_bias_fifo_out_rdy;

conv_post_bn_buf #(.TOUT(TOUT), .DAT_DW(DAT_DW), .Tb(Tb),
            .MAX_BN_DW(MAX_BN_DW), .AXI_DW(AXI_DW)) u_bn_buf
(
    .clk                            (clk),
    .rst_n                          (rst_n),

    // rd response from MCIF
    .mcif2Activation_BN_rd_resp_vld (mcif2Activation_BN_rd_resp_vld),
    .mcif2Activation_BN_rd_resp_rdy (mcif2Activation_BN_rd_resp_rdy),
    .mcif2Activation_BN_rd_resp_pkt (mcif2Activation_BN_rd_resp_pkt),
    .Activation2mcif_BN_rd_fifo_pop (Activation2mcif_BN_rd_fifo_pop),

    .BN_wt_and_bias_fifo_out_vld    (BN_wt_and_bias_fifo_out_vld),
    .BN_wt_and_bias_fifo_out_dat    (BN_wt_and_bias_fifo_out_dat),
    .BN_wt_and_bias_fifo_out_rdy    (BN_wt_and_bias_fifo_out_rdy[0])

);


wire [(MAX_BN_DW*TOUT)*Tb-1:0] BN_cal_out_dat;
wire [Tb-1:0]                  BN_cal_out_vld;
wire                           BN_cal_out_rdy;
wire [Tb-1:0]                  BN_cal_in_rdy;

genvar b;
generate
    for (b = 0; b < Tb; b = b + 1)
    begin:split
        conv_post_bn_calc #(.PREC(PREC), .TOUT(TOUT), .MAX_BN_DW(MAX_BN_DW),
                            .log2_H(log2_H), .log2_W(log2_W), .log2_CH(log2_CH), .LOG2_TOUT(LOG2_TOUT)) u_bn_calculation
        (
            .clk               (clk),
            .rst_n             (rst_n),
            .BN_mode           (BN_mode),
            .BN_relu           (BN_relu),
            .effect_pixel_out  (effect_pixel_out),
            .CHout_div_Tout    (CHout_div_Tout),

            .BN_parameters     (BN_wt_and_bias_fifo_out_dat),
            .BN_parameters_vld (BN_wt_and_bias_fifo_out_vld),
            .BN_parameters_rdy (BN_wt_and_bias_fifo_out_rdy[b]),

            .dat_in            (Conv2Activation_dat[(MAX_BN_DW*TOUT)*b+:(MAX_BN_DW*TOUT)]),
            .dat_in_vld        (Conv2Activation_dat_vld),
            .dat_in_rdy        (BN_cal_in_rdy[b]),

            .dat_out           (BN_cal_out_dat[(MAX_BN_DW*TOUT)*b+:(MAX_BN_DW*TOUT)]),
            .dat_out_vld       (BN_cal_out_vld[b]),
            .dat_out_rdy       (BN_cal_out_rdy)
        );
    end
endgenerate

assign Activation_BN_out_vld = BN_mode ? BN_cal_out_vld[0]    : Conv2Activation_dat_vld;
assign Activation_BN_out_dat = BN_mode ? BN_cal_out_dat       : Conv2Activation_dat    ;
assign Conv2Activation_dat_rdy = BN_mode ? BN_cal_in_rdy[0]     : Activation_BN_out_rdy  ;
assign BN_cal_out_rdy = BN_mode ? Activation_BN_out_rdy : 0                      ;

endmodule
