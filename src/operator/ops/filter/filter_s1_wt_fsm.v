`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// filter_s1_wt_fsm.v —— Filter 阶段 1 的权重侧读节拍:决定哪一拍从权重缓冲(filter_s0_top 的 u_wt_buf)读哪一组。
//   由 filter_s1_top 例化(实例 u_s1_wt_fsm),不例化别的模块。
//
//   start 之后,只要 credit 不为 0,每拍读一组:rd_wt_en = 1、rd_wt_addr = Tin_cnt(第几个权重组,
//   0..wt_group_num-1);每个输出点把全部权重组从头读一遍,读满 Dat_Out_Num 个输出点后 working 清零。
//   credit 的规则与 filter_s1_dat_fsm.v 相同(见那个文件头)。
//
// ⚠ 本文件与 filter_s1_dat_fsm.v 是一对:working、credit_cnt、Tin_cnt、Out_cnt 四段逻辑逐行相同,只有输出不同。
//   两边由同一个 start 启动、吃同一个 credit_vld,靠「逻辑相同」保持逐拍同步 —— 改一个必须同样改另一个。
// ⚠ credit 的 2'b01 那一支同样拿 credit_cnt 和常数 CONV1D_credit_cnt 比(见 filter_s1_dat_fsm.v 文件头:已证明不影响 FIFO 不溢出)。
// ⚠ rd_wt_addr 的宽度是 ELEM_FILTER_WT_LOG2DEPTH,Tin_cnt 是 log2_CONV1D_MAX_WT_NUM 位,赋值时截断:
//   wt_group_num 大于权重缓冲深度时读地址回绕。
// ⚠ 端口 wt_num 没有被读。
//-----------------------------------------------------------------

module filter_s1_wt_fsm
#(
    parameter TOUT = 16,  // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    // Filter weight-BRAM address-width knob (threaded from elem_group / filter_shell).
    // Only the LOG2DEPTH (rd_wt_addr width) is needed here.
    // Default == global macro (zero regression).
    parameter ELEM_FILTER_WT_LOG2DEPTH = `log2_CONV1D_WT_DEPTH,    // u_wt_buf 地址位宽 = rd_wt_addr 的宽
    parameter CONV1D_credit_cnt        = `CONV1D_credit_cnt,       // u_fifo_in 深度(2);credit 初值 = 它 × wt_group_num × TOUT
    parameter log2_CONV1D_MAX_WT_NUM   = `log2_CONV1D_MAX_WT_NUM,  // 8;wt_num / wt_group_num / Tin_cnt 的位宽
    parameter log2_CONV1D_credit_cnt   = `log2_CONV1D_credit_cnt   // credit_cnt 位宽的一项(见 credit_cnt 的声明)
)
(
    input                                 clk,           // 时钟
    input                                 rst_n,         // 复位,低有效

    input                                 start,         // = linebuf_load_done:行缓冲装好的单拍;装 credit、置 working

    input  [32-1:0]                       Dat_Out_Num,   // 本片输出点数,读满这么多点后结束
    input  [log2_CONV1D_MAX_WT_NUM-1:0]   wt_num,        // 上层接 0(CSR v2 删了 Kx),没有被读
    input  [log2_CONV1D_MAX_WT_NUM-1:0]   wt_group_num,  // 每个输出点读几组(Tin_cnt 上限 + 1)

    input                                 credit_vld,    // u_fifo_in 被取走一拍,credit 加 wt_group_num × TOUT
    output                                rd_wt_en,      // = working 且 credit 不为 0,与 dat_fsm 的 rd_dat_en 逐拍相同
    output [ELEM_FILTER_WT_LOG2DEPTH-1:0] rd_wt_addr     // = Tin_cnt 截到 u_wt_buf 地址宽,第几个权重组
);
reg  working;
wire done;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;


// Tout 档位适配(与 filter_s1_dat_fsm 同一约束):credit_cnt 初值
//   = `CONV1D_credit_cnt*(wt_group_num*TOUT)，含因子 TOUT。T32 下
//   2*(8*32)=512 > 9bit(max 511),不加宽会截位成 0 → FSM_go=0 → 权重 FSM 永不启动
//   → MAC 读到零权重 → FP16_acc_out 恒 0。所以位宽 +$clog2(TOUT) 容纳 TOUT 因子。
//   T8/16 时多出的高位恒 0,数值不变。
reg  [log2_CONV1D_MAX_WT_NUM+log2_CONV1D_credit_cnt+$clog2(TOUT)-1:0] credit_cnt;
wire FSM_go = |credit_cnt;  // credit_cnt!=0

wire credit_cnt_decrease = working & FSM_go;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        credit_cnt <= CONV1D_credit_cnt;
    else
        if (start)
            credit_cnt <= CONV1D_credit_cnt * (wt_group_num * TOUT);
        else
            case ({credit_cnt_decrease, credit_vld})
                2'b01: begin if (credit_cnt != CONV1D_credit_cnt) credit_cnt <= credit_cnt + (wt_group_num * TOUT); end
                2'b10: credit_cnt <= credit_cnt - 1;
                2'b11: credit_cnt <= credit_cnt + (wt_group_num * TOUT) - 1;
            endcase

///////////////////////////////////////////////////////
assign rd_wt_en = working & FSM_go;
reg  [log2_CONV1D_MAX_WT_NUM-1:0] Tin_cnt;
wire                              Tin_cnt_will_update_now = working & FSM_go;
wire                              Tin_cnt_is_max_now = (Tin_cnt == wt_group_num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        Tin_cnt <= 0;
    else
        if (Tin_cnt_will_update_now)
        begin
            if (Tin_cnt_is_max_now)
                Tin_cnt <= 0;
            else
                Tin_cnt <= Tin_cnt + 1;
        end

reg  [32-1:0] Out_cnt;
wire          Out_cnt_will_update_now = Tin_cnt_will_update_now & Tin_cnt_is_max_now;
wire          Out_cnt_is_max_now = (Out_cnt == Dat_Out_Num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        Out_cnt <= 0;
    else
        if (Out_cnt_will_update_now)
        begin
            if (Out_cnt_is_max_now)
                Out_cnt <= 0;
            else
                Out_cnt <= Out_cnt + 1;
        end

assign rd_wt_addr = Tin_cnt;
assign done = Out_cnt_will_update_now & Out_cnt_is_max_now;

endmodule
