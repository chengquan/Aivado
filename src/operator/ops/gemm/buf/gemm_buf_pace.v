`include "MATRIX_defines.vh"
`include "acc_dbg.vh"

//=================================================================
// gemm_buf_pace —— 给 FSM 的两路读请求发「放行」:credit 限流 + 权重块 / 激活遍交替节流。
//   上级:gemm_buf(实例 u_buf_pace)。无下级。
//   主要参数:S_FSM_CREDIT_NUM(credit 上限,= TOUT+1,与输出 FIFO 深度对应)、S_LOG2_FSM_CREDIT_NUM(计数器位宽)。
//
//   wt_blk_ahead(2 位)= 已读完、但激活还没用掉的权重块数:
//     rd_wt_blk_last_comb(一块的最后一行读握手)+1;rd_pass_last_comb(激活读完一遍,即用完一块)−1。
//     wt_go  = (ahead < 2)  & 有 credit —— 权重最多领先激活 2 块(阵列里两级权重暂存);
//     dat_go = (ahead != 0) & 有 credit —— 激活要等它这一遍用的那块权重先读完。
//   credit_cnt:初值 S_FSM_CREDIT_NUM(= TOUT+1)。激活读握手且 k_last_comb = 1(这次读会让累加器产出 C 的一行)−1;
//     credit_vld(输出 FIFO 出队一拍)+1,到上限不再加。为 0 时两路都不放行。
//   两个 *_go 是组合输出,gemm_buf_dat_ack / gemm_buf_wt_ack 把它与进各自的 rdy。buf_init 把两个计数器复位。
//   这两个计数器的不变式见 formal/AivadoFormal/Credit.lean(credit)与 WtSwitch.lean(领先 ≤ 2)。
//=================================================================
module gemm_buf_pace
#(
    parameter TOUT                  = 16,                    // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_FSM_CREDIT_NUM      = (TOUT + 1),               // credit 初值 = TOUT+1:在途加输出 FIFO 里最多这么多拍
    parameter S_LOG2_FSM_CREDIT_NUM = $clog2(S_FSM_CREDIT_NUM)  // = clog2(S_FSM_CREDIT_NUM),给 credit 计数器定宽
)
(
    input  clk,                  // 时钟
    input  rst_n,                // 复位,低有效
    input  buf_init,             // 每个 批 的 start:两个计数器同步复位
    input  rd_dat_vld,           // 激活读请求握手,与 rdy 同为 1 才算放行了一次
    input  rd_dat_rdy,           // 激活读请求握手,与 vld 同为 1 才算放行了一次
    input  k_last_comb,          // 当前这一遍是最后一个 k 组(每次读都出 C 的一行),组合
    input  credit_vld,           // 输出 FIFO 出队一拍,还一个 credit
    input  rd_pass_last_comb,    // 激活一遍最后一行的读握手那拍,组合
    input  rd_wt_blk_last_comb,  // 权重一块最后一行的读握手那拍,组合
    output dat_go,               // 1 = 放行激活读:权重已领先且 credit 不为 0
    output wt_go                 // 1 = 放行权重读:领先不到 2 块且 credit 不为 0
);
reg [1:0] wt_blk_ahead;  // 权重读比激活读领先的块数(0..2)
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wt_blk_ahead <= 2'd0;
    else if (buf_init)  // 每个 批 的 start 清零(正常走完的 批 本来就停在 0)
        wt_blk_ahead <= 2'd0;
    else
        case ({rd_wt_blk_last_comb, rd_pass_last_comb})
            2'b01: wt_blk_ahead <= wt_blk_ahead - 2'd1;
            2'b10: wt_blk_ahead <= wt_blk_ahead + 2'd1;
        endcase

reg  [S_LOG2_FSM_CREDIT_NUM:0] credit_cnt;
wire                           credit_go = |credit_cnt;  // 还有 credit

assign dat_go = (|wt_blk_ahead) & credit_go;  // 权重已领先 1 或 2 块:放行激活读
assign wt_go  = ~wt_blk_ahead[1] & credit_go;  // 权重领先不到 2 块:放行权重读

// 调试探针(只在定义 ACC_DBG 时引到 ILA):读请求 rdy 为 0 时,看是卡在 credit(credit_go)还是卡在领先计数(*_go)。
`ACC_DBG_PROBE wire dbg_bufInit  = buf_init;
`ACC_DBG_PROBE wire dbg_creditGo = credit_go;
`ACC_DBG_PROBE wire dbg_datChGo  = dat_go;
`ACC_DBG_PROBE wire dbg_wtChGo   = wt_go;
`ACC_DBG_PROBE wire dbg_cntBit0  = wt_blk_ahead[0];
`ACC_DBG_PROBE wire dbg_cntBit1  = wt_blk_ahead[1];

wire credit_cnt_decrease = rd_dat_vld & rd_dat_rdy & k_last_comb;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        credit_cnt <= S_FSM_CREDIT_NUM;
    else if (buf_init)  // 每个 批 的 start 复位成满 credit:上一个 op 若没把 credit 还满,残留的 0 会让读请求永远放不行
        credit_cnt <= S_FSM_CREDIT_NUM;
    else
        case ({credit_cnt_decrease, credit_vld})
        2'b01: begin if (credit_cnt != S_FSM_CREDIT_NUM) credit_cnt <= credit_cnt + 1; end
        2'b10: credit_cnt <= credit_cnt - 1;
        endcase

endmodule
