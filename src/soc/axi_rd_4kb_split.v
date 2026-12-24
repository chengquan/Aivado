//-----------------------------------------------------------------
// axi_rd_4kb_split.v —— AXI 读突发 4KB 边界拆分器(加速器 DMA 出口专用)
//-----------------------------------------------------------------
// 为什么要拆:算子特征行按字节连续排布(如 conv 行 224B),读突发天然会跨 4KB
//   页边界——AXI 协议禁止。行为级 DRAM 模型(axi4_ram_wide)不检查,仿真看不出;
//   真 MIG 对跨界突发行为未定义(Genesys2 上跨界读的尾部数据是错的)。
//   不逐个改算子的 DMA,而在 SoC 侧加速器读出口统一拆分:
//   一笔跨界 INCR 读 → 按边界切成多笔下游突发,R 流拼接(吞掉中间 RLAST)。
// 约束/假设(当前平台全部成立):
//   - 单笔在途(上游 resizer/xbar 链本就单笔锁定);
//   - 地址已对齐到本级 beat(resizer 出口按宽 beat 对齐);
//   - 只 INCR 需要拆;非 INCR(加速器不发)原样透传;
//   - 只管读通道;写通道的跨界由 axi_wr_4kb_split.v 拆。
//-----------------------------------------------------------------
`timescale 1ns/1ps
module axi_rd_4kb_split
#(
     parameter integer DW  = 128   // 数据位宽(= DRAM_DW)
    ,parameter integer IDW = 4
)
(
     input               clk_i        // 时钟
    ,input               rst_i        // 复位,高有效
    // ---- slave:接加速器 DMA 读口 ----
    ,input  [IDW-1:0]    s_arid_i     // 读地址通道:事务 ID
    ,input  [31:0]       s_araddr_i   // 读地址通道:首拍地址
    ,input  [7:0]        s_arlen_i    // 读地址通道:突发拍数 - 1
    ,input  [1:0]        s_arburst_i  // 读地址通道:突发类型
    ,input               s_arvalid_i  // 读地址通道:有效
    ,output              s_arready_o  // 读地址通道:就绪
    ,output [IDW-1:0]    s_rid_o      // 读数据通道:事务 ID
    ,output [DW-1:0]     s_rdata_o    // 读数据通道:数据
    ,output [1:0]        s_rresp_o    // 读数据通道:响应码
    ,output              s_rlast_o    // 读数据通道:突发的最后一拍
    ,output              s_rvalid_o   // 读数据通道:有效
    ,input               s_rready_i   // 读数据通道:就绪
    // ---- master:接 DRAM 仲裁器 ----
    ,output [IDW-1:0]    m_arid_o     // 读地址通道:事务 ID
    ,output [31:0]       m_araddr_o   // 读地址通道:首拍地址
    ,output [7:0]        m_arlen_o    // 读地址通道:突发拍数 - 1
    ,output [1:0]        m_arburst_o  // 读地址通道:突发类型
    ,output              m_arvalid_o  // 读地址通道:有效
    ,input               m_arready_i  // 读地址通道:就绪
    ,input  [IDW-1:0]    m_rid_i      // 读数据通道:事务 ID
    ,input  [DW-1:0]     m_rdata_i    // 读数据通道:数据
    ,input  [1:0]        m_rresp_i    // 读数据通道:响应码
    ,input               m_rlast_i    // 读数据通道:突发的最后一拍
    ,input               m_rvalid_i   // 读数据通道:有效
    ,output              m_rready_o   // 读数据通道:就绪
);

localparam integer LB = $clog2(DW/8);   // log2(每拍字节数)

`ifdef SPLIT_MULTI_OUTSTANDING
//=================================================================
// 多笔在途 4KB 拆分器(LLM 构建用),与板级交付的 r3 bit 逐字相同,理由同 axi_arb_wide。
//   ⚠CNN 必须走 `else 单笔分支(commit aef444b)。本分支自带 id_q/addr_q/left_q/burst_q 等声明。
//=================================================================
// delay-hiding §10.1:多笔在途(单笔分支走 ST_IDLE→AR→DATA→IDLE,每笔付满一次 AR→R 往返)。
//   AR 侧 chunk 生成器 与 R 侧解耦:发完一个 chunk AR 不等它的数据回,只要在途<SP_MAXOUT 就发下一个
//   (同一或下一笔上游突发的 chunk)→ 取数流水打满,填掉 burst 间往返空档。flag FIFO 记每个 chunk
//   是否其上游突发的末 chunk(+id),R 侧按序取、只在末 chunk 给上游 RLAST(中间 chunk 的吞掉)。
//   下游同一 slave(mvm 权重全 PS-DDR)→ R 顺序回,不需重排。SP_MAXOUT 配下游 IP 的 NUM_READ_OUTSTANDING。
localparam [2:0] SP_MAXOUT = 3'd4;   // 在途上限 4(flag FIFO 深 4),配 R_MAXOUT=4/R3_MAXOUT=4

reg  [IDW-1:0] id_q;
reg  [1:0]     burst_q;
reg  [31:0]    addr_q;    // 当前 chunk 起址(beat 对齐)
reg  [8:0]     left_q;    // 当前上游突发剩余拍数
reg            have_burst;// 当前上游突发还有 chunk 未发

wire [12:0] bound_bytes = 13'h1000 - {1'b0, addr_q[11:0]};
wire [12:0] bound_beats = bound_bytes >> LB;
wire        do_split    = (burst_q == 2'b01) && ({4'd0, left_q} > bound_beats);
wire [8:0]  chunk_w     = do_split ? bound_beats[8:0] : left_q;
wire        chunk_last  = (chunk_w == left_q);   // 本 chunk 是这笔上游突发最后一块

reg  [2:0] outst;                                 // 在途 chunk 数
wire       flag_in_rdy, flag_out_vld;
wire       m_ar_fire   = m_arvalid_o && m_arready_i;
wire       chunk_rlast = m_rvalid_i && m_rready_o && m_rlast_i;   // 一个 chunk 收完(末拍)

// 上游 AR:当前突发全部 chunk 发完(have_burst=0)才收下一笔
assign s_arready_o = !have_burst;
wire s_ar_fire = s_arvalid_i && s_arready_o;

// 发 chunk AR:有突发 + 在途未满 + flag FIFO 有位
assign m_arvalid_o = have_burst && (outst < SP_MAXOUT) && flag_in_rdy;
assign m_arid_o    = id_q;
assign m_araddr_o  = addr_q;
assign m_arlen_o   = chunk_w[7:0] - 8'd1;
assign m_arburst_o = burst_q;

// fabric 读串行诊断:split 多笔在途实际深度 + AR 握手
(* mark_debug="true" *) wire [2:0] dbg_spOutst = outst;        // split 在途 chunk 数(=2 多笔生效)
(* mark_debug="true" *) wire       dbg_spHaveB = have_burst;
(* mark_debug="true" *) wire       dbg_spSArv  = s_arvalid_i;  // 上游(加速器)想发 burst
(* mark_debug="true" *) wire       dbg_spSArr  = s_arready_o;  // split 收上游 burst(=!have_burst)
(* mark_debug="true" *) wire       dbg_spMArv  = m_arvalid_o;  // split 发下游 chunk AR
(* mark_debug="true" *) wire       dbg_spMArr  = m_arready_i;  // 下游(arb)收 chunk AR

always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    id_q<={IDW{1'b0}}; burst_q<=2'b01; addr_q<=32'd0; left_q<=9'd0; have_burst<=1'b0;
end else begin
    if (s_ar_fire) begin
        id_q<=s_arid_i; burst_q<=s_arburst_i; addr_q<=s_araddr_i;
        left_q<={1'b0,s_arlen_i}+9'd1; have_burst<=1'b1;
    end else if (m_ar_fire) begin
        if (chunk_last) have_burst<=1'b0;                          // 本突发发完 → 收下一笔
        else begin
            left_q<=left_q - chunk_w;
            addr_q<=addr_q + ({23'd0, chunk_w} << LB);
        end
    end
end

always @(posedge clk_i or posedge rst_i)
if (rst_i) outst<=3'd0;
else       outst <= outst + (m_ar_fire?3'd1:3'd0) - (chunk_rlast?3'd1:3'd0);

// flag FIFO:每发一个 chunk 记 {chunk_last, id};R 侧按序取
wire flag_last_head; wire [IDW-1:0] flag_id_head;
common_misc_hs_fifo #(.DATA_WIDTH(IDW+1),.FIFO_DEPTH(4),.log2_FIFO_DEPTH(2)) u_flag_fifo
(
    .clk          (clk_i),
    .rst_n        (~rst_i),
    .data_in_vld  (m_ar_fire),
    .data_in      ({chunk_last, id_q}),
    .data_in_rdy  (flag_in_rdy),
    .data_out_vld (flag_out_vld),
    .data_out     ({flag_last_head, flag_id_head}),
    .data_out_rdy (chunk_rlast)
);

// R 侧:数据透传,按 flag 重组 RLAST(中间 chunk 的吞掉)
assign s_rid_o    = flag_id_head;
assign s_rdata_o  = m_rdata_i;
assign s_rresp_o  = m_rresp_i;
assign s_rvalid_o = m_rvalid_i && flag_out_vld;
assign s_rlast_o  = m_rlast_i && flag_last_head;
assign m_rready_o = s_rready_i && flag_out_vld;

// ILA probes
(* mark_debug="true" *) wire [2:0] dbg_splitOutst   = outst;
(* mark_debug="true" *) wire       dbg_splitHaveB   = have_burst;
(* mark_debug="true" *) wire       dbg_splitMarvalid= m_arvalid_o;
(* mark_debug="true" *) wire       dbg_splitMarready= m_arready_i;
(* mark_debug="true" *) wire       dbg_splitSrvalid = s_rvalid_o;
(* mark_debug="true" *) wire       dbg_splitSrready = s_rready_i;
(* mark_debug="true" *) wire       dbg_splitMrvalid = m_rvalid_i;
(* mark_debug="true" *) wire       dbg_splitMrlast  = m_rlast_i;

`else
// ↓ 单笔分支专用声明(多笔分支自带同名量)
localparam [1:0] ST_IDLE=2'd0, ST_AR=2'd1, ST_DATA=2'd2;
reg [1:0]     st;
reg [IDW-1:0] id_q;
reg [1:0]     burst_q;
reg [31:0]    addr_q;    // 当前 chunk 起址(beat 对齐)
reg [8:0]     left_q;    // 剩余总拍数(1..256)
// 到 4KB 边界还有多少拍(地址 beat 对齐 → 整除);非 INCR 不拆(chunk=left)
wire [12:0] bound_bytes = 13'h1000 - {1'b0, addr_q[11:0]};
wire [12:0] bound_beats = bound_bytes >> LB;
wire        do_split    = (burst_q == 2'b01) && ({4'd0, left_q} > bound_beats);
wire [8:0]  chunk_w     = do_split ? bound_beats[8:0] : left_q;
wire        last_chunk  = (chunk_w == left_q);
//=================================================================
// (原单笔在途拆分器)
//=================================================================
always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) begin
        st <= ST_IDLE; id_q <= {IDW{1'b0}}; burst_q <= 2'b01; addr_q <= 32'd0; left_q <= 9'd0;
    end else begin
        case (st)
        ST_IDLE: if (s_arvalid_i && s_arready_o) begin
            id_q <= s_arid_i; burst_q <= s_arburst_i;
            addr_q <= s_araddr_i; left_q <= {1'b0, s_arlen_i} + 9'd1;
            st <= ST_AR;
        end
        ST_AR: if (m_arvalid_o && m_arready_i) st <= ST_DATA;
        ST_DATA: if (m_rvalid_i && m_rready_o && m_rlast_i) begin
            if (last_chunk) st <= ST_IDLE;
            else begin
                left_q <= left_q - chunk_w;
                addr_q <= addr_q + ({23'd0, chunk_w} << LB);
                st <= ST_AR;
            end
        end
        default: st <= ST_IDLE;
        endcase
    end
end

assign s_arready_o = (st == ST_IDLE);
assign m_arid_o    = id_q;
assign m_araddr_o  = addr_q;
assign m_arlen_o   = chunk_w[7:0] - 8'd1;
assign m_arburst_o = burst_q;
assign m_arvalid_o = (st == ST_AR);

// R 流透传:中间 chunk 的 RLAST 吞掉,只在最后 chunk 末拍给上游 RLAST
assign s_rid_o    = id_q;
assign s_rdata_o  = m_rdata_i;
assign s_rresp_o  = m_rresp_i;
assign s_rvalid_o = (st == ST_DATA) && m_rvalid_i;
assign s_rlast_o  = m_rlast_i && last_chunk;
assign m_rready_o = (st == ST_DATA) && s_rready_i;
`endif

endmodule
