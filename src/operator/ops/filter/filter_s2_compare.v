`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// filter_s2_compare.v —— 阶段 2 的第三步:把每个滑窗和与它所属 pattern 的门限比较,收集命中的索引并打包输出。
//   由 filter_s2_top 例化(实例 u_s2_compare,start = cal_A 的 done);每个 pattern 例化一个
//   common_fp_appx_fp20multfp20_out_fp20 u_mul(输出带一级寄存器的 FP20 乘法)。
//
//   门限:A_threshold[p] = A_in 的第 p 段 × FP20_factor。
//   比较:B_in_vld 那一拍,若 B_in > A_threshold[B_pattern_idx] 则命中,索引 = B_index。
//   打包:命中的索引依次存进 index_hold;第 TOUT 个命中到达的那一拍 out_index = {这个索引, index_hold}、
//         out_index_vld = 1。数满 Filter_Pattern_Num × Filter_Square_Acc_Num 个 B_in_vld 后一拍 done;
//         done 那一拍若还有不足 TOUT 个的尾巴(Tout_cnt ≠ 0),out_index_vld 再置 1 把它吐出去;out_last = done。
//   hit_num:start 清零,每命中一次加 1;下游用它算要写多少拍。
//
// ⚠ 大小比较是把两个 FP20 当无符号整数直接比。两边都是平方和(非负)时,这要求 FP20 的编码对非负数单调。
//   已证明(formal/AivadoFormal/Filter.lean 的 fp20_order):符号位都是 0、小的那个指数域不为 0 时,位型的次序就是数值的次序。
//   指数域为 0 的位型(运算件把它当 0)不在这条定理里。
// 尾拍只在 Tout_cnt ≠ 0 时才吐,推进 fifo 的拍数 = ceil(命中数 / TOUT)(formal/AivadoFormal/Filter.lean 的 pk_pushed_fixed)。
//   done 那一拍若无条件多吐一拍,命中数恰为 TOUT 的整数倍(含 0)时这一拍是多余的,下游不取它,
//   会留在索引 fifo 里排到下一次 S2 的最前面(同文件的 pk_residue)。
// ⚠ 索引宽度写死 16,而 index_hold / out_index 的拼接用的是 MAX_DAT_DW;两者现在恰好都是 16。
// ⚠ B_pattern_idx 是 32 位,只有低几位用来选门限。
//-----------------------------------------------------------------

module filter_s2_compare
#(
    parameter TOUT                  = 16,                   // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    parameter LOG2_TOUT             = $clog2(TOUT),            // log2(TOUT);除以 TOUT 都写成右移它
    parameter Filter_Pattern_Num    = `Filter_Pattern_Num,     // pattern 个数(10),每个一个门限乘法器
    parameter Filter_Square_Acc_Num = `Filter_Square_Acc_Num,  // 每个 pattern 的滑窗数(39);数满 pattern 数 × 它个后 done
    parameter MAX_DAT_DW            = `MAX_DAT_DW,             // index_hold 每段的位宽;与写死的 16 位索引恰好相等
    parameter MAX_FP_DW             = `MAX_FP_DW               // Filter 内部 FP20 的位宽(20)
)
(
    input                                         clk,            // 时钟
    input                                         rst_n,          // 复位,低有效

    input                                         start,          // = cal_A 的 done;清 hit_num、Tout_cnt、index_hold
    output reg                                    done,           // 全部滑窗比完后一拍的单拍(= out_last)

    input      [MAX_FP_DW-1:0]                    FP20_factor,    // 门限系数(FP20),每个 pattern 的门限 = A 段 × 它

    input      [MAX_FP_DW*Filter_Pattern_Num-1:0] A_in,           // cal_A 的 A_out,第 p 段 = pattern p 的总和
    input                                         B_in_vld,       // 每个滑窗一拍
    input      [MAX_FP_DW-1:0]                    B_in,           // 滑窗和(FP20),按无符号整数与门限比
    input      [16-1:0]                           B_index,        // 这个滑窗的 16 位索引,命中时收集
    input      [32-1:0]                           B_pattern_idx,  // 所属 pattern,用低位选门限

    output                                        out_index_vld,  // 凑满 TOUT 个命中那拍,或 done 那拍还有尾巴时
    output reg [16*TOUT-1:0]                      out_index,      // TOUT 个 16 位索引,先命中的在低位;组合。尾拍空着的 lane 是旧值或 0
    output                                        out_last,       // = done
    output reg [32-1:0]                           hit_num         // 命中个数,start 清零;下游用它算写几拍
);
reg working;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;

reg  [32-1:0] window_cnt;
wire          window_cnt_will_update_now = working & B_in_vld;
wire          window_cnt_is_max_now = (window_cnt == Filter_Square_Acc_Num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        window_cnt <= 0;
    else
        if (window_cnt_will_update_now)
        begin
            if (window_cnt_is_max_now)
                window_cnt <= 0;
            else
                window_cnt <= window_cnt + 1;
        end

reg  [32-1:0] pattern_cnt;
wire          pattern_cnt_will_update_now = window_cnt_will_update_now & window_cnt_is_max_now;
wire          pattern_cnt_is_max_now = (pattern_cnt == Filter_Pattern_Num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pattern_cnt <= 0;
    else
        if (pattern_cnt_will_update_now)
        begin
            if (pattern_cnt_is_max_now)
                pattern_cnt <= 0;
            else
                pattern_cnt <= pattern_cnt + 1;
        end

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        done <= 0;
    else
        done <= pattern_cnt_will_update_now & pattern_cnt_is_max_now;

wire [MAX_FP_DW-1:0] A_threshold[Filter_Pattern_Num-1:0];
genvar i;
generate
    for (i = 0; i < Filter_Pattern_Num; i = i + 1)
    begin:in_index

        common_fp_appx_fp20multfp20_out_fp20 u_mul
        (
            .clk (clk),
            .A   (A_in[MAX_FP_DW*i+:MAX_FP_DW]),
            .B   (FP20_factor),
            .out (A_threshold[i])
        );
    end
endgenerate


wire          hit_vld = (B_in_vld & (B_in > A_threshold[B_pattern_idx])) ? 1      : 0;
wire [16-1:0] hit_index = (B_in_vld & (B_in > A_threshold[B_pattern_idx])) ? B_index : 0;
wire          tp_out_last = done;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        hit_num <= 0;
    else
        if (start)
            hit_num <= 0;
        else
            if (hit_vld)
            begin
                if (tp_out_last)
                    hit_num <= 0;
                else
                    hit_num <= hit_num + 1;
            end


/////////////////////////////////// SEND OUT ///////////////////////////////////
reg  [LOG2_TOUT-1:0] Tout_cnt;
wire                 Tout_cnt_will_update_now = hit_vld;
wire                 Tout_cnt_is_max_now = (Tout_cnt == TOUT - 1) | tp_out_last;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        Tout_cnt <= 0;
    else
        if (start)
            Tout_cnt <= 0;
        else
            if (Tout_cnt_will_update_now)
            begin
                if (Tout_cnt_is_max_now)
                    Tout_cnt <= 0;
                else
                    Tout_cnt <= Tout_cnt + 1;
            end

reg [MAX_DAT_DW*(TOUT-1)-1:0] index_hold;
genvar j;
generate
    for (j = 0; j < TOUT - 1; j = j + 1)
    begin:out_dat
        always @(posedge clk)
            if (start)
                index_hold[MAX_DAT_DW*j+:MAX_DAT_DW] <= 0;
            else
                if (hit_vld & (j == Tout_cnt))
                    index_hold[MAX_DAT_DW*j+:MAX_DAT_DW] <= hit_index;
    end
endgenerate

always @(*) out_index    = {hit_index, index_hold[MAX_DAT_DW*(TOUT-1)-1:0]};
assign out_index_vld = (Tout_cnt_will_update_now & Tout_cnt_is_max_now) | (tp_out_last & (Tout_cnt != 0));
assign out_last = done;


endmodule
