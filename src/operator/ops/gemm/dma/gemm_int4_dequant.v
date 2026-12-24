`include "MATRIX_defines.vh"
// =============================================================================
// gemm_int4_dequant —— W4A16 的权重解压:在权重读响应路径上(gemm_dma_wt_f2w 里,MCIF 与写 WT BUF 的 skid FIFO 之间),把 DRAM 里的
//   INT4 权重流还原成阵列要的 FP16 F2W 权重流。阵列本身不变。
//
//   int4_en = 0:原样直通(FP16 权重)。
//   int4_en = 1:上游的拍由 gemm_dma_wt_f2w 的 i4_beat / i4_mod33 计数器分类:
//     · scale 拍(in_is_scale = 1):当前这段 128 个输入通道的 TOUT 个 FP16 系数(每路一个)。锁存,不输出。
//     · 权重拍(in_is_scale = 0):4·TOUT 个 INT4 = 4 个输入通道 × TOUT 路。展开成 4 个 FP16 拍:
//       out[lane] = fp16(int4) × scale[lane](appx_FP16multFP16,与阵列的 FP16 乘法相同),两拍吐完,一拍一对
//       (out_pkt = 第 n 个输入通道,out_pkt2 = 第 n+1 个)。
//   与 models/int4_format.py 的 unpack_int4_hw 逐位一致。
//   上级:gemm_dma_wt_f2w(u_int4_dequant)。下级:每个 lane 两个 common_fp_appx_fp16multfp16_out_fp16_comb(共 2×TOUT 个)。
//   主要参数:TOUT(路数)、AXI_DW(一拍的位宽 = TOUT 个 FP16)。
//   另外被 fpga/zcu102_psddr 下的 sim_int4_dequant/tb_i4dq.v、sim_int4_chain/tb_i4dq2.v、sim_int4_chain/tb_i4chain.v 例化,端口不能随意动;
//     测试台还按层次路径读 emitting / emit / wt_next_vld / scale_next_vld 这几个内部名字。
//   握手:in_vld / in_rdy 逐拍(scale 拍在暂存位空时收,权重拍在 skid 空时收);out_vld / out_rdy 一次握手带走一对拍。
//     out_vld2 与 out_vld 同步;设计里没有读者(对端只看 out_vld)。int4_en=0 时全部直通,in_rdy = out_rdy。
//   延迟:int4_en=1 时权重拍被收下后的下一拍开始吐(乘法是组合的,输出不寄存);int4_en=0 时零延迟。
//   ⚠ 下标位宽只够 TOUT ≤ 16:eidx 是 6 位(emit*TOUT+l 最大 63)、位偏移 bofs 是 8 位;TOUT=32 时会回绕。
//     INT4 是否在 TOUT=32 的配置下用过未核实。
// =============================================================================
module gemm_int4_dequant
#(
    parameter TOUT   = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter AXI_DW = `MAX_DAT_DW * 16 * `Tb  // 一拍的位宽 = TOUT 个 FP16(Tout 16 时 256)
)
(
    input               clk,          // 时钟
    input               rst_n,        // 复位,低有效
    input               int4_en,      // 1 = INT4 解压;0 = 直通(上层接 aw_mode & int4_en)

    // upstream(MCIF 的权重读响应,经 gemm_dma_wt_f2w 分类)
    input               in_vld,       // 上游一拍有效(上层只在 INT4 的 scale / 权重拍给)
    output              in_rdy,       // int4_en 时:scale 拍看暂存位空、权重拍看 skid 空;否则 = out_rdy
    input  [AXI_DW-1:0] in_pkt,       // scale 拍:TOUT 个 FP16 lane 系数;权重拍:4·TOUT 个 INT4,第 k 个输入通道的 lane l 在 [4·(k·TOUT+l) +: 4]
    input               in_is_scale,  // 1 = 这一拍是 scale 拍(只在 int4_en 时有意义)

    // downstream(到 gemm_dma_wt_f2w 写侧的 skid FIFO)
    output              out_vld,      // int4_en 时 = 正在吐;否则 = in_vld & ~in_is_scale
    input               out_rdy,      // 下游收下一对(INT4)或一拍(直通)
    output [AXI_DW-1:0] out_pkt,      // TOUT 个 FP16:INT4 时是一对里偶数那个输入通道的解压结果;否则 = in_pkt
    // int4_en 时一拍吐一对 FP16 拍(out_pkt = 第 n 个,out_pkt2 = 第 n+1 个),out_rdy 一次收一对;直通时 out_vld2 恒 0。
    output              out_vld2,     // = int4_en & 正在吐;设计里没有读者
    output [AXI_DW-1:0] out_pkt2      // INT4 时一对里奇数那个输入通道的 TOUT 个 FP16;直通时无意义
);
    localparam PIX_PER_BEAT = 4;  // 一个 INT4 拍 = 4 个输入通道(4·TOUT 个 INT4 / TOUT 路)

    // ---- 双缓冲:吐当前拍的同时预收下一拍(wt_next,hold 空时直接装 hold);scale 拍单独暂存在 scale_next,
    //      等它那一组的第一个权重拍装进 hold 时才生效,不影响正在吐的上一组。
    //      这样稳态下每拍输入都能被收下,scale 拍不产生气泡;只用一个缓冲时,吐的那几拍上游要停。----
    reg [AXI_DW-1:0] scale_reg;   // 当前正在吐的组的 lane-scales
    reg [AXI_DW-1:0] scale_next;  // 暂存的下一组 scales
    reg              scale_next_vld;
    reg              ngrp_pend;   // 收到 scale 后置位:下一个权重拍是新组首拍

    reg [AXI_DW-1:0] wt_hold;       // 正在展开的 INT4 权重拍
    reg [1:0]        emit;          // 正在吐第几个输入通道(0 / 2)
    reg              emitting;
    reg [AXI_DW-1:0] wt_next;       // skid:预收的下一权重拍
    reg              wt_next_vld;
    reg              wt_next_ngrp;  // 该暂存拍是否新组首拍(装 hold 时切换 scale_reg)

    // 一拍吐一对,emit 走 0 → 2 → 结束,一个 INT4 拍两拍吐完;最后一对被收下的那拍 emit == PIX_PER_BEAT-2。
    wire hold_free_now = ~emitting | (emitting & out_rdy & (emit == PIX_PER_BEAT - 2));
    wire take_scale = int4_en & in_vld &  in_is_scale & ~scale_next_vld;
    wire wt_offer = int4_en & in_vld & ~in_is_scale & ~wt_next_vld;  // in_rdy 对权重拍成立
    wire take_from_skid = hold_free_now &  wt_next_vld;
    wire take_direct = hold_free_now & ~wt_next_vld & wt_offer;      // bypass:hold 空且 skid 空
    wire take_to_skid = ~hold_free_now & wt_offer;                   // 吐着呢,先存 skid

    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin
            scale_reg <= 0; scale_next <= 0; scale_next_vld <= 1'b0; ngrp_pend <= 1'b0;
            wt_hold <= 0; emit <= 0; emitting <= 1'b0;
            wt_next <= 0; wt_next_vld <= 1'b0; wt_next_ngrp <= 1'b0;
        end else begin
            if (take_scale) begin scale_next <= in_pkt; scale_next_vld <= 1'b1; ngrp_pend <= 1'b1; end
            if (take_to_skid) begin
                wt_next <= in_pkt; wt_next_vld <= 1'b1; wt_next_ngrp <= ngrp_pend;
                if (~take_scale) ngrp_pend <= 1'b0;
            end
            if (take_from_skid) begin
                wt_hold <= wt_next; wt_next_vld <= 1'b0; emit <= 0; emitting <= 1'b1;
                if (wt_next_ngrp) begin scale_reg <= scale_next; scale_next_vld <= 1'b0; end
            end else if (take_direct) begin
                wt_hold <= in_pkt; emit <= 0; emitting <= 1'b1;
                if (ngrp_pend & ~take_scale) begin scale_reg <= scale_next; scale_next_vld <= 1'b0; ngrp_pend <= 1'b0; end
            end else if (emitting & out_rdy) begin
                if (emit == PIX_PER_BEAT - 2) emitting <= 1'b0;  // 一拍一对,两拍吐完
                emit <= emit + 2'd2;
            end
        end

    // ---- int4 (signed -8..7) -> FP16 (exact; 16-entry LUT) ----
    function [15:0] i4_to_fp16; input [3:0] q;
        case (q)
            4'd0:  i4_to_fp16 = 16'h0000; 4'd1:  i4_to_fp16 = 16'h3C00; 4'd2:  i4_to_fp16 = 16'h4000;
            4'd3:  i4_to_fp16 = 16'h4200; 4'd4:  i4_to_fp16 = 16'h4400; 4'd5:  i4_to_fp16 = 16'h4500;
            4'd6:  i4_to_fp16 = 16'h4600; 4'd7:  i4_to_fp16 = 16'h4700;
            4'd8:  i4_to_fp16 = 16'hC800; 4'd9:  i4_to_fp16 = 16'hC700; 4'd10: i4_to_fp16 = 16'hC600;
            4'd11: i4_to_fp16 = 16'hC500; 4'd12: i4_to_fp16 = 16'hC400; 4'd13: i4_to_fp16 = 16'hC200;
            4'd14: i4_to_fp16 = 16'hC000; default: i4_to_fp16 = 16'hBC00;  // 4'd15 = -1
        endcase
    endfunction

    // ---- 每路两个解压乘法器(一对拍:第 emit 个与第 emit+1 个输入通道)----
    wire [AXI_DW-1:0] deq_beat, deq_beat2;
    genvar l;
    generate for (l = 0; l < TOUT; l = l + 1) begin: gen_lane
        // hold 拍里第 eidx = emit·TOUT + l 个 INT4 在 [4·eidx +: 4]。
        // 位偏移要 8 位:eidx 到 63,×4 到 252;若写成 6 位的 (eidx << 2) 会对 64 取模,emit ≥ 1 时读回 emit = 0 的那几个。
        wire [5:0]  eidx = emit * TOUT + l;  // element index of beat n
        wire [7:0]  bofs = {eidx, 2'b00};    // eidx*4, 0..252 (no truncation)
        wire [3:0]  q = wt_hold[ bofs +: 4 ];
        wire [15:0] wfp = i4_to_fp16(q);
        common_fp_appx_fp16multfp16_out_fp16_comb u_mul(
            .A         (wfp),
            .B         (scale_reg[16*l +: 16]),
            .out       (deq_beat[16*l +: 16]),
            .overflow  (),
            .underflow ()
        );
        wire [5:0]  eidx2 = (emit + 2'd1) * TOUT + l;  // element index of beat n+1
        wire [7:0]  bofs2 = {eidx2, 2'b00};
        wire [3:0]  q2 = wt_hold[ bofs2 +: 4 ];
        wire [15:0] wfp2 = i4_to_fp16(q2);
        common_fp_appx_fp16multfp16_out_fp16_comb u_mul2(
            .A         (wfp2),
            .B         (scale_reg[16*l +: 16]),
            .out       (deq_beat2[16*l +: 16]),
            .overflow  (),
            .underflow ()
        );
    end endgenerate

    // ---- passthrough vs dequant ----
    assign out_pkt = int4_en ? deq_beat : in_pkt;
    assign out_vld = int4_en ? emitting : (in_vld & ~in_is_scale);
    assign out_pkt2 = deq_beat2;                          // 只在 INT4 时有意义
    assign out_vld2 = int4_en & emitting;                 // 直通时恒 0
    // in_rdy:scale 拍只要 scale_next 空就收;权重拍只要 wt_next 空就收(hold 空时直接装 hold);直通时 = out_rdy。
    assign in_rdy = int4_en ? (in_is_scale ? ~scale_next_vld : ~wt_next_vld) : out_rdy;

endmodule
