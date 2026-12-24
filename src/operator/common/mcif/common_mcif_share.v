//=================================================================
// common_mcif_share —— 几个算子共用一组 MCIF 通道(数据读 / 权重读 / 写)时的仲裁,放在算子外面。
//
// 谁例化它:group/matrix/matrix_group.v(ln / gemm / softmax / chpool 四个算子共用 matrix_mcif)、
//   group/elem/elem_group.v(elem / filter 共用 elem_mcif)。不例化别的模块。
//
// 规则(按客户号泛化;客户号越小优先级越高):
//   1. 放行。客户 i 的 CSR start(start_i,一拍)先进待放行位 pend_i;它在下面三条都满足的那一拍放行(launch_o 一拍):
//        · 有 start 或待放行;
//        · 除它自己以外没有客户在 working(它自己在 working 不挡 —— gemm 的 F2W / TRP 两个子功能前后衔接时就是这样);
//        · 同一拍没有更小号的客户被放行(working 要下一拍才起来,不这样会在同一拍放行两个)。
//      没放行的 start 留在 pend_i 里等。只挡新来的 start、不挡正在跑的,所以不会互相等死。
//   2. 总线归属。sel_i = working_i 且没有更小号的客户在 working —— 同一时刻最多一个 sel。
//      sel_i 的客户的请求 / 就绪 / pop 接到 MCIF,MCIF 回来的 rdy / vld / wr_rsp_complete 只给它;别的客户看到的全是 0。
//      读数据(*_rd_resp_pkt)不门控,广播给所有客户,靠 vld 区分。
//   3. 没有人占总线时三条通道全部静默(req = 0、rdy = 0)。IDLE_DRAIN_DAT / IDLE_DRAIN_WT = 1 时改成「收下并 pop」:
//      吃掉某个客户结束之后才到的读响应拍(matrix 的 TRP_DAT_IDLE_DRAIN / TRP_MODEHOLD 两个宏就是打开这两个参数,
//      为什么要它们见 matrix_group.v)。
//   权重读通道只连 HAS_WT 里为 1 的客户;其余客户的 c_wt_* 输出恒 0、输入不看。
//
// 包格式(与 matrix_mcif / elem_mcif 一致):
//   读请求  {len = 拍数 - 1 [LEN_W], 基址[32], 偏移[32]},MCIF 发 ARADDR = 基址 + 偏移。
//   读响应  一拍 AXI_DW 位;客户每收下一拍回一拍 *_rd_fifo_pop(归还 MCIF 的读 credit)。
//   写      命令与数据共用一个通道:最高位 1 = 命令 {1, 0…, 基址[32], nonposted, len, 偏移[32]},0 = 数据拍。
//           带 nonposted 的那条突发写完最后一拍时 MCIF 给一拍 wr_rsp_complete。
//=================================================================
module common_mcif_share #(
    parameter         N              = 2,        // 客户个数;客户号 0 优先级最高
    parameter         AXI_DW         = 128,      // 一拍读 / 写数据的位宽
    parameter         LEN_W          = 7,        // 包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter [N-1:0] HAS_WT         = {N{1'b0}},  // 哪些客户用权重读通道
    parameter         IDLE_DRAIN_DAT = 0,        // 1 = 没人占数据读通道时收下并 pop 迟到的响应拍
    parameter         IDLE_DRAIN_WT  = 0,        // 1 = 没有 HAS_WT 客户占权重读通道时同上
    parameter         RQ_W           = LEN_W + 64,               // 读请求包位宽(派生,不要覆盖)
    parameter         WR_W           = 2 + LEN_W + 32 + AXI_DW   // 写请求包位宽(派生,不要覆盖)
) (
    input                   clk,                // 时钟
    input                   rst_n,              // 复位,低有效
    // ---- 放行 ----
    input      [N-1:0]      start_i,            // 各客户 CSR 的 start,一拍
    output     [N-1:0]      launch_o,           // 放行后的启动,一拍;接各客户引擎的 start
    input      [N-1:0]      working_i,          // 各客户引擎的 working(launch 置、done 清)
    output     [N-1:0]      sel_o,              // 当前占总线的客户(独热或全 0),给调试和 done 选择用
    // ---- 客户侧:数据读 ----
    input      [N-1:0]      c_rd_req_vld,       // 读请求有效
    output     [N-1:0]      c_rd_req_rdy,       // = sel & MCIF 的 rdy
    input      [N*RQ_W-1:0] c_rd_req_pkt,       // 客户 i 占 [i*RQ_W +: RQ_W]
    output     [N-1:0]      c_rd_resp_vld,      // = sel & MCIF 的 vld
    input      [N-1:0]      c_rd_resp_rdy,      // 读响应就绪
    output     [AXI_DW-1:0] c_rd_resp_pkt,      // 读数据,广播
    input      [N-1:0]      c_rd_fifo_pop,      // 收下一拍回一拍
    // ---- 客户侧:权重读(只有 HAS_WT 客户) ----
    input      [N-1:0]      c_wt_req_vld,       // 读请求有效
    output     [N-1:0]      c_wt_req_rdy,       // = sel & HAS_WT & MCIF 的 rdy
    input      [N*RQ_W-1:0] c_wt_req_pkt,       // 客户 i 占 [i*RQ_W +: RQ_W]
    output     [N-1:0]      c_wt_resp_vld,      // = sel & HAS_WT & MCIF 的 vld
    input      [N-1:0]      c_wt_resp_rdy,      // 读响应就绪
    output     [AXI_DW-1:0] c_wt_resp_pkt,      // 权重数据,广播
    input      [N-1:0]      c_wt_fifo_pop,      // 收下一拍回一拍
    // ---- 客户侧:写 ----
    input      [N-1:0]      c_wr_req_vld,       // 写请求(命令 / 数据)有效
    output     [N-1:0]      c_wr_req_rdy,       // = sel & MCIF 的 rdy
    input      [N*WR_W-1:0] c_wr_req_pkt,       // 客户 i 占 [i*WR_W +: WR_W]
    output     [N-1:0]      c_wr_rsp_complete,  // = sel & MCIF 的 complete
    // ---- MCIF 侧 ----
    output                  m_rd_req_vld,       // 数据读请求
    input                   m_rd_req_rdy,
    output     [RQ_W-1:0]   m_rd_req_pkt,
    input                   m_rd_resp_vld,
    output                  m_rd_resp_rdy,
    input      [AXI_DW-1:0] m_rd_resp_pkt,
    output                  m_rd_fifo_pop,
    output                  m_wt_req_vld,       // 权重读请求
    input                   m_wt_req_rdy,
    output     [RQ_W-1:0]   m_wt_req_pkt,
    input                   m_wt_resp_vld,
    output                  m_wt_resp_rdy,
    input      [AXI_DW-1:0] m_wt_resp_pkt,
    output                  m_wt_fifo_pop,
    output                  m_wr_req_vld,       // 写请求
    input                   m_wr_req_rdy,
    output     [WR_W-1:0]   m_wr_req_pkt,
    input                   m_wr_rsp_complete
);

//=== 1. 放行 ==========================================================
reg  [N-1:0] pend_q;
reg  [N-1:0] go;
integer i, j;
always @(*) begin
    for (i = 0; i < N; i = i + 1) begin
        go[i] = start_i[i] | pend_q[i];
        for (j = 0; j < N; j = j + 1)
            if (j != i && working_i[j]) go[i] = 1'b0;     // 别的客户在跑
        for (j = 0; j < i; j = j + 1)
            if (go[j]) go[i] = 1'b0;                      // 同一拍更小号的已经放行
    end
end
assign launch_o = go;
always @(posedge clk or negedge rst_n)
    if (~rst_n) pend_q <= {N{1'b0}};
    else        pend_q <= (pend_q | start_i) & ~go;

//=== 2. 总线归属 ======================================================
reg [N-1:0] sel;
always @(*) begin
    for (i = 0; i < N; i = i + 1) begin
        sel[i] = working_i[i];
        for (j = 0; j < i; j = j + 1)
            if (working_i[j]) sel[i] = 1'b0;
    end
end
assign sel_o = sel;
wire [N-1:0] sel_wt = sel & HAS_WT;

//=== 3. 三条通道的复用(sel 至多一位为 1,用与-或) ======================
reg [RQ_W-1:0] rd_pkt, wt_pkt;
reg [WR_W-1:0] wr_pkt;
always @(*) begin
    rd_pkt = {RQ_W{1'b0}};
    wt_pkt = {RQ_W{1'b0}};
    wr_pkt = {WR_W{1'b0}};
    for (i = 0; i < N; i = i + 1) begin
        rd_pkt = rd_pkt | ({RQ_W{sel[i]}}    & c_rd_req_pkt[i*RQ_W +: RQ_W]);
        wt_pkt = wt_pkt | ({RQ_W{sel_wt[i]}} & c_wt_req_pkt[i*RQ_W +: RQ_W]);
        wr_pkt = wr_pkt | ({WR_W{sel[i]}}    & c_wr_req_pkt[i*WR_W +: WR_W]);
    end
end

wire dat_idle = ~|sel;
wire wt_idle  = ~|sel_wt;

assign m_rd_req_vld  = |(sel & c_rd_req_vld);
assign m_rd_req_pkt  = rd_pkt;
assign m_rd_resp_rdy = (IDLE_DRAIN_DAT && dat_idle) ? 1'b1          : |(sel & c_rd_resp_rdy);
assign m_rd_fifo_pop = (IDLE_DRAIN_DAT && dat_idle) ? m_rd_resp_vld : |(sel & c_rd_fifo_pop);
assign c_rd_req_rdy  = sel & {N{m_rd_req_rdy}};
assign c_rd_resp_vld = sel & {N{m_rd_resp_vld}};
assign c_rd_resp_pkt = m_rd_resp_pkt;

assign m_wt_req_vld  = |(sel_wt & c_wt_req_vld);
assign m_wt_req_pkt  = wt_pkt;
assign m_wt_resp_rdy = (IDLE_DRAIN_WT && wt_idle) ? 1'b1          : |(sel_wt & c_wt_resp_rdy);
assign m_wt_fifo_pop = (IDLE_DRAIN_WT && wt_idle) ? m_wt_resp_vld : |(sel_wt & c_wt_fifo_pop);
assign c_wt_req_rdy  = sel_wt & {N{m_wt_req_rdy}};
assign c_wt_resp_vld = sel_wt & {N{m_wt_resp_vld}};
assign c_wt_resp_pkt = m_wt_resp_pkt;

assign m_wr_req_vld      = |(sel & c_wr_req_vld);
assign m_wr_req_pkt      = wr_pkt;
assign c_wr_req_rdy      = sel & {N{m_wr_req_rdy}};
assign c_wr_rsp_complete = sel & {N{m_wr_rsp_complete}};

endmodule
