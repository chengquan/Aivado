//-----------------------------------------------------------------
//                         biRISC-V CPU
//                            V0.6.0
//                     Ultra-Embedded.com
//                     Copyright 2019-2020
//
//                   admin@ultra-embedded.com
//
//                     License: Apache 2.0
//-----------------------------------------------------------------
// Copyright 2020 Ultra-Embedded.com
// 
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
// 
//     http://www.apache.org/licenses/LICENSE-2.0
// 
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//-----------------------------------------------------------------

module riscv_top
//-----------------------------------------------------------------
// Params
//-----------------------------------------------------------------
#(
     parameter CORE_ID          = 0
    ,parameter ICACHE_AXI_ID    = 0
    ,parameter DCACHE_AXI_ID    = 0
    ,parameter SUPPORT_BRANCH_PREDICTION = 1
    ,parameter SUPPORT_MULDIV   = 1
    ,parameter SUPPORT_SUPER    = 0
    ,parameter SUPPORT_MMU      = 0
    ,parameter SUPPORT_DUAL_ISSUE = 1
    ,parameter SUPPORT_LOAD_BYPASS = 1
    ,parameter SUPPORT_MUL_BYPASS = 1
    ,parameter SUPPORT_REGFILE_XILINX = 0
    ,parameter EXTRA_DECODE_STAGE = 0
    ,parameter MEM_CACHE_ADDR_MIN = 32'h80000000
    ,parameter MEM_CACHE_ADDR_MAX = 32'h83ffffff   // cache 只覆盖 64MB 内核 RAM；DMA 池 @0x84000000 落在外面 → 非缓存,CPU/加速器 DMA 看同一份 DRAM(避免 cache 不一致)
    ,parameter NUM_BTB_ENTRIES  = 32
    ,parameter NUM_BTB_ENTRIES_W = 5
    ,parameter NUM_BHT_ENTRIES  = 512
    ,parameter NUM_BHT_ENTRIES_W = 9
    ,parameter RAS_ENABLE       = 1
    ,parameter GSHARE_ENABLE    = 0
    ,parameter BHT_ENABLE       = 1
    ,parameter NUM_RAS_ENTRIES  = 8
    ,parameter NUM_RAS_ENTRIES_W = 3
)
//-----------------------------------------------------------------
// Ports
//-----------------------------------------------------------------
(
    // Inputs
     input           clk_i
    ,input           rst_i
    ,input           axi_i_awready_i
    ,input           axi_i_wready_i
    ,input           axi_i_bvalid_i
    ,input  [  1:0]  axi_i_bresp_i
    ,input  [  3:0]  axi_i_bid_i
    ,input           axi_i_arready_i
    ,input           axi_i_rvalid_i
    ,input  [ 31:0]  axi_i_rdata_i
    ,input  [  1:0]  axi_i_rresp_i
    ,input  [  3:0]  axi_i_rid_i
    ,input           axi_i_rlast_i
    ,input           axi_d_awready_i
    ,input           axi_d_wready_i
    ,input           axi_d_bvalid_i
    ,input  [  1:0]  axi_d_bresp_i
    ,input  [  3:0]  axi_d_bid_i
    ,input           axi_d_arready_i
    ,input           axi_d_rvalid_i
    ,input  [ 31:0]  axi_d_rdata_i
    ,input  [  1:0]  axi_d_rresp_i
    ,input  [  3:0]  axi_d_rid_i
    ,input           axi_d_rlast_i
    ,input           intr_i
    ,input  [ 31:0]  reset_vector_i

    // Outputs
    ,output          axi_i_awvalid_o
    ,output [ 31:0]  axi_i_awaddr_o
    ,output [  3:0]  axi_i_awid_o
    ,output [  7:0]  axi_i_awlen_o
    ,output [  1:0]  axi_i_awburst_o
    ,output          axi_i_wvalid_o
    ,output [ 31:0]  axi_i_wdata_o
    ,output [  3:0]  axi_i_wstrb_o
    ,output          axi_i_wlast_o
    ,output          axi_i_bready_o
    ,output          axi_i_arvalid_o
    ,output [ 31:0]  axi_i_araddr_o
    ,output [  3:0]  axi_i_arid_o
    ,output [  7:0]  axi_i_arlen_o
    ,output [  1:0]  axi_i_arburst_o
    ,output          axi_i_rready_o
    ,output          axi_d_awvalid_o
    ,output [ 31:0]  axi_d_awaddr_o
    ,output [  3:0]  axi_d_awid_o
    ,output [  7:0]  axi_d_awlen_o
    ,output [  1:0]  axi_d_awburst_o
    ,output          axi_d_wvalid_o
    ,output [ 31:0]  axi_d_wdata_o
    ,output [  3:0]  axi_d_wstrb_o
    ,output          axi_d_wlast_o
    ,output          axi_d_bready_o
    ,output          axi_d_arvalid_o
    ,output [ 31:0]  axi_d_araddr_o
    ,output [  3:0]  axi_d_arid_o
    ,output [  7:0]  axi_d_arlen_o
    ,output [  1:0]  axi_d_arburst_o
    ,output          axi_d_rready_o
    // 调试 halt + 寄存器读写接口(给外部 Debug Module)
    ,input           dbg_halt_i
    ,output [ 31:0]  dbg_pc_o
    ,output          dbg_fetch_ready_o
    ,input  [  4:0]  dbg_reg_idx_i
    ,output [ 31:0]  dbg_reg_rdata_o
    ,input           dbg_reg_we_i
    ,input  [ 31:0]  dbg_reg_wdata_i
    ,input           dbg_step_i
    ,output          dbg_issued_o
    ,input           dbg_ebreakm_i
    ,output          dbg_ebreak_o
    ,output [ 31:0]  dbg_ebreak_pc_o
    ,input           dbg_redirect_i
    ,input  [ 31:0]  dbg_redirect_pc_i
);

wire           icache_valid_w;
wire           icache_flush_w;
wire           dcache_flush_w;
wire           dcache_invalidate_w;
wire           dcache_ack_w;
wire  [ 10:0]  dcache_resp_tag_w;
wire  [ 63:0]  icache_inst_w;
`ifdef ISA28
//-----------------------------------------------------------------
// ISA-28:取指字 SECDED 纠错 + 28→32 逆映射(纯组合,原译码器不动)。
// 启用时全部被取指代码必须经 tools/isa28 转码;fatal 时喂全 0 →
// 非法指令陷入,软件从金源重灌。见 docs/ISA28重编码-取指字SECDED-方案与验证.md
//-----------------------------------------------------------------
wire  [ 63:0]  icache_inst_raw_w;
wire           isa28_corrected_w;   // 单位错纠正事件(待接 CSR 计数)
wire           isa28_fatal_w;       // 双位错/编码非法(待接中断)

wire  [ 63:0]  isa28_dec_inst_w;

isa28_fetch_dec u_isa28_dec
(
     .raw_i(icache_inst_raw_w)
    ,.inst_o(isa28_dec_inst_w)
    ,.corrected_o(isa28_corrected_w)
    ,.fatal_o(isa28_fatal_w)
);

// 事件计数 + 首错 PC 锁存(经核内自定义 CSR 0xFC0/0xFC1 只读暴露给软件)。
// icache 流水一拍(单发未决,streaming 同拍收发也成立):accept 时寄存请求 PC,
// 与其后的响应配对(命中/缺失/冲刷三情形已按 icache.v 状态机核对)。
// 事件必须用响应 valid 门控——corrected/fatal 是对数据线的纯组合判断。
reg [31:0] isa28_pc_d1_q;
reg [15:0] isa28_corr_cnt_q;
reg [15:0] isa28_fatal_cnt_q;
reg [31:0] isa28_err_pc_q;
reg        isa28_err_seen_q;

// 保护窗口:窗内取指走 SECDED+逆映射,窗外透传标准编码。用于增量部署——
// 如只转码常驻固件/SBI 层(窗=其 .text),内核/用户态未转码代码原样共存。
// 默认全地址 = 原语义(hello/repair 等既有流程不受影响)。
`ifndef ISA28_WIN_BASE
 `define ISA28_WIN_BASE 32'h00000000
`endif
`ifndef ISA28_WIN_END
 `define ISA28_WIN_END  32'hFFFFFFFF
`endif
wire isa28_in_win_w = (isa28_pc_d1_q >= `ISA28_WIN_BASE)
                   && (isa28_pc_d1_q <  `ISA28_WIN_END);
assign icache_inst_w = isa28_in_win_w ? isa28_dec_inst_w : icache_inst_raw_w;

always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    isa28_pc_d1_q     <= 32'b0;
    isa28_corr_cnt_q  <= 16'b0;
    isa28_fatal_cnt_q <= 16'b0;
    isa28_err_pc_q    <= 32'b0;
    isa28_err_seen_q  <= 1'b0;
end else begin
    if (icache_rd_w && icache_accept_w)
        isa28_pc_d1_q <= icache_pc_w;
    if (icache_valid_w && isa28_in_win_w && isa28_corrected_w)
        isa28_corr_cnt_q <= isa28_corr_cnt_q + 16'd1;
    if (icache_valid_w && isa28_in_win_w && isa28_fatal_w)
        isa28_fatal_cnt_q <= isa28_fatal_cnt_q + 16'd1;
    if (icache_valid_w && isa28_in_win_w && (isa28_corrected_w || isa28_fatal_w) && !isa28_err_seen_q) begin
        isa28_err_pc_q   <= isa28_pc_d1_q;
        isa28_err_seen_q <= 1'b1;
    end
end

// ---------------------------------------------------------------------------
// 双错自愈:I-cache 是 DRAM 的副本,片上那份被打坏时冲掉它,硬件会自动从
// DRAM 重填出好数据。单错由 SECDED 组合纠正,走不到这里。
//
// 为什么不是"重执行":存储位真被翻了,原地重取/重跑拿到的还是同一份坏数据;
// 只有换数据源才有效 —— 这也是它与 idempotent 重执行的本质区别。
//
// 重试上限:若 DRAM 那份也坏了,冲刷→重填→仍双错会无限循环挂死,
// 故计数到 ISA28_MAX_REFILL 后停手,把 fatal 留给上层(计数器/中断)。
// ---------------------------------------------------------------------------
localparam ISA28_MAX_REFILL = 4;
reg  [2:0] isa28_refill_cnt_q;
reg        isa28_heal_q;          // 拉一拍冲刷脉冲

wire isa28_fatal_evt_w = icache_valid_w && isa28_in_win_w && isa28_fatal_w;
wire isa28_can_heal_w  = (isa28_refill_cnt_q < ISA28_MAX_REFILL[2:0]);

always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    isa28_refill_cnt_q <= 3'd0;
    isa28_heal_q       <= 1'b0;
end else begin
    isa28_heal_q <= 1'b0;
    if (isa28_fatal_evt_w && isa28_can_heal_w) begin
        isa28_heal_q       <= 1'b1;                        // 冲 I-cache
        isa28_refill_cnt_q <= isa28_refill_cnt_q + 3'd1;
    end
    // 取指恢复正常(窗内无错)则清零重试计数,便于后续再次自愈
    else if (icache_valid_w && isa28_in_win_w && !isa28_fatal_w)
        isa28_refill_cnt_q <= 3'd0;
end

// 压住条件 = 本拍双错 且 还有重试额度。额度耗尽时不再压,放行让上层处理,
// 避免 DRAM 那份也坏时取指永不返回。
wire isa28_squash_w = isa28_fatal_evt_w && isa28_can_heal_w;

wire [63:0] isa28_status_w = {isa28_err_pc_q, isa28_fatal_cnt_q, isa28_corr_cnt_q};
`endif
wire  [ 31:0]  cpu_id_w = CORE_ID;
wire           dcache_rd_w;
wire  [ 31:0]  dcache_addr_w;
wire           dcache_accept_w;
wire           icache_invalidate_w;
wire           dcache_writeback_w;
wire  [ 10:0]  dcache_req_tag_w;
wire           dcache_cacheable_w;
wire           icache_error_w;
wire  [ 31:0]  dcache_data_rd_w;
wire           icache_accept_w;
wire  [  3:0]  dcache_wr_w;
wire  [ 31:0]  icache_pc_w;
wire           icache_rd_w;
wire           dcache_error_w;
wire  [ 31:0]  dcache_data_wr_w;


dcache
#(.AXI_ID(DCACHE_AXI_ID))
u_dcache
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.mem_addr_i(dcache_addr_w)
    ,.mem_data_wr_i(dcache_data_wr_w)
    ,.mem_rd_i(dcache_rd_w)
    ,.mem_wr_i(dcache_wr_w)
    ,.mem_cacheable_i(dcache_cacheable_w)
    ,.mem_req_tag_i(dcache_req_tag_w)
    ,.mem_invalidate_i(dcache_invalidate_w)
    ,.mem_writeback_i(dcache_writeback_w)
    ,.mem_flush_i(dcache_flush_w)
    ,.axi_awready_i(axi_d_awready_i)
    ,.axi_wready_i(axi_d_wready_i)
    ,.axi_bvalid_i(axi_d_bvalid_i)
    ,.axi_bresp_i(axi_d_bresp_i)
    ,.axi_bid_i(axi_d_bid_i)
    ,.axi_arready_i(axi_d_arready_i)
    ,.axi_rvalid_i(axi_d_rvalid_i)
    ,.axi_rdata_i(axi_d_rdata_i)
    ,.axi_rresp_i(axi_d_rresp_i)
    ,.axi_rid_i(axi_d_rid_i)
    ,.axi_rlast_i(axi_d_rlast_i)

    // Outputs
    ,.mem_data_rd_o(dcache_data_rd_w)
    ,.mem_accept_o(dcache_accept_w)
    ,.mem_ack_o(dcache_ack_w)
    ,.mem_error_o(dcache_error_w)
    ,.mem_resp_tag_o(dcache_resp_tag_w)
    ,.axi_awvalid_o(axi_d_awvalid_o)
    ,.axi_awaddr_o(axi_d_awaddr_o)
    ,.axi_awid_o(axi_d_awid_o)
    ,.axi_awlen_o(axi_d_awlen_o)
    ,.axi_awburst_o(axi_d_awburst_o)
    ,.axi_wvalid_o(axi_d_wvalid_o)
    ,.axi_wdata_o(axi_d_wdata_o)
    ,.axi_wstrb_o(axi_d_wstrb_o)
    ,.axi_wlast_o(axi_d_wlast_o)
    ,.axi_bready_o(axi_d_bready_o)
    ,.axi_arvalid_o(axi_d_arvalid_o)
    ,.axi_araddr_o(axi_d_araddr_o)
    ,.axi_arid_o(axi_d_arid_o)
    ,.axi_arlen_o(axi_d_arlen_o)
    ,.axi_arburst_o(axi_d_arburst_o)
    ,.axi_rready_o(axi_d_rready_o)
);


riscv_core
#(
     .MEM_CACHE_ADDR_MIN(MEM_CACHE_ADDR_MIN)
    ,.MEM_CACHE_ADDR_MAX(MEM_CACHE_ADDR_MAX)
    ,.SUPPORT_BRANCH_PREDICTION(SUPPORT_BRANCH_PREDICTION)
    ,.SUPPORT_MULDIV(SUPPORT_MULDIV)
    ,.SUPPORT_SUPER(SUPPORT_SUPER)
    ,.SUPPORT_MMU(SUPPORT_MMU)
    ,.SUPPORT_DUAL_ISSUE(SUPPORT_DUAL_ISSUE)
    ,.SUPPORT_LOAD_BYPASS(SUPPORT_LOAD_BYPASS)
    ,.SUPPORT_MUL_BYPASS(SUPPORT_MUL_BYPASS)
    ,.SUPPORT_REGFILE_XILINX(SUPPORT_REGFILE_XILINX)
    ,.EXTRA_DECODE_STAGE(EXTRA_DECODE_STAGE)
    ,.NUM_BTB_ENTRIES(NUM_BTB_ENTRIES)
    ,.NUM_BTB_ENTRIES_W(NUM_BTB_ENTRIES_W)
    ,.NUM_BHT_ENTRIES(NUM_BHT_ENTRIES)
    ,.NUM_BHT_ENTRIES_W(NUM_BHT_ENTRIES_W)
    ,.RAS_ENABLE(RAS_ENABLE)
    ,.GSHARE_ENABLE(GSHARE_ENABLE)
    ,.BHT_ENABLE(BHT_ENABLE)
    ,.NUM_RAS_ENTRIES(NUM_RAS_ENTRIES)
    ,.NUM_RAS_ENTRIES_W(NUM_RAS_ENTRIES_W)
)
u_core
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.mem_d_data_rd_i(dcache_data_rd_w)
    ,.mem_d_accept_i(dcache_accept_w)
    ,.mem_d_ack_i(dcache_ack_w)
    ,.mem_d_error_i(dcache_error_w)
    ,.mem_d_resp_tag_i(dcache_resp_tag_w)
    ,.mem_i_accept_i(icache_accept_w)
`ifdef ISA28
    // 双错时压住 valid:坏指令不进流水线(免得污染寄存器/发出 store),
    // 核会自然重发同一 PC 的取指请求;此时 I-cache 已被冲刷,重发即命中
    // 缺失并从 DRAM 重填出好数据。重试耗尽后放行,让 fatal 走计数/中断,
    // 否则取指永远不返回 = 挂死。
    ,.mem_i_valid_i(icache_valid_w & ~isa28_squash_w)
`else
    ,.mem_i_valid_i(icache_valid_w)
`endif
    ,.mem_i_error_i(icache_error_w)
    ,.mem_i_inst_i(icache_inst_w)
`ifdef ISA28
    ,.isa28_status_i(isa28_status_w)
`endif
    ,.intr_i(intr_i)
    ,.reset_vector_i(reset_vector_i)
    ,.cpu_id_i(cpu_id_w)

    // Outputs
    ,.mem_d_addr_o(dcache_addr_w)
    ,.mem_d_data_wr_o(dcache_data_wr_w)
    ,.mem_d_rd_o(dcache_rd_w)
    ,.mem_d_wr_o(dcache_wr_w)
    ,.mem_d_cacheable_o(dcache_cacheable_w)
    ,.mem_d_req_tag_o(dcache_req_tag_w)
    ,.mem_d_invalidate_o(dcache_invalidate_w)
    ,.mem_d_writeback_o(dcache_writeback_w)
    ,.mem_d_flush_o(dcache_flush_w)
    ,.mem_i_rd_o(icache_rd_w)
    ,.mem_i_flush_o(icache_flush_w)
    ,.mem_i_invalidate_o(icache_invalidate_w)
    ,.mem_i_pc_o(icache_pc_w)
    ,.dbg_halt_i(dbg_halt_i)
    ,.dbg_pc_o(dbg_pc_o)
    ,.dbg_fetch_ready_o(dbg_fetch_ready_o)
    ,.dbg_reg_idx_i(dbg_reg_idx_i)
    ,.dbg_reg_rdata_o(dbg_reg_rdata_o)
    ,.dbg_reg_we_i(dbg_reg_we_i)
    ,.dbg_reg_wdata_i(dbg_reg_wdata_i)
    ,.dbg_step_i(dbg_step_i)
    ,.dbg_issued_o(dbg_issued_o)
    ,.dbg_ebreakm_i(dbg_ebreakm_i)
    ,.dbg_ebreak_o(dbg_ebreak_o)
    ,.dbg_ebreak_pc_o(dbg_ebreak_pc_o)
    ,.dbg_redirect_i(dbg_redirect_i)
    ,.dbg_redirect_pc_i(dbg_redirect_pc_i)
);


icache
#(.AXI_ID(ICACHE_AXI_ID))
u_icache
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.req_rd_i(icache_rd_w)
`ifdef ISA28
    ,.req_flush_i(icache_flush_w | isa28_heal_q)   // 双错自愈:冲掉坏行,从 DRAM 重填
`else
    ,.req_flush_i(icache_flush_w)
`endif
    ,.req_invalidate_i(icache_invalidate_w)
    ,.req_pc_i(icache_pc_w)
    ,.axi_awready_i(axi_i_awready_i)
    ,.axi_wready_i(axi_i_wready_i)
    ,.axi_bvalid_i(axi_i_bvalid_i)
    ,.axi_bresp_i(axi_i_bresp_i)
    ,.axi_bid_i(axi_i_bid_i)
    ,.axi_arready_i(axi_i_arready_i)
    ,.axi_rvalid_i(axi_i_rvalid_i)
    ,.axi_rdata_i(axi_i_rdata_i)
    ,.axi_rresp_i(axi_i_rresp_i)
    ,.axi_rid_i(axi_i_rid_i)
    ,.axi_rlast_i(axi_i_rlast_i)

    // Outputs
    ,.req_accept_o(icache_accept_w)
    ,.req_valid_o(icache_valid_w)
    ,.req_error_o(icache_error_w)
`ifdef ISA28
    ,.req_inst_o(icache_inst_raw_w)
`else
    ,.req_inst_o(icache_inst_w)
`endif
    ,.axi_awvalid_o(axi_i_awvalid_o)
    ,.axi_awaddr_o(axi_i_awaddr_o)
    ,.axi_awid_o(axi_i_awid_o)
    ,.axi_awlen_o(axi_i_awlen_o)
    ,.axi_awburst_o(axi_i_awburst_o)
    ,.axi_wvalid_o(axi_i_wvalid_o)
    ,.axi_wdata_o(axi_i_wdata_o)
    ,.axi_wstrb_o(axi_i_wstrb_o)
    ,.axi_wlast_o(axi_i_wlast_o)
    ,.axi_bready_o(axi_i_bready_o)
    ,.axi_arvalid_o(axi_i_arvalid_o)
    ,.axi_araddr_o(axi_i_araddr_o)
    ,.axi_arid_o(axi_i_arid_o)
    ,.axi_arlen_o(axi_i_arlen_o)
    ,.axi_arburst_o(axi_i_arburst_o)
    ,.axi_rready_o(axi_i_rready_o)
);



endmodule
