//=================================================================
// common_fp_fp16_argmax_tree —— NUM 路 FP16 取最大值,同时给出最大值是第几路;log2_NUM 级两两比较的树。
//   谁例化它:ops/softmax/softmax_s0_top(u_argmax)。它例化:common_fp_fp16_argmax_comb(每级 NUM/2^(i+1) 个)。
//   不 include 任何算子的宏头:NUM 的默认值写成字面 16,例化处都显式传。
//   DELAY 是一个字符串,每个字符对应树的一级:字符编码的最低位为 1(例如 "1")则这一级打一拍,否则组合直通;
//     最右边的字符对应最后一级。Softmax 用 `COMP_DELAY1 = "1111111"(每级都打拍 → 总延迟 log2_NUM 拍)。
//   没有 valid(调用者自己按延迟对齐);寄存器没有复位,rst_n 没有使用。
//   相等时的取舍(取 A 还是 B)由 common_fp_fp16_argmax_comb 决定,见那个文件。
//=================================================================

module common_fp_fp16_argmax_tree #
(
    parameter IN_DATA_WIDTH  = 16,           // 输入每路位宽(FP16 = 16)
    parameter OUT_DATA_WIDTH = 16,           // 输出位宽,应与 IN_DATA_WIDTH 相等
    parameter NUM            = 16,           // 比较的路数,须是 2 的幂;例化时 = TOUT
    parameter log2_NUM       = $clog2(NUM),  // log2(NUM),即树的级数
    parameter DELAY          = "1111"        // 每级是否打拍的字符串,见文件头
)
(
    input                            clk,    // 时钟
    input                            rst_n,  // 复位,低有效;没有使用(寄存器没有复位)
    input  [(IN_DATA_WIDTH*NUM)-1:0] i_dat,  // NUM 路 FP16,第 k 路在第 k 个 IN_DATA_WIDTH 位段
    output [OUT_DATA_WIDTH-1:0]      o_dat,  // 最大值(FP16);每级都打拍时比输入晚 log2_NUM 拍
    output [log2_NUM-1:0]            argmax  // 最大值是第几路,与 o_dat 同拍
);

wire [NUM*log2_NUM-1:0] all_index;

genvar k;
generate
    for (k = 0; k < NUM; k = k + 1)
    begin:index
        assign all_index[k*log2_NUM +: log2_NUM] = k;
    end
endgenerate

generate
        genvar i, j;
        for (i = 0; i < log2_NUM; i = i + 1)
        begin:loop_i
            wire [NUM/(2<<i)*IN_DATA_WIDTH-1:0] comp_A;
            wire [NUM/(2<<i)*IN_DATA_WIDTH-1:0] comp_B;
            wire [NUM/(2<<i)*IN_DATA_WIDTH-1:0] comp_out;
            wire [NUM/(2<<i)*log2_NUM-1:0]      A_index;
            wire [NUM/(2<<i)*log2_NUM-1:0]      B_index;
            wire [NUM/(2<<i)*log2_NUM-1:0]      larger_index;
            reg  [NUM/(2<<i)*IN_DATA_WIDTH-1:0] comp_out_buffered;
            reg  [NUM/(2<<i)*log2_NUM-1:0]      larger_index_buffered;

            if (i == 0)
                begin
                    assign {comp_A, comp_B} = i_dat;
                    assign {A_index, B_index} = all_index;
                end
            else
                begin
                    assign {comp_A, comp_B} = loop_i[i-1].comp_out_buffered;
                    assign {A_index, B_index} = loop_i[i-1].larger_index_buffered;
                end

            for (j = 0; j < NUM / (2 << i); j = j + 1)
            begin
                common_fp_fp16_argmax_comb
                #(
                    .NUM (NUM)
                )
                u_fp16_argmax_comb
                (
                    .A_index      (A_index[j*log2_NUM +: log2_NUM]),
                    .B_index      (B_index[j*log2_NUM +: log2_NUM]),
                    .A            (comp_A[j*IN_DATA_WIDTH +: IN_DATA_WIDTH]),
                    .B            (comp_B[j*IN_DATA_WIDTH +: IN_DATA_WIDTH]),
                    .out          (comp_out[j*IN_DATA_WIDTH +: IN_DATA_WIDTH]),
                    .larger_index (larger_index[j*log2_NUM +: log2_NUM])
                );
            end

            for (j = 0; j < NUM / (2 << i); j = j + 1)
            begin:BUF_COMP_OUT
                 if ( (DELAY >> (8 * (log2_NUM - i - 1))) & 1 )
                    begin
                        always @(posedge clk)
                        begin
                            comp_out_buffered[IN_DATA_WIDTH*j+:IN_DATA_WIDTH] <= comp_out[IN_DATA_WIDTH*j+:IN_DATA_WIDTH];
                            larger_index_buffered[log2_NUM*j+:log2_NUM]       <= larger_index[log2_NUM*j+:log2_NUM];
                        end
                    end
                else
                    begin
                        always @(*)
                        begin
                            comp_out_buffered[IN_DATA_WIDTH*j+:IN_DATA_WIDTH] = comp_out[IN_DATA_WIDTH*j+:IN_DATA_WIDTH];
                            larger_index_buffered[log2_NUM*j+:log2_NUM]       = larger_index[log2_NUM*j+:log2_NUM];
                        end
                    end
            end

        end

endgenerate
    assign o_dat = loop_i[log2_NUM-1].comp_out_buffered;
    assign argmax = loop_i[log2_NUM-1].larger_index_buffered;
endmodule
