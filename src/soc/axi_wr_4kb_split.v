//-----------------------------------------------------------------
// axi_wr_4kb_split.v —— AXI 写突发 4KB 边界拆分器(加速器 DMA 写出口专用)
//-----------------------------------------------------------------
// 为什么要拆:写突发也会跨 4KB 页边界。matrix 每次派发只写 1 个通道组(CHout=Tout → ch_bias 恒 0 →
//   写地址 = base + k*1024,恒 1024 对齐,不跨界);elem 残差加一次派发写【全部 D/Tout 个通道组】
//   (elem 的写回 u_wdma:ch_cnt_bias += feature_out_surface_stride = PIX*T = 32*T),token 数 T 不是 32 的倍数时
//   ch*32*T 不再 1024 对齐 → elem 的 1024B(32 拍×32B)写突发跨 4KB 页边界,违反 AXI。
//   ZCU102 的 256→128 降位器(dwconv/resizer)对跨界写突发行为未定义,会锁死整条 AXI 写通道
//   (CPU / 总线一起冻住;Genesys2 直连 256bit DDR3、无降位器,碰巧容忍)。
// 做法:与读拆分器对称,在加速器写出口把跨界 INCR 写突发按 4KB 边界切成多笔下游突发——
//   AW 逐段重发、W 数据流按段插 WLAST、B 响应吞掉中间段只在末段回上游(resp 取或)。
// 直通(改进清单 §22 的 (7)):不跨 4KB 的突发(和非 INCR 的)不进状态机,三个通道组合直连,
//   和一根线逐拍相同、不加拍;只有跨界的才锁存 AW、按段重发。若每一笔都先锁 AW(+1 拍)、W 等下游收下 AW 才放,
//   MobileNetV2 的逐层写回会慢约 1.6%。
//   直通时 W 在 AW 有效的那一拍起就放(AXI 允许 W 和 AW 同拍或更早到下游);AW 还没来时 W 先挡住——
//   不知道这一笔跨不跨界。上游(mcif_wr_1w)AW 不晚于 W,所以挡不到。
//   判据见 formal/cosim/run_wsplit.sh:直通笔的每一拍 m_* 与 s_* 逐位相同,跨界笔照旧拆对。
// 约束/假设(本平台全部成立,同读拆分器):
//   - 单笔在途(加速器 mcif_wr_1w 单写口,上游 resizer/xbar 链单笔锁定):直通笔的 B 回来之前不收下一笔 AW、不放下一笔 W;
//   - 地址已对齐到本级 beat(elem 写地址 32B 对齐 = 256bit beat 对齐);
//   - 只 INCR 需拆;非 INCR(加速器不发)走直通;
//   - WSTRB 全 1(mcif_wr_1w 硬编),分段后仍全 1,无需重算选通。
//-----------------------------------------------------------------
`timescale 1ns/1ps
module axi_wr_4kb_split
#(
     parameter integer DW  = 128   // 数据位宽(= DRAM_DW)
    ,parameter integer IDW = 4
)
(
     input               clk_i        // 时钟
    ,input               rst_i            // 复位,高有效
    // ---- slave:接加速器 DMA 写口(原始,可能跨界)----
    ,input  [IDW-1:0]    s_awid_i     // 写地址通道:事务 ID
    ,input  [31:0]       s_awaddr_i   // 写地址通道:首拍地址
    ,input  [7:0]        s_awlen_i    // 写地址通道:突发拍数 - 1
    ,input  [1:0]        s_awburst_i  // 写地址通道:突发类型
    ,input               s_awvalid_i  // 写地址通道:有效
    ,output              s_awready_o  // 写地址通道:就绪
    ,input  [DW-1:0]     s_wdata_i    // 写数据通道:数据
    ,input  [DW/8-1:0]   s_wstrb_i        // 写数据通道:字节选通
    ,input               s_wlast_i        // 上游整突发末拍;本件不据此定段末,仅消费
    ,input               s_wvalid_i       // 写数据通道:有效
    ,output              s_wready_o       // 写数据通道:就绪
    ,output [IDW-1:0]    s_bid_o          // 写响应通道:事务 ID
    ,output [1:0]        s_bresp_o        // 写响应通道:响应码
    ,output              s_bvalid_o       // 写响应通道:有效
    ,input               s_bready_i       // 写响应通道:就绪
    // ---- master:接 DRAM 仲裁器(合规,永不跨界)----
    ,output [IDW-1:0]    m_awid_o         // 写地址通道:事务 ID
    ,output [31:0]       m_awaddr_o       // 写地址通道:首拍地址
    ,output [7:0]        m_awlen_o        // 写地址通道:突发拍数 - 1
    ,output [1:0]        m_awburst_o      // 写地址通道:突发类型
    ,output              m_awvalid_o      // 写地址通道:有效
    ,input               m_awready_i      // 写地址通道:就绪
    ,output [DW-1:0]     m_wdata_o        // 写数据通道:数据
    ,output [DW/8-1:0]   m_wstrb_o        // 写数据通道:字节选通
    ,output              m_wlast_o   // 写数据通道:突发的最后一拍
    ,output              m_wvalid_o  // 写数据通道:有效
    ,input               m_wready_i  // 写数据通道:就绪
    ,input  [IDW-1:0]    m_bid_i     // 写响应通道:事务 ID
    ,input  [1:0]        m_bresp_i   // 写响应通道:响应码
    ,input               m_bvalid_i  // 写响应通道:有效
    ,output              m_bready_o  // 写响应通道:就绪
);

localparam integer LB = $clog2(DW/8);   // log2(每拍字节数)

// 状态:IDLE 等 AW;PASS = 直通笔的 AW 已收、等 W 收完和 B;AW / W / B = 拆分笔的三段(逐段循环)
localparam [2:0] ST_IDLE = 3'd0, ST_AW = 3'd1, ST_W = 3'd2, ST_B = 3'd3, ST_PASS = 3'd4;
reg [2:0]     st;
reg [IDW-1:0] id_q;
reg [1:0]     burst_q;
reg [31:0]    addr_q;    // 当前 chunk 起址(beat 对齐)
reg [8:0]     left_q;    // 剩余总拍数(1..256)
reg [7:0]     wcnt_q;    // 当前 chunk 内已发 W 拍数
reg [1:0]     bresp_q;   // 累积 BRESP(各段取或,末段回上游)
reg           pw_done_q; // 直通笔的 W 末拍已经收下(可能早于 AW 握手)

// ---- 入口判定(组合,看上游的 AW):INCR 且末拍越过本页 → 要拆
wire [13:0] s_end_ofs = {2'b0, s_awaddr_i[11:0]} + (({6'd0, s_awlen_i} + 14'd1) << LB);  // 页内起点 + 字节数
wire        s_cross   = (s_awburst_i == 2'b01) && (s_end_ofs > 14'h1000);
wire        pass_aw   = (st == ST_IDLE) && s_awvalid_i && ~s_cross;   // 这一拍是直通笔的 AW
wire        pass_on   = pass_aw || (st == ST_PASS);                   // 直通笔在途:三个通道直连

// ---- 拆分笔:到 4KB 边界还有多少拍(地址 beat 对齐 → 整除)
wire [12:0] bound_bytes = 13'h1000 - {1'b0, addr_q[11:0]};
wire [12:0] bound_beats = bound_bytes >> LB;
wire        do_split    = (burst_q == 2'b01) && ({4'd0, left_q} > bound_beats);
wire [8:0]  chunk_w     = do_split ? bound_beats[8:0] : left_q;
wire        last_chunk  = (chunk_w == left_q);
wire        w_seg_last  = (wcnt_q == chunk_w[7:0] - 8'd1);   // 本 chunk 末拍

wire        pass_w_hs   = pass_on && ~pw_done_q && s_wvalid_i && m_wready_i && s_wlast_i;   // 直通笔的 W 末拍握手
wire        pass_b_hs   = (st == ST_PASS) && m_bvalid_i && s_bready_i;

always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) begin
        st <= ST_IDLE; id_q <= {IDW{1'b0}}; burst_q <= 2'b01;
        addr_q <= 32'd0; left_q <= 9'd0; wcnt_q <= 8'd0; bresp_q <= 2'd0; pw_done_q <= 1'b0;
    end else begin
        if (pass_w_hs) pw_done_q <= 1'b1;
        case (st)
        ST_IDLE: if (s_awvalid_i && s_awready_o) begin
            if (s_cross) begin
                id_q <= s_awid_i; burst_q <= s_awburst_i;
                addr_q <= s_awaddr_i; left_q <= {1'b0, s_awlen_i} + 9'd1;
                wcnt_q <= 8'd0; bresp_q <= 2'd0;
                st <= ST_AW;
            end else
                st <= ST_PASS;
        end
        ST_PASS: if (pass_b_hs) begin       // B 只会在 W 收完之后来(AXI 从机的规矩)
            pw_done_q <= 1'b0;
            st <= ST_IDLE;
        end
        ST_AW: if (m_awvalid_o && m_awready_i) begin
            wcnt_q <= 8'd0;
            st <= ST_W;
        end
        ST_W: if (s_wvalid_i && s_wready_o) begin   // == m_wvalid & m_wready(本态透传)
            if (w_seg_last) st <= ST_B;
            else            wcnt_q <= wcnt_q + 8'd1;
        end
        ST_B: begin
            if (last_chunk) begin
                if (m_bvalid_i && s_bready_i) st <= ST_IDLE;   // 末段:回上游后收工
            end else if (m_bvalid_i) begin                     // 中间段:吞 B,进下一段
                bresp_q <= bresp_q | m_bresp_i;
                left_q  <= left_q - chunk_w;
                addr_q  <= addr_q + ({23'd0, chunk_w} << LB);
                st <= ST_AW;
            end
        end
        default: st <= ST_IDLE;
        endcase
    end
end

// AW:直通笔组合直连;拆分笔每段一发,len = 本段拍数 - 1
assign s_awready_o = (st == ST_IDLE) && (s_cross || m_awready_i);   // 跨界的笔先锁下来
assign m_awid_o    = pass_aw ? s_awid_i    : id_q;
assign m_awaddr_o  = pass_aw ? s_awaddr_i  : addr_q;
assign m_awlen_o   = pass_aw ? s_awlen_i   : chunk_w[7:0] - 8'd1;
assign m_awburst_o = pass_aw ? s_awburst_i : burst_q;
assign m_awvalid_o = pass_aw || (st == ST_AW);

// W:数据 / 选通恒透传;直通笔 WLAST 用上游的,拆分笔由本段拍计数给出
wire   w_on        = (pass_on && ~pw_done_q) || (st == ST_W);
assign m_wdata_o   = s_wdata_i;
assign m_wstrb_o   = s_wstrb_i;
assign m_wlast_o   = pass_on ? s_wlast_i : w_seg_last;
assign m_wvalid_o  = w_on && s_wvalid_i;
assign s_wready_o  = w_on && m_wready_i;

// B:直通笔直连;拆分笔中间段吞掉,只在末段把响应(累积或当前)回上游
assign s_bid_o     = (st == ST_PASS) ? m_bid_i : id_q;
assign s_bresp_o   = (st == ST_PASS) ? m_bresp_i : (bresp_q | m_bresp_i);
assign s_bvalid_o  = ((st == ST_PASS) || ((st == ST_B) && last_chunk)) && m_bvalid_i;
assign m_bready_o  = (st == ST_PASS) ? s_bready_i : (st == ST_B) && (last_chunk ? s_bready_i : 1'b1);

endmodule
