`include "CONV_defines.vh"
//=================================================================
// conv_core_top —— 卷积的计算核:脉动点积阵列(conv_core_array)+ 按 tap 累加 + 把控制信号延迟到与阵列输出对齐。
//   两档按 PREC 选累加件:
//     INT8 档      conv_core_acc_i8(整数累加 + 重量化)。另有逐通道参数 mult_g / bias_g / shift_g 和它们的
//                  延迟线 g_param_delay.u_param_delay(pc_mode = 0 时走整层 req_shift)。
//     FP16_INT4 档 conv_core_acc_fp(FP20 累加、转 FP16、可选 ReLU);req_shift / pc_mode / 参数口不用。
//   谁例化:conv_top(实例 u_systolic_top)。
//   例化:common_misc_vld_shift(u_shift_reg;INT8 档还有 g_param_delay.u_param_delay);generate 块 split[b](b < Tb)里
//         各一个 conv_core_array(u_systolic_control)和累加件(g_acc_i8 / g_acc_fp 里的 u_accumulation_delay2clk)。
//         块名 split 是按 Tb 展开的,和 reg14 的「CHout 拆分」没有关系;两个端到端 tb 按
//           u_systolic_top.split[0].<实例> 引用里面的信号,块名 / 实例名不要随手改。
//
//   接口(全部只有 vld、没有 rdy:这是一条固定延迟、不能反压的流水线):
//     输入  dat_vld + dat + 四个标志(CHinKyKx_max_now / stripe_pix_loop_start / stripe_pix_loop_end /
//           CHinKyKx_loop_end);wt_vld + wt + wt_cnt。
//     输出  Conv_out_dat_vld + Conv_out_dat(TOUT 个 lane,每个 MAX_BN_DW 位,INT8 结果符号扩展)。
//
//   延迟:MAC_LATENCY = Add_Tree_Delay + DSP_Delay + TOUT/TN 拍。
//     · dat_vld 和三个标志(不含 stripe_pix_loop_start,它只进阵列)经 u_shift_reg 打 MAC_LATENCY 拍后进累加;
//       阵列的数据通路(conv_core_array 以下)必须正好也是这么多拍 —— 本文件不检查。
//     · 累加模块里再打 2 拍 → 带 CHinKyKx_max_now 的那拍 dat_vld 到 Conv_out_dat_vld 共 MAC_LATENCY+2 拍。
//     · 参数:param_delay 只打 MAC_LATENCY-1 拍,因为上游 conv_buf_param 的输出已经寄存了一拍;
//       所以 mult_g/bias_g/shift_g 必须来自「读地址与 dat_vld 同拍」的 parambuf,合计才是 MAC_LATENCY 拍。
//=================================================================
module conv_core_top #
(
    parameter PREC           = "INT8",            // 档:"INT8"(累加 + 重量化)或 "FP16_INT4"(FP20 累加、转 FP16)
    parameter TOUT           = 8,                 // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT      = $clog2(TOUT),      // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter TIN            = 16,                // 输入通道并行度(conv_top 传)
    parameter LOG2_TIN       = $clog2(TIN),       // log2(TIN);分组靠移位,TIN 须是 2 的幂
    parameter TN             = TOUT / 2,          // 一个列组的路数 = TOUT/2
    parameter DAT_DW         = 8,                 // 激活位宽:INT8 档 8,FP 档 16
    parameter WT_DW          = 8,                 // 权重位宽:INT8 档 8,FP 档 4
    parameter PSUM_DW        = 16 + $clog2(TIN),  // 一个点积的位宽:INT8 档 16 + log2(TIN),FP 档 20(FP20);conv_top 传
    parameter MAX_BN_DW      = `MAX_BN_DW,        // 输出每通道一个槽的位宽(16),INT8 档 INT8 符号扩展在低 8 位、FP 档一个 FP16
    parameter Tb             = 1,                 // 并行份数,恒 1
    parameter Add_Tree_Delay = (LOG2_TIN + 5),    // 与 DSP_Delay 一起凑 MAC_LATENCY(默认 clog2(Tin)+5)
    parameter DSP_Delay      = 2,                 // 与 Add_Tree_Delay 一起凑 MAC_LATENCY(2)
    // ⚠ conv_top 例化本模块时【没有】传 MULT_DW / BIAS_DW(它把 PC_MULT_DW / PC_BIAS_DW 只传给了
    //   parambuf 和 paramdma),这里靠默认值 18 / 16 与那边相等。shift 的位宽 5 在本文件里是写死的字面量。
    parameter MULT_DW = 18,  // 逐通道 mult 的位宽,有符号(默认 18)
    parameter BIAS_DW = 16,  // 逐通道 bias 的位宽,有符号(默认 16)
    parameter PC_EN   = 1    // INT8 档编进了逐通道缩放(conv_top 的 WT_SCALE_SET 含 CHANNEL);0 时不生成参数延迟线
)
(
    input                              clk,                    // 时钟
    input                              rst_n,                  // 复位,低有效
    input                              relu,                   // 1 = 重量化后负数截 0(CSR reg16 bit0)
    input      [4:0]                   req_shift,              // requantize 右移位数(CSR 可配),透传给 conv_core_acc_i8
    // ---- per-channel requant 参数(当前输出通道组);pc_mode=0 时不被选用 ----
    input                              pc_mode,                // 0 = 整层 req_shift,1 = 用逐通道参数(CSR reg16 bit7)
    input      [TOUT*MULT_DW-1:0]      mult_g,                 // 当前输出通道组 TOUT 个 lane 的参数
    input      [TOUT*BIAS_DW-1:0]      bias_g,                 // 各 lane 的 bias,lane j = [BIAS_DW*j +: BIAS_DW]
    input      [TOUT*5-1:0]            shift_g,                // 各 lane 的 shift(5 位),lane j = [5*j +: 5]
    // data from BUF(控制位来自 FSM)
    input                              dat_vld,                // BUF2MAC_dat 有效
    input      [TIN*DAT_DW*Tb-1:0]     dat,                    // TIN 个激活,组内通道 0 在低位;padding 时全 0
    input                              CHinKyKx_max_now,       // 这一拍进 MAC 的数据属于最后一个 tap(已与 BUF2MAC_dat 对齐)
    input                              stripe_pix_loop_start,  // 这一拍进 MAC 的是条内第一个像素(已与 BUF2MAC_dat 对齐)
    input                              stripe_pix_loop_end,    // 这一拍进 MAC 的是条内最后一个像素(已与 BUF2MAC_dat 对齐)
    input                              CHinKyKx_loop_end,      // 这一拍是一个输出通道组最后一个 tap 的最后一个像素(已对齐)
    // wt from BUF(wt_cnt 来自 FSM)
    input                              wt_vld,                 // BUF2MAC_wt 有效
    input      [TIN*WT_DW-1:0]         wt,                     // 一行权重:某个输出通道在某个 tap 上的 TIN 个激活
    input      [LOG2_TOUT-1:0]         wt_cnt,                 // BUF2MAC_wt 这一行是组内第几个输出通道(已与 BUF2MAC_wt 对齐)
    // dat to ACT
    output                             Conv_out_dat_vld,       // 一拍结果有效:只在最后一个 tap 为 1
    output reg [MAX_BN_DW*TOUT*Tb-1:0] Conv_out_dat            // TOUT 个 MAX_BN_DW 位的槽,通道 0 在低位,INT8 符号扩展
);

localparam SYSTOLIC_DELAY = TOUT / TN;
localparam MAC_LATENCY    = Add_Tree_Delay + DSP_Delay + SYSTOLIC_DELAY;

// ---- 参数延迟线:深度 MAC_LATENCY-1,加上 conv_buf_param 输出寄存的那一拍,合计 MAC_LATENCY 拍,
//   与下面 u_shift_reg 里的 dat_vld 同时到达累加模块。
//   (同一个输出通道组内参数不变,这条延迟只在换组的那几拍起作用。)
//   这里的 ROW_DW 是 {mult_g, bias_g, shift_g} 拼起来的宽度,与 parambuf 的一行同宽、同布局。
// 时序修:conv_buf_param 现【寄存输出】(+1拍),故这里深度 MAC_LATENCY→MAC_LATENCY-1
//   补偿,净 param 延迟仍 = MAC_LATENCY,对齐不变(sim 多组 bit-exact 已验)。
localparam ROW_DW = TOUT * (MULT_DW + BIAS_DW + 5);
wire [TOUT*MULT_DW-1:0] mult_d;
wire [TOUT*BIAS_DW-1:0] bias_d;
wire [TOUT*5-1:0]       shift_d;
generate
if (PREC == "INT8" && PC_EN) begin : g_param_delay
    wire [ROW_DW-1:0] params_in = {mult_g, bias_g, shift_g};
    wire [ROW_DW-1:0] params_dly;
    common_misc_vld_shift #(.DATA_WIDTH(ROW_DW), .DEPTH(MAC_LATENCY - 1)) u_param_delay
        (
            .clk     (clk),
            .rst_n   (rst_n),
            .data_in (params_in),
            .data_out (params_dly));
    assign mult_d  = params_dly[ROW_DW-1                 -: TOUT*MULT_DW];
    assign bias_d  = params_dly[TOUT*BIAS_DW+TOUT*5-1 -: TOUT*BIAS_DW];
    assign shift_d = params_dly[TOUT*5-1             -: TOUT*5];
end else begin : g_no_param
    assign mult_d  = {(TOUT*MULT_DW){1'b0}};
    assign bias_d  = {(TOUT*BIAS_DW){1'b0}};
    assign shift_d = {(TOUT*5){1'b0}};
end
endgenerate

// ---- 控制信号延迟线:dat_vld 和三个标志打 MAC_LATENCY 拍,跟着阵列的部分和一起进累加模块 ----
wire [TOUT*PSUM_DW-1:0] mac2acc_dat[Tb-1:0];
wire                    mac2acc_dat_vld, mac2acc_CHinKyKx_max_now, mac2acc_stripe_pix_loop_end, mac2acc_CHinKyKx_loop_end;

common_misc_vld_shift #(.DATA_WIDTH(4), .DEPTH(MAC_LATENCY)) u_shift_reg
(
    .clk      (clk),
    .rst_n    (rst_n),
    .data_in  ({dat_vld, CHinKyKx_max_now, stripe_pix_loop_end, CHinKyKx_loop_end}),
    .data_out ({mac2acc_dat_vld, mac2acc_CHinKyKx_max_now, mac2acc_stripe_pix_loop_end, mac2acc_CHinKyKx_loop_end})
);

wire [MAX_BN_DW*TOUT-1:0] tp_Conv_out_dat[Tb-1:0];
wire                      tp_Conv_out_dat_vld[Tb-1:0];
genvar b;
generate
    for (b = 0; b < Tb; b = b + 1)
    begin:split
        conv_core_array #(
            .PREC      (PREC),
            .TOUT      (TOUT),
            .LOG2_TOUT (LOG2_TOUT),
            .TIN       (TIN),
            .LOG2_TIN  (LOG2_TIN),
            .TN        (TN),
            .DAT_DW    (DAT_DW),
            .WT_DW     (WT_DW),
            .PSUM_DW   (PSUM_DW)
        ) u_systolic_control
        (
            .clk                   (clk),
            .rst_n                 (rst_n),
            .dat_vld               (dat_vld),
            .dat                   (dat[(TIN*DAT_DW)*b+:(TIN*DAT_DW)]),
            .stripe_pix_loop_start (stripe_pix_loop_start),
            .stripe_pix_loop_end   (stripe_pix_loop_end),
            .wt_vld                (wt_vld),
            .wt                    (wt),
            .wt_cnt                (wt_cnt),
            .dat_o                 (mac2acc_dat[b])
        );

        // 累加:INT8 档整数累加 + 重量化(逐层 req_shift 或逐通道参数);FP 档 FP20 累加后转 FP16
        if (PREC == "INT8") begin : g_acc_i8
            conv_core_acc_i8 #(
                .TOUT      (TOUT),
                .PSUM_DW   (PSUM_DW),
                .MAX_BN_DW (MAX_BN_DW),
                .MULT_DW   (MULT_DW),
                .BIAS_DW   (BIAS_DW)
            ) u_accumulation_delay2clk
            (
                .clk                   (clk),
                .rst_n                 (rst_n),
                .relu                  (relu),
                .req_shift             (req_shift),
                .pc_mode               (pc_mode),
                .mult_i                (mult_d),
                .bias_i                (bias_d),
                .shift_i               (shift_d),
                .dat_vld_i             (mac2acc_dat_vld),
                .stripe_pix_loop_end_i (mac2acc_stripe_pix_loop_end),
                .CHinKyKx_max_now_i    (mac2acc_CHinKyKx_max_now),
                .CHinKyKx_loop_end_i   (mac2acc_CHinKyKx_loop_end),
                .dat_i                 (mac2acc_dat[b]),
                .Conv_out_dat_vld      (tp_Conv_out_dat_vld[b]),
                .Conv_out_dat          (tp_Conv_out_dat[b])
            );
        end else begin : g_acc_fp
            conv_core_acc_fp #(
                .TOUT      (TOUT),
                .MAX_BN_DW (MAX_BN_DW),
                .PSUM_DW   (PSUM_DW)
            ) u_accumulation_delay2clk
            (
                .clk                   (clk),
                .rst_n                 (rst_n),
                .relu                  (relu),
                .dat_vld_i             (mac2acc_dat_vld),
                .stripe_pix_loop_end_i (mac2acc_stripe_pix_loop_end),
                .CHinKyKx_max_now_i    (mac2acc_CHinKyKx_max_now),
                .CHinKyKx_loop_end_i   (mac2acc_CHinKyKx_loop_end),
                .dat_i                 (mac2acc_dat[b]),
                .Conv_out_dat_vld      (tp_Conv_out_dat_vld[b]),
                .Conv_out_dat          (tp_Conv_out_dat[b])
            );
        end

        // ⚠ 组合 always 里用的是非阻塞赋值(lint 报 COMBDLY);功能上是纯连线。
        always @(*)
            Conv_out_dat[b*(MAX_BN_DW *TOUT)+:MAX_BN_DW *TOUT] <= tp_Conv_out_dat[b];
    end
endgenerate

assign Conv_out_dat_vld = tp_Conv_out_dat_vld[0];
endmodule
