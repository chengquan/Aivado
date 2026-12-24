`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// filter_s2_cal_b.v —— 阶段 2 的第二步:在每个 pattern 内做滑窗求和,把每个滑窗的和与索引送给 filter_s2_compare。
//   由 filter_s2_top 例化(实例 u_s2_cal_b,start = cal_A 的 done);例化 common_fp_appx_fp20addfp20_out_fp20_comb u_add1。
//
//   每个 pattern 有 Filter_Square_Acc_Num(39)个滑窗,第 w 个滑窗 = 该 pattern 的第 w、w+1 两组之和
//   (窗长 Filter_Square_Acc_factor = 2)。
//   读一遍:三层计数 rd_group_cnt(窗内第几组)→ rd_window_cnt(第几个滑窗)→ rd_pattern_cnt(第几个 pattern),
//           每拍一个地址 rd_pattern_cnt × 40 + rd_window_cnt + rd_group_cnt;rd_en / rd_addr 比计数器晚一拍。
//   算一遍:cal_* 三个计数器同构,由 dat_in_vld 推进;窗内最后一组到达的下一拍 B_out_vld = 1,同时给出
//           B_out         这个滑窗的和(FP20)
//           B_index       (pattern 号 × 40 + 滑窗号 + 1) × 25,16 位 —— 最后写回 DDR 的就是它
//           B_pattern_idx pattern 号(compare 用它选门限)
//   全部滑窗算完后一拍 done(只在模块内用来清 working)。
//
// ⚠ 地址和 B_index 里用 (Filter_Square_Acc_Num + 1) 充当「每个 pattern 的组数」,它与 Filter_Pattern_cycle_in_Group
//   (cal_A 用的那个)只是数值上都等于 40;B_index 里的 25 是写死的 Filter_Square_Num_in_Group。改宏时这里不会跟着变。
// ⚠ B_index 只有 16 位:默认参数下最大 (9 × 40 + 38 + 1) × 25 = 9975,装得下。
//-----------------------------------------------------------------

module filter_s2_cal_b #(
    parameter Filter_Pattern_Num       = `Filter_Pattern_Num,        // pattern 个数(10)
    parameter Filter_Square_Acc_Num    = `Filter_Square_Acc_Num,     // 每个 pattern 的滑窗数(39);它 + 1 被当成每个 pattern 的组数
    parameter Filter_Square_Acc_factor = `Filter_Square_Acc_factor,  // 窗长,单位是组(2)
    parameter MAX_FP_DW                = `MAX_FP_DW,                 // Filter 内部 FP20 的位宽(20)
    parameter log2_CONV1D_MAX_OUT_NUM  = `log2_CONV1D_MAX_OUT_NUM    // rd_addr 的位宽(9)
)
(
    input                                    clk,           // 时钟
    input                                    rst_n,         // 复位,低有效

    input                                    start,         // = cal_A 的 done
    output reg                               working,       // start 置 1、全部滑窗算完后一拍清 0;filter_s2_top 用它分读口

    output reg                               rd_en,         // = rd_working 打一拍
    output reg [log2_CONV1D_MAX_OUT_NUM-1:0] rd_addr,       // pattern 号 × 40 + 窗号 + 窗内组号,打一拍
    input      [MAX_FP_DW-1:0]               dat_in,        // 读回的一组平方和(FP20)
    input                                    dat_in_vld,    // rd_en 后 1 拍;每来一个累加一次

    output reg                               B_out_vld,     // 每个滑窗一拍:窗内最后一组到达的下一拍
    output reg [MAX_FP_DW-1:0]               B_out,         // 这个滑窗的和(FP20)
    output reg [16-1:0]                      B_index,       // (pattern 号 × 40 + 窗号 + 1) × 25,写回 DDR 的就是它
    output reg [32-1:0]                      B_pattern_idx  // pattern 号,compare 用它选门限
);
reg done;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;

//////////////////////////  read B   /////////////////////////////////////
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
wire          rd_group_cnt_is_max_now = (rd_group_cnt == Filter_Square_Acc_factor - 1);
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

reg  [32-1:0] rd_window_cnt;
wire          rd_window_cnt_will_update_now = rd_group_cnt_will_update_now & rd_group_cnt_is_max_now;
wire          rd_window_cnt_is_max_now = (rd_window_cnt == Filter_Square_Acc_Num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rd_window_cnt <= 0;
    else
        if (rd_window_cnt_will_update_now)
        begin
            if (rd_window_cnt_is_max_now)
                rd_window_cnt <= 0;
            else
                rd_window_cnt <= rd_window_cnt + 1;
        end

reg  [32-1:0] rd_pattern_cnt;
wire          rd_pattern_cnt_will_update_now = rd_window_cnt_will_update_now & rd_window_cnt_is_max_now;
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


always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rd_en <= 0;
    else
        rd_en <= rd_working;

always @(posedge clk)
    rd_addr <= rd_pattern_cnt * (Filter_Square_Acc_Num + 1) + rd_window_cnt + rd_group_cnt;


//////////////////////////  cal B   /////////////////////////////////////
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
wire          cal_group_cnt_is_max_now = (cal_group_cnt == Filter_Square_Acc_factor - 1);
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

reg  [32-1:0] cal_window_cnt;
wire          cal_window_cnt_will_update_now = cal_group_cnt_will_update_now & cal_group_cnt_is_max_now;
wire          cal_window_cnt_is_max_now = (cal_window_cnt == Filter_Square_Acc_Num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        cal_window_cnt <= 0;
    else
        if (cal_window_cnt_will_update_now)
        begin
            if (cal_window_cnt_is_max_now)
                cal_window_cnt <= 0;
            else
                cal_window_cnt <= cal_window_cnt + 1;
        end

reg  [32-1:0] cal_pattern_cnt;
wire          cal_pattern_cnt_will_update_now = cal_window_cnt_will_update_now & cal_window_cnt_is_max_now;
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

////////////////////////////////////////////////////////////////////////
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

always @(posedge clk)
    if (cal_group_cnt_is_max_now & cal_group_cnt_will_update_now)
        begin
            B_out      <= adder_out;
            B_index    <= (cal_pattern_cnt * (Filter_Square_Acc_Num + 1) + cal_window_cnt + 1) * 25;
            B_pattern_idx <= cal_pattern_cnt;
        end

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        B_out_vld <= 1'b0;
    else
        B_out_vld <= cal_group_cnt_is_max_now & cal_group_cnt_will_update_now;


endmodule
