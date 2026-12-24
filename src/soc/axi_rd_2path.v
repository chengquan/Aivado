//-----------------------------------------------------------------
// axi_rd_2path.v —— 一个 512 位的只读主口拆到两条 256 位的读路上(multi-hp 研究,MX 算子读口 RD_DW = 512 时用)。
//
// 为什么:MX 算子的读口一拍 512 位 × 100 MHz = 6.4 GB/s。PS 的一个 HP 口(128 位 × 300 MHz)理论 4.8 GB/s、实测 4.69,
//   一个口不够;板上现成的那条 256 位路(axi_cdc256 → axi_dwconv → HP)是 256 位 × 100 MHz = 3.2 GB/s,两条正好 6.4。
//
// 做法:
//   · AR:上游的 512 位突发(len+1 拍,每拍 64 字节)轮流交给第 0 / 1 条路,在那条路上就是同一段地址、2·(len+1) 拍的 256 位突发
//     (字节连续,上游不跨 4 KB 下游也不跨)。只有那条路的接收 FIFO 还装得下整个突发(按 512 位的拍数预留)才收下,
//     所以下游的 RREADY 恒能给 1,两条路互不阻塞;每收一笔把 {路号, len} 记进次序 FIFO。
//   · R:每条路自己按序回数据,两拍 256 位拼成一拍 512 位(先来的是低半 = 低地址)压进本路的 FIFO;
//     出口按次序 FIFO 的队头从对应那条路的 FIFO 一拍一拍取,数到 len 给 RLAST,弹掉队头。
//     一条路在送当前突发时,另一条路可以把下一笔突发先收进自己的 FIFO —— 两条路并行,出口最快一拍一个 512 位拍。
//   · RID 恒 0。RRESP = 拼成这一拍的两拍 256 位里较重的那个(OKAY 0 < EXOKAY 1 < SLVERR 2 < DECERR 3,取数值大的),
//     跟数据一起进本路 FIFO:下游哪一拍报读错误,上游那一拍就报(2026-12-09 前恒 OKAY,吞掉错误 —— 和位宽转换器读错误
//     那一条是同一类,Lean 台账第 24 处;MX 的读 DMA 自己现在不看 RRESP,但上游能看到才谈得上处理)。
// 前提(MX 读 DMA 满足,仿真台检查):突发首地址 64 字节对齐、不跨 4 KB、len + 1 <= FIFO_DEPTH。
//
// 参数:FIFO_DEPTH 每条路的 FIFO 深度(512 位一项;默认 128 = 两笔 4 KB 突发),LOG2_FIFO_DEPTH 它的指针位宽,
//       ORD_DEPTH / LOG2_ORD_DEPTH 次序 FIFO 的深度(同时在途的突发数上限)。
//-----------------------------------------------------------------
module axi_rd_2path #(
     parameter integer FIFO_DEPTH      = 128
    ,parameter integer LOG2_FIFO_DEPTH = 7
    ,parameter integer ORD_DEPTH       = 8
    ,parameter integer LOG2_ORD_DEPTH  = 3
)(
     input              clk_i              // 时钟(SoC 100 MHz)
    ,input              rst_i              // 复位,高有效
    // ---- 上游:512 位只读主口(MX 的读 DMA)----
    ,input  [  3:0]     s_arid_i           // 读地址通道:事务 ID(不用)
    ,input  [ 31:0]     s_araddr_i         // 读地址通道:首拍地址(64 字节对齐)
    ,input  [  7:0]     s_arlen_i          // 读地址通道:512 位拍数 - 1
    ,input              s_arvalid_i        // 读地址通道:有效
    ,output             s_arready_o        // 读地址通道:就绪
    ,output [  3:0]     s_rid_o            // 读数据通道:恒 0
    ,output [511:0]     s_rdata_o          // 读数据通道:数据
    ,output [  1:0]     s_rresp_o          // 读数据通道:响应码 = 拼成这一拍的两拍下游响应里较重的那个
    ,output             s_rlast_o          // 读数据通道:突发末拍
    ,output             s_rvalid_o         // 读数据通道:有效
    ,input              s_rready_i         // 读数据通道:就绪
    // ---- 下游两条 256 位读路(各接一条 cdc256 → dwconv → HP 的链)----
    ,output [ 31:0]     m0_araddr_o        // 第 0 条路:首拍地址
    ,output [  7:0]     m0_arlen_o         // 第 0 条路:256 位拍数 - 1 = 2·(上游 len + 1) - 1
    ,output             m0_arvalid_o       // 第 0 条路:有效
    ,input              m0_arready_i       // 第 0 条路:就绪
    ,input  [255:0]     m0_rdata_i         // 第 0 条路:读数据
    ,input  [  1:0]     m0_rresp_i         // 第 0 条路:读响应码
    ,input              m0_rvalid_i        // 第 0 条路:读数据有效
    ,output             m0_rready_o        // 第 0 条路:就绪(预留保证恒能收)
    ,output [ 31:0]     m1_araddr_o        // 第 1 条路,同上
    ,output [  7:0]     m1_arlen_o
    ,output             m1_arvalid_o
    ,input              m1_arready_i
    ,input  [255:0]     m1_rdata_i
    ,input  [  1:0]     m1_rresp_i
    ,input              m1_rvalid_i
    ,output             m1_rready_o
);
    wire rst_n = ~rst_i;

    //=== 1. AR:轮流分路,按整笔预留接收 FIFO ===
    reg        sel_q;                                   // 下一笔给哪条路
    reg        m0_arv_q, m1_arv_q;
    reg [31:0] m0_araddr_q, m1_araddr_q;
    reg [ 7:0] m0_arlen_q, m1_arlen_q;
    reg [LOG2_FIFO_DEPTH:0] free0_q, free1_q;           // 每条路 FIFO 还没预留出去的项数(512 位一项)
    wire [8:0] need = {1'b0, s_arlen_i} + 9'd1;         // 这笔要几项
    wire ord_in_rdy;
    wire slot0 = ~m0_arv_q & (free0_q >= need);
    wire slot1 = ~m1_arv_q & (free1_q >= need);
    assign s_arready_o = rst_n & ord_in_rdy & (sel_q ? slot1 : slot0);
    wire ar_hs = s_arvalid_i & s_arready_o;
    wire pop0, pop1;                                    // 出口从第 0 / 1 条路的 FIFO 取走一项

    always @(posedge clk_i or posedge rst_i)
        if (rst_i) begin
            sel_q <= 1'b0; m0_arv_q <= 1'b0; m1_arv_q <= 1'b0;
            m0_araddr_q <= 32'd0; m1_araddr_q <= 32'd0; m0_arlen_q <= 8'd0; m1_arlen_q <= 8'd0;
            free0_q <= FIFO_DEPTH; free1_q <= FIFO_DEPTH;
        end else begin
            if (ar_hs) sel_q <= ~sel_q;
            if (ar_hs & ~sel_q) begin m0_arv_q <= 1'b1; m0_araddr_q <= s_araddr_i; m0_arlen_q <= {s_arlen_i[6:0], 1'b1}; end
            else if (m0_arready_i) m0_arv_q <= 1'b0;
            if (ar_hs &  sel_q) begin m1_arv_q <= 1'b1; m1_araddr_q <= s_araddr_i; m1_arlen_q <= {s_arlen_i[6:0], 1'b1}; end
            else if (m1_arready_i) m1_arv_q <= 1'b0;
            free0_q <= free0_q - ((ar_hs & ~sel_q) ? need[LOG2_FIFO_DEPTH:0] : 0) + (pop0 ? 1 : 0);
            free1_q <= free1_q - ((ar_hs &  sel_q) ? need[LOG2_FIFO_DEPTH:0] : 0) + (pop1 ? 1 : 0);
        end
    assign m0_araddr_o = m0_araddr_q; assign m0_arlen_o = m0_arlen_q; assign m0_arvalid_o = m0_arv_q;
    assign m1_araddr_o = m1_araddr_q; assign m1_arlen_o = m1_arlen_q; assign m1_arvalid_o = m1_arv_q;

    //=== 2. 次序 FIFO:{路号, len} ===
    wire       ord_vld;
    wire [8:0] ord_dout;
    wire       ord_pop;
    common_misc_hs_fifo #(.DATA_WIDTH(9), .FIFO_DEPTH(ORD_DEPTH), .log2_FIFO_DEPTH(LOG2_ORD_DEPTH)) u_ord_fifo (
        .clk(clk_i), .rst_n(rst_n),
        .data_in_vld(ar_hs), .data_in({sel_q, s_arlen_i}), .data_in_rdy(ord_in_rdy),
        .data_out_vld(ord_vld), .data_out(ord_dout), .data_out_rdy(ord_pop)
    );

    //=== 3. 每条路:两拍 256 位拼成一拍 512 位,进本路 FIFO ===
    reg          lo0_have, lo1_have;
    reg  [255:0] lo0_q, lo1_q;
    reg  [  1:0] lr0_q, lr1_q;                         // 低半那拍的响应码
    wire         f0_in_rdy, f1_in_rdy, f0_vld, f1_vld;
    wire [513:0] f0_dout, f1_dout;                     // {响应码, 高半, 低半}
    wire [  1:0] wr0 = (m0_rresp_i > lr0_q) ? m0_rresp_i : lr0_q;   // 两拍里较重的响应
    wire [  1:0] wr1 = (m1_rresp_i > lr1_q) ? m1_rresp_i : lr1_q;
    wire         push0 = m0_rvalid_i & m0_rready_o & lo0_have;
    wire         push1 = m1_rvalid_i & m1_rready_o & lo1_have;
    assign m0_rready_o = ~lo0_have | f0_in_rdy;        // 预留保证 f*_in_rdy 在要压的那拍为 1
    assign m1_rready_o = ~lo1_have | f1_in_rdy;
    always @(posedge clk_i or posedge rst_i)
        if (rst_i) begin lo0_have <= 1'b0; lo1_have <= 1'b0; lo0_q <= 256'd0; lo1_q <= 256'd0; lr0_q <= 2'd0; lr1_q <= 2'd0; end
        else begin
            if (m0_rvalid_i & m0_rready_o) begin lo0_have <= ~lo0_have; if (~lo0_have) begin lo0_q <= m0_rdata_i; lr0_q <= m0_rresp_i; end end
            if (m1_rvalid_i & m1_rready_o) begin lo1_have <= ~lo1_have; if (~lo1_have) begin lo1_q <= m1_rdata_i; lr1_q <= m1_rresp_i; end end
        end
    common_misc_hs_fifo #(.DATA_WIDTH(514), .FIFO_DEPTH(FIFO_DEPTH), .log2_FIFO_DEPTH(LOG2_FIFO_DEPTH)) u_fifo0 (
        .clk(clk_i), .rst_n(rst_n),
        .data_in_vld(push0), .data_in({wr0, m0_rdata_i, lo0_q}), .data_in_rdy(f0_in_rdy),
        .data_out_vld(f0_vld), .data_out(f0_dout), .data_out_rdy(pop0)
    );
    common_misc_hs_fifo #(.DATA_WIDTH(514), .FIFO_DEPTH(FIFO_DEPTH), .log2_FIFO_DEPTH(LOG2_FIFO_DEPTH)) u_fifo1 (
        .clk(clk_i), .rst_n(rst_n),
        .data_in_vld(push1), .data_in({wr1, m1_rdata_i, lo1_q}), .data_in_rdy(f1_in_rdy),
        .data_out_vld(f1_vld), .data_out(f1_dout), .data_out_rdy(pop1)
    );

    //=== 4. 出口:按次序 FIFO 的队头取 ===
    reg  [7:0] beat_q;                                 // 队头这笔已经送出的拍数
    wire       head = ord_dout[8];
    wire [7:0] head_len = ord_dout[7:0];
    assign s_rvalid_o = ord_vld & (head ? f1_vld : f0_vld);
    wire [513:0] hd   = head ? f1_dout : f0_dout;
    assign s_rdata_o  = hd[511:0];
    assign s_rlast_o  = (beat_q == head_len);
    assign s_rid_o    = 4'd0;
    assign s_rresp_o  = hd[513:512];
    wire   r_hs = s_rvalid_o & s_rready_i;
    assign pop0 = r_hs & ~head;
    assign pop1 = r_hs &  head;
    assign ord_pop = r_hs & s_rlast_o;
    always @(posedge clk_i or posedge rst_i)
        if (rst_i) beat_q <= 8'd0;
        else if (r_hs) beat_q <= s_rlast_o ? 8'd0 : beat_q + 8'd1;
endmodule
