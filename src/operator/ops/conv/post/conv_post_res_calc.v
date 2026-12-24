`include "CONV_defines.vh"
//=================================================================
// conv_post_res_calc —— 逐通道残差运算:ew_mode = 0 加,= 1 乘;可选 ReLU。
//   被 conv_post_res 例化(实例名 u_resadd_calculation)。
//   s0 = 卷积输出(每通道一个 MAX_BN_DW 位的槽),s1 = 残差(紧密排列,每通道 DAT_DW 位)。
//   两档的算法不同(PREC 选):
//     INT8 档      取 s0 各槽低 8 位与 INT8 残差做整数加 / 乘,饱和到 INT8,再符号扩展回槽宽;
//     FP16_INT4 档 两个 FP16 经 common_fp_appx_fp16addfp16_out_fp16_comb / ..._multfp16_... 加 / 乘。
//   握手两档相同:两路 vld 同时为 1、且本级寄存器空着或正被取走时,两路一起握手;结果寄存 1 拍输出。
//   ⚠ dat_out_vld = vld_r1 & dat_out_rdy:valid 组合依赖 ready,下游不能再让 ready 组合依赖 valid。
//   ⚠ INT8 档的饱和上下限写死成 127 / -128,没有跟参数 I8_OUT_DW。
//=================================================================
module conv_post_res_calc #
(
    parameter PREC      = "INT8",              // 档,选残差的算法(见文件头)
    parameter TOUT      = 8,                  // 输出通道并行度,一组 TOUT 个通道
    parameter DAT_DW    = 8,                  // 残差每通道的位宽:INT8 档 8,FP 档 16
    parameter Tb        = 1,                  // 并行份数,恒 1
    parameter I8_ACC_DW = `I8_ACC_DW,         // 中间结果位宽(32),加 / 乘不溢出
    parameter I8_OUT_DW = `I8_OUT_DW,         // 输出位宽(INT8 = 8)
    parameter MAX_BN_DW = `MAX_BN_DW,         // 输出每通道一个槽的位宽(16),INT8 档 INT8 符号扩展在低 8 位、FP 档一个 FP16
    parameter AXI_DW    = DAT_DW * TOUT * Tb  // 一拍残差的位宽 = 一个像素的 TOUT 个激活
)
(
    input                              clk,          // 时钟
    input                              rst_n,        // 复位,低有效

    // from CSR
    input                              ew_mode,      // 0: add, 1: mul(只有 1 位)
    input                              relu_en,      // 1 = 残差运算之后负数截 0(CSR reg28 bit0)

    // input data stream
    input                              s0_dat_vld,
    input      [TOUT*Tb*MAX_BN_DW-1:0] s0_dat_dat,   // 卷积输出:TOUT 个 MAX_BN_DW 位槽(INT8 档取各槽低 8 位)
    output                             s0_dat_rdy,   // = 本级可收 & s1_dat_vld(两路一起握手)

    // input shortcut data stream
    input                              s1_dat_vld,
    input      [AXI_DW-1:0]            s1_dat_dat,   // 残差:TOUT 个激活,通道 0 在低位
    output                             s1_dat_rdy,   // = 本级可收 & s0_dat_vld(两路一起握手)

    // output data stream
    output                             dat_out_vld,  // = 结果有效 & dat_out_rdy(组合依赖 ready)
    output reg [TOUT*Tb*MAX_BN_DW-1:0] dat_out_dat,  // TOUT 个 MAX_BN_DW 位的槽,通道 0 在低位(INT8 档符号扩展)
    input                              dat_out_rdy   // 就绪:下游能收 dat_out_dat
);

reg  vld_r1;
wire rdy_r1;

wire dat_in_rdy = ~vld_r1 || rdy_r1;
always @(posedge clk or negedge rst_n)
    if (!rst_n)
        vld_r1 <= 1'b0;
    else
        if (dat_in_rdy)
            vld_r1 <= s0_dat_vld & s1_dat_vld;

assign dat_out_vld = vld_r1 & rdy_r1;
assign rdy_r1 = dat_out_rdy;

assign s0_dat_rdy = dat_in_rdy & s1_dat_vld;
assign s1_dat_rdy = dat_in_rdy & s0_dat_vld;

genvar i;
generate
if (PREC == "INT8") begin : g_i8
    // INT8 残差加:
    //   s0 = conv requantize 后的 INT8(在 MAX_BN_DW 槽低 8 位,符号扩展);s1 = INT8 残差(8bit)。
    //   add: sat_int8(s0 + s1);mul: sat_int8(s0 * s1)(ew_mode=1,纯整数,一般 ResAdd 只用 add)。
    //   结果再符号扩展回 MAX_BN_DW 槽。relu_en:负数→0。
    for (i = 0; i < TOUT * Tb; i = i + 1)
    begin:shift
        wire signed [I8_OUT_DW-1:0] a_i8 = s0_dat_dat[MAX_BN_DW*i +: I8_OUT_DW];  // conv INT8
        wire signed [I8_OUT_DW-1:0] b_i8 = s1_dat_dat[DAT_DW*i +: DAT_DW];        // 残差 INT8
        wire signed [I8_ACC_DW-1:0] sum = a_i8 + b_i8;                            // 加(防溢出用宽位)
        wire signed [I8_ACC_DW-1:0] prod = a_i8 * b_i8;                           // 乘(ew_mode=1)
        wire signed [I8_ACC_DW-1:0] res = (ew_mode == 0) ? sum : prod;

        // 饱和到 INT8 + 可选 relu
        reg signed [I8_OUT_DW-1:0] q;
        always @(*) begin
            if (relu_en && res < 0)              q = 0;
            else if (res >  127)                 q = 8'sd127;
            else if (res < -128)                 q = -8'sd128;
            else                                 q = res[I8_OUT_DW-1:0];
        end

        always @(posedge clk)
            if (dat_in_rdy & s0_dat_vld & s1_dat_vld)
                // 符号扩展回 MAX_BN_DW 槽(与 plain conv 输出格式一致,供下游 pack 取低 8 位)
                dat_out_dat[MAX_BN_DW*i+:MAX_BN_DW] <= {{(MAX_BN_DW-I8_OUT_DW){q[I8_OUT_DW-1]}}, q};
    end
end else begin : g_fp
    // 两个 FP16 的加 / 乘(近似 FP16 运算件,与 BN 那一级同一套)
    for (i = 0; i < TOUT * Tb; i = i + 1)
    begin:shift
        wire [MAX_BN_DW-1:0] s0_elem = s0_dat_dat[MAX_BN_DW*i+:MAX_BN_DW];
        wire [MAX_BN_DW-1:0] s1_elem = s1_dat_dat[DAT_DW*i+:DAT_DW];
        wire [MAX_BN_DW-1:0] sum_elem;
        wire [MAX_BN_DW-1:0] prod_elem;

        common_fp_appx_fp16addfp16_out_fp16_comb u_add
        (
            .A   (s0_elem),
            .B   (s1_elem),
            .out (sum_elem)
        );
        common_fp_appx_fp16multfp16_out_fp16_comb u_mul
        (
            .A   (s0_elem),
            .B   (s1_elem),
            .out (prod_elem)
        );

        always @(posedge clk)
            if (dat_in_rdy & s0_dat_vld & s1_dat_vld)
                if (ew_mode == 0)
                    dat_out_dat[MAX_BN_DW*i+:MAX_BN_DW] <= (relu_en & sum_elem[MAX_BN_DW-1]) ? 0 : sum_elem;
                else
                    dat_out_dat[MAX_BN_DW*i+:MAX_BN_DW] <= (relu_en & prod_elem[MAX_BN_DW-1]) ? 0 : prod_elem;
    end
end
endgenerate

endmodule
