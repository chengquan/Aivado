// common_fp_fp16_argmax_comb —— 两个 FP16 按带符号的数值比大小,输出较大的那个(out)和它的索引(larger_index)。纯组合。
//   文件名是 common_fp_fp16_argmax_comb.v,与模块名不同;比的也不是绝对值。
//   A_mag_is_larger = (|A| > |B|),只比指数域和尾数;再按两个符号位分四种情况:
//     A ≥ 0、B < 0 → 选 A;A < 0、B ≥ 0 → 选 B;都为负 → 选绝对值小的;都非负 → 选绝对值大的。
//   两个输入逐位相同(并列)时选索引小的那个,与符号无关。
//     这样 Softmax 的 argmax 树在一个通道组里有并列的最大值时给出最小的通道号,和 CPU 从头扫、严格大于才换的结果一样
//     (并列时按符号选 A / B 会与 CPU 不一致,反例见 Lean arg_tie_examples)。
//     并列时两个值相同,所以 out 不受这条规则影响;只用 out 的地方(池化的取最大、softmax_s0_cal)与它无关。
//   不识别 NaN / Inf;±0 只看符号位(+0 算比 −0 大)。NUM 只决定索引的位宽 $clog2(NUM)。
//   ⚠ A_mag_is_larger 在 always @(*) 里用的是非阻塞赋值,后面的 always @(*) 又读它;仿真与综合是否一致,没有验证。
//     仿真这一侧:用 2 万组输入和「按数值取较大者」的模型逐行对过,一致(formal/cosim/run_fp2.sh)。
//   例化:common_fp_fp16_argmax_tree(同目录)、
//         ops/softmax 的 softmax_s0_cal.v。
//   ops/conv/tb/fp16_stubs_for_int8_sim.v 里有同名桩,改端口要一起改。
`include "TOP_defines.vh"

module common_fp_fp16_argmax_comb
#(
    parameter NUM = 32  // 候选总数,只决定索引位宽 $clog2(NUM)
)(
    input      [$clog2(NUM)-1:0] A_index,      // A 的索引
    input      [$clog2(NUM)-1:0] B_index,      // B 的索引
    input      [16-1:0]          A,            // FP16
    input      [16-1:0]          B,            // FP16
    output reg [16-1:0]          out,          // FP16 larger one
    output reg [$clog2(NUM)-1:0] larger_index  // out 对应的索引(A_index 或 B_index)
);

    reg A_mag_is_larger;
    always @(*) begin
        if (B[14:10] > A[14:10])
            A_mag_is_larger <= 0;
        else
            if (B[14:10] < A[14:10])
                A_mag_is_larger <= 1;
            else
                A_mag_is_larger <= (B[9:0] >= A[9:0]) ? 0 : 1;
    end

    always @(*) begin
        if (A == B) begin
            out          = A;
            larger_index = (A_index < B_index) ? A_index : B_index;
        end
        else case ({A[15], B[15]})
            2'b01: begin out =      A; larger_index = A_index;       end
            2'b10: begin out =      B; larger_index = B_index;       end
            2'b11: begin out         = A_mag_is_larger ? B       :   A      ;
                        larger_index = A_mag_is_larger ? B_index :   A_index; end
          default: begin out         = A_mag_is_larger ? A       :   B      ;
                        larger_index = A_mag_is_larger ? A_index :   B_index; end
        endcase
    end

endmodule
