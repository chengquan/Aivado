`include "ELEM_defines.vh"
//-----------------------------------------------------------------
// filter_s1_dat_fsm.v —— Filter 阶段 1 的数据侧读节拍:决定哪一拍从行缓冲读哪一组窗口、什么时候让行缓冲移位。
//   由 filter_s1_top 例化(实例 u_s1_dat_fsm),不例化别的模块。
//
//   start(= 行缓冲装好)之后,只要 credit 不为 0,每拍读一组:rd_dat_en = 1、rd_dat_addr = Tin_cnt。
//     Tin_cnt  当前输出点的第几个权重组,0..wt_group_num-1;
//     Out_cnt  第几个输出点,0..Dat_Out_Num-1。
//   一个输出点的最后一组读出的同一拍,line_shift_en = 1(行缓冲左移 1 个样本,即卷积步长固定为 1)。
//   最后一个输出点的最后一组读完,working 清零。
//
//   credit:start 时装 CONV1D_credit_cnt × wt_group_num × TOUT;每读一组减 1;credit_vld(下游 FIFO 被取走
//   一拍输出)加 wt_group_num × TOUT。含义见 filter_s1_top.v 文件头。
//
// ⚠ 本文件与 filter_s1_wt_fsm.v 是一对:working、credit_cnt、Tin_cnt、Out_cnt 四段逻辑逐行相同,只有输出不同
//   (这里出 rd_dat_en / rd_dat_addr / line_shift_en,那边出 rd_wt_en / rd_wt_addr)。两边由同一个 start 启动、
//   吃同一个 credit_vld,靠「逻辑相同」保持逐拍同步 —— 改一个必须同样改另一个。
// ⚠ 2'b01 那一支用 credit_cnt != CONV1D_credit_cnt(常数 2)当「未满」的判断,而满值是
//   CONV1D_credit_cnt × wt_group_num × TOUT。只有 credit_cnt 恰好等于 2 且这一拍没有读的时候才会少加一次。
//   working 期间走不到(credit 不为 0 就在读,走的是 2'b10 / 2'b11),所以它只在一片读完之后起作用,而下一片的 start 会重装;
//   对任意次序都有「credit + 已读组数 ≤ 2K + K × 已取走拍数」(K = wt_group_num × TOUT),u_fifo_in 至多 2 拍
//   (formal/AivadoFormal/Filter.lean 的 wc_inv / wc_fifo_le;仿真监视器 formal/cosim/lean_filter_monitor.v 逐拍核对)。
// ⚠ 端口 wt_num 没有被读(tap 数由 wt_group_num 决定)。输入口 slice_pos、Px 也没有被读。
// ⚠ 输出口 working、done、output_index(= Out_cnt)在 filter_s1_top 里没有读者(output_index 只接到 filter_s1_buf
//   一个没人读的输入口上)。slice_pos、Px 和这三个输出口是有意留着的:删掉它们行为不变,
//   但「全算子」配置的综合网表会变(差别出现在兄弟模块 filter_s1_wt_fsm 上,少 1 个 LUT);只恢复其中一半
//   (只留 working / done,或只留 slice_pos / Px / output_index)都不够。filter_s1_wt_fsm 没有对应的 working / done 输出口
//   (删掉不影响网表),所以这一对文件端口不对称,逻辑逐行相同。
//   记录见 docs/rtl-cleanup/2026-11-18/D-02_ElementWise.md 开头。
// ⚠ Tin_cnt 数的是权重组(上限 wt_group_num-1),不是组内的 tap;models/dse.py 的注释按这个名字引用它。
//-----------------------------------------------------------------

module filter_s1_dat_fsm
#(
    parameter TOUT                     = 16,                      // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    parameter CONV1D_credit_cnt        = `CONV1D_credit_cnt,         // u_fifo_in 深度(2);credit 初值 = 它 × wt_group_num × TOUT
    parameter log2_CONV1D_LINE_BUF_LEN = `log2_CONV1D_LINE_BUF_LEN,  // rd_dat_addr 的位宽
    parameter log2_CONV1D_MAX_WT_NUM   = `log2_CONV1D_MAX_WT_NUM,    // 8;wt_num / wt_group_num / Tin_cnt 的位宽
    parameter log2_CONV1D_credit_cnt   = `log2_CONV1D_credit_cnt     // credit_cnt 位宽的一项(见 credit_cnt 的声明)
)
(
    input                                     clk,           // 时钟
    input                                     rst_n,         // 复位,低有效

    input                                     start,         // = linebuf_load_done:行缓冲装好的单拍;装 credit、置 working
    output reg                                working,       // working / done / slice_pos / Px / output_index:模块外(或模块内)没有读者,有意留着,见文件头
    output                                    done,          // 最后一个点的最后一组读出那拍;没有读者,有意留着

    input      [1:0]                          slice_pos,          // 没有被读,有意留着
    input      [log2_CONV1D_MAX_WT_NUM-1:0]   Px,            // 没有被读,有意留着
    input      [32-1:0]                       Dat_Out_Num,   // 本片输出点数,读满这么多点后结束
    input      [log2_CONV1D_MAX_WT_NUM-1:0]   wt_num,        // 上层接 0(CSR v2 删了 Kx),没有被读
    input      [log2_CONV1D_MAX_WT_NUM-1:0]   wt_group_num,  // 每个输出点读几组(Tin_cnt 上限 + 1)

    input                                     credit_vld,    // u_fifo_in 被取走一拍,credit 加 wt_group_num × TOUT
    output     [32-1:0]                       output_index,  // = Out_cnt;只接到 filter_s1_buf 一个不读的口,有意留着
    output                                    rd_dat_en,     // = working 且 credit 不为 0,每拍读一组
    output     [log2_CONV1D_LINE_BUF_LEN-1:0] rd_dat_addr,   // = Tin_cnt,第几个权重组
    output                                    line_shift_en  // 一个点的最后一组读出那拍,行缓冲左移 1 个样本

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


// Tout 档位适配:credit_cnt 初值 = `CONV1D_credit_cnt*(wt_group_num*TOUT)，含因子 TOUT。
//   只用 log2_MAX_WT_NUM+log2_credit_cnt=9bit(max 511)的话,Tout32 时初值=2*8*32=512 溢出→截成0→
//   FSM_go=|credit_cnt=0→FSM 永不启动→S1 卡死。所以位宽 +$clog2(TOUT) 容纳 TOUT 因子。
//   Tout8 时多出的 3bit 高位恒0,数值不变。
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
//////////////////////////////////////////////////////////////////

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

assign output_index = Out_cnt       ;
assign rd_dat_en = working & FSM_go ;
assign rd_dat_addr = Tin_cnt        ;
assign done = Out_cnt_will_update_now & Out_cnt_is_max_now;

assign line_shift_en = Out_cnt_will_update_now;

endmodule
