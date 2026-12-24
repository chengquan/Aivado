//-----------------------------------------------------------------
//                        RISC-V Test SoC
//                            V0.1
//                     Ultra-Embedded.com
//                     Copyright 2014-2019
//
//                   admin@ultra-embedded.com
//
//                       License: BSD
//-----------------------------------------------------------------
//
// Copyright (c) 2014-2019, Ultra-Embedded.com
// All rights reserved.
// 
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions 
// are met:
//   - Redistributions of source code must retain the above copyright
//     notice, this list of conditions and the following disclaimer.
//   - Redistributions in binary form must reproduce the above copyright
//     notice, this list of conditions and the following disclaimer 
//     in the documentation and/or other materials provided with the 
//     distribution.
//   - Neither the name of the author nor the names of its contributors 
//     may be used to endorse or promote products derived from this 
//     software without specific prior written permission.
// 
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS 
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT 
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR 
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE AUTHOR BE 
// LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR 
// CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF 
// SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR 
// BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF 
// LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF 
// THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF 
// SUCH DAMAGE.
//-----------------------------------------------------------------

//-----------------------------------------------------------------
//                          Generated File
//-----------------------------------------------------------------

`include "TOP_defines.vh"   // 为 u_operator 传 `AXI_DAT_WIDTH(=MAX_DAT_DW*Tout)所需
`include "acc_rd512.vh"   // ACC_RD512 = ACC_MX_RD512 或 ACC_GEMM_WT_RD512(平台 512 位读口的总开关)

module soc
#(
    // DRAM 数据位宽(方案②):加速器宽 DMA 旁路 32-bit arb,从 accw_dma_* 宽口穿出 SoC,
    //   在上层与升宽后的 CPU 路宽合流;DRAM_DW 取任何值都是这一条路。
     parameter integer DRAM_DW = 32
)
(
    // Inputs
     input           clk_i
    ,input           rst_i
    ,input           inport_awvalid_i
    ,input  [ 31:0]  inport_awaddr_i
    ,input  [  3:0]  inport_awid_i
    ,input  [  7:0]  inport_awlen_i
    ,input  [  1:0]  inport_awburst_i
    ,input           inport_wvalid_i
    ,input  [ 31:0]  inport_wdata_i
    ,input  [  3:0]  inport_wstrb_i
    ,input           inport_wlast_i
    ,input           inport_bready_i
    ,input           inport_arvalid_i
    ,input  [ 31:0]  inport_araddr_i
    ,input  [  3:0]  inport_arid_i
    ,input  [  7:0]  inport_arlen_i
    ,input  [  1:0]  inport_arburst_i
    ,input           inport_rready_i
    ,input           mem_awready_i
    ,input           mem_wready_i
    ,input           mem_bvalid_i
    ,input  [  1:0]  mem_bresp_i
    ,input  [  3:0]  mem_bid_i
    ,input           mem_arready_i
    ,input           mem_rvalid_i
    ,input  [ 31:0]  mem_rdata_i
    ,input  [  1:0]  mem_rresp_i
    ,input  [  3:0]  mem_rid_i
    ,input           mem_rlast_i
    ,input           cpu_i_awvalid_i
    ,input  [ 31:0]  cpu_i_awaddr_i
    ,input  [  3:0]  cpu_i_awid_i
    ,input  [  7:0]  cpu_i_awlen_i
    ,input  [  1:0]  cpu_i_awburst_i
    ,input           cpu_i_wvalid_i
    ,input  [ 31:0]  cpu_i_wdata_i
    ,input  [  3:0]  cpu_i_wstrb_i
    ,input           cpu_i_wlast_i
    ,input           cpu_i_bready_i
    ,input           cpu_i_arvalid_i
    ,input  [ 31:0]  cpu_i_araddr_i
    ,input  [  3:0]  cpu_i_arid_i
    ,input  [  7:0]  cpu_i_arlen_i
    ,input  [  1:0]  cpu_i_arburst_i
    ,input           cpu_i_rready_i
    ,input           cpu_d_awvalid_i
    ,input  [ 31:0]  cpu_d_awaddr_i
    ,input  [  3:0]  cpu_d_awid_i
    ,input  [  7:0]  cpu_d_awlen_i
    ,input  [  1:0]  cpu_d_awburst_i
    ,input           cpu_d_wvalid_i
    ,input  [ 31:0]  cpu_d_wdata_i
    ,input  [  3:0]  cpu_d_wstrb_i
    ,input           cpu_d_wlast_i
    ,input           cpu_d_bready_i
    ,input           cpu_d_arvalid_i
    ,input  [ 31:0]  cpu_d_araddr_i
    ,input  [  3:0]  cpu_d_arid_i
    ,input  [  7:0]  cpu_d_arlen_i
    ,input  [  1:0]  cpu_d_arburst_i
    ,input           cpu_d_rready_i
    ,input           spi_miso_i
    ,input           uart_txd_i
    ,input  [ 31:0]  gpio_input_i
    ,input           qspi_miso_i

    // Outputs
    ,output          intr_o
    ,output          inport_awready_o
    ,output          inport_wready_o
    ,output          inport_bvalid_o
    ,output [  1:0]  inport_bresp_o
    ,output [  3:0]  inport_bid_o
    ,output          inport_arready_o
    ,output          inport_rvalid_o
    ,output [ 31:0]  inport_rdata_o
    ,output [  1:0]  inport_rresp_o
    ,output [  3:0]  inport_rid_o
    ,output          inport_rlast_o
    ,output          mem_awvalid_o
    ,output [ 31:0]  mem_awaddr_o
    ,output [  3:0]  mem_awid_o
    ,output [  7:0]  mem_awlen_o
    ,output [  1:0]  mem_awburst_o
    ,output          mem_wvalid_o
    ,output [ 31:0]  mem_wdata_o
    ,output [  3:0]  mem_wstrb_o
    ,output          mem_wlast_o
    ,output          mem_bready_o
    ,output          mem_arvalid_o
    ,output [ 31:0]  mem_araddr_o
    ,output [  3:0]  mem_arid_o
    ,output [  7:0]  mem_arlen_o
    ,output [  1:0]  mem_arburst_o
    ,output          mem_rready_o
    ,output          cpu_i_awready_o
    ,output          cpu_i_wready_o
    ,output          cpu_i_bvalid_o
    ,output [  1:0]  cpu_i_bresp_o
    ,output [  3:0]  cpu_i_bid_o
    ,output          cpu_i_arready_o
    ,output          cpu_i_rvalid_o
    ,output [ 31:0]  cpu_i_rdata_o
    ,output [  1:0]  cpu_i_rresp_o
    ,output [  3:0]  cpu_i_rid_o
    ,output          cpu_i_rlast_o
    ,output          cpu_d_awready_o
    ,output          cpu_d_wready_o
    ,output          cpu_d_bvalid_o
    ,output [  1:0]  cpu_d_bresp_o
    ,output [  3:0]  cpu_d_bid_o
    ,output          cpu_d_arready_o
    ,output          cpu_d_rvalid_o
    ,output [ 31:0]  cpu_d_rdata_o
    ,output [  1:0]  cpu_d_rresp_o
    ,output [  3:0]  cpu_d_rid_o
    ,output          cpu_d_rlast_o
    ,output          spi_clk_o
    ,output          spi_mosi_o
    ,output          spi_cs_o
    ,output          uart_rxd_o
    ,output [ 31:0]  gpio_output_o
    ,output [ 31:0]  gpio_output_enable_o
    ,output          qspi_clk_o
    ,output          qspi_mosi_o
    ,output          qspi_cs_o
    // ---- 方案② 加速器宽 DMA master(位宽=DRAM_DW;DRAM_DW=32 时全 tie-off)----
    //   旁路 32-bit arb,在上层(biriscv_soc)与升宽后的 CPU 路在 axi_arb_wide 合流。
    ,output [  3:0]          accw_dma_awid_o
    ,output [ 31:0]          accw_dma_awaddr_o
    ,output [  7:0]          accw_dma_awlen_o
    ,output [  1:0]          accw_dma_awburst_o
    ,output                  accw_dma_awvalid_o
    ,input                   accw_dma_awready_i
    ,output [DRAM_DW-1:0]    accw_dma_wdata_o
    ,output [DRAM_DW/8-1:0]  accw_dma_wstrb_o
    ,output                  accw_dma_wlast_o
    ,output                  accw_dma_wvalid_o
    ,input                   accw_dma_wready_i
    ,input  [  3:0]          accw_dma_bid_i
    ,input  [  1:0]          accw_dma_bresp_i
    ,input                   accw_dma_bvalid_i
    ,output                  accw_dma_bready_o
    ,output [  3:0]          accw_dma_arid_o
    ,output [ 31:0]          accw_dma_araddr_o
    ,output [  7:0]          accw_dma_arlen_o
    ,output [  1:0]          accw_dma_arburst_o
    ,output                  accw_dma_arvalid_o
    ,input                   accw_dma_arready_i
    ,input  [  3:0]          accw_dma_rid_i
    ,input  [DRAM_DW-1:0]    accw_dma_rdata_i
    ,input  [  1:0]          accw_dma_rresp_i
    ,input                   accw_dma_rlast_i
    ,input                   accw_dma_rvalid_i
    ,output                  accw_dma_rready_o
`ifdef ACC_RD512
    // MX 算子的 512 位只读主口(multi-hp 研究):原样穿出 SoC(不进 32 位 arb,也不进宽位仲裁),板级顶层拆两路接 HP2 / HP3
    ,output [  3:0]          accmx_dma_arid_o
    ,output [ 31:0]          accmx_dma_araddr_o
    ,output [  7:0]          accmx_dma_arlen_o
    ,output                  accmx_dma_arvalid_o
    ,input                   accmx_dma_arready_i
    ,input  [511:0]          accmx_dma_rdata_i
    ,input  [  1:0]          accmx_dma_rresp_i
    ,input                   accmx_dma_rlast_i
    ,input                   accmx_dma_rvalid_i
    ,output                  accmx_dma_rready_o
`endif
`ifdef ACC_WT_HP3
    // 加速器第二个只读主口(multi-hp 研究):矩阵组的权重口,原样穿出 SoC(不进 32 位 arb,也不进宽位仲裁),上层接 HP3
    ,output [  3:0]          accwt_dma_arid_o
    ,output [ 31:0]          accwt_dma_araddr_o
    ,output [  7:0]          accwt_dma_arlen_o
    ,output                  accwt_dma_arvalid_o
    ,input                   accwt_dma_arready_i
    ,input  [DRAM_DW-1:0]    accwt_dma_rdata_i
    ,input  [  1:0]          accwt_dma_rresp_i
    ,input                   accwt_dma_rvalid_i
    ,output                  accwt_dma_rready_o
`endif
);

wire  [  3:0]  axi_retime_arid_w;
wire           axi_arb_out_arvalid_w;
wire           axi_retime_arvalid_w;
wire           axi_tap_output2_wvalid_w;
wire           axi_arb_out_rready_w;
wire           axi_arb_out_wvalid_w;
wire           axi_tap_output0_awready_w;
wire  [  3:0]  axi_arb_out_arid_w;
wire  [ 31:0]  axi_tap_output3_wdata_w;
wire           axi_tap_output2_arvalid_w;
wire  [  3:0]  axi_retime_wstrb_w;
wire  [  3:0]  axi_arb_out_bid_w;
wire           axi_tap_output2_rvalid_w;
wire           axi_tap_output3_wready_w;
wire  [ 31:0]  axi_tap_output0_araddr_w;
wire           axi_tap_output4_awready_w;
wire           axi_tap_output4_wvalid_w;
wire           axi_tap_output3_wvalid_w;
wire  [  3:0]  axi_tap_output3_wstrb_w;
wire           axi_arb_out_awready_w;
wire           axi_arb_out_wready_w;
wire           axi_retime_wready_w;
wire           axi_arb_out_bready_w;
wire           axi_tap_output0_arready_w;
wire           axi_arb_out_wlast_w;
wire  [ 31:0]  axi_tap_output4_awaddr_w;
wire           axi_tap_output4_arvalid_w;
wire           axi_tap_output3_arready_w;
wire           axi_retime_wlast_w;
wire  [  7:0]  axi_arb_out_awlen_w;
wire           axi_tap_output3_bvalid_w;
wire           axi_tap_output1_awready_w;
wire           axi_retime_awvalid_w;
wire           axi_tap_output4_awvalid_w;
wire  [  1:0]  axi_tap_output2_rresp_w;
wire  [  1:0]  axi_arb_out_awburst_w;
wire           axi_tap_output1_arvalid_w;
wire  [  3:0]  axi_arb_out_rid_w;
wire  [  1:0]  axi_arb_out_bresp_w;
wire  [  1:0]  axi_tap_output3_bresp_w;
wire  [  1:0]  axi_tap_output2_bresp_w;
wire  [  1:0]  axi_retime_arburst_w;
wire  [ 31:0]  axi_tap_output3_awaddr_w;
wire  [ 31:0]  axi_retime_rdata_w;
wire           axi_tap_output2_arready_w;
wire  [ 31:0]  axi_tap_output4_rdata_w;
wire           axi_tap_output4_arready_w;
wire  [  1:0]  axi_tap_output0_bresp_w;
wire           axi_retime_bvalid_w;
wire  [  1:0]  axi_tap_output4_bresp_w;
wire           axi_tap_output1_bready_w;
wire           axi_tap_output0_bready_w;
wire           axi_retime_awready_w;
wire           axi_tap_output1_awvalid_w;
wire           axi_retime_rlast_w;
wire  [ 31:0]  axi_arb_out_araddr_w;
wire           axi_tap_output0_rready_w;
wire           axi_tap_output2_bready_w;
wire           axi_tap_output2_wready_w;
wire  [  3:0]  axi_retime_rid_w;
wire  [  1:0]  axi_arb_out_rresp_w;
wire           axi_retime_arready_w;
wire  [  7:0]  axi_retime_awlen_w;
wire           axi_tap_output0_arvalid_w;
wire  [  1:0]  axi_retime_rresp_w;
wire  [ 31:0]  axi_tap_output4_araddr_w;
wire  [  3:0]  axi_retime_bid_w;
wire           axi_tap_output0_rvalid_w;
wire           axi_tap_output0_wvalid_w;
wire           axi_tap_output3_rvalid_w;
wire           axi_tap_output0_wready_w;
wire  [ 31:0]  axi_tap_output0_awaddr_w;
wire           axi_tap_output1_wready_w;
wire  [ 31:0]  axi_arb_out_awaddr_w;
wire           axi_arb_out_rvalid_w;
wire           interrupt1_w;
wire           interrupt0_w;
wire           interrupt3_w;
wire           interrupt2_w;
wire           interrupt5_w;          // qspi flash 控制器中断
// QSPI flash 控制器(PERIPH5 @0x95000000)的 AXI-Lite 连线
wire           axi_tap_output5_awvalid_w, axi_tap_output5_wvalid_w;
wire           axi_tap_output5_bready_w,  axi_tap_output5_arvalid_w;
wire           axi_tap_output5_rready_w;
wire  [ 31:0]  axi_tap_output5_awaddr_w,  axi_tap_output5_wdata_w, axi_tap_output5_araddr_w;
wire  [  3:0]  axi_tap_output5_wstrb_w;
wire           axi_tap_output5_awready_w, axi_tap_output5_wready_w;
wire           axi_tap_output5_bvalid_w,  axi_tap_output5_arready_w, axi_tap_output5_rvalid_w;
wire  [  1:0]  axi_tap_output5_bresp_w,   axi_tap_output5_rresp_w;
wire  [ 31:0]  axi_tap_output5_rdata_w;
wire  [ 31:0]  axi_retime_wdata_w;
wire           axi_tap_output3_awvalid_w;
wire           axi_tap_output4_rready_w;
wire           axi_tap_output1_rvalid_w;
wire  [ 31:0]  axi_tap_output3_rdata_w;
wire           axi_retime_bready_w;
wire  [  1:0]  axi_retime_awburst_w;
wire  [  3:0]  axi_arb_out_wstrb_w;
wire           axi_tap_output1_wvalid_w;
wire  [  3:0]  axi_tap_output1_wstrb_w;
wire           axi_tap_output2_rready_w;
wire  [  3:0]  axi_tap_output2_wstrb_w;
wire  [ 31:0]  axi_tap_output1_awaddr_w;
wire  [  3:0]  axi_tap_output4_wstrb_w;
wire           axi_tap_output0_bvalid_w;
wire  [ 31:0]  axi_arb_out_wdata_w;
wire           axi_arb_out_rlast_w;
wire  [ 31:0]  axi_tap_output0_rdata_w;
wire  [  1:0]  axi_arb_out_arburst_w;
wire           axi_tap_output0_awvalid_w;
wire           axi_tap_output4_rvalid_w;
wire           axi_tap_output1_bvalid_w;
wire           axi_retime_rready_w;
wire           axi_tap_output1_rready_w;
wire  [ 31:0]  axi_tap_output4_wdata_w;
wire  [ 31:0]  axi_tap_output2_wdata_w;
wire  [ 31:0]  axi_tap_output0_wdata_w;
wire  [ 31:0]  axi_tap_output2_araddr_w;
wire  [  1:0]  axi_tap_output0_rresp_w;
wire           axi_retime_rvalid_w;
wire  [ 31:0]  axi_tap_output2_awaddr_w;
wire  [ 31:0]  axi_tap_output2_rdata_w;
wire           axi_tap_output4_wready_w;
wire  [ 31:0]  axi_tap_output1_araddr_w;
wire  [ 31:0]  axi_retime_araddr_w;
wire           axi_tap_output3_arvalid_w;
wire  [  1:0]  axi_tap_output3_rresp_w;
wire           axi_arb_out_bvalid_w;
wire           axi_arb_out_arready_w;
wire  [ 31:0]  axi_arb_out_rdata_w;
wire           axi_arb_out_awvalid_w;
wire           axi_tap_output3_awready_w;
wire           axi_tap_output2_awready_w;
wire  [ 31:0]  axi_retime_awaddr_w;
wire  [  3:0]  axi_arb_out_awid_w;
wire           axi_tap_output3_bready_w;
wire  [  1:0]  axi_retime_bresp_w;
wire           axi_retime_wvalid_w;
wire  [  1:0]  axi_tap_output1_bresp_w;
wire  [ 31:0]  axi_tap_output1_rdata_w;
wire           axi_tap_output1_arready_w;
wire  [  7:0]  axi_retime_arlen_w;
wire           axi_tap_output3_rready_w;
wire  [ 31:0]  axi_tap_output3_araddr_w;
wire           axi_tap_output2_awvalid_w;
wire  [  7:0]  axi_arb_out_arlen_w;
wire  [  3:0]  axi_retime_awid_w;
wire  [  1:0]  axi_tap_output4_rresp_w;
wire  [  1:0]  axi_tap_output1_rresp_w;
wire  [  3:0]  axi_tap_output0_wstrb_w;
wire           axi_tap_output2_bvalid_w;
wire           axi_tap_output4_bready_w;
wire  [ 31:0]  axi_tap_output1_wdata_w;
wire           axi_tap_output4_bvalid_w;


irq_ctrl u_intc
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.cfg_awvalid_i(axi_tap_output0_awvalid_w)
    ,.cfg_awaddr_i(axi_tap_output0_awaddr_w)
    ,.cfg_wvalid_i(axi_tap_output0_wvalid_w)
    ,.cfg_wdata_i(axi_tap_output0_wdata_w)
    ,.cfg_wstrb_i(axi_tap_output0_wstrb_w)
    ,.cfg_bready_i(axi_tap_output0_bready_w)
    ,.cfg_arvalid_i(axi_tap_output0_arvalid_w)
    ,.cfg_araddr_i(axi_tap_output0_araddr_w)
    ,.cfg_rready_i(axi_tap_output0_rready_w)
    ,.interrupt0_i(interrupt0_w)
    ,.interrupt1_i(interrupt1_w)
    ,.interrupt2_i(interrupt2_w)
    ,.interrupt3_i(interrupt3_w)
    ,.interrupt4_i(acc_intr_w)     // 第 5 路:Aivado 加速器 done 中断

    // Outputs
    ,.cfg_awready_o(axi_tap_output0_awready_w)
    ,.cfg_wready_o(axi_tap_output0_wready_w)
    ,.cfg_bvalid_o(axi_tap_output0_bvalid_w)
    ,.cfg_bresp_o(axi_tap_output0_bresp_w)
    ,.cfg_arready_o(axi_tap_output0_arready_w)
    ,.cfg_rvalid_o(axi_tap_output0_rvalid_w)
    ,.cfg_rdata_o(axi_tap_output0_rdata_w)
    ,.cfg_rresp_o(axi_tap_output0_rresp_w)
    ,.intr_o(intr_o)
);


uart_lite u_uart
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.cfg_awvalid_i(axi_tap_output2_awvalid_w)
    ,.cfg_awaddr_i(axi_tap_output2_awaddr_w)
    ,.cfg_wvalid_i(axi_tap_output2_wvalid_w)
    ,.cfg_wdata_i(axi_tap_output2_wdata_w)
    ,.cfg_wstrb_i(axi_tap_output2_wstrb_w)
    ,.cfg_bready_i(axi_tap_output2_bready_w)
    ,.cfg_arvalid_i(axi_tap_output2_arvalid_w)
    ,.cfg_araddr_i(axi_tap_output2_araddr_w)
    ,.cfg_rready_i(axi_tap_output2_rready_w)
    ,.rx_i(uart_txd_i)

    // Outputs
    ,.cfg_awready_o(axi_tap_output2_awready_w)
    ,.cfg_wready_o(axi_tap_output2_wready_w)
    ,.cfg_bvalid_o(axi_tap_output2_bvalid_w)
    ,.cfg_bresp_o(axi_tap_output2_bresp_w)
    ,.cfg_arready_o(axi_tap_output2_arready_w)
    ,.cfg_rvalid_o(axi_tap_output2_rvalid_w)
    ,.cfg_rdata_o(axi_tap_output2_rdata_w)
    ,.cfg_rresp_o(axi_tap_output2_rresp_w)
    ,.tx_o(uart_rxd_o)
    ,.intr_o(interrupt1_w)
);


timer u_timer
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.cfg_awvalid_i(axi_tap_output1_awvalid_w)
    ,.cfg_awaddr_i(axi_tap_output1_awaddr_w)
    ,.cfg_wvalid_i(axi_tap_output1_wvalid_w)
    ,.cfg_wdata_i(axi_tap_output1_wdata_w)
    ,.cfg_wstrb_i(axi_tap_output1_wstrb_w)
    ,.cfg_bready_i(axi_tap_output1_bready_w)
    ,.cfg_arvalid_i(axi_tap_output1_arvalid_w)
    ,.cfg_araddr_i(axi_tap_output1_araddr_w)
    ,.cfg_rready_i(axi_tap_output1_rready_w)

    // Outputs
    ,.cfg_awready_o(axi_tap_output1_awready_w)
    ,.cfg_wready_o(axi_tap_output1_wready_w)
    ,.cfg_bvalid_o(axi_tap_output1_bvalid_w)
    ,.cfg_bresp_o(axi_tap_output1_bresp_w)
    ,.cfg_arready_o(axi_tap_output1_arready_w)
    ,.cfg_rvalid_o(axi_tap_output1_rvalid_w)
    ,.cfg_rdata_o(axi_tap_output1_rdata_w)
    ,.cfg_rresp_o(axi_tap_output1_rresp_w)
    ,.intr_o(interrupt0_w)
);


axi4_lite_tap u_axi_tap
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.inport_awvalid_i(axi_arb_out_awvalid_w)
    ,.inport_awaddr_i(axi_arb_out_awaddr_w)
    ,.inport_awid_i(axi_arb_out_awid_w)
    ,.inport_awlen_i(axi_arb_out_awlen_w)
    ,.inport_awburst_i(axi_arb_out_awburst_w)
    ,.inport_wvalid_i(axi_arb_out_wvalid_w)
    ,.inport_wdata_i(axi_arb_out_wdata_w)
    ,.inport_wstrb_i(axi_arb_out_wstrb_w)
    ,.inport_wlast_i(axi_arb_out_wlast_w)
    ,.inport_bready_i(axi_arb_out_bready_w)
    ,.inport_arvalid_i(axi_arb_out_arvalid_w)
    ,.inport_araddr_i(axi_arb_out_araddr_w)
    ,.inport_arid_i(axi_arb_out_arid_w)
    ,.inport_arlen_i(axi_arb_out_arlen_w)
    ,.inport_arburst_i(axi_arb_out_arburst_w)
    ,.inport_rready_i(axi_arb_out_rready_w)
    ,.outport_awready_i(axi_retime_awready_w)
    ,.outport_wready_i(axi_retime_wready_w)
    ,.outport_bvalid_i(axi_retime_bvalid_w)
    ,.outport_bresp_i(axi_retime_bresp_w)
    ,.outport_bid_i(axi_retime_bid_w)
    ,.outport_arready_i(axi_retime_arready_w)
    ,.outport_rvalid_i(axi_retime_rvalid_w)
    ,.outport_rdata_i(axi_retime_rdata_w)
    ,.outport_rresp_i(axi_retime_rresp_w)
    ,.outport_rid_i(axi_retime_rid_w)
    ,.outport_rlast_i(axi_retime_rlast_w)
    ,.outport_peripheral0_awready_i(axi_tap_output0_awready_w)
    ,.outport_peripheral0_wready_i(axi_tap_output0_wready_w)
    ,.outport_peripheral0_bvalid_i(axi_tap_output0_bvalid_w)
    ,.outport_peripheral0_bresp_i(axi_tap_output0_bresp_w)
    ,.outport_peripheral0_arready_i(axi_tap_output0_arready_w)
    ,.outport_peripheral0_rvalid_i(axi_tap_output0_rvalid_w)
    ,.outport_peripheral0_rdata_i(axi_tap_output0_rdata_w)
    ,.outport_peripheral0_rresp_i(axi_tap_output0_rresp_w)
    ,.outport_peripheral1_awready_i(axi_tap_output1_awready_w)
    ,.outport_peripheral1_wready_i(axi_tap_output1_wready_w)
    ,.outport_peripheral1_bvalid_i(axi_tap_output1_bvalid_w)
    ,.outport_peripheral1_bresp_i(axi_tap_output1_bresp_w)
    ,.outport_peripheral1_arready_i(axi_tap_output1_arready_w)
    ,.outport_peripheral1_rvalid_i(axi_tap_output1_rvalid_w)
    ,.outport_peripheral1_rdata_i(axi_tap_output1_rdata_w)
    ,.outport_peripheral1_rresp_i(axi_tap_output1_rresp_w)
    ,.outport_peripheral2_awready_i(axi_tap_output2_awready_w)
    ,.outport_peripheral2_wready_i(axi_tap_output2_wready_w)
    ,.outport_peripheral2_bvalid_i(axi_tap_output2_bvalid_w)
    ,.outport_peripheral2_bresp_i(axi_tap_output2_bresp_w)
    ,.outport_peripheral2_arready_i(axi_tap_output2_arready_w)
    ,.outport_peripheral2_rvalid_i(axi_tap_output2_rvalid_w)
    ,.outport_peripheral2_rdata_i(axi_tap_output2_rdata_w)
    ,.outport_peripheral2_rresp_i(axi_tap_output2_rresp_w)
    ,.outport_peripheral3_awready_i(axi_tap_output3_awready_w)
    ,.outport_peripheral3_wready_i(axi_tap_output3_wready_w)
    ,.outport_peripheral3_bvalid_i(axi_tap_output3_bvalid_w)
    ,.outport_peripheral3_bresp_i(axi_tap_output3_bresp_w)
    ,.outport_peripheral3_arready_i(axi_tap_output3_arready_w)
    ,.outport_peripheral3_rvalid_i(axi_tap_output3_rvalid_w)
    ,.outport_peripheral3_rdata_i(axi_tap_output3_rdata_w)
    ,.outport_peripheral3_rresp_i(axi_tap_output3_rresp_w)
    ,.outport_peripheral4_awready_i(axi_tap_output4_awready_w)
    ,.outport_peripheral4_wready_i(axi_tap_output4_wready_w)
    ,.outport_peripheral4_bvalid_i(axi_tap_output4_bvalid_w)
    ,.outport_peripheral4_bresp_i(axi_tap_output4_bresp_w)
    ,.outport_peripheral4_arready_i(axi_tap_output4_arready_w)
    ,.outport_peripheral4_rvalid_i(axi_tap_output4_rvalid_w)
    ,.outport_peripheral4_rdata_i(axi_tap_output4_rdata_w)
    ,.outport_peripheral4_rresp_i(axi_tap_output4_rresp_w)
    ,.outport_peripheral5_awready_i(axi_tap_output5_awready_w)
    ,.outport_peripheral5_wready_i(axi_tap_output5_wready_w)
    ,.outport_peripheral5_bvalid_i(axi_tap_output5_bvalid_w)
    ,.outport_peripheral5_bresp_i(axi_tap_output5_bresp_w)
    ,.outport_peripheral5_arready_i(axi_tap_output5_arready_w)
    ,.outport_peripheral5_rvalid_i(axi_tap_output5_rvalid_w)
    ,.outport_peripheral5_rdata_i(axi_tap_output5_rdata_w)
    ,.outport_peripheral5_rresp_i(axi_tap_output5_rresp_w)
    ,.outport_peripheral6_awready_i(axi_tap_output6_awready_w)
    ,.outport_peripheral6_wready_i(axi_tap_output6_wready_w)
    ,.outport_peripheral6_bvalid_i(axi_tap_output6_bvalid_w)
    ,.outport_peripheral6_bresp_i(axi_tap_output6_bresp_w)
    ,.outport_peripheral6_arready_i(axi_tap_output6_arready_w)
    ,.outport_peripheral6_rvalid_i(axi_tap_output6_rvalid_w)
    ,.outport_peripheral6_rdata_i(axi_tap_output6_rdata_w)
    ,.outport_peripheral6_rresp_i(axi_tap_output6_rresp_w)
    ,.outport_peripheral7_awready_i(axi_tap_output7_awready_w)
    ,.outport_peripheral7_wready_i(axi_tap_output7_wready_w)
    ,.outport_peripheral7_bvalid_i(axi_tap_output7_bvalid_w)
    ,.outport_peripheral7_bresp_i(axi_tap_output7_bresp_w)
    ,.outport_peripheral7_arready_i(axi_tap_output7_arready_w)
    ,.outport_peripheral7_rvalid_i(axi_tap_output7_rvalid_w)
    ,.outport_peripheral7_rdata_i(axi_tap_output7_rdata_w)
    ,.outport_peripheral7_rresp_i(axi_tap_output7_rresp_w)

    // Outputs
    ,.inport_awready_o(axi_arb_out_awready_w)
    ,.inport_wready_o(axi_arb_out_wready_w)
    ,.inport_bvalid_o(axi_arb_out_bvalid_w)
    ,.inport_bresp_o(axi_arb_out_bresp_w)
    ,.inport_bid_o(axi_arb_out_bid_w)
    ,.inport_arready_o(axi_arb_out_arready_w)
    ,.inport_rvalid_o(axi_arb_out_rvalid_w)
    ,.inport_rdata_o(axi_arb_out_rdata_w)
    ,.inport_rresp_o(axi_arb_out_rresp_w)
    ,.inport_rid_o(axi_arb_out_rid_w)
    ,.inport_rlast_o(axi_arb_out_rlast_w)
    ,.outport_awvalid_o(axi_retime_awvalid_w)
    ,.outport_awaddr_o(axi_retime_awaddr_w)
    ,.outport_awid_o(axi_retime_awid_w)
    ,.outport_awlen_o(axi_retime_awlen_w)
    ,.outport_awburst_o(axi_retime_awburst_w)
    ,.outport_wvalid_o(axi_retime_wvalid_w)
    ,.outport_wdata_o(axi_retime_wdata_w)
    ,.outport_wstrb_o(axi_retime_wstrb_w)
    ,.outport_wlast_o(axi_retime_wlast_w)
    ,.outport_bready_o(axi_retime_bready_w)
    ,.outport_arvalid_o(axi_retime_arvalid_w)
    ,.outport_araddr_o(axi_retime_araddr_w)
    ,.outport_arid_o(axi_retime_arid_w)
    ,.outport_arlen_o(axi_retime_arlen_w)
    ,.outport_arburst_o(axi_retime_arburst_w)
    ,.outport_rready_o(axi_retime_rready_w)
    ,.outport_peripheral0_awvalid_o(axi_tap_output0_awvalid_w)
    ,.outport_peripheral0_awaddr_o(axi_tap_output0_awaddr_w)
    ,.outport_peripheral0_wvalid_o(axi_tap_output0_wvalid_w)
    ,.outport_peripheral0_wdata_o(axi_tap_output0_wdata_w)
    ,.outport_peripheral0_wstrb_o(axi_tap_output0_wstrb_w)
    ,.outport_peripheral0_bready_o(axi_tap_output0_bready_w)
    ,.outport_peripheral0_arvalid_o(axi_tap_output0_arvalid_w)
    ,.outport_peripheral0_araddr_o(axi_tap_output0_araddr_w)
    ,.outport_peripheral0_rready_o(axi_tap_output0_rready_w)
    ,.outport_peripheral1_awvalid_o(axi_tap_output1_awvalid_w)
    ,.outport_peripheral1_awaddr_o(axi_tap_output1_awaddr_w)
    ,.outport_peripheral1_wvalid_o(axi_tap_output1_wvalid_w)
    ,.outport_peripheral1_wdata_o(axi_tap_output1_wdata_w)
    ,.outport_peripheral1_wstrb_o(axi_tap_output1_wstrb_w)
    ,.outport_peripheral1_bready_o(axi_tap_output1_bready_w)
    ,.outport_peripheral1_arvalid_o(axi_tap_output1_arvalid_w)
    ,.outport_peripheral1_araddr_o(axi_tap_output1_araddr_w)
    ,.outport_peripheral1_rready_o(axi_tap_output1_rready_w)
    ,.outport_peripheral2_awvalid_o(axi_tap_output2_awvalid_w)
    ,.outport_peripheral2_awaddr_o(axi_tap_output2_awaddr_w)
    ,.outport_peripheral2_wvalid_o(axi_tap_output2_wvalid_w)
    ,.outport_peripheral2_wdata_o(axi_tap_output2_wdata_w)
    ,.outport_peripheral2_wstrb_o(axi_tap_output2_wstrb_w)
    ,.outport_peripheral2_bready_o(axi_tap_output2_bready_w)
    ,.outport_peripheral2_arvalid_o(axi_tap_output2_arvalid_w)
    ,.outport_peripheral2_araddr_o(axi_tap_output2_araddr_w)
    ,.outport_peripheral2_rready_o(axi_tap_output2_rready_w)
    ,.outport_peripheral3_awvalid_o(axi_tap_output3_awvalid_w)
    ,.outport_peripheral3_awaddr_o(axi_tap_output3_awaddr_w)
    ,.outport_peripheral3_wvalid_o(axi_tap_output3_wvalid_w)
    ,.outport_peripheral3_wdata_o(axi_tap_output3_wdata_w)
    ,.outport_peripheral3_wstrb_o(axi_tap_output3_wstrb_w)
    ,.outport_peripheral3_bready_o(axi_tap_output3_bready_w)
    ,.outport_peripheral3_arvalid_o(axi_tap_output3_arvalid_w)
    ,.outport_peripheral3_araddr_o(axi_tap_output3_araddr_w)
    ,.outport_peripheral3_rready_o(axi_tap_output3_rready_w)
    ,.outport_peripheral4_awvalid_o(axi_tap_output4_awvalid_w)
    ,.outport_peripheral4_awaddr_o(axi_tap_output4_awaddr_w)
    ,.outport_peripheral4_wvalid_o(axi_tap_output4_wvalid_w)
    ,.outport_peripheral4_wdata_o(axi_tap_output4_wdata_w)
    ,.outport_peripheral4_wstrb_o(axi_tap_output4_wstrb_w)
    ,.outport_peripheral4_bready_o(axi_tap_output4_bready_w)
    ,.outport_peripheral4_arvalid_o(axi_tap_output4_arvalid_w)
    ,.outport_peripheral4_araddr_o(axi_tap_output4_araddr_w)
    ,.outport_peripheral4_rready_o(axi_tap_output4_rready_w)
    ,.outport_peripheral5_awvalid_o(axi_tap_output5_awvalid_w)
    ,.outport_peripheral5_awaddr_o(axi_tap_output5_awaddr_w)
    ,.outport_peripheral5_wvalid_o(axi_tap_output5_wvalid_w)
    ,.outport_peripheral5_wdata_o(axi_tap_output5_wdata_w)
    ,.outport_peripheral5_wstrb_o(axi_tap_output5_wstrb_w)
    ,.outport_peripheral5_bready_o(axi_tap_output5_bready_w)
    ,.outport_peripheral5_arvalid_o(axi_tap_output5_arvalid_w)
    ,.outport_peripheral5_araddr_o(axi_tap_output5_araddr_w)
    ,.outport_peripheral5_rready_o(axi_tap_output5_rready_w)
    ,.outport_peripheral6_awvalid_o(axi_tap_output6_awvalid_w)
    ,.outport_peripheral6_awaddr_o(axi_tap_output6_awaddr_w)
    ,.outport_peripheral6_wvalid_o(axi_tap_output6_wvalid_w)
    ,.outport_peripheral6_wdata_o(axi_tap_output6_wdata_w)
    ,.outport_peripheral6_wstrb_o(axi_tap_output6_wstrb_w)
    ,.outport_peripheral6_bready_o(axi_tap_output6_bready_w)
    ,.outport_peripheral6_arvalid_o(axi_tap_output6_arvalid_w)
    ,.outport_peripheral6_araddr_o(axi_tap_output6_araddr_w)
    ,.outport_peripheral6_rready_o(axi_tap_output6_rready_w)
    ,.outport_peripheral7_awvalid_o(axi_tap_output7_awvalid_w)
    ,.outport_peripheral7_awaddr_o(axi_tap_output7_awaddr_w)
    ,.outport_peripheral7_wvalid_o(axi_tap_output7_wvalid_w)
    ,.outport_peripheral7_wdata_o(axi_tap_output7_wdata_w)
    ,.outport_peripheral7_wstrb_o(axi_tap_output7_wstrb_w)
    ,.outport_peripheral7_bready_o(axi_tap_output7_bready_w)
    ,.outport_peripheral7_arvalid_o(axi_tap_output7_arvalid_w)
    ,.outport_peripheral7_araddr_o(axi_tap_output7_araddr_w)
    ,.outport_peripheral7_rready_o(axi_tap_output7_rready_w)
);


axi4_arb u_arb
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.inport0_awvalid_i(inport_awvalid_i)
    ,.inport0_awaddr_i(inport_awaddr_i)
    ,.inport0_awid_i(inport_awid_i)
    ,.inport0_awlen_i(inport_awlen_i)
    ,.inport0_awburst_i(inport_awburst_i)
    ,.inport0_wvalid_i(inport_wvalid_i)
    ,.inport0_wdata_i(inport_wdata_i)
    ,.inport0_wstrb_i(inport_wstrb_i)
    ,.inport0_wlast_i(inport_wlast_i)
    ,.inport0_bready_i(inport_bready_i)
    ,.inport0_arvalid_i(inport_arvalid_i)
    ,.inport0_araddr_i(inport_araddr_i)
    ,.inport0_arid_i(inport_arid_i)
    ,.inport0_arlen_i(inport_arlen_i)
    ,.inport0_arburst_i(inport_arburst_i)
    ,.inport0_rready_i(inport_rready_i)
    ,.inport1_awvalid_i(cpu_d_awvalid_i)
    ,.inport1_awaddr_i(cpu_d_awaddr_i)
    ,.inport1_awid_i(cpu_d_awid_i)
    ,.inport1_awlen_i(cpu_d_awlen_i)
    ,.inport1_awburst_i(cpu_d_awburst_i)
    ,.inport1_wvalid_i(cpu_d_wvalid_i)
    ,.inport1_wdata_i(cpu_d_wdata_i)
    ,.inport1_wstrb_i(cpu_d_wstrb_i)
    ,.inport1_wlast_i(cpu_d_wlast_i)
    ,.inport1_bready_i(cpu_d_bready_i)
    ,.inport1_arvalid_i(cpu_d_arvalid_i)
    ,.inport1_araddr_i(cpu_d_araddr_i)
    ,.inport1_arid_i(cpu_d_arid_i)
    ,.inport1_arlen_i(cpu_d_arlen_i)
    ,.inport1_arburst_i(cpu_d_arburst_i)
    ,.inport1_rready_i(cpu_d_rready_i)
    ,.inport2_awvalid_i(cpu_i_awvalid_i)
    ,.inport2_awaddr_i(cpu_i_awaddr_i)
    ,.inport2_awid_i(cpu_i_awid_i)
    ,.inport2_awlen_i(cpu_i_awlen_i)
    ,.inport2_awburst_i(cpu_i_awburst_i)
    ,.inport2_wvalid_i(cpu_i_wvalid_i)
    ,.inport2_wdata_i(cpu_i_wdata_i)
    ,.inport2_wstrb_i(cpu_i_wstrb_i)
    ,.inport2_wlast_i(cpu_i_wlast_i)
    ,.inport2_bready_i(cpu_i_bready_i)
    ,.inport2_arvalid_i(cpu_i_arvalid_i)
    ,.inport2_araddr_i(cpu_i_araddr_i)
    ,.inport2_arid_i(cpu_i_arid_i)
    ,.inport2_arlen_i(cpu_i_arlen_i)
    ,.inport2_arburst_i(cpu_i_arburst_i)
    ,.inport2_rready_i(cpu_i_rready_i)
    ,.inport3_awvalid_i(arb3_awvalid_w)
    ,.inport3_awaddr_i(arb3_awaddr_w)
    ,.inport3_awid_i(arb3_awid_w)
    ,.inport3_awlen_i(arb3_awlen_w)
    ,.inport3_awburst_i(arb3_awburst_w)
    ,.inport3_wvalid_i(arb3_wvalid_w)
    ,.inport3_wdata_i(arb3_wdata_w)
    ,.inport3_wstrb_i(arb3_wstrb_w)
    ,.inport3_wlast_i(arb3_wlast_w)
    ,.inport3_bready_i(arb3_bready_w)
    ,.inport3_arvalid_i(arb3_arvalid_w)
    ,.inport3_araddr_i(arb3_araddr_w)
    ,.inport3_arid_i(arb3_arid_w)
    ,.inport3_arlen_i(arb3_arlen_w)
    ,.inport3_arburst_i(arb3_arburst_w)
    ,.inport3_rready_i(arb3_rready_w)
    ,.outport_awready_i(axi_arb_out_awready_w)
    ,.outport_wready_i(axi_arb_out_wready_w)
    ,.outport_bvalid_i(axi_arb_out_bvalid_w)
    ,.outport_bresp_i(axi_arb_out_bresp_w)
    ,.outport_bid_i(axi_arb_out_bid_w)
    ,.outport_arready_i(axi_arb_out_arready_w)
    ,.outport_rvalid_i(axi_arb_out_rvalid_w)
    ,.outport_rdata_i(axi_arb_out_rdata_w)
    ,.outport_rresp_i(axi_arb_out_rresp_w)
    ,.outport_rid_i(axi_arb_out_rid_w)
    ,.outport_rlast_i(axi_arb_out_rlast_w)

    // Outputs
    ,.inport0_awready_o(inport_awready_o)
    ,.inport0_wready_o(inport_wready_o)
    ,.inport0_bvalid_o(inport_bvalid_o)
    ,.inport0_bresp_o(inport_bresp_o)
    ,.inport0_bid_o(inport_bid_o)
    ,.inport0_arready_o(inport_arready_o)
    ,.inport0_rvalid_o(inport_rvalid_o)
    ,.inport0_rdata_o(inport_rdata_o)
    ,.inport0_rresp_o(inport_rresp_o)
    ,.inport0_rid_o(inport_rid_o)
    ,.inport0_rlast_o(inport_rlast_o)
    ,.inport1_awready_o(cpu_d_awready_o)
    ,.inport1_wready_o(cpu_d_wready_o)
    ,.inport1_bvalid_o(cpu_d_bvalid_o)
    ,.inport1_bresp_o(cpu_d_bresp_o)
    ,.inport1_bid_o(cpu_d_bid_o)
    ,.inport1_arready_o(cpu_d_arready_o)
    ,.inport1_rvalid_o(cpu_d_rvalid_o)
    ,.inport1_rdata_o(cpu_d_rdata_o)
    ,.inport1_rresp_o(cpu_d_rresp_o)
    ,.inport1_rid_o(cpu_d_rid_o)
    ,.inport1_rlast_o(cpu_d_rlast_o)
    ,.inport2_awready_o(cpu_i_awready_o)
    ,.inport2_wready_o(cpu_i_wready_o)
    ,.inport2_bvalid_o(cpu_i_bvalid_o)
    ,.inport2_bresp_o(cpu_i_bresp_o)
    ,.inport2_bid_o(cpu_i_bid_o)
    ,.inport2_arready_o(cpu_i_arready_o)
    ,.inport2_rvalid_o(cpu_i_rvalid_o)
    ,.inport2_rdata_o(cpu_i_rdata_o)
    ,.inport2_rresp_o(cpu_i_rresp_o)
    ,.inport2_rid_o(cpu_i_rid_o)
    ,.inport2_rlast_o(cpu_i_rlast_o)
    ,.inport3_awready_o(arb3_awready_w)
    ,.inport3_wready_o(arb3_wready_w)
    ,.inport3_bvalid_o(arb3_bvalid_w)
    ,.inport3_bresp_o(arb3_bresp_w)
    ,.inport3_bid_o(arb3_bid_w)
    ,.inport3_arready_o(arb3_arready_w)
    ,.inport3_rvalid_o(arb3_rvalid_w)
    ,.inport3_rdata_o(arb3_rdata_w)
    ,.inport3_rresp_o(arb3_rresp_w)
    ,.inport3_rid_o(arb3_rid_w)
    ,.inport3_rlast_o(arb3_rlast_w)
    ,.outport_awvalid_o(axi_arb_out_awvalid_w)
    ,.outport_awaddr_o(axi_arb_out_awaddr_w)
    ,.outport_awid_o(axi_arb_out_awid_w)
    ,.outport_awlen_o(axi_arb_out_awlen_w)
    ,.outport_awburst_o(axi_arb_out_awburst_w)
    ,.outport_wvalid_o(axi_arb_out_wvalid_w)
    ,.outport_wdata_o(axi_arb_out_wdata_w)
    ,.outport_wstrb_o(axi_arb_out_wstrb_w)
    ,.outport_wlast_o(axi_arb_out_wlast_w)
    ,.outport_bready_o(axi_arb_out_bready_w)
    ,.outport_arvalid_o(axi_arb_out_arvalid_w)
    ,.outport_araddr_o(axi_arb_out_araddr_w)
    ,.outport_arid_o(axi_arb_out_arid_w)
    ,.outport_arlen_o(axi_arb_out_arlen_w)
    ,.outport_arburst_o(axi_arb_out_arburst_w)
    ,.outport_rready_o(axi_arb_out_rready_w)
);


// 可选外设裁剪:+define+DISABLE_SPI 时不例化 spi_lite,AXI 支路接空应答者(写丢掉、读回 0,
//   CPU 访问 0x93000000 不挂死)、中断/引脚清零。UART/QSPI/JTAG 不可裁(默认必选)。
`ifdef DISABLE_SPI
// —— SPI 裁掉:output3 支路接 common_axi_lite_stub(写丢掉、读回 0)+ 引脚/中断清零 ——
//   应答晚握手一拍:axi4_lite_tap 按握手时锁存的口号路由应答,和握手同拍的应答(组合 tie-off)
//   会按上一次访问的口号走、被丢掉,CPU 第一次碰这个口就挂死(docs/rtl-cleanup/2026-12-07-cache-fix.md)。
common_axi_lite_stub u_spi_stub (
     .clk(clk_i), .rst_n(~rst_i)
    ,.S_AXI_AWVALID(axi_tap_output3_awvalid_w), .S_AXI_AWREADY(axi_tap_output3_awready_w), .S_AXI_AWADDR(axi_tap_output3_awaddr_w)
    ,.S_AXI_WDATA(axi_tap_output3_wdata_w), .S_AXI_WVALID(axi_tap_output3_wvalid_w), .S_AXI_WREADY(axi_tap_output3_wready_w), .S_AXI_WSTRB(axi_tap_output3_wstrb_w)
    ,.S_AXI_BRESP(axi_tap_output3_bresp_w), .S_AXI_BVALID(axi_tap_output3_bvalid_w), .S_AXI_BREADY(axi_tap_output3_bready_w)
    ,.S_AXI_ARVALID(axi_tap_output3_arvalid_w), .S_AXI_ARREADY(axi_tap_output3_arready_w), .S_AXI_ARADDR(axi_tap_output3_araddr_w)
    ,.S_AXI_RDATA(axi_tap_output3_rdata_w), .S_AXI_RRESP(axi_tap_output3_rresp_w), .S_AXI_RVALID(axi_tap_output3_rvalid_w), .S_AXI_RREADY(axi_tap_output3_rready_w)
);
assign spi_clk_o  = 1'b0;
assign spi_mosi_o = 1'b0;
assign spi_cs_o   = 1'b1;   // CS 高=不选中(空闲电平)
assign interrupt2_w = 1'b0;
`else
spi_lite u_spi
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.cfg_awvalid_i(axi_tap_output3_awvalid_w)
    ,.cfg_awaddr_i(axi_tap_output3_awaddr_w)
    ,.cfg_wvalid_i(axi_tap_output3_wvalid_w)
    ,.cfg_wdata_i(axi_tap_output3_wdata_w)
    ,.cfg_wstrb_i(axi_tap_output3_wstrb_w)
    ,.cfg_bready_i(axi_tap_output3_bready_w)
    ,.cfg_arvalid_i(axi_tap_output3_arvalid_w)
    ,.cfg_araddr_i(axi_tap_output3_araddr_w)
    ,.cfg_rready_i(axi_tap_output3_rready_w)
    ,.spi_miso_i(spi_miso_i)

    // Outputs
    ,.cfg_awready_o(axi_tap_output3_awready_w)
    ,.cfg_wready_o(axi_tap_output3_wready_w)
    ,.cfg_bvalid_o(axi_tap_output3_bvalid_w)
    ,.cfg_bresp_o(axi_tap_output3_bresp_w)
    ,.cfg_arready_o(axi_tap_output3_arready_w)
    ,.cfg_rvalid_o(axi_tap_output3_rvalid_w)
    ,.cfg_rdata_o(axi_tap_output3_rdata_w)
    ,.cfg_rresp_o(axi_tap_output3_rresp_w)
    ,.spi_clk_o(spi_clk_o)
    ,.spi_mosi_o(spi_mosi_o)
    ,.spi_cs_o(spi_cs_o)
    ,.intr_o(interrupt2_w)
);
`endif // DISABLE_SPI


axi4_retime u_retime
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.inport_awvalid_i(axi_retime_awvalid_w)
    ,.inport_awaddr_i(axi_retime_awaddr_w)
    ,.inport_awid_i(axi_retime_awid_w)
    ,.inport_awlen_i(axi_retime_awlen_w)
    ,.inport_awburst_i(axi_retime_awburst_w)
    ,.inport_wvalid_i(axi_retime_wvalid_w)
    ,.inport_wdata_i(axi_retime_wdata_w)
    ,.inport_wstrb_i(axi_retime_wstrb_w)
    ,.inport_wlast_i(axi_retime_wlast_w)
    ,.inport_bready_i(axi_retime_bready_w)
    ,.inport_arvalid_i(axi_retime_arvalid_w)
    ,.inport_araddr_i(axi_retime_araddr_w)
    ,.inport_arid_i(axi_retime_arid_w)
    ,.inport_arlen_i(axi_retime_arlen_w)
    ,.inport_arburst_i(axi_retime_arburst_w)
    ,.inport_rready_i(axi_retime_rready_w)
    ,.outport_awready_i(mem_awready_i)
    ,.outport_wready_i(mem_wready_i)
    ,.outport_bvalid_i(mem_bvalid_i)
    ,.outport_bresp_i(mem_bresp_i)
    ,.outport_bid_i(mem_bid_i)
    ,.outport_arready_i(mem_arready_i)
    ,.outport_rvalid_i(mem_rvalid_i)
    ,.outport_rdata_i(mem_rdata_i)
    ,.outport_rresp_i(mem_rresp_i)
    ,.outport_rid_i(mem_rid_i)
    ,.outport_rlast_i(mem_rlast_i)

    // Outputs
    ,.inport_awready_o(axi_retime_awready_w)
    ,.inport_wready_o(axi_retime_wready_w)
    ,.inport_bvalid_o(axi_retime_bvalid_w)
    ,.inport_bresp_o(axi_retime_bresp_w)
    ,.inport_bid_o(axi_retime_bid_w)
    ,.inport_arready_o(axi_retime_arready_w)
    ,.inport_rvalid_o(axi_retime_rvalid_w)
    ,.inport_rdata_o(axi_retime_rdata_w)
    ,.inport_rresp_o(axi_retime_rresp_w)
    ,.inport_rid_o(axi_retime_rid_w)
    ,.inport_rlast_o(axi_retime_rlast_w)
    ,.outport_awvalid_o(mem_awvalid_o)
    ,.outport_awaddr_o(mem_awaddr_o)
    ,.outport_awid_o(mem_awid_o)
    ,.outport_awlen_o(mem_awlen_o)
    ,.outport_awburst_o(mem_awburst_o)
    ,.outport_wvalid_o(mem_wvalid_o)
    ,.outport_wdata_o(mem_wdata_o)
    ,.outport_wstrb_o(mem_wstrb_o)
    ,.outport_wlast_o(mem_wlast_o)
    ,.outport_bready_o(mem_bready_o)
    ,.outport_arvalid_o(mem_arvalid_o)
    ,.outport_araddr_o(mem_araddr_o)
    ,.outport_arid_o(mem_arid_o)
    ,.outport_arlen_o(mem_arlen_o)
    ,.outport_arburst_o(mem_arburst_o)
    ,.outport_rready_o(mem_rready_o)
);


// 可选外设裁剪:+define+DISABLE_GPIO 时不例化 gpio,AXI 支路接空应答者 + 引脚/中断清零。
`ifdef DISABLE_GPIO
// —— GPIO 裁掉:output4 支路接 common_axi_lite_stub(写丢掉、读回 0)+ 输出/中断清零 ——
//   应答晚握手一拍:axi4_lite_tap 按握手时锁存的口号路由应答,和握手同拍的应答(组合 tie-off)
//   会按上一次访问的口号走、被丢掉,CPU 第一次碰这个口就挂死(docs/rtl-cleanup/2026-12-07-cache-fix.md)。
common_axi_lite_stub u_gpio_stub (
     .clk(clk_i), .rst_n(~rst_i)
    ,.S_AXI_AWVALID(axi_tap_output4_awvalid_w), .S_AXI_AWREADY(axi_tap_output4_awready_w), .S_AXI_AWADDR(axi_tap_output4_awaddr_w)
    ,.S_AXI_WDATA(axi_tap_output4_wdata_w), .S_AXI_WVALID(axi_tap_output4_wvalid_w), .S_AXI_WREADY(axi_tap_output4_wready_w), .S_AXI_WSTRB(axi_tap_output4_wstrb_w)
    ,.S_AXI_BRESP(axi_tap_output4_bresp_w), .S_AXI_BVALID(axi_tap_output4_bvalid_w), .S_AXI_BREADY(axi_tap_output4_bready_w)
    ,.S_AXI_ARVALID(axi_tap_output4_arvalid_w), .S_AXI_ARREADY(axi_tap_output4_arready_w), .S_AXI_ARADDR(axi_tap_output4_araddr_w)
    ,.S_AXI_RDATA(axi_tap_output4_rdata_w), .S_AXI_RRESP(axi_tap_output4_rresp_w), .S_AXI_RVALID(axi_tap_output4_rvalid_w), .S_AXI_RREADY(axi_tap_output4_rready_w)
);
assign gpio_output_o        = 32'h0;
assign gpio_output_enable_o = 32'h0;   // 全输入模式(oe=0)
assign interrupt3_w = 1'b0;
`else
gpio u_gpio
(
    // Inputs
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.cfg_awvalid_i(axi_tap_output4_awvalid_w)
    ,.cfg_awaddr_i(axi_tap_output4_awaddr_w)
    ,.cfg_wvalid_i(axi_tap_output4_wvalid_w)
    ,.cfg_wdata_i(axi_tap_output4_wdata_w)
    ,.cfg_wstrb_i(axi_tap_output4_wstrb_w)
    ,.cfg_bready_i(axi_tap_output4_bready_w)
    ,.cfg_arvalid_i(axi_tap_output4_arvalid_w)
    ,.cfg_araddr_i(axi_tap_output4_araddr_w)
    ,.cfg_rready_i(axi_tap_output4_rready_w)
    ,.gpio_input_i(gpio_input_i)

    // Outputs
    ,.cfg_awready_o(axi_tap_output4_awready_w)
    ,.cfg_wready_o(axi_tap_output4_wready_w)
    ,.cfg_bvalid_o(axi_tap_output4_bvalid_w)
    ,.cfg_bresp_o(axi_tap_output4_bresp_w)
    ,.cfg_arready_o(axi_tap_output4_arready_w)
    ,.cfg_rvalid_o(axi_tap_output4_rvalid_w)
    ,.cfg_rdata_o(axi_tap_output4_rdata_w)
    ,.cfg_rresp_o(axi_tap_output4_rresp_w)
    ,.gpio_output_o(gpio_output_o)
    ,.gpio_output_enable_o(gpio_output_enable_o)
    ,.intr_o(interrupt3_w)
);
`endif // DISABLE_GPIO

//-----------------------------------------------------------------
// QSPI flash 控制器(PERIPH5 @0x95000000)
//-----------------------------------------------------------------
qspi_lite u_qspi
(
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    ,.cfg_awvalid_i(axi_tap_output5_awvalid_w)
    ,.cfg_awaddr_i(axi_tap_output5_awaddr_w)
    ,.cfg_wvalid_i(axi_tap_output5_wvalid_w)
    ,.cfg_wdata_i(axi_tap_output5_wdata_w)
    ,.cfg_wstrb_i(axi_tap_output5_wstrb_w)
    ,.cfg_bready_i(axi_tap_output5_bready_w)
    ,.cfg_arvalid_i(axi_tap_output5_arvalid_w)
    ,.cfg_araddr_i(axi_tap_output5_araddr_w)
    ,.cfg_rready_i(axi_tap_output5_rready_w)
    ,.spi_miso_i(qspi_miso_i)

    ,.cfg_awready_o(axi_tap_output5_awready_w)
    ,.cfg_wready_o(axi_tap_output5_wready_w)
    ,.cfg_bvalid_o(axi_tap_output5_bvalid_w)
    ,.cfg_bresp_o(axi_tap_output5_bresp_w)
    ,.cfg_arready_o(axi_tap_output5_arready_w)
    ,.cfg_rvalid_o(axi_tap_output5_rvalid_w)
    ,.cfg_rdata_o(axi_tap_output5_rdata_w)
    ,.cfg_rresp_o(axi_tap_output5_rresp_w)
    ,.spi_clk_o(qspi_clk_o)
    ,.spi_mosi_o(qspi_mosi_o)
    ,.spi_cs_o(qspi_cs_o)
    ,.intr_o(interrupt5_w)
);


//-----------------------------------------------------------------
// Aivado AI accelerator
//   PERIPH6 @ 0x96000000 -> accelerator CSR (CSB control)
//   PERIPH7 @ 0x97000000 -> accelerator on-chip buffer MMIO window
//   128-bit DMA master is terminated inside the wrapper (private RAM)
//-----------------------------------------------------------------
// PERIPH6 (CSR) AXI-Lite wires
wire        axi_tap_output6_awvalid_w, axi_tap_output6_wvalid_w;
wire        axi_tap_output6_bready_w,  axi_tap_output6_arvalid_w;
wire        axi_tap_output6_rready_w;
wire [31:0] axi_tap_output6_awaddr_w,  axi_tap_output6_wdata_w, axi_tap_output6_araddr_w;
wire [ 3:0] axi_tap_output6_wstrb_w;
wire        axi_tap_output6_awready_w, axi_tap_output6_wready_w;
wire        axi_tap_output6_bvalid_w,  axi_tap_output6_arready_w, axi_tap_output6_rvalid_w;
wire [ 1:0] axi_tap_output6_bresp_w,   axi_tap_output6_rresp_w;
wire [31:0] axi_tap_output6_rdata_w;
// PERIPH7 (MMIO window) AXI-Lite wires
wire        axi_tap_output7_awvalid_w, axi_tap_output7_wvalid_w;
wire        axi_tap_output7_bready_w,  axi_tap_output7_arvalid_w;
wire        axi_tap_output7_rready_w;
wire [31:0] axi_tap_output7_awaddr_w,  axi_tap_output7_wdata_w, axi_tap_output7_araddr_w;
wire [ 3:0] axi_tap_output7_wstrb_w;
wire        axi_tap_output7_awready_w, axi_tap_output7_wready_w;
wire        axi_tap_output7_bvalid_w,  axi_tap_output7_arready_w, axi_tap_output7_rvalid_w;
wire [ 1:0] axi_tap_output7_bresp_w,   axi_tap_output7_rresp_w;
wire [31:0] axi_tap_output7_rdata_w;
wire        acc_intr_w;
// Aivado accelerator DMA(位宽 = DRAM_DW)。DRAM_DW=32 接 32-bit arb inport3;
//   DRAM_DW>32 经下方 generate 从 accw_dma_* 宽口穿出(旁路 arb)。
wire [ 3:0]         acc_dma_awid_w;   wire [31:0] acc_dma_awaddr_w; wire [7:0] acc_dma_awlen_w;
wire [ 1:0]         acc_dma_awburst_w; wire acc_dma_awvalid_w; wire acc_dma_awready_w;
wire [DRAM_DW-1:0]  acc_dma_wdata_w;  wire [DRAM_DW/8-1:0] acc_dma_wstrb_w; wire acc_dma_wlast_w;
wire                acc_dma_wvalid_w; wire acc_dma_wready_w;
wire [ 3:0]         acc_dma_bid_w;    wire [1:0] acc_dma_bresp_w; wire acc_dma_bvalid_w; wire acc_dma_bready_w;
wire [ 3:0]         acc_dma_arid_w;   wire [31:0] acc_dma_araddr_w; wire [7:0] acc_dma_arlen_w;
wire [ 1:0]         acc_dma_arburst_w; wire acc_dma_arvalid_w; wire acc_dma_arready_w;
wire [ 3:0]         acc_dma_rid_w;    wire [DRAM_DW-1:0] acc_dma_rdata_w; wire [1:0] acc_dma_rresp_w;
wire                acc_dma_rlast_w;  wire acc_dma_rvalid_w; wire acc_dma_rready_w;

// arb inport3 桥接线(恒 32-bit,因 axi4_arb 是 32 位)。generate 决定它接谁:
//   DRAM_DW=32 → 接加速器 acc_dma_*(原路);DRAM_DW>32 → tie-off(加速器旁路 arb)。
wire [ 3:0] arb3_awid_w;   wire [31:0] arb3_awaddr_w; wire [7:0] arb3_awlen_w;
wire [ 1:0] arb3_awburst_w; wire arb3_awvalid_w; wire arb3_awready_w;
wire [31:0] arb3_wdata_w;  wire [3:0] arb3_wstrb_w; wire arb3_wlast_w;
wire        arb3_wvalid_w; wire arb3_wready_w;
wire [ 3:0] arb3_bid_w;    wire [1:0] arb3_bresp_w; wire arb3_bvalid_w; wire arb3_bready_w;
wire [ 3:0] arb3_arid_w;   wire [31:0] arb3_araddr_w; wire [7:0] arb3_arlen_w;
wire [ 1:0] arb3_arburst_w; wire arb3_arvalid_w; wire arb3_arready_w;
wire [ 3:0] arb3_rid_w;    wire [31:0] arb3_rdata_w; wire [1:0] arb3_rresp_w;
wire        arb3_rlast_w;  wire arb3_rvalid_w; wire arb3_rready_w;

generate
begin : g_acc_wide
    // ===== 统一宽路:加速器宽 DMA 恒从 accw_dma_* 穿出,旁路 32b arb =====
    //   不管 DRAM_DW 多少,加速器都独立走宽口 → 上层 axi_arb_wide 2→1 合 CPU 流 → DRAM。
    //   arb(axi4_arb)只剩 jtag/I$/D$ 三 master(inport0/2/1),inport3 恒 tie-off。
    assign accw_dma_awid_o    = acc_dma_awid_w;
    assign accw_dma_awaddr_o  = acc_dma_awaddr_w;
    assign accw_dma_awlen_o   = acc_dma_awlen_w;
    assign accw_dma_awburst_o = acc_dma_awburst_w;
    assign accw_dma_awvalid_o = acc_dma_awvalid_w;
    assign acc_dma_awready_w  = accw_dma_awready_i;
    assign accw_dma_wdata_o   = acc_dma_wdata_w;
    assign accw_dma_wstrb_o   = acc_dma_wstrb_w;
    assign accw_dma_wlast_o   = acc_dma_wlast_w;
    assign accw_dma_wvalid_o  = acc_dma_wvalid_w;
    assign acc_dma_wready_w   = accw_dma_wready_i;
    assign acc_dma_bid_w      = accw_dma_bid_i;
    assign acc_dma_bresp_w    = accw_dma_bresp_i;
    assign acc_dma_bvalid_w   = accw_dma_bvalid_i;
    assign accw_dma_bready_o  = acc_dma_bready_w;
    assign accw_dma_arid_o    = acc_dma_arid_w;
    assign accw_dma_araddr_o  = acc_dma_araddr_w;
    assign accw_dma_arlen_o   = acc_dma_arlen_w;
    assign accw_dma_arburst_o = acc_dma_arburst_w;
    assign accw_dma_arvalid_o = acc_dma_arvalid_w;
    assign acc_dma_arready_w  = accw_dma_arready_i;
    assign acc_dma_rid_w      = accw_dma_rid_i;
    assign acc_dma_rdata_w    = accw_dma_rdata_i;
    assign acc_dma_rresp_w    = accw_dma_rresp_i;
    assign acc_dma_rlast_w    = accw_dma_rlast_i;
    assign acc_dma_rvalid_w   = accw_dma_rvalid_i;
    assign accw_dma_rready_o  = acc_dma_rready_w;
    // arb inport3 无加速器流入 → tie-off(arb 只剩 jtag/I$/D$ 三 master)
    assign arb3_awid_w=4'b0; assign arb3_awaddr_w=32'b0; assign arb3_awlen_w=8'b0;
    assign arb3_awburst_w=2'b0; assign arb3_awvalid_w=1'b0;
    assign arb3_wdata_w=32'b0; assign arb3_wstrb_w=4'b0; assign arb3_wlast_w=1'b0; assign arb3_wvalid_w=1'b0;
    assign arb3_bready_w=1'b0;
    assign arb3_arid_w=4'b0; assign arb3_araddr_w=32'b0; assign arb3_arlen_w=8'b0;
    assign arb3_arburst_w=2'b0; assign arb3_arvalid_w=1'b0; assign arb3_rready_w=1'b0;
end
endgenerate

// M_AXI_DATA_WIDTH 传 `AXI_DAT_WIDTH(=MAX_DAT_DW*Tout,随阵列)而非默认写死 128:
//   算子输出宽 ACC_DW=`AXI_DAT_WIDTH。默认 128 时 u_rsz_out 做 ACC_DW→128:Tout8 128→128 直通,
//   Tout16 ACC_DW=256→128【真降位】→ LN 的小 / 非对齐传输在全 SoC 路径上挂死。
//   传 `AXI_DAT_WIDTH → M_AXI_DATA_WIDTH==ACC_DW → u_rsz_out 恒等宽直通(Tout8 与 128 相同;Tout16 不降位、带宽翻倍)。
`ifdef CI8_NARROW_ACC
// CNN 全 INT8:M_AXI_DATA_WIDTH 也窄到 8*Tout(=`AXI_DAT_WIDTH/2,256@T32),
//   使 u_rsz_out 恒等 256→256、u_dma_wide 256→128(RATIO=2,同 Tout16),不再有 FP16 上采。
aivado_acc_flat #(.M_AXI_DATA_WIDTH(`AXI_DAT_WIDTH/2), .DMA_DW(DRAM_DW)) u_operator
`else
aivado_acc_flat #(.M_AXI_DATA_WIDTH(`AXI_DAT_WIDTH), .DMA_DW(DRAM_DW)) u_operator
`endif
(
     .clk_i(clk_i)
    ,.rst_i(rst_i)
    // CSR face <- PERIPH6
    ,.csr_awvalid_i(axi_tap_output6_awvalid_w)
    ,.csr_awaddr_i (axi_tap_output6_awaddr_w)
    ,.csr_wvalid_i (axi_tap_output6_wvalid_w)
    ,.csr_wdata_i  (axi_tap_output6_wdata_w)
    ,.csr_wstrb_i  (axi_tap_output6_wstrb_w)
    ,.csr_bready_i (axi_tap_output6_bready_w)
    ,.csr_arvalid_i(axi_tap_output6_arvalid_w)
    ,.csr_araddr_i (axi_tap_output6_araddr_w)
    ,.csr_rready_i (axi_tap_output6_rready_w)
    ,.csr_awready_o(axi_tap_output6_awready_w)
    ,.csr_wready_o (axi_tap_output6_wready_w)
    ,.csr_bvalid_o (axi_tap_output6_bvalid_w)
    ,.csr_bresp_o  (axi_tap_output6_bresp_w)
    ,.csr_arready_o(axi_tap_output6_arready_w)
    ,.csr_rvalid_o (axi_tap_output6_rvalid_w)
    ,.csr_rdata_o  (axi_tap_output6_rdata_w)
    ,.csr_rresp_o  (axi_tap_output6_rresp_w)
    // MMIO face <- PERIPH7
    ,.mem_awvalid_i(axi_tap_output7_awvalid_w)
    ,.mem_awaddr_i (axi_tap_output7_awaddr_w)
    ,.mem_wvalid_i (axi_tap_output7_wvalid_w)
    ,.mem_wdata_i  (axi_tap_output7_wdata_w)
    ,.mem_wstrb_i  (axi_tap_output7_wstrb_w)
    ,.mem_bready_i (axi_tap_output7_bready_w)
    ,.mem_arvalid_i(axi_tap_output7_arvalid_w)
    ,.mem_araddr_i (axi_tap_output7_araddr_w)
    ,.mem_rready_i (axi_tap_output7_rready_w)
    ,.mem_awready_o(axi_tap_output7_awready_w)
    ,.mem_wready_o (axi_tap_output7_wready_w)
    ,.mem_bvalid_o (axi_tap_output7_bvalid_w)
    ,.mem_bresp_o  (axi_tap_output7_bresp_w)
    ,.mem_arready_o(axi_tap_output7_arready_w)
    ,.mem_rvalid_o (axi_tap_output7_rvalid_w)
    ,.mem_rdata_o  (axi_tap_output7_rdata_w)
    ,.mem_rresp_o  (axi_tap_output7_rresp_w)
    // 32-bit DMA master (down-sized) -> axi4_arb inport3 (shares main DRAM)
    ,.dma_awid_o   (acc_dma_awid_w)
    ,.dma_awaddr_o (acc_dma_awaddr_w)
    ,.dma_awlen_o  (acc_dma_awlen_w)
    ,.dma_awburst_o(acc_dma_awburst_w)
    ,.dma_awvalid_o(acc_dma_awvalid_w)
    ,.dma_awready_i(acc_dma_awready_w)
    ,.dma_wdata_o  (acc_dma_wdata_w)
    ,.dma_wstrb_o  (acc_dma_wstrb_w)
    ,.dma_wlast_o  (acc_dma_wlast_w)
    ,.dma_wvalid_o (acc_dma_wvalid_w)
    ,.dma_wready_i (acc_dma_wready_w)
    ,.dma_bid_i    (acc_dma_bid_w)
    ,.dma_bresp_i  (acc_dma_bresp_w)
    ,.dma_bvalid_i (acc_dma_bvalid_w)
    ,.dma_bready_o (acc_dma_bready_w)
    ,.dma_arid_o   (acc_dma_arid_w)
    ,.dma_araddr_o (acc_dma_araddr_w)
    ,.dma_arlen_o  (acc_dma_arlen_w)
    ,.dma_arburst_o(acc_dma_arburst_w)
    ,.dma_arvalid_o(acc_dma_arvalid_w)
    ,.dma_arready_i(acc_dma_arready_w)
    ,.dma_rid_i    (acc_dma_rid_w)
    ,.dma_rdata_i  (acc_dma_rdata_w)
    ,.dma_rresp_i  (acc_dma_rresp_w)
    ,.dma_rlast_i  (acc_dma_rlast_w)
    ,.dma_rvalid_i (acc_dma_rvalid_w)
    ,.dma_rready_o (acc_dma_rready_w)
`ifdef ACC_RD512
    ,.dmax_arid_o   (accmx_dma_arid_o)
    ,.dmax_araddr_o (accmx_dma_araddr_o)
    ,.dmax_arlen_o  (accmx_dma_arlen_o)
    ,.dmax_arvalid_o(accmx_dma_arvalid_o)
    ,.dmax_arready_i(accmx_dma_arready_i)
    ,.dmax_rdata_i  (accmx_dma_rdata_i)
    ,.dmax_rresp_i  (accmx_dma_rresp_i)
    ,.dmax_rlast_i  (accmx_dma_rlast_i)
    ,.dmax_rvalid_i (accmx_dma_rvalid_i)
    ,.dmax_rready_o (accmx_dma_rready_o)
`endif
`ifdef ACC_WT_HP3
    ,.dmaw_arid_o   (accwt_dma_arid_o)
    ,.dmaw_araddr_o (accwt_dma_araddr_o)
    ,.dmaw_arlen_o  (accwt_dma_arlen_o)
    ,.dmaw_arvalid_o(accwt_dma_arvalid_o)
    ,.dmaw_arready_i(accwt_dma_arready_i)
    ,.dmaw_rdata_i  (accwt_dma_rdata_i)
    ,.dmaw_rresp_i  (accwt_dma_rresp_i)
    ,.dmaw_rvalid_i (accwt_dma_rvalid_i)
    ,.dmaw_rready_o (accwt_dma_rready_o)
`endif
    ,.intr_o(acc_intr_w)
);


endmodule
