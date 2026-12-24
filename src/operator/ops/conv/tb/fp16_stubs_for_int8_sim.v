// fp16_stubs_for_int8_sim.v -- SIMULATION ONLY. Not read by any build or synthesis flow.
//
// The convint8 tree instantiates three FP16 primitives on paths INT8 never activates. The real
// ones live in operator/common/fp, which iverilog rejects (indefinite-width concatenations
// that Vivado accepts as an extension). Stubbing them keeps the INT8 end-to-end sim buildable
// without touching synthesisable source. Ports mirror the real modules exactly; outputs are zero,
// so if a test ever does drive these paths the result is obviously wrong rather than plausible.
`timescale 1ns/1ps

module common_fp_appx_fp16multfp16_out_fp16_comb
(
    input      [15:0] A,         // FP16 操作数(桩里不用)
    input      [15:0] B,         // FP16 操作数(桩里不用)
    output reg [15:0] out,       // 恒为 0:INT8 通路不会走到这里,走到了结果一看就错
    output reg        overflow,  // 恒为 0
    output reg        underflow  // 恒为 0
);
    always @* begin out = 16'd0; overflow = 1'b0; underflow = 1'b0; end
endmodule

module common_fp_appx_fp16addfp16_out_fp16_comb
(
    input      [15:0] A,         // FP16 操作数(桩里不用)
    input      [15:0] B,         // FP16 操作数(桩里不用)
    output reg [15:0] out,       // 恒为 0:INT8 通路不会走到这里,走到了结果一看就错
    output reg        overflow,  // 恒为 0
    output reg        underflow  // 恒为 0
);
    always @* begin out = 16'd0; overflow = 1'b0; underflow = 1'b0; end
endmodule

module common_fp_fp16_argmax_comb
#(
    parameter NUM = 32
)(
    input      [$clog2(NUM)-1:0] A_index,      // A 的下标(桩里不用)
    input      [$clog2(NUM)-1:0] B_index,      // B 的下标(桩里不用)
    input      [15:0]            A,            // FP16 操作数(桩里不用)
    input      [15:0]            B,            // FP16 操作数(桩里不用)
    output reg [15:0]            out,          // 恒为 0
    output reg [$clog2(NUM)-1:0] larger_index  // 恒为 0
);
    always @* begin out = 16'd0; larger_index = {$clog2(NUM){1'b0}}; end
endmodule
