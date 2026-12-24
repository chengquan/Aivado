`include "MATRIX_defines.vh"

//=================================================================
// mx_dma_rd —— GEMM 的 MX 档的读 DMA:发读请求(激活、权重流,一组 token 一遍),把读响应的握手分给激活 / 权重两边。
//   上级:mx_shell(实例 u_dma_rd)。下级:无。
//   主要参数:ROWS(阵列行数 = 一组最多几个 token)、log2_AXI_BURST_LEN(请求包里拍数字段的位宽,宏)。
//
//   DRAM 布局(一拍 = 256 位 = 32 字节):
//     激活:token t 的第 g 组(16 个通道,一拍)在 act_base + t·act_tstride + g·act_gstride。
//           act_gstride = 32 时一个 token 的激活连续,按突发读;否则一组一拍地读(特征图布局 [C/16][T][16])。
//     权重:N 行首尾相接,整个权重流 wt_beats 拍从 wt_base 连续读;每组 token 从头读一遍(组内 ROWS 个 token 共用这一遍)。
//   请求次序:token 按 ROWS 个一组(最后一组可以不满),第一组每个 token 的激活 → 整个权重流 → 第二组每个 token 的激活 → …。
//     不等响应,连续发,受 MCIF credit 节流(rd_req_rdy)。分组与 mx_fsm、mx_post 相同。
//     连续读时一笔突发不跨 4 KB 边界,最多 128 拍;rd_req_pkt = {拍数 - 1, 32 位地址, 32'd0}。
//   读响应:按请求的次序回来。激活阶段(phase_act)在量化器收拍时(act_rdy)收;
//     权重阶段(phase_wt)在输出 FIFO 有余量时(wt_rdy)收 —— 流水里没有反压,入口这一处信用就是全部的流控。
//
//   RD_DW = 512(一拍读 512 位 = 64 字节):权重流按 64 字节一拍读(缩放拍只用低 256 位,两个 256 位数据拍并成一拍,
//     布局见 models/mx/mx_gemv_ref.py 的 pack_weights(dw=512))。激活还是一组一拍 32 字节(量化器一拍收 16 个 FP16):
//     连续时(act_gstride = 32)按 64 字节的突发读,首地址落在 64 字节的哪一半就从哪一半起;不连续时一组一笔。
//     每笔请求记一项 {起始半拍, 32 字节拍数} 进 FIFO(读响应按请求的次序回来);收响应时按它把一个 64 字节拍拆成一个或两个
//     32 字节的激活拍交给量化器(act_half 指当前是哪一半),最后一个要用的半拍收下时才收下这个 64 字节拍。
//
//   文件结构:1. 读请求发生器  2. 读响应的握手  3. 激活的半拍号(RD_DW = 512)
//=================================================================
module mx_dma_rd
#(
    parameter ROWS               = 1,                   // 阵列行数
    parameter KMAX_LOG2          = 13,                  // K 的上限 2^KMAX_LOG2(mx_shell 传下来)
    parameter RD_DW              = 256,                 // 一拍读几位:256,或 512
    parameter AW                 = KMAX_LOG2 - 3,       // 一个 token 的激活拍数 K/16 的位数(派生)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN  // 请求包里「拍数 - 1」字段的位宽(宏,7)
)
(
    input                              clk,          // 算子时钟
    input                              rst_n,        // 异步复位,低有效
    input                              go,           // 一拍:本次调用开始(mx_fsm)

    // ---- 配置(mx_fsm 锁存)----
    input  [31:0]                      act_base,     // 激活首地址
    input  [31:0]                      wt_base,      // 权重流首地址
    input  [31:0]                      act_gstride,  // 激活组距;32 = 连续,按突发读
    input  [31:0]                      act_tstride,  // 激活 token 距
    input  [15:0]                      nt,           // token 数(>= 1)
    input  [AW-1:0]                    act_beats,    // 一个 token 的激活拍数
    input  [31:0]                      wt_beats,     // 整个权重流的拍数

    // ---- MCIF 读请求 ----
    output                             rd_req_vld,   // 读请求有效
    input                              rd_req_rdy,   // MCIF 收下读请求(受 credit 节流)
    output [log2_AXI_BURST_LEN+64-1:0] rd_req_pkt,   // {突发拍数 - 1, 32 位地址, 32'd0}

    // ---- MCIF 读响应 ----
    input                              rd_resp_vld,  // 读数据有效(数据 rd_resp_pkt 由 mx_shell 直接连到各层)
    output                             rd_resp_rdy,  // 收下这一拍
    input                              phase_act,    // mx_fsm:这一拍是激活
    input                              phase_wt,     // mx_fsm:这一拍是权重
    input                              act_rdy,      // mx_core_quant:正在收激活拍
    input                              wt_rdy,       // mx_post:输出 FIFO 有余量(信用)
    output                             act_hs,       // 收下一个激活拍
    output                             wt_hs,        // 收下一个权重拍
    output                             act_half      // RD_DW = 512:当前激活拍在 64 字节的高半(1)还是低半(0);256 时恒 0
);

localparam L  = log2_AXI_BURST_LEN;
localparam RW = (ROWS > 1) ? $clog2(ROWS) : 1;  // 组内行号位宽

//=== 1. 读请求发生器 ========================================================
localparam RQ_IDLE = 2'd0, RQ_ACT = 2'd1, RQ_WT = 2'd2;
reg [1:0]    rq_st;
reg [15:0]   rq_tok;    // 正在发第几个 token(激活)/ 这一组的最后一个 token(权重流)
reg [RW-1:0] rq_r;      // 这个 token 是组里第几个
reg [31:0]   rq_addr;   // 下一笔的地址
reg [31:0]   rq_rem;    // 这一段(一个 token 的激活或整个权重流)还剩几拍
reg [31:0]   rq_tbase;  // 这个 token 的激活首地址

localparam BSH = (RD_DW == 512) ? 6 : 5;   // 一拍的字节数的 log2
//   RD_DW = 512 时激活一拍一笔(半拍的地址各不相同),权重流连续读
wire       rq_contig   = (rq_st == RQ_WT) | ((RD_DW == 256) & (act_gstride == 32'd32));
//   RD_DW = 512 的连续激活:按 64 字节的突发读。o = 首地址在 64 字节里的哪一半;need = 剩下的 32 字节拍要几个 64 字节拍;
//   这一笔读 n64 个(不跨 4 KB),推进 adv32 个 32 字节拍(读到头时就是剩下的全部,否则 2·n64 − o)
wire        a512   = (RD_DW == 512) & (rq_st == RQ_ACT) & (act_gstride == 32'd32);
wire        a_o    = rq_addr[5];
wire [31:0] a_need = ({31'd0, a_o} + rq_rem + 32'd1) >> 1;
wire [7:0]  a_4k   = 8'd64 - {2'b0, rq_addr[11:6]};
wire [7:0]  a_n64  = (a_need < {24'b0, a_4k}) ? a_need[7:0] : a_4k;
wire [31:0] a_adv  = (a_need < {24'b0, a_4k}) ? rq_rem : ({23'd0, a_n64, 1'b0} - {31'd0, a_o});
wire [7:0] to4k        = (RD_DW == 512) ? 8'd64 - {2'b0, rq_addr[11:6]}     // 到 4KB 边界还有几拍(1..64)
                                        : 8'd128 - {1'b0, rq_addr[11:5]};  //                     (1..128)
wire [7:0] rq_len0     = ~rq_contig ? 8'd1 : (rq_rem < {24'b0, to4k}) ? rq_rem[7:0] : to4k;
wire [7:0] rq_len      = a512 ? a_n64 : rq_len0;                 // 这一笔的总线拍数
wire [31:0] rq_adv     = a512 ? a_adv : {24'b0, rq_len0};       // 这一笔推进几个(rq_rem 的单位)拍
wire       rq_hs       = rd_req_vld & rd_req_rdy;
wire       rq_lastreq  = (rq_rem == rq_adv);
wire       rq_more     = (rq_tok + 16'd1 < nt);                                // 后面还有 token
wire       rq_grp_full = ({{(16-RW){1'b0}}, rq_r} == ROWS - 1) | ~rq_more;  // 这个 token 是组里最后一个

assign rd_req_vld = (rq_st != RQ_IDLE);
//   RD_DW = 512:地址取到 64 字节对齐(激活拍的半拍号另记,见第 3 节;权重流本来就对齐)
wire [31:0] rq_addr_bus = (RD_DW == 512) ? {rq_addr[31:6], 6'd0} : rq_addr;
assign rd_req_pkt = {rq_len[L-1:0] - {{(L-1){1'b0}}, 1'b1}, rq_addr_bus, 32'd0};

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        rq_st    <= RQ_IDLE;
        rq_tok   <= 0;
        rq_r     <= 0;
        rq_addr  <= 0;
        rq_rem   <= 0;
        rq_tbase <= 0;
    end
    else if (go)
    begin
        rq_st    <= RQ_ACT;
        rq_tok   <= 16'd0;
        rq_r     <= 0;
        rq_tbase <= act_base;
        rq_addr  <= act_base;
        rq_rem   <= {{(32-AW){1'b0}}, act_beats};
    end
    else if (rq_hs)
    begin
        rq_rem  <= rq_rem - rq_adv;
        rq_addr <= rq_addr + (a512 ? (rq_adv << 5) : rq_contig ? ({24'b0, rq_len} << BSH) : act_gstride);
        if (rq_lastreq)
        begin
            if ((rq_st == RQ_ACT) & rq_grp_full)   // 这一组的激活发完:发整个权重流
            begin
                rq_st   <= RQ_WT;
                rq_addr <= wt_base;
                rq_rem  <= wt_beats;
            end
            else if (rq_more)                       // 组内下一个 token,或权重流发完、下一组的第一个 token:发它的激活
            begin
                rq_st    <= RQ_ACT;
                rq_tok   <= rq_tok + 16'd1;
                rq_r     <= (rq_st == RQ_ACT) ? rq_r + 1'b1 : {RW{1'b0}};
                rq_tbase <= rq_tbase + act_tstride;
                rq_addr  <= rq_tbase + act_tstride;
                rq_rem   <= {{(32-AW){1'b0}}, act_beats};
            end
            else
                rq_st <= RQ_IDLE;
        end
    end

//=== 2. 读响应的握手 ========================================================
wire cn_hs = rd_resp_vld & rd_resp_rdy;

wire act_last_half;  // RD_DW = 512:当前激活半拍是这个 64 字节拍里最后要用的一个(256 时恒 1)
assign rd_resp_rdy = (phase_act & act_rdy & act_last_half) | (phase_wt & wt_rdy);
//   激活:256 时一个响应拍一个激活拍;512 时每个半拍交给量化器算一个(收响应拍在最后一个半拍)
assign act_hs      = (RD_DW == 512) ? (rd_resp_vld & phase_act & act_rdy) : (cn_hs & phase_act);
assign wt_hs       = cn_hs & phase_wt;

//=== 3. 激活的半拍(RD_DW = 512)============================================
generate
    if (RD_DW == 512)
    begin: g_half
        // 每笔激活请求一项 {起始半拍 h0, 32 字节拍数 n};深度 256 >= 在途请求数(每笔至少一拍,MCIF 信用以拍计)
        reg  [8:0] hq [0:255];
        reg  [7:0] hq_wp, hq_rp;
        reg  [7:0] hk;                                   // 当前这笔已经交出几个半拍
        wire [8:0] hd   = hq[hq_rp];
        wire       h0   = hd[8];
        wire [7:0] hn   = hd[7:0];                       // 1 .. 128
        wire       last = (hk == hn - 8'd1);             // 这笔的最后一个半拍
        assign act_half      = h0 ^ hk[0];               // 一笔之内半拍交替
        assign act_last_half = act_half | last;
        always @(posedge clk or negedge rst_n)
            if (~rst_n)
            begin
                hq_wp <= 8'd0;
                hq_rp <= 8'd0;
                hk    <= 8'd0;
            end
            else if (go)
            begin
                hq_wp <= 8'd0;
                hq_rp <= 8'd0;
                hk    <= 8'd0;
            end
            else
            begin
                if (rq_hs & (rq_st == RQ_ACT))
                    hq_wp <= hq_wp + 8'd1;
                if (act_hs)
                begin
                    hk    <= last ? 8'd0 : hk + 8'd1;
                    hq_rp <= last ? hq_rp + 8'd1 : hq_rp;
                end
            end
        always @(posedge clk)
            if (rq_hs & (rq_st == RQ_ACT))
                hq[hq_wp] <= {rq_addr[5], rq_adv[7:0]};
    end
    else
    begin: g_nohalf
        assign act_half      = 1'b0;
        assign act_last_half = 1'b1;
    end
endgenerate

endmodule
