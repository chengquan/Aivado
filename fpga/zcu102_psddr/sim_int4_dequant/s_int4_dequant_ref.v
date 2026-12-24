`include "MATRIX_defines.vh"
// =============================================================================
// gemm_int4_dequant -- W4A16 weight dequant expander (sits in the wt response path,
//   between MCIF and gemm_dma_wt_f2w). Turns the on-DDR INT4 weight stream back into
//   the FP16 F2W stream the (unchanged) systolic MAC array expects.
//
//   int4_en=0 : transparent passthrough (FP16 weights) -- attention QK^T/AV and any
//               FP16 MVM are byte-identical to before.
//   int4_en=1 : the upstream beats are (per gemm_dma_wt_f2w's int4 classifier):
//                 * scale-beat  (in_is_scale=1): 16 FP16 lane-scales for the current
//                   input-group (chin//128). Latched, no output.
//                 * weight-beat (in_is_scale=0): 256b = 64 INT4 = 4 chin-pixels x 16
//                   lanes. Expanded 1->4 FP16 beats: out[lane] = int4->fp16 * scale[lane]
//                   (appx_FP16multFP16, matches the MAC's FP16xFP16). Emitted over 4
//                   cycles; upstream stalled while emitting.
//   Contract == int4_format.unpack_int4_hw (numpy, byte-exact vs reshape_f2w(dequant)).
// =============================================================================
module s_int4_dequant_ref
#(
    parameter TOUT   = `Tout,
    parameter AXI_DW = `MAX_DAT_DW*`Tout*`Tb          // 256 @ Tout16 (16 x FP16)
)
(
    input                   clk,              // 时钟
    input                   rst_n,            // 复位,低有效
    input                   int4_en,

    // upstream (from MCIF wt response fifo)
    input                   in_vld,
    output                  in_rdy,
    input  [AXI_DW-1:0]     in_pkt,
    input                   in_is_scale,      // 1 = this beat is a scale-beat (int4_en only)

    // downstream (to gemm_dma_wt_f2w scatter)
    output                  out_vld,
    input                   out_rdy,
    output [AXI_DW-1:0]     out_pkt
);
    localparam PIX_PER_BEAT = 4;              // 64 INT4 / 16 lanes = 4 chin-pixels per INT4 beat

    // ---- current input-group's 16 FP16 lane-scales ----
    reg [AXI_DW-1:0] scale_reg;
    wire load_scale = int4_en & in_vld & in_rdy & in_is_scale;
    always @(posedge clk or negedge rst_n)
        if(~rst_n)            scale_reg <= {AXI_DW{1'b0}};
        else if(load_scale)   scale_reg <= in_pkt;

    // ---- 1->4 emit counter (which of the 4 chin-pixels in the held INT4 beat) ----
    reg [AXI_DW-1:0] wt_hold;                  // held INT4 weight beat being expanded
    reg [1:0]        emit;                     // 0..3 : current sub-pixel
    reg              emitting;
    wire start_emit = int4_en & in_vld & in_rdy & ~in_is_scale;

    always @(posedge clk or negedge rst_n)
        if(~rst_n) begin
            wt_hold<=0; emit<=0; emitting<=1'b0;
        end else begin
            if(start_emit) begin wt_hold<=in_pkt; emit<=0; emitting<=1'b1; end
            else if(emitting & out_rdy) begin
                if(emit==PIX_PER_BEAT-1) emitting<=1'b0;
                emit<=emit+1'b1;
            end
        end

    // ---- int4 (signed -8..7) -> FP16 (exact; 16-entry LUT) ----
    function [15:0] i4_to_fp16; input [3:0] q;
        case(q)
            4'd0:  i4_to_fp16=16'h0000; 4'd1:  i4_to_fp16=16'h3C00; 4'd2:  i4_to_fp16=16'h4000;
            4'd3:  i4_to_fp16=16'h4200; 4'd4:  i4_to_fp16=16'h4400; 4'd5:  i4_to_fp16=16'h4500;
            4'd6:  i4_to_fp16=16'h4600; 4'd7:  i4_to_fp16=16'h4700;
            4'd8:  i4_to_fp16=16'hC800; 4'd9:  i4_to_fp16=16'hC700; 4'd10: i4_to_fp16=16'hC600;
            4'd11: i4_to_fp16=16'hC500; 4'd12: i4_to_fp16=16'hC400; 4'd13: i4_to_fp16=16'hC200;
            4'd14: i4_to_fp16=16'hC000; default: i4_to_fp16=16'hBC00;   // 4'd15 = -1
        endcase
    endfunction

    // ---- 16 parallel dequant multiplies for the current sub-pixel `emit` ----
    wire [AXI_DW-1:0] deq_beat;
    genvar l;
    generate for(l=0; l<TOUT; l=l+1) begin: gen_lane
        // int4 element index in the held beat = emit*16 + l ; nibble => bits [4*idx +: 4].
        // bit offset MUST be wide enough: eidx(0..63)*4 = 0..252 needs 8b; a 6-bit (eidx<<2) wraps
        //   mod 64 so emit>=1 aliased back to emit=0's nibbles (bug found in tb_dq sim). Use concat.
        wire [5:0] eidx = emit*TOUT + l;                  // element index 0..63
        wire [7:0] bofs = {eidx, 2'b00};                  // eidx*4, 0..252 (no truncation)
        wire [3:0] q    = wt_hold[ bofs +: 4 ];
        wire [15:0] wfp = i4_to_fp16(q);
        common_fp_appx_fp16multfp16_out_fp16_comb u_mul(
            .A(wfp), .B(scale_reg[16*l +: 16]),
            .out(deq_beat[16*l +: 16]), .overflow(), .underflow());
    end endgenerate

    // ---- passthrough vs dequant ----
    assign out_pkt = int4_en ? deq_beat : in_pkt;
    assign out_vld = int4_en ? emitting : (in_vld & ~in_is_scale);
    // upstream ready: FP16 -> mirror out_rdy. INT4 -> accept ANY beat (scale or weight) only when NOT
    //   mid-emit. scale MUST also wait for ~emitting: else the next group's scale-beat (in_rdy would
    //   be 1) latches scale_reg WHILE the current weight-beat is still emitting pixels 1..3 -> those
    //   pixels get the wrong (next-group) scale. Found via the 2-input-group tb_dq sim.
    assign in_rdy  = int4_en ? ~emitting : out_rdy;

endmodule
