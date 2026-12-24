`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// filter_s2_cal_a.v —— 阶段 2 的第一步:对每个 pattern,把它名下的全部平方累加组求和。
//   由 filter_s2_top 例化(实例 u_s2_cal_a);例化 common_fp_appx_fp20addfp20_out_fp20_comb u_add1(组合加法)。
//
//   u_acc25_buf 里第 p 个 pattern 占从地址 p × Filter_Pattern_cycle_in_Group(40)起的连续 40 组,
//   p = 0..Filter_Pattern_Num-1。
//   读一遍:start 后每拍发一个读地址,不停顿(rd_en = rd_working,rd_addr = rd_pattern_cnt × 40 + rd_group_cnt)。
//   算一遍:每来一个 dat_in_vld 累加一次(cal_group_cnt / cal_pattern_cnt 与读侧的两个计数器同构,只是由
//           dat_in_vld 推进);一个 pattern 的 40 组加完,把和存进 A_out 的第 p 段(每段 MAX_FP_DW 位)。
//   start 那一拍把 A_out 清零;全部 pattern 算完后一拍 done,working 清零。
//   A_out 在 done 之后保持不变,filter_s2_compare 一直用它。
//-----------------------------------------------------------------

module filter_s2_cal_a #(
    parameter Filter_Pattern_Num            = `Filter_Pattern_Num,             // pattern 个数(10)
    parameter Filter_Pattern_cycle_in_Group = `Filter_Pattern_cycle_in_Group,  // 每个 pattern 几组(40),也是读地址的 pattern 步长
    parameter MAX_FP_DW                     = `MAX_FP_DW,                      // Filter 内部 FP20 的位宽(20)
    parameter log2_CONV1D_MAX_OUT_NUM       = `log2_CONV1D_MAX_OUT_NUM         // rd_addr 的位宽(9)
)
(
    input                                         clk,         // 时钟
    input                                         rst_n,       // 复位,低有效

    input                                         start,       // 1 拍脉冲(S2 的 start);同拍把 A_out 清零
    output reg                                    working,     // start 置 1、done 清 0;filter_s2_top 用它分 u_acc25_buf 读口
    output reg                                    done,        // 全部 pattern 加完后一拍的单拍;启动 cal_B 和 compare

    output                                        rd_en,       // = rd_working,每拍一个地址不停顿
    output     [log2_CONV1D_MAX_OUT_NUM-1:0]      rd_addr,     // pattern 号 × 40 + 组号
    input      [MAX_FP_DW-1:0]                    dat_in,      // 读回的一组平方和(FP20)
    input                                         dat_in_vld,  // rd_en 后 1 拍;每来一个累加一次

    output reg [MAX_FP_DW*Filter_Pattern_Num-1:0] A_out        // 每个 pattern 一段 FP20 和,第 p 段在 [20p+:20];done 后保持
);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;

//////////////////////////  read A   /////////////////////////////////////
reg  rd_working;
wire rd_done;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rd_working <= 1'b0;
    else
        if (start)
            rd_working <= 1'b1;
        else
            if (rd_done)
                rd_working <= 1'b0;

reg  [32-1:0] rd_group_cnt;
wire          rd_group_cnt_will_update_now = rd_working;
wire          rd_group_cnt_is_max_now = (rd_group_cnt == Filter_Pattern_cycle_in_Group - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rd_group_cnt <= 0;
    else
        if (rd_group_cnt_will_update_now)
        begin
            if (rd_group_cnt_is_max_now)
                rd_group_cnt <= 0;
            else
                rd_group_cnt <= rd_group_cnt + 1;
        end

reg  [32-1:0] rd_pattern_cnt;
wire          rd_pattern_cnt_will_update_now = rd_group_cnt_will_update_now & rd_group_cnt_is_max_now;
wire          rd_pattern_cnt_is_max_now = (rd_pattern_cnt == Filter_Pattern_Num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rd_pattern_cnt <= 0;
    else
        if (rd_pattern_cnt_will_update_now)
        begin
            if (rd_pattern_cnt_is_max_now)
                rd_pattern_cnt <= 0;
            else
                rd_pattern_cnt <= rd_pattern_cnt + 1;
        end

assign rd_done = rd_pattern_cnt_will_update_now & rd_pattern_cnt_is_max_now;
assign rd_en = rd_working;
assign rd_addr = rd_pattern_cnt * Filter_Pattern_cycle_in_Group + rd_group_cnt;

//////////////////////////  cal A   /////////////////////////////////////
reg  cal_working;
wire cal_done;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        cal_working <= 1'b0;
    else
        if (start)
            cal_working <= 1'b1;
        else
            if (cal_done)
                cal_working <= 1'b0;

reg  [32-1:0] cal_group_cnt;
wire          cal_group_cnt_will_update_now = cal_working & dat_in_vld;
wire          cal_group_cnt_is_max_now = (cal_group_cnt == Filter_Pattern_cycle_in_Group - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        cal_group_cnt <= 0;
    else
        if (cal_group_cnt_will_update_now)
        begin
            if (cal_group_cnt_is_max_now)
                cal_group_cnt <= 0;
            else
                cal_group_cnt <= cal_group_cnt + 1;
        end

reg  [32-1:0] cal_pattern_cnt;
wire          cal_pattern_cnt_will_update_now = cal_group_cnt_will_update_now & cal_group_cnt_is_max_now;
wire          cal_pattern_cnt_is_max_now = (cal_pattern_cnt == Filter_Pattern_Num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        cal_pattern_cnt <= 0;
    else
        if (cal_pattern_cnt_will_update_now)
        begin
            if (cal_pattern_cnt_is_max_now)
                cal_pattern_cnt <= 0;
            else
                cal_pattern_cnt <= cal_pattern_cnt + 1;
        end

assign cal_done = cal_pattern_cnt_will_update_now & cal_pattern_cnt_is_max_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        done <= 0;
    else
        done <= cal_done;

///////////////////////////////////////////////////////////////////
reg load_new_data;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        load_new_data <= 1'b1;
    else
        if (cal_group_cnt_is_max_now & cal_group_cnt_will_update_now)
            load_new_data <= 1'b1;
        else
            if (cal_group_cnt_will_update_now)
                load_new_data <= 1'b0;


reg  [MAX_FP_DW-1:0] tp_memory;
reg  [MAX_FP_DW-1:0] adder_in_0;
reg  [MAX_FP_DW-1:0] adder_in_1;
wire [MAX_FP_DW-1:0] adder_out;
always @(*)
    adder_in_1 = dat_in;

always @(*)
    adder_in_0 = load_new_data ? 0 : tp_memory;

always @(posedge clk)
    if (cal_group_cnt_will_update_now)
        tp_memory <= adder_out;

common_fp_appx_fp20addfp20_out_fp20_comb u_add1
(
    .A   (adder_in_0),
    .B   (adder_in_1),
    .out (adder_out)
);

genvar i;
generate
    for (i = 0; i < Filter_Pattern_Num; i = i + 1)
    begin:out_index
        always @(posedge clk)
            if (start)
                A_out[MAX_FP_DW*i+:MAX_FP_DW] <= 0;
            else
                if (cal_group_cnt_is_max_now & cal_group_cnt_will_update_now & (cal_pattern_cnt == i))
                    A_out[MAX_FP_DW*i+:MAX_FP_DW] <= adder_out;

    end
endgenerate

endmodule
