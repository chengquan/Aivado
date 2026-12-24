`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// filter_s2_acc25.v —— 平方累加:把 filter_s1_cal 送来的 FP20 平方值每 Filter_Square_Num_in_Group(25)个
//   求和成一组,把每组的和连同组号送出去(filter_ctrl_top 用它们写 u_acc25_buf)。
//   由 filter_ctrl_top 例化(实例 u_s2_acc25);例化 common_fp_appx_fp20addfp20_out_fp20_comb u_add1(组合加法)。
//
// ⚠ 文件名带 S2,但它不属于阶段 2:start 接的是 Filter_S0_start,吃的是之后各次 S1 的输出。
//
//   start 置 working;working 期间每个 square_in_vld 记一个输入:
//     square_total_cnt     一共收了几个;数满 Filter_Total_Dat_In_Num(10000)个后一拍 done,working 清零;
//     square_in_group_cnt  组内第几个(0..24);
//     square_group_cnt     第几组(0..Filter_Square_Acc_Group_Num-1),也就是输出的 acc25_out_addr。
//   每组最后一个输入到达的下一拍:acc25_out_vld = 1,acc25_out_dat = 这一组的和,acc25_out_addr = 组号。
//   没有反压。
//
// ⚠ 累加本身(load_new_data、tp_memory)和 acc_out_vld 只看 square_in_vld,不看 working;三个计数器才看 working。
//   working 为 0 时进来的平方值会被加进 tp_memory 但不计数。会不会有这种输入取决于软件的启动顺序,未验证。
// ⚠ start 只置 working,不清三个计数器(它们数满 Filter_Total_Dat_In_Num 才回 0)。所以一次 S0 之后各片 S1 的输出点总数
//   必须正好是 Filter_Total_Dat_In_Num(10000);少了的话,下一次运算的分组从半中间接着数(按代码推断,没有仿真)。
// ⚠ acc_out_addr 声明成 MAX_FP_DW(20)位,装的是 log2_CONV1D_MAX_OUT_NUM(9)位的组号;赋给端口时截断,
//   结果不受影响。
// ⚠ square_in_group_cnt 的位宽借用了 log2_CONV1D_MAX_WT_NUM(8 位),与权重个数无关,只是够装 0..24。
// ⚠ 输出口 working、done 在 filter_ctrl_top 里没有读者(接到 acc25_working / acc25_done 两根没人读的线上)。
//   有意留着:把它们改成内部寄存器行为不变,但「全算子」配置的综合网表会变
//   (约 10 个 LUT 的函数不同,各模块的 LUT 个数不变)。记录见 docs/rtl-cleanup/2026-11-18/D-02_ElementWise.md 开头。
//-----------------------------------------------------------------

module filter_s2_acc25 #(
    parameter Filter_Square_Acc_Group_Num = `Filter_Square_Acc_Group_Num,  // 一共几组(400),组号 0..它-1
    parameter Filter_Square_Num_in_Group  = `Filter_Square_Num_in_Group,   // 每组几个平方值(25)
    parameter Filter_Total_Dat_In_Num     = `Filter_Total_Dat_In_Num,      // 一共收几个平方值(10000),收满后 done
    parameter MAX_FP_DW                   = `MAX_FP_DW,                    // Filter 内部 FP20 的位宽(20)
    parameter log2_CONV1D_MAX_OUT_NUM     = `log2_CONV1D_MAX_OUT_NUM,      // 组号(u_acc25_buf 地址)的位宽(9)
    parameter log2_CONV1D_MAX_WT_NUM      = `log2_CONV1D_MAX_WT_NUM        // 只借来当组内计数器的位宽(8)
)
(
    input                                    clk,             // 时钟
    input                                    rst_n,           // 复位,低有效

    input                                    start,           // = Filter_S0_start,置 working
    output reg                               working,         // working / done:模块外没有读者,有意留着,见文件头
    output reg                               done,            // 收满 Filter_Total_Dat_In_Num 个后一拍的单拍

    input      [MAX_FP_DW-1:0]               square_in_dat,   // 一个输出点的 FP20 平方(来自 filter_s1_cal)
    input                                    square_in_vld,   // 每个输出点一拍

    output     [log2_CONV1D_MAX_OUT_NUM-1:0] acc25_out_addr,  // 组号 0..399,作 u_acc25_buf 的写地址
    output     [MAX_FP_DW-1:0]               acc25_out_dat,   // 这一组 25 个平方值的和(FP20)
    output                                   acc25_out_vld    // 每组最后一个到达后一拍的单拍,作 u_acc25_buf 的写使能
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

reg  [32-1:0] square_total_cnt;
wire          square_total_cnt_will_update_now = square_in_vld & working;
wire          square_total_cnt_is_max_now = (square_total_cnt == Filter_Total_Dat_In_Num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        square_total_cnt <= 0;
    else
        if (square_total_cnt_will_update_now)
        begin
            if (square_total_cnt_is_max_now)
                square_total_cnt <= 0;
            else
                square_total_cnt <= square_total_cnt + 1;
        end

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        done <= 0;
    else
        done <= square_total_cnt_will_update_now & square_total_cnt_is_max_now;

///////////////////////////////////////////////////////////////

reg  [log2_CONV1D_MAX_WT_NUM-1:0] square_in_group_cnt;
wire                              square_in_group_cnt_will_update_now = square_in_vld & working;
wire                              square_in_group_cnt_is_max_now = (square_in_group_cnt == Filter_Square_Num_in_Group - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        square_in_group_cnt <= 0;
    else
        if (square_in_group_cnt_will_update_now)
        begin
            if (square_in_group_cnt_is_max_now)
                square_in_group_cnt <= 0;
            else
                square_in_group_cnt <= square_in_group_cnt + 1;
        end

reg  [log2_CONV1D_MAX_OUT_NUM-1:0] square_group_cnt;
wire                               square_group_cnt_will_update_now = square_in_group_cnt_will_update_now & square_in_group_cnt_is_max_now;
wire                               square_group_cnt_is_max_now = (square_group_cnt == Filter_Square_Acc_Group_Num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        square_group_cnt <= 0;
    else
        if (square_group_cnt_will_update_now)
        begin
            if (square_group_cnt_is_max_now)
                square_group_cnt <= 0;
            else
                square_group_cnt <= square_group_cnt + 1;
        end

reg load_new_data;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        load_new_data <= 1'b1;
    else
        if (square_in_group_cnt_is_max_now & square_in_vld)
            load_new_data <= 1'b1;
        else
            if (square_in_vld)
                load_new_data <= 1'b0;


reg  [MAX_FP_DW-1:0] tp_memory;
reg  [MAX_FP_DW-1:0] adder_in_0;
reg  [MAX_FP_DW-1:0] adder_in_1;
wire [MAX_FP_DW-1:0] adder_out;
always @(*)
    adder_in_1 = square_in_dat;

always @(*)
    adder_in_0 = load_new_data ? 0 : tp_memory;

always @(posedge clk)
    if (square_in_vld)
        tp_memory <= adder_out;

common_fp_appx_fp20addfp20_out_fp20_comb u_add1
(
    .A   (adder_in_0),
    .B   (adder_in_1),
    .out (adder_out)
);

reg                 acc_out_vld;
reg [MAX_FP_DW-1:0] acc_out;
reg [MAX_FP_DW-1:0] acc_out_addr;
always @(posedge clk)
begin
    acc_out      <= adder_out;
    acc_out_addr <= square_group_cnt;
end

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        acc_out_vld <= 1'b0;
    else
        acc_out_vld <= square_in_group_cnt_is_max_now & square_in_vld;

assign acc25_out_addr = acc_out_addr;
assign acc25_out_dat = acc_out     ;
assign acc25_out_vld = acc_out_vld ;

endmodule
