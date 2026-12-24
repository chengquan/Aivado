`include "CONV_defines.vh"
//=================================================================
// conv_post_pack —— INT8 档:把每通道 MAX_BN_DW(16)位的槽压成紧密 INT8:每个槽取低 8 位,拼成 8*Tout 位。
//   被 conv_post_top 例化(g_pack.u_i8_out_pack),夹在残差加和写回 DMA 之间;FP 档没有这一级。
//
//   纯组合直通:out_dat = 各槽的低 8 位,out_vld = in_vld,in_rdy = out_rdy。没有寄存,没有延迟。
//
//   ⚠ 名字里的 pack 和文件里的 phase / idx / pix_base 对应「两个通道组配成一对、攒两拍输出」的打包方式,
//     本模块不做这种打包:这三个寄存器恒为 0;remain / stripe_n / idx_max / idx_is_last 和输入 effect_pixel
//     只被它们用,都不参与输出。它们留着是因为 testbench 按层次路径读 phase / idx / pix_base
//     (tb_convint8、tb_soc_convint8、ops/conv/tb 和 ops/convdw 的 tb)。
//=================================================================
module conv_post_pack #
(
    parameter TOUT      = 8,                  // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT = $clog2(TOUT),       // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter DAT_DW    = 8,                  // 激活位宽:INT8 档 8,FP 档 16
    parameter I8_OUT_DW = `I8_OUT_DW,         // 输出位宽(INT8 = 8)
    parameter MAX_BN_DW = `MAX_BN_DW,         // 输出每通道一个槽的位宽(16),INT8 档 INT8 符号扩展在低 8 位、FP 档一个 FP16
    parameter Tb        = 1,                  // 并行份数,恒 1
    parameter log2_H    = `log2_H,            // 高度 / 行号的位宽
    parameter log2_W    = `log2_W,            // 宽度 / 列号的位宽
    parameter AXI_DW    = DAT_DW * TOUT * Tb  // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
)
(
    input                          clk,           // 时钟
    input                          rst_n,         // 复位,低有效

    // from CSR:输出总像素数(只有下面的退役逻辑在读)
    input  [(log2_W+log2_H-1):0]   effect_pixel,  // 输出像素总数(CSR reg9),只有退役逻辑在读

    // 上游:Tout 个 16bit 槽(低 8 位是 INT8)
    input                          in_vld,
    input  [MAX_BN_DW*TOUT*Tb-1:0] in_dat,        // TOUT 个 MAX_BN_DW 位的槽,取各槽低 8 位
    output                         in_rdy,        // = out_rdy,组合直通

    // 下游(到 wdma):Tout 个紧密 INT8 = AXI_DW 位
    output                         out_vld,       // = in_vld,组合直通
    output [AXI_DW-1:0]            out_dat,       // TOUT 个 INT8,通道 0 在低位
    input                          out_rdy        // 就绪:下游(wdma)能收 out_dat;组合直通回 in_rdy
);
    localparam PACKED_DW = I8_OUT_DW * TOUT * Tb;  // Tout 个 INT8(= AXI_DW)

    // ---- 取每槽低 8 位:Tout 个 16bit 槽 → Tout 个 INT8 ----
    wire [PACKED_DW-1:0] packed_dat;
    genvar gi;
    generate
        for (gi = 0; gi < TOUT * Tb; gi = gi + 1) begin : g_pick
            assign packed_dat[gi*I8_OUT_DW +: I8_OUT_DW]
                 = in_dat[gi*MAX_BN_DW +: I8_OUT_DW];   // 槽低 8 位
        end
    endgenerate

    // ---- 退役的状态(恒 0,见文件头):phase、idx、pix_base ----
    reg                       phase;     // 恒 0
    reg [LOG2_TOUT-1:0]       idx;       // 恒 0
    reg [(log2_W+log2_H-1):0] pix_base;  // 恒 0

    // 以下四根线只被退役逻辑用
    wire [(log2_W+log2_H):0] remain = effect_pixel - pix_base;
    wire [(log2_W+log2_H):0] stripe_n = (remain >= TOUT) ? TOUT : remain;
    wire [LOG2_TOUT-1:0]     idx_max = stripe_n[LOG2_TOUT:0] - 1'b1;  // N-1
    wire                     idx_is_last = (idx == idx_max);

    // 对外 AXI 宽 8*Tout(=PACKED_DW=AXI_DW):输出"一拍一组 Tout 个 INT8"(与 FP16 Conv 相同,无配对)。
    //   ResAdd 每拍出一组 Tout 个 16bit 槽 → 取低 8 位 = packed_dat(Tout 个 INT8 = 8*Tout = AXI_DW) → 直通输出。
    //   不缓存、不配对(16*Tout 宽的配对输出只在总线是 16*Tout 时才需要)。
    //   phase/idx/pix_base 逻辑不参与数据通路。
    assign in_rdy = out_rdy;          // 直通:上下游同握手
    assign out_vld = in_vld;
    assign out_dat = packed_dat;         // 一组 Tout 个 INT8 直出(取每 16bit 槽低 8 位)

    // 退役的配对状态机(直通后不再驱动数据,置常态避免 latch/未驱动告警)。
    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin
            phase    <= 1'b0;
            idx      <= 'd0;
            pix_base <= 'd0;
        end
        else begin
            phase    <= 1'b0;
            idx      <= 'd0;
            pix_base <= 'd0;
        end

endmodule
