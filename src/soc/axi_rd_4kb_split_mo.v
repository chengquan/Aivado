//-----------------------------------------------------------------
// axi_rd_4kb_split_mo.v —— AXI 读突发 4KB 边界拆分器,多笔在途版(INT8 卷积权重宽读口专用)
//-----------------------------------------------------------------
// 逻辑就是 axi_rd_4kb_split.v 里 `ifdef SPLIT_MULTI_OUTSTANDING 那一支(LLM 的 bit 用、上过板),逐行照抄,
//   只去掉了 mark_debug 探针;端口和参数和 axi_rd_4kb_split 一样。单独成一个模块的原因:
//   - 那一支由全局宏选,CNN 的 bit 不能开(开了 SoC 主读口那一份也换成多笔版,docs/from-src-fabric性能缺口-定位与修复.md §5);
//   - 卷积权重宽读口(conv_shell 的 g_wt_wide,WT_RD_DW > 激活宽)后面是平台的 axi_rd_2path:一笔突发整笔走一条 256 位链,
//     单笔在途的拆分器一次只让一条链干活,512 位口实际只有一条链的速度(≈ 32 字节 / 拍,docs/rtl-cleanup/2026-12-09-conv-rd512.md §12);
//     多笔在途时一笔 8 KB 的权重命令拆成的两个 4 KB 块同时在两条链上走。
// 下游要求按序回 R(axi_rd_2path 按 AR 顺序回,成立)。在途上限 SP_MAXOUT = 4 ≤ axi_rd_2path 的 ORD_DEPTH(8)。
// 改这里之前先看 axi_rd_4kb_split.v 的那一支是不是也要改(两份逻辑要一致;scripts/check_split_mo_copy.py 比对)。
//-----------------------------------------------------------------
`timescale 1ns/1ps
module axi_rd_4kb_split_mo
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

endmodule
