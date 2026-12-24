`include "TOP_defines.vh"
`include "acc_tier_flags.vh"
`include "CONV_defines.vh"
`include "POOL_defines.vh"
`include "acc_rd512.vh"     // ACC_CONV_WT_RD512 → ACC_RD512(平台的 512 位读口 dmax_*)+ CONV_WT_RD_DW = 512
`ifdef ACC_RD512
  `ifdef CONV_WT_RD_DW
    `define CI8_WT_RD_WIDE   // u_convint8 的权重装载走 dmax_*,一拍 `CONV_WT_RD_DW 位
  `endif
`endif
`ifdef CI8_WT_RD_WIDE
  `define CI8_WT_RD_PARAM ,.WT_RD_DW(`CONV_WT_RD_DW)
`else
  `define CI8_WT_RD_PARAM
`endif
`ifndef CI8_ARR_TOUT
  `define CI8_ARR_TOUT `Tout
`endif
`ifndef CI8_ARR_TIN
  `define CI8_ARR_TIN `Tout
`endif
`ifdef MATRIX_TOUT_T4
    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*4*`Tb)
`elsif MATRIX_TOUT_T16
    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*16*`Tb)
`elsif MATRIX_TOUT_T32
    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*32*`Tb)
`else
    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*8*`Tb)
`endif
`ifdef EL_TOUT_T4
    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*4*`Tb)
`elsif EL_TOUT_T16
    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*16*`Tb)
`elsif EL_TOUT_T32
    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*32*`Tb)
`else
    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*8*`Tb)
`endif
//-----------------------------------------------------------------
// aivado_acc_flat.v —— 【平铺版加速器顶层,自动生成,勿手改】由 gen_acc_top.py 生成。
//   镜像手写 aivado_acc_flat.v:6 个算子 + 双 crossbar + CSR-intercept +
//   MMIO-ctrl + u_rsz_out + u_dma_wide + IRQ 边沿检测,全部平铺同一层。
//   对外端口:clk_i/rst_i + csr_* + mem_* + dma_* + intr_o。
//   ★本文件的【精确重生成命令】:
//     python src/operator/top/gen_acc_top.py --keys conv,convint8,elem,matrix,pool,depthwise --disable-guards conv,elem,matrix,depthwise --ila --arr-macros --narrow-acc-dw -o src/operator/top/aivado_acc_flat_pc.v
//   算子集合/模块名来自【唯一真相源】gui/ops_builtin.json。
//   ⚠ 不带原有开关重跑会丢掉:DISABLE_* 编译期裁剪守卫、ILA 探针、CI8_ARR 阵列尺寸宏、
//     窄 INT8 公共总线 ACC_DW —— 交付 build 依赖这四项。加/减算子改 --keys 即可。
//   控制地址窗口(csr_*addr 选路字段,SEL_LO=18,SEL_W=4;done / 中断位号 = 窗口号):
//     窗口 0 → conv(conv_shell 的 u_conv)
//     窗口 1 → convint8(conv_shell 的 u_convint8)
//     窗口 2 → elem(elem_group 的 u_elem)
//     窗口 3 → gemm(matrix_group 的 u_matrix)
//     窗口 4 → pool(pool_shell 的 u_pool)
//     窗口 5 → depthwise(dw_shell 的 u_depthwise)
//     窗口 6 → softmax(matrix_group 的 u_matrix)
//     窗口 7 → ln(matrix_group 的 u_matrix)
//     窗口 8 → chpool(matrix_group 的 u_matrix)
//     窗口 9 → filter(elem_group 的 u_elem)
//   没列出的窗口接 common_axi_lite_stub(写丢弃,读回 0 = ID 寄存器读到「没有算子」)。
//-----------------------------------------------------------------
module aivado_acc_flat
#(
     parameter integer M_AXI_ID_WIDTH   = 4
    ,parameter integer M_AXI_DATA_WIDTH = 128
    ,parameter integer DMA_DW           = 32
    // 数据 xbar 的写授权方式(见 axi_xbar_Nto1 的 AW_ONLY_GRANT)。AUTO=1:算子位宽 != 总线位宽
    //   (走升宽 / 降宽 resizer)的主口自动置 1;AUTO=0:直接用 MASK(bit i = 主口 i)。
    ,parameter integer XBAR_AW_ONLY_AUTO = 1
    ,parameter [5:0]   XBAR_AW_ONLY_MASK = 6'b0
)
(
     input          clk_i                             // 时钟
    ,input          rst_i                             // 复位,高有效;取反成 rst_n 给算子和两个 xbar

    // ---- CSR face: AXI4-Lite slave (control registers) ----
    ,input          csr_awvalid_i                     // 写地址通道:有效
    ,input  [31:0]  csr_awaddr_i                      // 写地址通道:首拍地址
    ,input          csr_wvalid_i                      // 写数据通道:有效
    ,input  [31:0]  csr_wdata_i                       // 写数据通道:数据
    ,input  [ 3:0]  csr_wstrb_i                       // 写数据通道:字节选通
    ,input          csr_bready_i                      // 写响应通道:就绪
    ,input          csr_arvalid_i                     // 读地址通道:有效
    ,input  [31:0]  csr_araddr_i                      // 读地址通道:首拍地址
    ,input          csr_rready_i                      // 读数据通道:就绪
    ,output         csr_awready_o                     // 写地址通道:就绪
    ,output         csr_wready_o                      // 写数据通道:就绪
    ,output         csr_bvalid_o                      // 写响应通道:有效
    ,output [ 1:0]  csr_bresp_o                       // 写响应通道:响应码
    ,output         csr_arready_o                     // 读地址通道:就绪
    ,output         csr_rvalid_o                      // 读数据通道:有效
    ,output [31:0]  csr_rdata_o                       // 读数据通道:数据
    ,output [ 1:0]  csr_rresp_o                       // 读数据通道:响应码

    // ---- MMIO face: AXI4-Lite slave (on-chip buffer window) ----
    ,input          mem_awvalid_i                     // 写地址通道:有效
    ,input  [31:0]  mem_awaddr_i                      // 写地址通道:首拍地址
    ,input          mem_wvalid_i                      // 写数据通道:有效
    ,input  [31:0]  mem_wdata_i                       // 写数据通道:数据
    ,input  [ 3:0]  mem_wstrb_i                       // 写数据通道:字节选通
    ,input          mem_bready_i                      // 写响应通道:就绪
    ,input          mem_arvalid_i                     // 读地址通道:有效
    ,input  [31:0]  mem_araddr_i                      // 读地址通道:首拍地址
    ,input          mem_rready_i                      // 读数据通道:就绪
    ,output         mem_awready_o                     // 写地址通道:就绪
    ,output         mem_wready_o                      // 写数据通道:就绪
    ,output         mem_bvalid_o                      // 写响应通道:有效
    ,output [ 1:0]  mem_bresp_o                       // 写响应通道:响应码
    ,output         mem_arready_o                     // 读地址通道:就绪
    ,output         mem_rvalid_o                      // 读数据通道:有效
    ,output [31:0]  mem_rdata_o                       // 读数据通道:数据
    ,output [ 1:0]  mem_rresp_o                       // 读数据通道:响应码

    // ---- AXI4 DMA master (位宽 = DMA_DW) ----
    ,output [M_AXI_ID_WIDTH-1:0]    dma_awid_o        // 写地址通道:事务 ID
    ,output [31:0]                  dma_awaddr_o      // 写地址通道:首拍地址
    ,output [7:0]                   dma_awlen_o       // 写地址通道:突发拍数 - 1
    ,output [1:0]                   dma_awburst_o     // 写地址通道:突发类型
    ,output                         dma_awvalid_o     // 写地址通道:有效
    ,input                          dma_awready_i     // 写地址通道:就绪
    ,output [DMA_DW-1:0]            dma_wdata_o       // 写数据通道:数据
    ,output [DMA_DW/8-1:0]          dma_wstrb_o       // 写数据通道:字节选通
    ,output                         dma_wlast_o       // 写数据通道:突发的最后一拍
    ,output                         dma_wvalid_o      // 写数据通道:有效
    ,input                          dma_wready_i      // 写数据通道:就绪
    ,input  [M_AXI_ID_WIDTH-1:0]    dma_bid_i         // 写响应通道:事务 ID
    ,input  [1:0]                   dma_bresp_i       // 写响应通道:响应码
    ,input                          dma_bvalid_i      // 写响应通道:有效
    ,output                         dma_bready_o      // 写响应通道:就绪
    ,output [M_AXI_ID_WIDTH-1:0]    dma_arid_o        // 读地址通道:事务 ID
    ,output [31:0]                  dma_araddr_o      // 读地址通道:首拍地址
    ,output [7:0]                   dma_arlen_o       // 读地址通道:突发拍数 - 1
    ,output [1:0]                   dma_arburst_o     // 读地址通道:突发类型
    ,output                         dma_arvalid_o     // 读地址通道:有效
    ,input                          dma_arready_i     // 读地址通道:就绪
    ,input  [M_AXI_ID_WIDTH-1:0]    dma_rid_i         // 读数据通道:事务 ID
    ,input  [DMA_DW-1:0]            dma_rdata_i       // 读数据通道:数据
    ,input  [1:0]                   dma_rresp_i       // 读数据通道:响应码
    ,input                          dma_rlast_i       // 读数据通道:突发的最后一拍
    ,input                          dma_rvalid_i      // 读数据通道:有效
    ,output                         dma_rready_o      // 读数据通道:就绪
`ifdef ACC_RD512
    // ---- 平台的 512 位只读主口(ACC_RD512,见 acc_rd512.vh;默认不编):不进 u_data_xbar,板级顶层经 axi_rd_2path
    //      拆到两条 256 位链(HP2 / HP3)。本顶层里用它的只有 u_convint8 的权重装载(CONV_WT_RD_DW) ----
    ,output [M_AXI_ID_WIDTH-1:0]    dmax_arid_o       // 读 DMA 的 ARID(恒 0)
    ,output [31:0]                  dmax_araddr_o     // 读地址通道:首拍地址(64 字节对齐)
    ,output [7:0]                   dmax_arlen_o      // 512 位拍数 - 1(conv_shell 里的 axi_rd_4kb_split_mo 保证不跨 4 KB)
    ,output                         dmax_arvalid_o    // 读地址通道:有效
    ,input                          dmax_arready_i    // 读地址通道:就绪
    ,input  [511:0]                 dmax_rdata_i      // 读数据通道:数据
    ,input  [1:0]                   dmax_rresp_i      // 读数据通道:响应码(两条链里较重的那个,axi_rd_2path 给)
    ,input                          dmax_rlast_i      // 读数据通道:突发末拍
    ,input                          dmax_rvalid_i     // 读数据通道:有效
    ,output                         dmax_rready_o     // 读数据通道:就绪
`endif

    // ---- interrupt ----
    ,output         intr_o                            // = |(IRQ_PEND & IRQ_EN),电平
);

wire rst_n = ~rst_i;
`ifdef CI8_NARROW_ACC
// ★CNN 全 INT8(convint8+pool 均 8*Tout):公共总线=INT8 原生宽 8*Tout(256@T32),
//   去掉 INT8 被上采到 FP16 宽(16*Tout)再降回的多余往返。
localparam integer ACC_DW = `I8_AXI_DAT_WIDTH;
`else
localparam integer ACC_DW = `AXI_DAT_WIDTH;
`endif

//=================================================================
// 1) CSR intercept FSM (model_sw @0x400 + IRQ CSR @0x404/0x408/0x40C)
//=================================================================
localparam [31:0] MODEL_SW_OFF = 32'h400;
localparam [11:0] IRQ_EN_OFF   = 12'h404;
localparam [11:0] IRQ_PEND_OFF = 12'h408;
localparam [11:0] IRQ_CLR_OFF  = 12'h40C;

localparam integer ACC_NWIN = 10;  // 控制窗口数
wire [ACC_NWIN-1:0] acc_op_done;  // bit w = 窗口 w 那个算子的 STATUS.done 电平

reg model_sw_q;

wire aw_hit_msw = (csr_awaddr_i[11:0] == MODEL_SW_OFF[11:0]);
wire ar_hit_msw = (csr_araddr_i[11:0] == MODEL_SW_OFF[11:0]);
wire aw_hit_irq = (csr_awaddr_i[11:0] == IRQ_EN_OFF) || (csr_awaddr_i[11:0] == IRQ_CLR_OFF);
wire ar_hit_irq = (csr_araddr_i[11:0] == IRQ_EN_OFF) || (csr_araddr_i[11:0] == IRQ_PEND_OFF)
                  || (csr_araddr_i[11:0] == IRQ_CLR_OFF);
wire aw_hit_local = aw_hit_msw | aw_hit_irq;
wire ar_hit_local = ar_hit_msw | ar_hit_irq;

localparam [1:0] L_IDLE=2'd0, L_WR=2'd1, L_RD=2'd2;
reg [1:0] l_state_q;

wire l_accept_rd = (l_state_q==L_IDLE) &&  csr_arvalid_i && ar_hit_local;
wire l_accept_wr = (l_state_q==L_IDLE) && ~csr_arvalid_i && csr_awvalid_i && csr_wvalid_i && aw_hit_local;

always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) begin
        model_sw_q <= 1'b0;
        l_state_q  <= L_IDLE;
    end else case (l_state_q)
        L_IDLE: begin
            if (l_accept_rd)      l_state_q <= L_RD;
            else if (l_accept_wr) begin
                if (aw_hit_msw) model_sw_q <= csr_wdata_i[0];
                l_state_q  <= L_WR;
            end
        end
        L_WR: if (csr_bready_i) l_state_q <= L_IDLE;
        L_RD: if (csr_rready_i) l_state_q <= L_IDLE;
        default: l_state_q <= L_IDLE;
    endcase
end

wire wr_is_local = l_accept_wr || (l_state_q==L_WR);
wire rd_is_local = l_accept_rd || (l_state_q==L_RD);

wire        acc_awvalid = csr_awvalid_i & ~(csr_awvalid_i & aw_hit_local);
wire        acc_wvalid  = csr_wvalid_i  & ~(csr_awvalid_i & aw_hit_local);
wire        acc_arvalid = csr_arvalid_i & ~ar_hit_local;
wire        acc_awready, acc_wready, acc_bvalid, acc_arready, acc_rvalid;
wire [31:0] acc_rdata;
wire [1:0]  acc_bresp, acc_rresp;

assign csr_awready_o = wr_is_local ? l_accept_wr             : acc_awready;
assign csr_wready_o  = wr_is_local ? l_accept_wr             : acc_wready;
assign csr_bvalid_o  = wr_is_local ? (l_state_q==L_WR)       : acc_bvalid;
assign csr_bresp_o   = wr_is_local ? 2'b00                   : acc_bresp;
assign csr_arready_o = rd_is_local ? l_accept_rd             : acc_arready;
assign csr_rvalid_o  = rd_is_local ? (l_state_q==L_RD)       : acc_rvalid;
wire [31:0] local_rdata =
      (csr_araddr_i[11:0]==IRQ_PEND_OFF) ? {{(32-ACC_NWIN){1'b0}}, irq_pend_q} :
      (csr_araddr_i[11:0]==IRQ_EN_OFF)   ? {{(32-ACC_NWIN){1'b0}}, irq_en_q}   :
                                           {31'b0, model_sw_q};
assign csr_rdata_o   = rd_is_local ? local_rdata             : acc_rdata;
assign csr_rresp_o   = rd_is_local ? 2'b00                   : acc_rresp;

//=================================================================
// 2) MMIO ctrl —— 8 个片上 mem 口共享给算子(本子集未用到的口挂空)。
//=================================================================
wire          acc_mem0_wen;  wire [11:0] acc_mem0_waddr;  wire [255:0] acc_mem0_wdata;
wire          acc_mem0_ren;  wire [11:0] acc_mem0_raddr;  wire [255:0] acc_mem0_rdata;
wire          acc_mem1_wen;  wire [12:0] acc_mem1_waddr;  wire [127:0] acc_mem1_wdata;
wire          acc_mem1_ren;  wire [12:0] acc_mem1_raddr;  wire [127:0] acc_mem1_rdata;
wire          acc_mem2_wen;  wire [12:0] acc_mem2_waddr;  wire [127:0] acc_mem2_wdata;
wire          acc_mem2_ren;  wire [12:0] acc_mem2_raddr;  wire [127:0] acc_mem2_rdata;
wire          acc_mem3_wen;  wire [12:0] acc_mem3_waddr;  wire [127:0] acc_mem3_wdata;
wire          acc_mem3_ren;  wire [12:0] acc_mem3_raddr;  wire [127:0] acc_mem3_rdata;
wire          acc_mem4_wen;  wire [12:0] acc_mem4_waddr;  wire [127:0] acc_mem4_wdata;
wire          acc_mem4_ren;  wire [12:0] acc_mem4_raddr;  wire [127:0] acc_mem4_rdata;
wire          acc_mem5_wen;  wire [ 8:0] acc_mem5_waddr;  wire [127:0] acc_mem5_wdata;
wire          acc_mem5_ren;  wire [ 8:0] acc_mem5_raddr;  wire [127:0] acc_mem5_rdata;
wire          acc_mem6_wen;  wire [11:0] acc_mem6_waddr;  wire [127:0] acc_mem6_wdata;
wire          acc_mem6_ren;  wire [11:0] acc_mem6_raddr;  wire [127:0] acc_mem6_rdata;
wire          acc_mem7_wen;  wire [12:0] acc_mem7_waddr;  wire [127:0] acc_mem7_wdata;
wire          acc_mem7_ren;  wire [12:0] acc_mem7_raddr;  wire [127:0] acc_mem7_rdata;

acc_sram256_mmio_ctrl_8mem #(.RD_LATENCY(1)) u_acc_mmio
(
     .clk_i          (clk_i)
    ,.rst_ni         (rst_n)
    ,.S_AXI_AWVALID(mem_awvalid_i)
    ,.S_AXI_AWREADY(mem_awready_o)
    ,.S_AXI_AWADDR (mem_awaddr_i)
    ,.S_AXI_WDATA  (mem_wdata_i)
    ,.S_AXI_WVALID (mem_wvalid_i)
    ,.S_AXI_WREADY (mem_wready_o)
    ,.S_AXI_WSTRB  (mem_wstrb_i)
    ,.S_AXI_BRESP  (mem_bresp_o)
    ,.S_AXI_BVALID (mem_bvalid_o)
    ,.S_AXI_BREADY (mem_bready_i)
    ,.S_AXI_ARVALID(mem_arvalid_i)
    ,.S_AXI_ARREADY(mem_arready_o)
    ,.S_AXI_ARADDR (mem_araddr_i)
    ,.S_AXI_RDATA  (mem_rdata_o)
    ,.S_AXI_RRESP  (mem_rresp_o)
    ,.S_AXI_RVALID (mem_rvalid_o)
    ,.S_AXI_RREADY (mem_rready_i)
    ,.mem0_wen(acc_mem0_wen), .mem0_waddr(acc_mem0_waddr), .mem0_wdata(acc_mem0_wdata)
    ,.mem0_ren(acc_mem0_ren), .mem0_raddr(acc_mem0_raddr), .mem0_rdata(acc_mem0_rdata)
    ,.mem1_wen(acc_mem1_wen), .mem1_waddr(acc_mem1_waddr), .mem1_wdata(acc_mem1_wdata)
    ,.mem1_ren(acc_mem1_ren), .mem1_raddr(acc_mem1_raddr), .mem1_rdata(acc_mem1_rdata)
    ,.mem2_wen(acc_mem2_wen), .mem2_waddr(acc_mem2_waddr), .mem2_wdata(acc_mem2_wdata)
    ,.mem2_ren(acc_mem2_ren), .mem2_raddr(acc_mem2_raddr), .mem2_rdata(acc_mem2_rdata)
    ,.mem3_wen(acc_mem3_wen), .mem3_waddr(acc_mem3_waddr), .mem3_wdata(acc_mem3_wdata)
    ,.mem3_ren(acc_mem3_ren), .mem3_raddr(acc_mem3_raddr), .mem3_rdata(acc_mem3_rdata)
    ,.mem4_wen(acc_mem4_wen), .mem4_waddr(acc_mem4_waddr), .mem4_wdata(acc_mem4_wdata)
    ,.mem4_ren(acc_mem4_ren), .mem4_raddr(acc_mem4_raddr), .mem4_rdata(acc_mem4_rdata)
    ,.mem5_wen(acc_mem5_wen), .mem5_waddr(acc_mem5_waddr), .mem5_wdata(acc_mem5_wdata)
    ,.mem5_ren(acc_mem5_ren), .mem5_raddr(acc_mem5_raddr), .mem5_rdata(acc_mem5_rdata)
    ,.mem6_wen(acc_mem6_wen), .mem6_waddr(acc_mem6_waddr), .mem6_wdata(acc_mem6_wdata)
    ,.mem6_ren(acc_mem6_ren), .mem6_raddr(acc_mem6_raddr), .mem6_rdata(acc_mem6_rdata)
    ,.mem7_wen(acc_mem7_wen), .mem7_waddr(acc_mem7_waddr), .mem7_wdata(acc_mem7_wdata)
    ,.mem7_ren(acc_mem7_ren), .mem7_raddr(acc_mem7_raddr), .mem7_rdata(acc_mem7_rdata)
);

//=================================================================
// 3) 加速器主体 —— 控制 crossbar + 算子 + per-op resizer + 数据 xbar
//    S_AXI ← 上方 CSR intercept 的 acc_* 信号;M_AXI → accw_* 宽口(下方 u_rsz_out 收窄)。
//=================================================================
localparam integer ACC_TOP_DW = ACC_DW;

    // ---- 控制 crossbar 北向 10 组 S_AXI(flatten,接各算子)----
    wire [10-1:0]    c_awvalid, c_awready, c_wvalid, c_wready, c_bvalid, c_bready;
    wire [10-1:0]    c_arvalid, c_arready, c_rvalid, c_rready;
    wire [10*32-1:0] c_awaddr, c_wdata, c_araddr, c_rdata;
    wire [10*4-1:0]  c_wstrb;
    wire [10*2-1:0]  c_bresp, c_rresp;

    common_axi_lite_xbar_1ton #(.N_SLV(ACC_NWIN), .SEL_LO(18)) u_ctrl_xbar
    (
        .clk(clk_i), .rst_n(rst_n),
        .S_AWVALID(acc_awvalid),.S_AWREADY(acc_awready),.S_AWADDR(csr_awaddr_i),
        .S_WDATA(csr_wdata_i),.S_WVALID(acc_wvalid),.S_WREADY(acc_wready),.S_WSTRB(csr_wstrb_i),
        .S_BRESP(acc_bresp),.S_BVALID(acc_bvalid),.S_BREADY(csr_bready_i),
        .S_ARVALID(acc_arvalid),.S_ARREADY(acc_arready),.S_ARADDR(csr_araddr_i),
        .S_RDATA(acc_rdata),.S_RRESP(acc_rresp),.S_RVALID(acc_rvalid),.S_RREADY(csr_rready_i),
        .M_AWVALID(c_awvalid),.M_AWREADY(c_awready),.M_AWADDR(c_awaddr),
        .M_WDATA(c_wdata),.M_WVALID(c_wvalid),.M_WREADY(c_wready),.M_WSTRB(c_wstrb),
        .M_BRESP(c_bresp),.M_BVALID(c_bvalid),.M_BREADY(c_bready),
        .M_ARVALID(c_arvalid),.M_ARREADY(c_arready),.M_ARADDR(c_araddr),
        .M_RDATA(c_rdata),.M_RRESP(c_rresp),.M_RVALID(c_rvalid),.M_RREADY(c_rready)
    );

    // ---- 各算子 M_AXI 北向信号(控制类信号宽度无关 → 仍 flatten;数据 W/R 类 per-op 宽 → 分路声明)----
    // 控制/地址类(与位宽无关,N 路 flatten):
    wire [6*M_AXI_ID_WIDTH-1:0]   d_awid, d_bid, d_arid, d_rid;
    wire [6*32-1:0]               d_awaddr, d_araddr;
    wire [6*8-1:0]                d_awlen, d_arlen;
    wire [6*3-1:0]                d_awsize, d_awprot, d_arsize, d_arprot;
    wire [6*2-1:0]                d_awburst, d_bresp, d_arburst, d_rresp;
    wire [6*4-1:0]                d_awcache, d_awqos, d_arcache, d_arqos;
    wire [6-1:0]                  d_awlock, d_awvalid, d_awready, d_arlock, d_arvalid, d_arready;
    wire [6-1:0]                  d_wlast, d_wvalid, d_wready, d_bvalid, d_bready, d_rlast, d_rvalid, d_rready;
    // ★ILA 专用调试线:只抓 conv_shell 算子(索引1,有驱动)的读/写握手
    (* mark_debug="true" *) wire dbg_ci8_arvalid  = d_arvalid[1];
    (* mark_debug="true" *) wire dbg_ci8_arready  = d_arready[1];
    (* mark_debug="true" *) wire dbg_ci8_rvalid   = d_rvalid[1];
    (* mark_debug="true" *) wire dbg_ci8_rready   = d_rready[1];
    (* mark_debug="true" *) wire dbg_ci8_rlast    = d_rlast[1];
    (* mark_debug="true" *) wire dbg_ci8_awvalid  = d_awvalid[1];
    (* mark_debug="true" *) wire dbg_ci8_awready  = d_awready[1];
    (* mark_debug="true" *) wire dbg_ci8_wvalid   = d_wvalid[1];
    (* mark_debug="true" *) wire dbg_ci8_wready   = d_wready[1];
    (* mark_debug="true" *) wire dbg_ci8_wlast    = d_wlast[1];
    (* mark_debug="true" *) wire dbg_ci8_bvalid   = d_bvalid[1];
    (* mark_debug="true" *) wire dbg_dma_arvalid  = dma_arvalid_o;
    (* mark_debug="true" *) wire dbg_dma_arready  = dma_arready_i;
    (* mark_debug="true" *) wire dbg_dma_rvalid   = dma_rvalid_i;
    (* mark_debug="true" *) wire dbg_dma_rready   = dma_rready_o;
    (* mark_debug="true" *) wire dbg_dma_rlast    = dma_rlast_i;
    (* mark_debug="true" *) wire dbg_dma_awvalid  = dma_awvalid_o;
    (* mark_debug="true" *) wire dbg_dma_awready  = dma_awready_i;
    (* mark_debug="true" *) wire dbg_dma_wvalid   = dma_wvalid_o;
    (* mark_debug="true" *) wire dbg_dma_wready   = dma_wready_i;
    (* mark_debug="true" *) wire dbg_dma_bvalid   = dma_bvalid_i;
    // ★装配边界 ID 探针:op1 ↔ resizer 的 AR/R id + DDR 侧 AR/R id(tag)。
    (* mark_debug="true" *) wire [M_AXI_ID_WIDTH-1:0] dbg_ci8_arid = d_arid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH];
    (* mark_debug="true" *) wire [M_AXI_ID_WIDTH-1:0] dbg_ci8_rid  = d_rid [1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH];
    (* mark_debug="true" *) wire [M_AXI_ID_WIDTH-1:0] dbg_dma_arid = dma_arid_o;
    (* mark_debug="true" *) wire [M_AXI_ID_WIDTH-1:0] dbg_dma_rid  = dma_rid_i;
    // op1 M_AXI 读地址(mcif base+offset 之后、任何 resizer 之前)。
    (* mark_debug="true" *) wire [31:0] dbg3_ci8_araddr = d_araddr[1*32 +: 32];
    // 数据类(per-op 算子天然宽 W/R):算子 k 的 W/R 总线宽 = dw_str[k]
    wire [`AXI_DAT_WIDTH-1:0]   d0_wdata, d0_rdata;   // conv_shell: op_dw=`AXI_DAT_WIDTH (Tout=`Tout)
    wire [(`AXI_DAT_WIDTH)/8-1:0] d0_wstrb;
    wire [`I8_AXI_DAT_WIDTH-1:0]   d1_wdata, d1_rdata;   // conv_shell: op_dw=`I8_AXI_DAT_WIDTH (Tout=`Tout)
    wire [(`I8_AXI_DAT_WIDTH)/8-1:0] d1_wstrb;
    wire [`EL_AXI_DAT_WIDTH-1:0]   d2_wdata, d2_rdata;   // elem_group: op_dw=`EL_AXI_DAT_WIDTH (Tout=`Tout)
    wire [(`EL_AXI_DAT_WIDTH)/8-1:0] d2_wstrb;
    wire [`MATRIX_AXI_DAT_WIDTH-1:0]   d3_wdata, d3_rdata;   // matrix_group: op_dw=`MATRIX_AXI_DAT_WIDTH (Tout=`Tout)
    wire [(`MATRIX_AXI_DAT_WIDTH)/8-1:0] d3_wstrb;
    wire [`POOL_AXI_DAT_WIDTH-1:0]   d4_wdata, d4_rdata;   // pool_shell: op_dw=`POOL_AXI_DAT_WIDTH (Tout=`Tout)
    wire [(`POOL_AXI_DAT_WIDTH)/8-1:0] d4_wstrb;
    wire [`I8_AXI_DAT_WIDTH-1:0]   d5_wdata, d5_rdata;   // dw_shell: op_dw=`I8_AXI_DAT_WIDTH (Tout=`Tout)
    wire [(`I8_AXI_DAT_WIDTH)/8-1:0] d5_wstrb;

    // ---- per-op resizer 输出(已收到统一总线宽 ACC_TOP_DW)的总线,flatten 接 xbar slave 侧 ----
    wire [6*M_AXI_ID_WIDTH-1:0]   b_awid, b_bid, b_arid, b_rid;
    wire [6*32-1:0]               b_awaddr, b_araddr;
    wire [6*8-1:0]                b_awlen, b_arlen;
    wire [6*3-1:0]                b_awsize, b_arsize;
    wire [6*2-1:0]                b_awburst, b_bresp, b_arburst, b_rresp;
    wire [6*3-1:0]                b_awprot, b_arprot;
    wire [6*4-1:0]                b_awcache, b_awqos, b_arcache, b_arqos;
    wire [6-1:0]                  b_awlock, b_arlock;
    wire [6-1:0]                  b_awvalid, b_awready, b_arvalid, b_arready;
    wire [6*ACC_TOP_DW-1:0]              b_wdata, b_rdata;
    wire [6*(ACC_TOP_DW/8)-1:0]          b_wstrb;
    wire [6-1:0]                  b_wlast, b_wvalid, b_wready, b_bvalid, b_bready, b_rlast, b_rvalid, b_rready;

    // ===== 数据口 0:conv_shell(控制窗口 conv 0,继承全局宏 `Tout → op_dw=`AXI_DAT_WIDTH) =====
`ifndef DISABLE_CONV
    conv_shell #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH),.M_AXI_DATA_WIDTH(`AXI_DAT_WIDTH),.PREC("FP16_INT4")) u_conv
    (
        .clk(clk_i),.rst_n(rst_n),.model_sw(model_sw_q),
        .S_AXI_AWVALID(c_awvalid[0]), .S_AXI_AWREADY(c_awready[0]), .S_AXI_AWADDR(c_awaddr[0*32 +: 32]), .S_AXI_WDATA(c_wdata[0*32 +: 32]), .S_AXI_WVALID(c_wvalid[0]), .S_AXI_WREADY(c_wready[0]), .S_AXI_WSTRB(c_wstrb[0*4 +: 4]), .S_AXI_BRESP(c_bresp[0*2 +: 2]), .S_AXI_BVALID(c_bvalid[0]), .S_AXI_BREADY(c_bready[0]), .S_AXI_ARVALID(c_arvalid[0]), .S_AXI_ARREADY(c_arready[0]), .S_AXI_ARADDR(c_araddr[0*32 +: 32]), .S_AXI_RDATA(c_rdata[0*32 +: 32]), .S_AXI_RRESP(c_rresp[0*2 +: 2]), .S_AXI_RVALID(c_rvalid[0]), .S_AXI_RREADY(c_rready[0]),
        .done_o(acc_op_done[0]),
        .mem0_wen(acc_mem0_wen),.mem0_waddr(acc_mem0_waddr),.mem0_wdata(acc_mem0_wdata),.mem0_ren(acc_mem0_ren),.mem0_raddr(acc_mem0_raddr),.mem0_rdata(acc_mem0_rdata),
        .mem1_wen(acc_mem1_wen),.mem1_waddr(acc_mem1_waddr),.mem1_wdata(acc_mem1_wdata),.mem1_ren(acc_mem1_ren),.mem1_raddr(acc_mem1_raddr),.mem1_rdata(acc_mem1_rdata),
        .M_AXI_AWID(d_awid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_AWADDR(d_awaddr[0*32 +: 32]),.M_AXI_AWLEN(d_awlen[0*8 +: 8]),.M_AXI_AWSIZE(d_awsize[0*3 +: 3]),.M_AXI_AWBURST(d_awburst[0*2 +: 2]),.M_AXI_AWLOCK(d_awlock[0]),.M_AXI_AWCACHE(d_awcache[0*4 +: 4]),.M_AXI_AWPROT(d_awprot[0*3 +: 3]),.M_AXI_AWQOS(d_awqos[0*4 +: 4]),.M_AXI_AWVALID(d_awvalid[0]),.M_AXI_AWREADY(d_awready[0]),
        .M_AXI_WDATA(d0_wdata),.M_AXI_WSTRB(d0_wstrb),.M_AXI_WLAST(d_wlast[0]),.M_AXI_WVALID(d_wvalid[0]),.M_AXI_WREADY(d_wready[0]),.M_AXI_BID(d_bid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_BRESP(d_bresp[0*2 +: 2]),.M_AXI_BVALID(d_bvalid[0]),.M_AXI_BREADY(d_bready[0]),
        .M_AXI_ARID(d_arid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_ARADDR(d_araddr[0*32 +: 32]),.M_AXI_ARLEN(d_arlen[0*8 +: 8]),.M_AXI_ARSIZE(d_arsize[0*3 +: 3]),.M_AXI_ARBURST(d_arburst[0*2 +: 2]),.M_AXI_ARLOCK(d_arlock[0]),.M_AXI_ARCACHE(d_arcache[0*4 +: 4]),.M_AXI_ARPROT(d_arprot[0*3 +: 3]),.M_AXI_ARQOS(d_arqos[0*4 +: 4]),.M_AXI_ARVALID(d_arvalid[0]),.M_AXI_ARREADY(d_arready[0]),
        .M_AXI_RID(d_rid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_RDATA(d0_rdata),.M_AXI_RRESP(d_rresp[0*2 +: 2]),.M_AXI_RLAST(d_rlast[0]),.M_AXI_RVALID(d_rvalid[0]),.M_AXI_RREADY(d_rready[0])
    );
`else
// 【编译期裁剪 conv_shell】(+define+DISABLE_CONV):窗口 0 接 stub,mem 口 tie-off
common_axi_lite_stub u_win0_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[0]), .S_AXI_AWREADY(c_awready[0]), .S_AXI_AWADDR(c_awaddr[0*32 +: 32]), .S_AXI_WDATA(c_wdata[0*32 +: 32]), .S_AXI_WVALID(c_wvalid[0]), .S_AXI_WREADY(c_wready[0]), .S_AXI_WSTRB(c_wstrb[0*4 +: 4]), .S_AXI_BRESP(c_bresp[0*2 +: 2]), .S_AXI_BVALID(c_bvalid[0]), .S_AXI_BREADY(c_bready[0]), .S_AXI_ARVALID(c_arvalid[0]), .S_AXI_ARREADY(c_arready[0]), .S_AXI_ARADDR(c_araddr[0*32 +: 32]), .S_AXI_RDATA(c_rdata[0*32 +: 32]), .S_AXI_RRESP(c_rresp[0*2 +: 2]), .S_AXI_RVALID(c_rvalid[0]), .S_AXI_RREADY(c_rready[0])
);
assign acc_op_done[0] = 1'b0;
assign acc_mem0_wen=1'b0; assign acc_mem0_waddr=12'b0; assign acc_mem0_wdata=256'b0; assign acc_mem0_ren=1'b0; assign acc_mem0_raddr=12'b0;
assign acc_mem1_wen=1'b0; assign acc_mem1_waddr=13'b0; assign acc_mem1_wdata=128'b0; assign acc_mem1_ren=1'b0; assign acc_mem1_raddr=13'b0;
`endif // DISABLE_CONV

    // ===== 数据口 1:conv_shell(控制窗口 convint8 1,继承全局宏 `Tout → op_dw=`I8_AXI_DAT_WIDTH) =====
    conv_shell #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH),.M_AXI_DATA_WIDTH(`I8_AXI_DAT_WIDTH),.PREC("INT8"),.TOUT(`CI8_ARR_TOUT),.TIN(`CI8_ARR_TIN)`CI8_WT_RD_PARAM) u_convint8
    (
        .clk(clk_i),.rst_n(rst_n),.model_sw(model_sw_q),
        .S_AXI_AWVALID(c_awvalid[1]), .S_AXI_AWREADY(c_awready[1]), .S_AXI_AWADDR(c_awaddr[1*32 +: 32]), .S_AXI_WDATA(c_wdata[1*32 +: 32]), .S_AXI_WVALID(c_wvalid[1]), .S_AXI_WREADY(c_wready[1]), .S_AXI_WSTRB(c_wstrb[1*4 +: 4]), .S_AXI_BRESP(c_bresp[1*2 +: 2]), .S_AXI_BVALID(c_bvalid[1]), .S_AXI_BREADY(c_bready[1]), .S_AXI_ARVALID(c_arvalid[1]), .S_AXI_ARREADY(c_arready[1]), .S_AXI_ARADDR(c_araddr[1*32 +: 32]), .S_AXI_RDATA(c_rdata[1*32 +: 32]), .S_AXI_RRESP(c_rresp[1*2 +: 2]), .S_AXI_RVALID(c_rvalid[1]), .S_AXI_RREADY(c_rready[1]),
        .done_o(acc_op_done[1]),
        .mem0_wen(acc_mem6_wen),.mem0_waddr(acc_mem6_waddr),.mem0_wdata(acc_mem6_wdata),.mem0_ren(acc_mem6_ren),.mem0_raddr(acc_mem6_raddr),.mem0_rdata(acc_mem6_rdata),
        .mem1_wen(acc_mem7_wen),.mem1_waddr(acc_mem7_waddr),.mem1_wdata(acc_mem7_wdata),.mem1_ren(acc_mem7_ren),.mem1_raddr(acc_mem7_raddr),.mem1_rdata(acc_mem7_rdata),
`ifdef CI8_WT_RD_WIDE
        .M_AXI_WT_ARADDR(dmax_araddr_o),.M_AXI_WT_ARLEN(dmax_arlen_o),.M_AXI_WT_ARVALID(dmax_arvalid_o),.M_AXI_WT_ARREADY(dmax_arready_i),
        .M_AXI_WT_RDATA(dmax_rdata_i[`CONV_WT_RD_DW-1:0]),.M_AXI_WT_RRESP(dmax_rresp_i),.M_AXI_WT_RLAST(dmax_rlast_i),.M_AXI_WT_RVALID(dmax_rvalid_i),.M_AXI_WT_RREADY(dmax_rready_o),
`endif
        .M_AXI_AWID(d_awid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_AWADDR(d_awaddr[1*32 +: 32]),.M_AXI_AWLEN(d_awlen[1*8 +: 8]),.M_AXI_AWSIZE(d_awsize[1*3 +: 3]),.M_AXI_AWBURST(d_awburst[1*2 +: 2]),.M_AXI_AWLOCK(d_awlock[1]),.M_AXI_AWCACHE(d_awcache[1*4 +: 4]),.M_AXI_AWPROT(d_awprot[1*3 +: 3]),.M_AXI_AWQOS(d_awqos[1*4 +: 4]),.M_AXI_AWVALID(d_awvalid[1]),.M_AXI_AWREADY(d_awready[1]),
        .M_AXI_WDATA(d1_wdata),.M_AXI_WSTRB(d1_wstrb),.M_AXI_WLAST(d_wlast[1]),.M_AXI_WVALID(d_wvalid[1]),.M_AXI_WREADY(d_wready[1]),.M_AXI_BID(d_bid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_BRESP(d_bresp[1*2 +: 2]),.M_AXI_BVALID(d_bvalid[1]),.M_AXI_BREADY(d_bready[1]),
        .M_AXI_ARID(d_arid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_ARADDR(d_araddr[1*32 +: 32]),.M_AXI_ARLEN(d_arlen[1*8 +: 8]),.M_AXI_ARSIZE(d_arsize[1*3 +: 3]),.M_AXI_ARBURST(d_arburst[1*2 +: 2]),.M_AXI_ARLOCK(d_arlock[1]),.M_AXI_ARCACHE(d_arcache[1*4 +: 4]),.M_AXI_ARPROT(d_arprot[1*3 +: 3]),.M_AXI_ARQOS(d_arqos[1*4 +: 4]),.M_AXI_ARVALID(d_arvalid[1]),.M_AXI_ARREADY(d_arready[1]),
        .M_AXI_RID(d_rid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_RDATA(d1_rdata),.M_AXI_RRESP(d_rresp[1*2 +: 2]),.M_AXI_RLAST(d_rlast[1]),.M_AXI_RVALID(d_rvalid[1]),.M_AXI_RREADY(d_rready[1])
    );

    // ===== 数据口 2:elem_group(控制窗口 elem 2 / filter 9,继承全局宏 `Tout → op_dw=`EL_AXI_DAT_WIDTH) =====
`ifndef DISABLE_ELEM
    elem_group #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH),.M_AXI_DATA_WIDTH(`EL_AXI_DAT_WIDTH)) u_elem
    (
        .clk(clk_i),.rst_n(rst_n),
        .elem_S_AXI_AWVALID(c_awvalid[2]), .elem_S_AXI_AWREADY(c_awready[2]), .elem_S_AXI_AWADDR(c_awaddr[2*32 +: 32]), .elem_S_AXI_WDATA(c_wdata[2*32 +: 32]), .elem_S_AXI_WVALID(c_wvalid[2]), .elem_S_AXI_WREADY(c_wready[2]), .elem_S_AXI_WSTRB(c_wstrb[2*4 +: 4]), .elem_S_AXI_BRESP(c_bresp[2*2 +: 2]), .elem_S_AXI_BVALID(c_bvalid[2]), .elem_S_AXI_BREADY(c_bready[2]), .elem_S_AXI_ARVALID(c_arvalid[2]), .elem_S_AXI_ARREADY(c_arready[2]), .elem_S_AXI_ARADDR(c_araddr[2*32 +: 32]), .elem_S_AXI_RDATA(c_rdata[2*32 +: 32]), .elem_S_AXI_RRESP(c_rresp[2*2 +: 2]), .elem_S_AXI_RVALID(c_rvalid[2]), .elem_S_AXI_RREADY(c_rready[2]),
        .elem_done_o(acc_op_done[2]),
        .filter_S_AXI_AWVALID(c_awvalid[9]), .filter_S_AXI_AWREADY(c_awready[9]), .filter_S_AXI_AWADDR(c_awaddr[9*32 +: 32]), .filter_S_AXI_WDATA(c_wdata[9*32 +: 32]), .filter_S_AXI_WVALID(c_wvalid[9]), .filter_S_AXI_WREADY(c_wready[9]), .filter_S_AXI_WSTRB(c_wstrb[9*4 +: 4]), .filter_S_AXI_BRESP(c_bresp[9*2 +: 2]), .filter_S_AXI_BVALID(c_bvalid[9]), .filter_S_AXI_BREADY(c_bready[9]), .filter_S_AXI_ARVALID(c_arvalid[9]), .filter_S_AXI_ARREADY(c_arready[9]), .filter_S_AXI_ARADDR(c_araddr[9*32 +: 32]), .filter_S_AXI_RDATA(c_rdata[9*32 +: 32]), .filter_S_AXI_RRESP(c_rresp[9*2 +: 2]), .filter_S_AXI_RVALID(c_rvalid[9]), .filter_S_AXI_RREADY(c_rready[9]),
        .filter_done_o(acc_op_done[9]),
        .M_AXI_AWID(d_awid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_AWADDR(d_awaddr[2*32 +: 32]),.M_AXI_AWLEN(d_awlen[2*8 +: 8]),.M_AXI_AWSIZE(d_awsize[2*3 +: 3]),.M_AXI_AWBURST(d_awburst[2*2 +: 2]),.M_AXI_AWLOCK(d_awlock[2]),.M_AXI_AWCACHE(d_awcache[2*4 +: 4]),.M_AXI_AWPROT(d_awprot[2*3 +: 3]),.M_AXI_AWQOS(d_awqos[2*4 +: 4]),.M_AXI_AWVALID(d_awvalid[2]),.M_AXI_AWREADY(d_awready[2]),
        .M_AXI_WDATA(d2_wdata),.M_AXI_WSTRB(d2_wstrb),.M_AXI_WLAST(d_wlast[2]),.M_AXI_WVALID(d_wvalid[2]),.M_AXI_WREADY(d_wready[2]),.M_AXI_BID(d_bid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_BRESP(d_bresp[2*2 +: 2]),.M_AXI_BVALID(d_bvalid[2]),.M_AXI_BREADY(d_bready[2]),
        .M_AXI_ARID(d_arid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_ARADDR(d_araddr[2*32 +: 32]),.M_AXI_ARLEN(d_arlen[2*8 +: 8]),.M_AXI_ARSIZE(d_arsize[2*3 +: 3]),.M_AXI_ARBURST(d_arburst[2*2 +: 2]),.M_AXI_ARLOCK(d_arlock[2]),.M_AXI_ARCACHE(d_arcache[2*4 +: 4]),.M_AXI_ARPROT(d_arprot[2*3 +: 3]),.M_AXI_ARQOS(d_arqos[2*4 +: 4]),.M_AXI_ARVALID(d_arvalid[2]),.M_AXI_ARREADY(d_arready[2]),
        .M_AXI_RID(d_rid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_RDATA(d2_rdata),.M_AXI_RRESP(d_rresp[2*2 +: 2]),.M_AXI_RLAST(d_rlast[2]),.M_AXI_RVALID(d_rvalid[2]),.M_AXI_RREADY(d_rready[2])
    );
`else
// 【编译期裁剪 elem_group】(+define+DISABLE_ELEM):窗口 2 / 9 接 stub,mem 口 tie-off
common_axi_lite_stub u_win2_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[2]), .S_AXI_AWREADY(c_awready[2]), .S_AXI_AWADDR(c_awaddr[2*32 +: 32]), .S_AXI_WDATA(c_wdata[2*32 +: 32]), .S_AXI_WVALID(c_wvalid[2]), .S_AXI_WREADY(c_wready[2]), .S_AXI_WSTRB(c_wstrb[2*4 +: 4]), .S_AXI_BRESP(c_bresp[2*2 +: 2]), .S_AXI_BVALID(c_bvalid[2]), .S_AXI_BREADY(c_bready[2]), .S_AXI_ARVALID(c_arvalid[2]), .S_AXI_ARREADY(c_arready[2]), .S_AXI_ARADDR(c_araddr[2*32 +: 32]), .S_AXI_RDATA(c_rdata[2*32 +: 32]), .S_AXI_RRESP(c_rresp[2*2 +: 2]), .S_AXI_RVALID(c_rvalid[2]), .S_AXI_RREADY(c_rready[2])
);
assign acc_op_done[2] = 1'b0;
common_axi_lite_stub u_win9_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[9]), .S_AXI_AWREADY(c_awready[9]), .S_AXI_AWADDR(c_awaddr[9*32 +: 32]), .S_AXI_WDATA(c_wdata[9*32 +: 32]), .S_AXI_WVALID(c_wvalid[9]), .S_AXI_WREADY(c_wready[9]), .S_AXI_WSTRB(c_wstrb[9*4 +: 4]), .S_AXI_BRESP(c_bresp[9*2 +: 2]), .S_AXI_BVALID(c_bvalid[9]), .S_AXI_BREADY(c_bready[9]), .S_AXI_ARVALID(c_arvalid[9]), .S_AXI_ARREADY(c_arready[9]), .S_AXI_ARADDR(c_araddr[9*32 +: 32]), .S_AXI_RDATA(c_rdata[9*32 +: 32]), .S_AXI_RRESP(c_rresp[9*2 +: 2]), .S_AXI_RVALID(c_rvalid[9]), .S_AXI_RREADY(c_rready[9])
);
assign acc_op_done[9] = 1'b0;
`endif // DISABLE_ELEM

    // ===== 数据口 3:matrix_group(控制窗口 gemm 3 / softmax 6 / ln 7 / chpool 8,继承全局宏 `Tout → op_dw=`MATRIX_AXI_DAT_WIDTH) =====
`ifndef DISABLE_MATRIX
    matrix_group #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH),.M_AXI_DATA_WIDTH(`MATRIX_AXI_DAT_WIDTH)) u_matrix
    (
        .clk(clk_i),.rst_n(rst_n),.model_sw(model_sw_q),
        .gemm_S_AXI_AWVALID(c_awvalid[3]), .gemm_S_AXI_AWREADY(c_awready[3]), .gemm_S_AXI_AWADDR(c_awaddr[3*32 +: 32]), .gemm_S_AXI_WDATA(c_wdata[3*32 +: 32]), .gemm_S_AXI_WVALID(c_wvalid[3]), .gemm_S_AXI_WREADY(c_wready[3]), .gemm_S_AXI_WSTRB(c_wstrb[3*4 +: 4]), .gemm_S_AXI_BRESP(c_bresp[3*2 +: 2]), .gemm_S_AXI_BVALID(c_bvalid[3]), .gemm_S_AXI_BREADY(c_bready[3]), .gemm_S_AXI_ARVALID(c_arvalid[3]), .gemm_S_AXI_ARREADY(c_arready[3]), .gemm_S_AXI_ARADDR(c_araddr[3*32 +: 32]), .gemm_S_AXI_RDATA(c_rdata[3*32 +: 32]), .gemm_S_AXI_RRESP(c_rresp[3*2 +: 2]), .gemm_S_AXI_RVALID(c_rvalid[3]), .gemm_S_AXI_RREADY(c_rready[3]),
        .gemm_done_o(acc_op_done[3]),
        .softmax_S_AXI_AWVALID(c_awvalid[6]), .softmax_S_AXI_AWREADY(c_awready[6]), .softmax_S_AXI_AWADDR(c_awaddr[6*32 +: 32]), .softmax_S_AXI_WDATA(c_wdata[6*32 +: 32]), .softmax_S_AXI_WVALID(c_wvalid[6]), .softmax_S_AXI_WREADY(c_wready[6]), .softmax_S_AXI_WSTRB(c_wstrb[6*4 +: 4]), .softmax_S_AXI_BRESP(c_bresp[6*2 +: 2]), .softmax_S_AXI_BVALID(c_bvalid[6]), .softmax_S_AXI_BREADY(c_bready[6]), .softmax_S_AXI_ARVALID(c_arvalid[6]), .softmax_S_AXI_ARREADY(c_arready[6]), .softmax_S_AXI_ARADDR(c_araddr[6*32 +: 32]), .softmax_S_AXI_RDATA(c_rdata[6*32 +: 32]), .softmax_S_AXI_RRESP(c_rresp[6*2 +: 2]), .softmax_S_AXI_RVALID(c_rvalid[6]), .softmax_S_AXI_RREADY(c_rready[6]),
        .softmax_done_o(acc_op_done[6]),
        .ln_S_AXI_AWVALID(c_awvalid[7]), .ln_S_AXI_AWREADY(c_awready[7]), .ln_S_AXI_AWADDR(c_awaddr[7*32 +: 32]), .ln_S_AXI_WDATA(c_wdata[7*32 +: 32]), .ln_S_AXI_WVALID(c_wvalid[7]), .ln_S_AXI_WREADY(c_wready[7]), .ln_S_AXI_WSTRB(c_wstrb[7*4 +: 4]), .ln_S_AXI_BRESP(c_bresp[7*2 +: 2]), .ln_S_AXI_BVALID(c_bvalid[7]), .ln_S_AXI_BREADY(c_bready[7]), .ln_S_AXI_ARVALID(c_arvalid[7]), .ln_S_AXI_ARREADY(c_arready[7]), .ln_S_AXI_ARADDR(c_araddr[7*32 +: 32]), .ln_S_AXI_RDATA(c_rdata[7*32 +: 32]), .ln_S_AXI_RRESP(c_rresp[7*2 +: 2]), .ln_S_AXI_RVALID(c_rvalid[7]), .ln_S_AXI_RREADY(c_rready[7]),
        .ln_done_o(acc_op_done[7]),
        .chpool_S_AXI_AWVALID(c_awvalid[8]), .chpool_S_AXI_AWREADY(c_awready[8]), .chpool_S_AXI_AWADDR(c_awaddr[8*32 +: 32]), .chpool_S_AXI_WDATA(c_wdata[8*32 +: 32]), .chpool_S_AXI_WVALID(c_wvalid[8]), .chpool_S_AXI_WREADY(c_wready[8]), .chpool_S_AXI_WSTRB(c_wstrb[8*4 +: 4]), .chpool_S_AXI_BRESP(c_bresp[8*2 +: 2]), .chpool_S_AXI_BVALID(c_bvalid[8]), .chpool_S_AXI_BREADY(c_bready[8]), .chpool_S_AXI_ARVALID(c_arvalid[8]), .chpool_S_AXI_ARREADY(c_arready[8]), .chpool_S_AXI_ARADDR(c_araddr[8*32 +: 32]), .chpool_S_AXI_RDATA(c_rdata[8*32 +: 32]), .chpool_S_AXI_RRESP(c_rresp[8*2 +: 2]), .chpool_S_AXI_RVALID(c_rvalid[8]), .chpool_S_AXI_RREADY(c_rready[8]),
        .chpool_done_o(acc_op_done[8]),
        .mem2_wen(acc_mem2_wen),.mem2_waddr(acc_mem2_waddr),.mem2_wdata(acc_mem2_wdata),.mem2_ren(acc_mem2_ren),.mem2_raddr(acc_mem2_raddr),.mem2_rdata(acc_mem2_rdata),
        .mem3_wen(acc_mem3_wen),.mem3_waddr(acc_mem3_waddr),.mem3_wdata(acc_mem3_wdata),.mem3_ren(acc_mem3_ren),.mem3_raddr(acc_mem3_raddr),.mem3_rdata(acc_mem3_rdata),
        .mem4_wen(acc_mem4_wen),.mem4_waddr(acc_mem4_waddr),.mem4_wdata(acc_mem4_wdata),.mem4_ren(acc_mem4_ren),.mem4_raddr(acc_mem4_raddr),.mem4_rdata(acc_mem4_rdata),
        .mem5_wen(acc_mem5_wen),.mem5_waddr(acc_mem5_waddr),.mem5_wdata(acc_mem5_wdata),.mem5_ren(acc_mem5_ren),.mem5_raddr(acc_mem5_raddr),.mem5_rdata(acc_mem5_rdata),
        .M_AXI_AWID(d_awid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_AWADDR(d_awaddr[3*32 +: 32]),.M_AXI_AWLEN(d_awlen[3*8 +: 8]),.M_AXI_AWSIZE(d_awsize[3*3 +: 3]),.M_AXI_AWBURST(d_awburst[3*2 +: 2]),.M_AXI_AWLOCK(d_awlock[3]),.M_AXI_AWCACHE(d_awcache[3*4 +: 4]),.M_AXI_AWPROT(d_awprot[3*3 +: 3]),.M_AXI_AWQOS(d_awqos[3*4 +: 4]),.M_AXI_AWVALID(d_awvalid[3]),.M_AXI_AWREADY(d_awready[3]),
        .M_AXI_WDATA(d3_wdata),.M_AXI_WSTRB(d3_wstrb),.M_AXI_WLAST(d_wlast[3]),.M_AXI_WVALID(d_wvalid[3]),.M_AXI_WREADY(d_wready[3]),.M_AXI_BID(d_bid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_BRESP(d_bresp[3*2 +: 2]),.M_AXI_BVALID(d_bvalid[3]),.M_AXI_BREADY(d_bready[3]),
        .M_AXI_ARID(d_arid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_ARADDR(d_araddr[3*32 +: 32]),.M_AXI_ARLEN(d_arlen[3*8 +: 8]),.M_AXI_ARSIZE(d_arsize[3*3 +: 3]),.M_AXI_ARBURST(d_arburst[3*2 +: 2]),.M_AXI_ARLOCK(d_arlock[3]),.M_AXI_ARCACHE(d_arcache[3*4 +: 4]),.M_AXI_ARPROT(d_arprot[3*3 +: 3]),.M_AXI_ARQOS(d_arqos[3*4 +: 4]),.M_AXI_ARVALID(d_arvalid[3]),.M_AXI_ARREADY(d_arready[3]),
        .M_AXI_RID(d_rid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_RDATA(d3_rdata),.M_AXI_RRESP(d_rresp[3*2 +: 2]),.M_AXI_RLAST(d_rlast[3]),.M_AXI_RVALID(d_rvalid[3]),.M_AXI_RREADY(d_rready[3])
    );
`else
// 【编译期裁剪 matrix_group】(+define+DISABLE_MATRIX):窗口 3 / 6 / 7 / 8 接 stub,mem 口 tie-off
common_axi_lite_stub u_win3_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[3]), .S_AXI_AWREADY(c_awready[3]), .S_AXI_AWADDR(c_awaddr[3*32 +: 32]), .S_AXI_WDATA(c_wdata[3*32 +: 32]), .S_AXI_WVALID(c_wvalid[3]), .S_AXI_WREADY(c_wready[3]), .S_AXI_WSTRB(c_wstrb[3*4 +: 4]), .S_AXI_BRESP(c_bresp[3*2 +: 2]), .S_AXI_BVALID(c_bvalid[3]), .S_AXI_BREADY(c_bready[3]), .S_AXI_ARVALID(c_arvalid[3]), .S_AXI_ARREADY(c_arready[3]), .S_AXI_ARADDR(c_araddr[3*32 +: 32]), .S_AXI_RDATA(c_rdata[3*32 +: 32]), .S_AXI_RRESP(c_rresp[3*2 +: 2]), .S_AXI_RVALID(c_rvalid[3]), .S_AXI_RREADY(c_rready[3])
);
assign acc_op_done[3] = 1'b0;
common_axi_lite_stub u_win6_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[6]), .S_AXI_AWREADY(c_awready[6]), .S_AXI_AWADDR(c_awaddr[6*32 +: 32]), .S_AXI_WDATA(c_wdata[6*32 +: 32]), .S_AXI_WVALID(c_wvalid[6]), .S_AXI_WREADY(c_wready[6]), .S_AXI_WSTRB(c_wstrb[6*4 +: 4]), .S_AXI_BRESP(c_bresp[6*2 +: 2]), .S_AXI_BVALID(c_bvalid[6]), .S_AXI_BREADY(c_bready[6]), .S_AXI_ARVALID(c_arvalid[6]), .S_AXI_ARREADY(c_arready[6]), .S_AXI_ARADDR(c_araddr[6*32 +: 32]), .S_AXI_RDATA(c_rdata[6*32 +: 32]), .S_AXI_RRESP(c_rresp[6*2 +: 2]), .S_AXI_RVALID(c_rvalid[6]), .S_AXI_RREADY(c_rready[6])
);
assign acc_op_done[6] = 1'b0;
common_axi_lite_stub u_win7_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[7]), .S_AXI_AWREADY(c_awready[7]), .S_AXI_AWADDR(c_awaddr[7*32 +: 32]), .S_AXI_WDATA(c_wdata[7*32 +: 32]), .S_AXI_WVALID(c_wvalid[7]), .S_AXI_WREADY(c_wready[7]), .S_AXI_WSTRB(c_wstrb[7*4 +: 4]), .S_AXI_BRESP(c_bresp[7*2 +: 2]), .S_AXI_BVALID(c_bvalid[7]), .S_AXI_BREADY(c_bready[7]), .S_AXI_ARVALID(c_arvalid[7]), .S_AXI_ARREADY(c_arready[7]), .S_AXI_ARADDR(c_araddr[7*32 +: 32]), .S_AXI_RDATA(c_rdata[7*32 +: 32]), .S_AXI_RRESP(c_rresp[7*2 +: 2]), .S_AXI_RVALID(c_rvalid[7]), .S_AXI_RREADY(c_rready[7])
);
assign acc_op_done[7] = 1'b0;
common_axi_lite_stub u_win8_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[8]), .S_AXI_AWREADY(c_awready[8]), .S_AXI_AWADDR(c_awaddr[8*32 +: 32]), .S_AXI_WDATA(c_wdata[8*32 +: 32]), .S_AXI_WVALID(c_wvalid[8]), .S_AXI_WREADY(c_wready[8]), .S_AXI_WSTRB(c_wstrb[8*4 +: 4]), .S_AXI_BRESP(c_bresp[8*2 +: 2]), .S_AXI_BVALID(c_bvalid[8]), .S_AXI_BREADY(c_bready[8]), .S_AXI_ARVALID(c_arvalid[8]), .S_AXI_ARREADY(c_arready[8]), .S_AXI_ARADDR(c_araddr[8*32 +: 32]), .S_AXI_RDATA(c_rdata[8*32 +: 32]), .S_AXI_RRESP(c_rresp[8*2 +: 2]), .S_AXI_RVALID(c_rvalid[8]), .S_AXI_RREADY(c_rready[8])
);
assign acc_op_done[8] = 1'b0;
assign acc_mem2_wen=1'b0; assign acc_mem2_waddr=13'b0; assign acc_mem2_wdata=128'b0; assign acc_mem2_ren=1'b0; assign acc_mem2_raddr=13'b0;
assign acc_mem3_wen=1'b0; assign acc_mem3_waddr=13'b0; assign acc_mem3_wdata=128'b0; assign acc_mem3_ren=1'b0; assign acc_mem3_raddr=13'b0;
assign acc_mem4_wen=1'b0; assign acc_mem4_waddr=13'b0; assign acc_mem4_wdata=128'b0; assign acc_mem4_ren=1'b0; assign acc_mem4_raddr=13'b0;
assign acc_mem5_wen=1'b0; assign acc_mem5_waddr=9'b0; assign acc_mem5_wdata=128'b0; assign acc_mem5_ren=1'b0; assign acc_mem5_raddr=9'b0;
`endif // DISABLE_MATRIX

    // ===== 数据口 4:pool_shell(控制窗口 pool 4,继承全局宏 `Tout → op_dw=`POOL_AXI_DAT_WIDTH) =====
    pool_shell #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH),.M_AXI_DATA_WIDTH(`POOL_AXI_DAT_WIDTH)) u_pool
    (
        .clk(clk_i),.rst_n(rst_n),
        .S_AXI_AWVALID(c_awvalid[4]), .S_AXI_AWREADY(c_awready[4]), .S_AXI_AWADDR(c_awaddr[4*32 +: 32]), .S_AXI_WDATA(c_wdata[4*32 +: 32]), .S_AXI_WVALID(c_wvalid[4]), .S_AXI_WREADY(c_wready[4]), .S_AXI_WSTRB(c_wstrb[4*4 +: 4]), .S_AXI_BRESP(c_bresp[4*2 +: 2]), .S_AXI_BVALID(c_bvalid[4]), .S_AXI_BREADY(c_bready[4]), .S_AXI_ARVALID(c_arvalid[4]), .S_AXI_ARREADY(c_arready[4]), .S_AXI_ARADDR(c_araddr[4*32 +: 32]), .S_AXI_RDATA(c_rdata[4*32 +: 32]), .S_AXI_RRESP(c_rresp[4*2 +: 2]), .S_AXI_RVALID(c_rvalid[4]), .S_AXI_RREADY(c_rready[4]),
        .done_o(acc_op_done[4]),
        .M_AXI_AWID(d_awid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_AWADDR(d_awaddr[4*32 +: 32]),.M_AXI_AWLEN(d_awlen[4*8 +: 8]),.M_AXI_AWSIZE(d_awsize[4*3 +: 3]),.M_AXI_AWBURST(d_awburst[4*2 +: 2]),.M_AXI_AWLOCK(d_awlock[4]),.M_AXI_AWCACHE(d_awcache[4*4 +: 4]),.M_AXI_AWPROT(d_awprot[4*3 +: 3]),.M_AXI_AWQOS(d_awqos[4*4 +: 4]),.M_AXI_AWVALID(d_awvalid[4]),.M_AXI_AWREADY(d_awready[4]),
        .M_AXI_WDATA(d4_wdata),.M_AXI_WSTRB(d4_wstrb),.M_AXI_WLAST(d_wlast[4]),.M_AXI_WVALID(d_wvalid[4]),.M_AXI_WREADY(d_wready[4]),.M_AXI_BID(d_bid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_BRESP(d_bresp[4*2 +: 2]),.M_AXI_BVALID(d_bvalid[4]),.M_AXI_BREADY(d_bready[4]),
        .M_AXI_ARID(d_arid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_ARADDR(d_araddr[4*32 +: 32]),.M_AXI_ARLEN(d_arlen[4*8 +: 8]),.M_AXI_ARSIZE(d_arsize[4*3 +: 3]),.M_AXI_ARBURST(d_arburst[4*2 +: 2]),.M_AXI_ARLOCK(d_arlock[4]),.M_AXI_ARCACHE(d_arcache[4*4 +: 4]),.M_AXI_ARPROT(d_arprot[4*3 +: 3]),.M_AXI_ARQOS(d_arqos[4*4 +: 4]),.M_AXI_ARVALID(d_arvalid[4]),.M_AXI_ARREADY(d_arready[4]),
        .M_AXI_RID(d_rid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_RDATA(d4_rdata),.M_AXI_RRESP(d_rresp[4*2 +: 2]),.M_AXI_RLAST(d_rlast[4]),.M_AXI_RVALID(d_rvalid[4]),.M_AXI_RREADY(d_rready[4])
    );

    // ===== 数据口 5:dw_shell(控制窗口 depthwise 5,继承全局宏 `Tout → op_dw=`I8_AXI_DAT_WIDTH) =====
`ifndef DISABLE_DEPTHWISE
    dw_shell #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH),.M_AXI_DATA_WIDTH(`I8_AXI_DAT_WIDTH)) u_depthwise
    (
        .clk(clk_i),.rst_n(rst_n),
        .S_AXI_AWVALID(c_awvalid[5]), .S_AXI_AWREADY(c_awready[5]), .S_AXI_AWADDR(c_awaddr[5*32 +: 32]), .S_AXI_WDATA(c_wdata[5*32 +: 32]), .S_AXI_WVALID(c_wvalid[5]), .S_AXI_WREADY(c_wready[5]), .S_AXI_WSTRB(c_wstrb[5*4 +: 4]), .S_AXI_BRESP(c_bresp[5*2 +: 2]), .S_AXI_BVALID(c_bvalid[5]), .S_AXI_BREADY(c_bready[5]), .S_AXI_ARVALID(c_arvalid[5]), .S_AXI_ARREADY(c_arready[5]), .S_AXI_ARADDR(c_araddr[5*32 +: 32]), .S_AXI_RDATA(c_rdata[5*32 +: 32]), .S_AXI_RRESP(c_rresp[5*2 +: 2]), .S_AXI_RVALID(c_rvalid[5]), .S_AXI_RREADY(c_rready[5]),
        .done_o(acc_op_done[5]),
        .M_AXI_AWID(d_awid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_AWADDR(d_awaddr[5*32 +: 32]),.M_AXI_AWLEN(d_awlen[5*8 +: 8]),.M_AXI_AWSIZE(d_awsize[5*3 +: 3]),.M_AXI_AWBURST(d_awburst[5*2 +: 2]),.M_AXI_AWLOCK(d_awlock[5]),.M_AXI_AWCACHE(d_awcache[5*4 +: 4]),.M_AXI_AWPROT(d_awprot[5*3 +: 3]),.M_AXI_AWQOS(d_awqos[5*4 +: 4]),.M_AXI_AWVALID(d_awvalid[5]),.M_AXI_AWREADY(d_awready[5]),
        .M_AXI_WDATA(d5_wdata),.M_AXI_WSTRB(d5_wstrb),.M_AXI_WLAST(d_wlast[5]),.M_AXI_WVALID(d_wvalid[5]),.M_AXI_WREADY(d_wready[5]),.M_AXI_BID(d_bid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_BRESP(d_bresp[5*2 +: 2]),.M_AXI_BVALID(d_bvalid[5]),.M_AXI_BREADY(d_bready[5]),
        .M_AXI_ARID(d_arid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_ARADDR(d_araddr[5*32 +: 32]),.M_AXI_ARLEN(d_arlen[5*8 +: 8]),.M_AXI_ARSIZE(d_arsize[5*3 +: 3]),.M_AXI_ARBURST(d_arburst[5*2 +: 2]),.M_AXI_ARLOCK(d_arlock[5]),.M_AXI_ARCACHE(d_arcache[5*4 +: 4]),.M_AXI_ARPROT(d_arprot[5*3 +: 3]),.M_AXI_ARQOS(d_arqos[5*4 +: 4]),.M_AXI_ARVALID(d_arvalid[5]),.M_AXI_ARREADY(d_arready[5]),
        .M_AXI_RID(d_rid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.M_AXI_RDATA(d5_rdata),.M_AXI_RRESP(d_rresp[5*2 +: 2]),.M_AXI_RLAST(d_rlast[5]),.M_AXI_RVALID(d_rvalid[5]),.M_AXI_RREADY(d_rready[5])
    );
`else
// 【编译期裁剪 dw_shell】(+define+DISABLE_DEPTHWISE):窗口 5 接 stub,mem 口 tie-off
common_axi_lite_stub u_win5_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[5]), .S_AXI_AWREADY(c_awready[5]), .S_AXI_AWADDR(c_awaddr[5*32 +: 32]), .S_AXI_WDATA(c_wdata[5*32 +: 32]), .S_AXI_WVALID(c_wvalid[5]), .S_AXI_WREADY(c_wready[5]), .S_AXI_WSTRB(c_wstrb[5*4 +: 4]), .S_AXI_BRESP(c_bresp[5*2 +: 2]), .S_AXI_BVALID(c_bvalid[5]), .S_AXI_BREADY(c_bready[5]), .S_AXI_ARVALID(c_arvalid[5]), .S_AXI_ARREADY(c_arready[5]), .S_AXI_ARADDR(c_araddr[5*32 +: 32]), .S_AXI_RDATA(c_rdata[5*32 +: 32]), .S_AXI_RRESP(c_rresp[5*2 +: 2]), .S_AXI_RVALID(c_rvalid[5]), .S_AXI_RREADY(c_rready[5])
);
assign acc_op_done[5] = 1'b0;
`endif // DISABLE_DEPTHWISE

`ifdef ACC_RD512
// ---- 平台的 512 位读口 dmax_*:本顶层里只给 u_convint8 的权重装载用(CI8_WT_RD_WIDE,见文件头) ----
`ifdef CI8_WT_RD_WIDE
    assign dmax_arid_o = {M_AXI_ID_WIDTH{1'b0}};   // 卷积的权重读口一次只有一笔在途,不带 ID
`else
    assign dmax_arid_o = {M_AXI_ID_WIDTH{1'b0}};  assign dmax_araddr_o = 32'd0;  assign dmax_arlen_o = 8'd0;
    assign dmax_arvalid_o = 1'b0;  assign dmax_rready_o = 1'b1;   // 只开了平台、卷积仍收 256 位:dmax_* 空着
`endif
`ifdef ACC_MX_RD512
    ACC_MX_RD512_needs_hand_written_top u_mx512_check ();   // 故意不存在的模块:MX 的 512 位读口只在 aivado_acc_flat.v 里接
`endif
`ifdef ACC_GEMM_WT_RD512
    ACC_GEMM_WT_RD512_needs_hand_written_top u_gemm512_check ();   // 故意不存在的模块:GEMM 宽装载只在 aivado_acc_flat.v 里接
`endif
`endif

    // ===== per-op AXI 宽度转换器:各算子天然宽 → 统一总线 ACC_TOP_DW =====
    //   收窄发生在算子【外部】(算子内部接口不缩)。op_dw==总线宽 直通;>总线宽 下采。
    // 算子 0 conv_shell:S_DW=`AXI_DAT_WIDTH → M_DW=ACC_TOP_DW (随全局宏:`Tout<=8 等宽直通 / =16 下采 256->128)
`ifndef DISABLE_CONV
    axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH),.S_DW(`AXI_DAT_WIDTH),.M_DW(ACC_TOP_DW)) u_rsz_0
    (
        .clk_i(clk_i),.rst_i(rst_i),
        .s_awid_i(d_awid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_awaddr_i(d_awaddr[0*32 +: 32]),.s_awlen_i(d_awlen[0*8 +: 8]),.s_awsize_i(d_awsize[0*3 +: 3]),.s_awburst_i(d_awburst[0*2 +: 2]),.s_awvalid_i(d_awvalid[0]),.s_awready_o(d_awready[0]),
        .s_wdata_i(d0_wdata),.s_wstrb_i(d0_wstrb),.s_wlast_i(d_wlast[0]),.s_wvalid_i(d_wvalid[0]),.s_wready_o(d_wready[0]),
        .s_bid_o(d_bid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_bresp_o(d_bresp[0*2 +: 2]),.s_bvalid_o(d_bvalid[0]),.s_bready_i(d_bready[0]),
        .s_arid_i(d_arid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_araddr_i(d_araddr[0*32 +: 32]),.s_arlen_i(d_arlen[0*8 +: 8]),.s_arsize_i(d_arsize[0*3 +: 3]),.s_arburst_i(d_arburst[0*2 +: 2]),.s_arvalid_i(d_arvalid[0]),.s_arready_o(d_arready[0]),
        .s_rid_o(d_rid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_rdata_o(d0_rdata),.s_rresp_o(d_rresp[0*2 +: 2]),.s_rlast_o(d_rlast[0]),.s_rvalid_o(d_rvalid[0]),.s_rready_i(d_rready[0]),
        .m_awid_o(b_awid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_awaddr_o(b_awaddr[0*32 +: 32]),.m_awlen_o(b_awlen[0*8 +: 8]),.m_awsize_o(b_awsize[0*3 +: 3]),.m_awburst_o(b_awburst[0*2 +: 2]),.m_awvalid_o(b_awvalid[0]),.m_awready_i(b_awready[0]),
        .m_wdata_o(b_wdata[0*ACC_TOP_DW +: ACC_TOP_DW]),.m_wstrb_o(b_wstrb[0*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]),.m_wlast_o(b_wlast[0]),.m_wvalid_o(b_wvalid[0]),.m_wready_i(b_wready[0]),
        .m_bid_i(b_bid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_bresp_i(b_bresp[0*2 +: 2]),.m_bvalid_i(b_bvalid[0]),.m_bready_o(b_bready[0]),
        .m_arid_o(b_arid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_araddr_o(b_araddr[0*32 +: 32]),.m_arlen_o(b_arlen[0*8 +: 8]),.m_arsize_o(b_arsize[0*3 +: 3]),.m_arburst_o(b_arburst[0*2 +: 2]),.m_arvalid_o(b_arvalid[0]),.m_arready_i(b_arready[0]),
        .m_rid_i(b_rid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_rdata_i(b_rdata[0*ACC_TOP_DW +: ACC_TOP_DW]),.m_rresp_i(b_rresp[0*2 +: 2]),.m_rlast_i(b_rlast[0]),.m_rvalid_i(b_rvalid[0]),.m_rready_o(b_rready[0])
    );
`else
// 【裁 CONV】u_rsz_0 裁 → 数据 xbar b_*[0] tie-off
assign b_awid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]={M_AXI_ID_WIDTH{1'b0}};
assign b_awaddr[0*32 +: 32]=32'b0; assign b_awlen[0*8 +: 8]=8'b0; assign b_awsize[0*3 +: 3]=3'b0; assign b_awburst[0*2 +: 2]=2'b0; assign b_awvalid[0]=1'b0;
assign b_wdata[0*ACC_TOP_DW +: ACC_TOP_DW]={ACC_TOP_DW{1'b0}}; assign b_wstrb[0*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]={(ACC_TOP_DW/8){1'b0}}; assign b_wlast[0]=1'b0; assign b_wvalid[0]=1'b0; assign b_bready[0]=1'b0;
assign b_arid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]={M_AXI_ID_WIDTH{1'b0}};
assign b_araddr[0*32 +: 32]=32'b0; assign b_arlen[0*8 +: 8]=8'b0; assign b_arsize[0*3 +: 3]=3'b0; assign b_arburst[0*2 +: 2]=2'b0; assign b_arvalid[0]=1'b0; assign b_rready[0]=1'b0;
`endif // DISABLE_CONV

    // 算子 1 conv_shell:S_DW=`I8_AXI_DAT_WIDTH → M_DW=ACC_TOP_DW (随全局宏:`Tout<=8 等宽直通 / =16 下采 256->128)
    axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH),.S_DW(`I8_AXI_DAT_WIDTH),.M_DW(ACC_TOP_DW)) u_rsz_1
    (
        .clk_i(clk_i),.rst_i(rst_i),
        .s_awid_i(d_awid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_awaddr_i(d_awaddr[1*32 +: 32]),.s_awlen_i(d_awlen[1*8 +: 8]),.s_awsize_i(d_awsize[1*3 +: 3]),.s_awburst_i(d_awburst[1*2 +: 2]),.s_awvalid_i(d_awvalid[1]),.s_awready_o(d_awready[1]),
        .s_wdata_i(d1_wdata),.s_wstrb_i(d1_wstrb),.s_wlast_i(d_wlast[1]),.s_wvalid_i(d_wvalid[1]),.s_wready_o(d_wready[1]),
        .s_bid_o(d_bid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_bresp_o(d_bresp[1*2 +: 2]),.s_bvalid_o(d_bvalid[1]),.s_bready_i(d_bready[1]),
        .s_arid_i(d_arid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_araddr_i(d_araddr[1*32 +: 32]),.s_arlen_i(d_arlen[1*8 +: 8]),.s_arsize_i(d_arsize[1*3 +: 3]),.s_arburst_i(d_arburst[1*2 +: 2]),.s_arvalid_i(d_arvalid[1]),.s_arready_o(d_arready[1]),
        .s_rid_o(d_rid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_rdata_o(d1_rdata),.s_rresp_o(d_rresp[1*2 +: 2]),.s_rlast_o(d_rlast[1]),.s_rvalid_o(d_rvalid[1]),.s_rready_i(d_rready[1]),
        .m_awid_o(b_awid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_awaddr_o(b_awaddr[1*32 +: 32]),.m_awlen_o(b_awlen[1*8 +: 8]),.m_awsize_o(b_awsize[1*3 +: 3]),.m_awburst_o(b_awburst[1*2 +: 2]),.m_awvalid_o(b_awvalid[1]),.m_awready_i(b_awready[1]),
        .m_wdata_o(b_wdata[1*ACC_TOP_DW +: ACC_TOP_DW]),.m_wstrb_o(b_wstrb[1*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]),.m_wlast_o(b_wlast[1]),.m_wvalid_o(b_wvalid[1]),.m_wready_i(b_wready[1]),
        .m_bid_i(b_bid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_bresp_i(b_bresp[1*2 +: 2]),.m_bvalid_i(b_bvalid[1]),.m_bready_o(b_bready[1]),
        .m_arid_o(b_arid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_araddr_o(b_araddr[1*32 +: 32]),.m_arlen_o(b_arlen[1*8 +: 8]),.m_arsize_o(b_arsize[1*3 +: 3]),.m_arburst_o(b_arburst[1*2 +: 2]),.m_arvalid_o(b_arvalid[1]),.m_arready_i(b_arready[1]),
        .m_rid_i(b_rid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_rdata_i(b_rdata[1*ACC_TOP_DW +: ACC_TOP_DW]),.m_rresp_i(b_rresp[1*2 +: 2]),.m_rlast_i(b_rlast[1]),.m_rvalid_i(b_rvalid[1]),.m_rready_o(b_rready[1])
    );

    // 算子 2 elem_group:S_DW=`EL_AXI_DAT_WIDTH → M_DW=ACC_TOP_DW (随全局宏:`Tout<=8 等宽直通 / =16 下采 256->128)
`ifndef DISABLE_ELEM
    axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH),.S_DW(`EL_AXI_DAT_WIDTH),.M_DW(ACC_TOP_DW)) u_rsz_2
    (
        .clk_i(clk_i),.rst_i(rst_i),
        .s_awid_i(d_awid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_awaddr_i(d_awaddr[2*32 +: 32]),.s_awlen_i(d_awlen[2*8 +: 8]),.s_awsize_i(d_awsize[2*3 +: 3]),.s_awburst_i(d_awburst[2*2 +: 2]),.s_awvalid_i(d_awvalid[2]),.s_awready_o(d_awready[2]),
        .s_wdata_i(d2_wdata),.s_wstrb_i(d2_wstrb),.s_wlast_i(d_wlast[2]),.s_wvalid_i(d_wvalid[2]),.s_wready_o(d_wready[2]),
        .s_bid_o(d_bid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_bresp_o(d_bresp[2*2 +: 2]),.s_bvalid_o(d_bvalid[2]),.s_bready_i(d_bready[2]),
        .s_arid_i(d_arid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_araddr_i(d_araddr[2*32 +: 32]),.s_arlen_i(d_arlen[2*8 +: 8]),.s_arsize_i(d_arsize[2*3 +: 3]),.s_arburst_i(d_arburst[2*2 +: 2]),.s_arvalid_i(d_arvalid[2]),.s_arready_o(d_arready[2]),
        .s_rid_o(d_rid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_rdata_o(d2_rdata),.s_rresp_o(d_rresp[2*2 +: 2]),.s_rlast_o(d_rlast[2]),.s_rvalid_o(d_rvalid[2]),.s_rready_i(d_rready[2]),
        .m_awid_o(b_awid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_awaddr_o(b_awaddr[2*32 +: 32]),.m_awlen_o(b_awlen[2*8 +: 8]),.m_awsize_o(b_awsize[2*3 +: 3]),.m_awburst_o(b_awburst[2*2 +: 2]),.m_awvalid_o(b_awvalid[2]),.m_awready_i(b_awready[2]),
        .m_wdata_o(b_wdata[2*ACC_TOP_DW +: ACC_TOP_DW]),.m_wstrb_o(b_wstrb[2*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]),.m_wlast_o(b_wlast[2]),.m_wvalid_o(b_wvalid[2]),.m_wready_i(b_wready[2]),
        .m_bid_i(b_bid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_bresp_i(b_bresp[2*2 +: 2]),.m_bvalid_i(b_bvalid[2]),.m_bready_o(b_bready[2]),
        .m_arid_o(b_arid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_araddr_o(b_araddr[2*32 +: 32]),.m_arlen_o(b_arlen[2*8 +: 8]),.m_arsize_o(b_arsize[2*3 +: 3]),.m_arburst_o(b_arburst[2*2 +: 2]),.m_arvalid_o(b_arvalid[2]),.m_arready_i(b_arready[2]),
        .m_rid_i(b_rid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_rdata_i(b_rdata[2*ACC_TOP_DW +: ACC_TOP_DW]),.m_rresp_i(b_rresp[2*2 +: 2]),.m_rlast_i(b_rlast[2]),.m_rvalid_i(b_rvalid[2]),.m_rready_o(b_rready[2])
    );
`else
// 【裁 ELEM】u_rsz_2 裁 → 数据 xbar b_*[2] tie-off
assign b_awid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]={M_AXI_ID_WIDTH{1'b0}};
assign b_awaddr[2*32 +: 32]=32'b0; assign b_awlen[2*8 +: 8]=8'b0; assign b_awsize[2*3 +: 3]=3'b0; assign b_awburst[2*2 +: 2]=2'b0; assign b_awvalid[2]=1'b0;
assign b_wdata[2*ACC_TOP_DW +: ACC_TOP_DW]={ACC_TOP_DW{1'b0}}; assign b_wstrb[2*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]={(ACC_TOP_DW/8){1'b0}}; assign b_wlast[2]=1'b0; assign b_wvalid[2]=1'b0; assign b_bready[2]=1'b0;
assign b_arid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]={M_AXI_ID_WIDTH{1'b0}};
assign b_araddr[2*32 +: 32]=32'b0; assign b_arlen[2*8 +: 8]=8'b0; assign b_arsize[2*3 +: 3]=3'b0; assign b_arburst[2*2 +: 2]=2'b0; assign b_arvalid[2]=1'b0; assign b_rready[2]=1'b0;
`endif // DISABLE_ELEM

    // 算子 3 matrix_group:S_DW=`MATRIX_AXI_DAT_WIDTH → M_DW=ACC_TOP_DW (随全局宏:`Tout<=8 等宽直通 / =16 下采 256->128)
`ifndef DISABLE_MATRIX
    axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH),.S_DW(`MATRIX_AXI_DAT_WIDTH),.M_DW(ACC_TOP_DW)) u_rsz_3
    (
        .clk_i(clk_i),.rst_i(rst_i),
        .s_awid_i(d_awid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_awaddr_i(d_awaddr[3*32 +: 32]),.s_awlen_i(d_awlen[3*8 +: 8]),.s_awsize_i(d_awsize[3*3 +: 3]),.s_awburst_i(d_awburst[3*2 +: 2]),.s_awvalid_i(d_awvalid[3]),.s_awready_o(d_awready[3]),
        .s_wdata_i(d3_wdata),.s_wstrb_i(d3_wstrb),.s_wlast_i(d_wlast[3]),.s_wvalid_i(d_wvalid[3]),.s_wready_o(d_wready[3]),
        .s_bid_o(d_bid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_bresp_o(d_bresp[3*2 +: 2]),.s_bvalid_o(d_bvalid[3]),.s_bready_i(d_bready[3]),
        .s_arid_i(d_arid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_araddr_i(d_araddr[3*32 +: 32]),.s_arlen_i(d_arlen[3*8 +: 8]),.s_arsize_i(d_arsize[3*3 +: 3]),.s_arburst_i(d_arburst[3*2 +: 2]),.s_arvalid_i(d_arvalid[3]),.s_arready_o(d_arready[3]),
        .s_rid_o(d_rid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_rdata_o(d3_rdata),.s_rresp_o(d_rresp[3*2 +: 2]),.s_rlast_o(d_rlast[3]),.s_rvalid_o(d_rvalid[3]),.s_rready_i(d_rready[3]),
        .m_awid_o(b_awid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_awaddr_o(b_awaddr[3*32 +: 32]),.m_awlen_o(b_awlen[3*8 +: 8]),.m_awsize_o(b_awsize[3*3 +: 3]),.m_awburst_o(b_awburst[3*2 +: 2]),.m_awvalid_o(b_awvalid[3]),.m_awready_i(b_awready[3]),
        .m_wdata_o(b_wdata[3*ACC_TOP_DW +: ACC_TOP_DW]),.m_wstrb_o(b_wstrb[3*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]),.m_wlast_o(b_wlast[3]),.m_wvalid_o(b_wvalid[3]),.m_wready_i(b_wready[3]),
        .m_bid_i(b_bid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_bresp_i(b_bresp[3*2 +: 2]),.m_bvalid_i(b_bvalid[3]),.m_bready_o(b_bready[3]),
        .m_arid_o(b_arid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_araddr_o(b_araddr[3*32 +: 32]),.m_arlen_o(b_arlen[3*8 +: 8]),.m_arsize_o(b_arsize[3*3 +: 3]),.m_arburst_o(b_arburst[3*2 +: 2]),.m_arvalid_o(b_arvalid[3]),.m_arready_i(b_arready[3]),
        .m_rid_i(b_rid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_rdata_i(b_rdata[3*ACC_TOP_DW +: ACC_TOP_DW]),.m_rresp_i(b_rresp[3*2 +: 2]),.m_rlast_i(b_rlast[3]),.m_rvalid_i(b_rvalid[3]),.m_rready_o(b_rready[3])
    );
`else
// 【裁 MATRIX】u_rsz_3 裁 → 数据 xbar b_*[3] tie-off
assign b_awid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]={M_AXI_ID_WIDTH{1'b0}};
assign b_awaddr[3*32 +: 32]=32'b0; assign b_awlen[3*8 +: 8]=8'b0; assign b_awsize[3*3 +: 3]=3'b0; assign b_awburst[3*2 +: 2]=2'b0; assign b_awvalid[3]=1'b0;
assign b_wdata[3*ACC_TOP_DW +: ACC_TOP_DW]={ACC_TOP_DW{1'b0}}; assign b_wstrb[3*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]={(ACC_TOP_DW/8){1'b0}}; assign b_wlast[3]=1'b0; assign b_wvalid[3]=1'b0; assign b_bready[3]=1'b0;
assign b_arid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]={M_AXI_ID_WIDTH{1'b0}};
assign b_araddr[3*32 +: 32]=32'b0; assign b_arlen[3*8 +: 8]=8'b0; assign b_arsize[3*3 +: 3]=3'b0; assign b_arburst[3*2 +: 2]=2'b0; assign b_arvalid[3]=1'b0; assign b_rready[3]=1'b0;
`endif // DISABLE_MATRIX

    // 算子 4 pool_shell:S_DW=`POOL_AXI_DAT_WIDTH → M_DW=ACC_TOP_DW (随全局宏:`Tout<=8 等宽直通 / =16 下采 256->128)
    axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH),.S_DW(`POOL_AXI_DAT_WIDTH),.M_DW(ACC_TOP_DW)) u_rsz_4
    (
        .clk_i(clk_i),.rst_i(rst_i),
        .s_awid_i(d_awid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_awaddr_i(d_awaddr[4*32 +: 32]),.s_awlen_i(d_awlen[4*8 +: 8]),.s_awsize_i(d_awsize[4*3 +: 3]),.s_awburst_i(d_awburst[4*2 +: 2]),.s_awvalid_i(d_awvalid[4]),.s_awready_o(d_awready[4]),
        .s_wdata_i(d4_wdata),.s_wstrb_i(d4_wstrb),.s_wlast_i(d_wlast[4]),.s_wvalid_i(d_wvalid[4]),.s_wready_o(d_wready[4]),
        .s_bid_o(d_bid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_bresp_o(d_bresp[4*2 +: 2]),.s_bvalid_o(d_bvalid[4]),.s_bready_i(d_bready[4]),
        .s_arid_i(d_arid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_araddr_i(d_araddr[4*32 +: 32]),.s_arlen_i(d_arlen[4*8 +: 8]),.s_arsize_i(d_arsize[4*3 +: 3]),.s_arburst_i(d_arburst[4*2 +: 2]),.s_arvalid_i(d_arvalid[4]),.s_arready_o(d_arready[4]),
        .s_rid_o(d_rid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_rdata_o(d4_rdata),.s_rresp_o(d_rresp[4*2 +: 2]),.s_rlast_o(d_rlast[4]),.s_rvalid_o(d_rvalid[4]),.s_rready_i(d_rready[4]),
        .m_awid_o(b_awid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_awaddr_o(b_awaddr[4*32 +: 32]),.m_awlen_o(b_awlen[4*8 +: 8]),.m_awsize_o(b_awsize[4*3 +: 3]),.m_awburst_o(b_awburst[4*2 +: 2]),.m_awvalid_o(b_awvalid[4]),.m_awready_i(b_awready[4]),
        .m_wdata_o(b_wdata[4*ACC_TOP_DW +: ACC_TOP_DW]),.m_wstrb_o(b_wstrb[4*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]),.m_wlast_o(b_wlast[4]),.m_wvalid_o(b_wvalid[4]),.m_wready_i(b_wready[4]),
        .m_bid_i(b_bid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_bresp_i(b_bresp[4*2 +: 2]),.m_bvalid_i(b_bvalid[4]),.m_bready_o(b_bready[4]),
        .m_arid_o(b_arid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_araddr_o(b_araddr[4*32 +: 32]),.m_arlen_o(b_arlen[4*8 +: 8]),.m_arsize_o(b_arsize[4*3 +: 3]),.m_arburst_o(b_arburst[4*2 +: 2]),.m_arvalid_o(b_arvalid[4]),.m_arready_i(b_arready[4]),
        .m_rid_i(b_rid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_rdata_i(b_rdata[4*ACC_TOP_DW +: ACC_TOP_DW]),.m_rresp_i(b_rresp[4*2 +: 2]),.m_rlast_i(b_rlast[4]),.m_rvalid_i(b_rvalid[4]),.m_rready_o(b_rready[4])
    );

    // 算子 5 dw_shell:S_DW=`I8_AXI_DAT_WIDTH → M_DW=ACC_TOP_DW (随全局宏:`Tout<=8 等宽直通 / =16 下采 256->128)
`ifndef DISABLE_DEPTHWISE
    axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH),.S_DW(`I8_AXI_DAT_WIDTH),.M_DW(ACC_TOP_DW)) u_rsz_5
    (
        .clk_i(clk_i),.rst_i(rst_i),
        .s_awid_i(d_awid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_awaddr_i(d_awaddr[5*32 +: 32]),.s_awlen_i(d_awlen[5*8 +: 8]),.s_awsize_i(d_awsize[5*3 +: 3]),.s_awburst_i(d_awburst[5*2 +: 2]),.s_awvalid_i(d_awvalid[5]),.s_awready_o(d_awready[5]),
        .s_wdata_i(d5_wdata),.s_wstrb_i(d5_wstrb),.s_wlast_i(d_wlast[5]),.s_wvalid_i(d_wvalid[5]),.s_wready_o(d_wready[5]),
        .s_bid_o(d_bid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_bresp_o(d_bresp[5*2 +: 2]),.s_bvalid_o(d_bvalid[5]),.s_bready_i(d_bready[5]),
        .s_arid_i(d_arid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_araddr_i(d_araddr[5*32 +: 32]),.s_arlen_i(d_arlen[5*8 +: 8]),.s_arsize_i(d_arsize[5*3 +: 3]),.s_arburst_i(d_arburst[5*2 +: 2]),.s_arvalid_i(d_arvalid[5]),.s_arready_o(d_arready[5]),
        .s_rid_o(d_rid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.s_rdata_o(d5_rdata),.s_rresp_o(d_rresp[5*2 +: 2]),.s_rlast_o(d_rlast[5]),.s_rvalid_o(d_rvalid[5]),.s_rready_i(d_rready[5]),
        .m_awid_o(b_awid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_awaddr_o(b_awaddr[5*32 +: 32]),.m_awlen_o(b_awlen[5*8 +: 8]),.m_awsize_o(b_awsize[5*3 +: 3]),.m_awburst_o(b_awburst[5*2 +: 2]),.m_awvalid_o(b_awvalid[5]),.m_awready_i(b_awready[5]),
        .m_wdata_o(b_wdata[5*ACC_TOP_DW +: ACC_TOP_DW]),.m_wstrb_o(b_wstrb[5*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]),.m_wlast_o(b_wlast[5]),.m_wvalid_o(b_wvalid[5]),.m_wready_i(b_wready[5]),
        .m_bid_i(b_bid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_bresp_i(b_bresp[5*2 +: 2]),.m_bvalid_i(b_bvalid[5]),.m_bready_o(b_bready[5]),
        .m_arid_o(b_arid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_araddr_o(b_araddr[5*32 +: 32]),.m_arlen_o(b_arlen[5*8 +: 8]),.m_arsize_o(b_arsize[5*3 +: 3]),.m_arburst_o(b_arburst[5*2 +: 2]),.m_arvalid_o(b_arvalid[5]),.m_arready_i(b_arready[5]),
        .m_rid_i(b_rid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]),.m_rdata_i(b_rdata[5*ACC_TOP_DW +: ACC_TOP_DW]),.m_rresp_i(b_rresp[5*2 +: 2]),.m_rlast_i(b_rlast[5]),.m_rvalid_i(b_rvalid[5]),.m_rready_o(b_rready[5])
    );
`else
// 【裁 DEPTHWISE】u_rsz_5 裁 → 数据 xbar b_*[5] tie-off
assign b_awid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]={M_AXI_ID_WIDTH{1'b0}};
assign b_awaddr[5*32 +: 32]=32'b0; assign b_awlen[5*8 +: 8]=8'b0; assign b_awsize[5*3 +: 3]=3'b0; assign b_awburst[5*2 +: 2]=2'b0; assign b_awvalid[5]=1'b0;
assign b_wdata[5*ACC_TOP_DW +: ACC_TOP_DW]={ACC_TOP_DW{1'b0}}; assign b_wstrb[5*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]={(ACC_TOP_DW/8){1'b0}}; assign b_wlast[5]=1'b0; assign b_wvalid[5]=1'b0; assign b_bready[5]=1'b0;
assign b_arid[5*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]={M_AXI_ID_WIDTH{1'b0}};
assign b_araddr[5*32 +: 32]=32'b0; assign b_arlen[5*8 +: 8]=8'b0; assign b_arsize[5*3 +: 3]=3'b0; assign b_arburst[5*2 +: 2]=2'b0; assign b_arvalid[5]=1'b0; assign b_rready[5]=1'b0;
`endif // DISABLE_DEPTHWISE

    // ---- 辅助信号(awlock/awcache/awprot/awqos/ar*)绕过 resizer 直连 xbar ----
    assign b_awlock  = d_awlock;
    assign b_awcache = d_awcache;
    assign b_awprot  = d_awprot;
    assign b_awqos   = d_awqos;
    assign b_arlock  = d_arlock;
    assign b_arcache = d_arcache;
    assign b_arprot  = d_arprot;
    assign b_arqos   = d_arqos;

    // ===== 数据互联:6 路(已统一 ACC_TOP_DW)→ N→1 仲裁 → accw_* 宽口 =====
    //   各路已被 per-op resizer 收到 ACC_TOP_DW;此 xbar 在统一位宽上做固定优先级仲裁。
    // 变宽主口(算子位宽 != ACC_TOP_DW,经 resizer 升宽或降宽)要 AW-only 授权,否则与 resizer 的「AW 握手后才给 W」互等死锁;
    //   等宽的口走直通(W 不等 AW),置 0。
    //   被 DISABLE_* 裁掉的主口恒 0(其位宽宏在裁剪构建里可能根本没定义)。
`ifndef DISABLE_CONV
    localparam [0:0] XAW_0 = (`AXI_DAT_WIDTH != ACC_TOP_DW);
`else
    localparam [0:0] XAW_0 = 1'b0;
`endif
    localparam [0:0] XAW_1 = (`I8_AXI_DAT_WIDTH != ACC_TOP_DW);
`ifndef DISABLE_ELEM
    localparam [0:0] XAW_2 = (`EL_AXI_DAT_WIDTH != ACC_TOP_DW);
`else
    localparam [0:0] XAW_2 = 1'b0;
`endif
`ifndef DISABLE_MATRIX
    localparam [0:0] XAW_3 = (`MATRIX_AXI_DAT_WIDTH != ACC_TOP_DW);
`else
    localparam [0:0] XAW_3 = 1'b0;
`endif
    localparam [0:0] XAW_4 = (`POOL_AXI_DAT_WIDTH != ACC_TOP_DW);
`ifndef DISABLE_DEPTHWISE
    localparam [0:0] XAW_5 = (`I8_AXI_DAT_WIDTH != ACC_TOP_DW);
`else
    localparam [0:0] XAW_5 = 1'b0;
`endif
    localparam [5:0] XBAR_AW_ONLY = XBAR_AW_ONLY_AUTO ? {XAW_5, XAW_4, XAW_3, XAW_2, XAW_1, XAW_0} : XBAR_AW_ONLY_MASK;
    axi_xbar_Nto1 #(.N_MST(6),.ID_WIDTH(M_AXI_ID_WIDTH),.DATA_WIDTH(ACC_TOP_DW),.AW_ONLY_GRANT(XBAR_AW_ONLY)) u_data_xbar
    (
        .clk(clk_i),.rst_n(rst_n),
        .S_AWID(b_awid),.S_AWADDR(b_awaddr),.S_AWLEN(b_awlen),.S_AWSIZE(b_awsize),.S_AWBURST(b_awburst),.S_AWLOCK(b_awlock),.S_AWCACHE(b_awcache),.S_AWPROT(b_awprot),.S_AWQOS(b_awqos),.S_AWVALID(b_awvalid),.S_AWREADY(b_awready),
        .S_WDATA(b_wdata),.S_WSTRB(b_wstrb),.S_WLAST(b_wlast),.S_WVALID(b_wvalid),.S_WREADY(b_wready),
        .S_BID(b_bid),.S_BRESP(b_bresp),.S_BVALID(b_bvalid),.S_BREADY(b_bready),
        .S_ARID(b_arid),.S_ARADDR(b_araddr),.S_ARLEN(b_arlen),.S_ARSIZE(b_arsize),.S_ARBURST(b_arburst),.S_ARLOCK(b_arlock),.S_ARCACHE(b_arcache),.S_ARPROT(b_arprot),.S_ARQOS(b_arqos),.S_ARVALID(b_arvalid),.S_ARREADY(b_arready),
        .S_RID(b_rid),.S_RDATA(b_rdata),.S_RRESP(b_rresp),.S_RLAST(b_rlast),.S_RVALID(b_rvalid),.S_RREADY(b_rready),
        .M_AWID(accw_awid),.M_AWADDR(accw_awaddr),.M_AWLEN(accw_awlen),.M_AWSIZE(accw_awsize),.M_AWBURST(accw_awburst),.M_AWLOCK(accw_awlock),.M_AWCACHE(accw_awcache),.M_AWPROT(accw_awprot),.M_AWQOS(accw_awqos),.M_AWVALID(accw_awvalid),.M_AWREADY(accw_awready),
        .M_WDATA(accw_wdata),.M_WSTRB(accw_wstrb),.M_WLAST(accw_wlast),.M_WVALID(accw_wvalid),.M_WREADY(accw_wready),
        .M_BID(accw_bid),.M_BRESP(accw_bresp),.M_BVALID(accw_bvalid),.M_BREADY(accw_bready),
        .M_ARID(accw_arid),.M_ARADDR(accw_araddr),.M_ARLEN(accw_arlen),.M_ARSIZE(accw_arsize),.M_ARBURST(accw_arburst),.M_ARLOCK(accw_arlock),.M_ARCACHE(accw_arcache),.M_ARPROT(accw_arprot),.M_ARQOS(accw_arqos),.M_ARVALID(accw_arvalid),.M_ARREADY(accw_arready),
        .M_RID(accw_rid),.M_RDATA(accw_rdata),.M_RRESP(accw_rresp),.M_RLAST(accw_rlast),.M_RVALID(accw_rvalid),.M_RREADY(accw_rready)
    );

//=================================================================
// 4) 宽(ACC_DW)→ 窄(128)宽度转换 u_rsz_out。
//=================================================================
wire [M_AXI_ID_WIDTH-1:0] accw_awid;   wire [31:0] accw_awaddr; wire [7:0] accw_awlen;
wire [2:0] accw_awsize; wire [1:0] accw_awburst; wire accw_awlock;
wire [3:0] accw_awcache; wire [2:0] accw_awprot; wire [3:0] accw_awqos;
wire accw_awvalid; wire accw_awready;
wire [ACC_DW-1:0] accw_wdata; wire [ACC_DW/8-1:0] accw_wstrb;
wire accw_wlast; wire accw_wvalid; wire accw_wready;
wire [M_AXI_ID_WIDTH-1:0] accw_bid; wire [1:0] accw_bresp; wire accw_bvalid; wire accw_bready;
wire [M_AXI_ID_WIDTH-1:0] accw_arid; wire [31:0] accw_araddr; wire [7:0] accw_arlen;
wire [2:0] accw_arsize; wire [1:0] accw_arburst; wire accw_arlock;
wire [3:0] accw_arcache; wire [2:0] accw_arprot; wire [3:0] accw_arqos;
wire accw_arvalid; wire accw_arready;
wire [M_AXI_ID_WIDTH-1:0] accw_rid; wire [ACC_DW-1:0] accw_rdata;
wire [1:0] accw_rresp; wire accw_rlast; wire accw_rvalid; wire accw_rready;

assign w128_awlock=accw_awlock; assign w128_awcache=accw_awcache;
assign w128_awprot=accw_awprot; assign w128_awqos=accw_awqos;
assign w128_arlock=accw_arlock; assign w128_arcache=accw_arcache;
assign w128_arprot=accw_arprot; assign w128_arqos=accw_arqos;
axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(ACC_DW), .M_DW(M_AXI_DATA_WIDTH)) u_rsz_out
(
     .clk_i(clk_i), .rst_i(rst_i)
    ,.s_awid_i(accw_awid), .s_awaddr_i(accw_awaddr), .s_awlen_i(accw_awlen)
    ,.s_awsize_i(accw_awsize), .s_awburst_i(accw_awburst), .s_awvalid_i(accw_awvalid), .s_awready_o(accw_awready)
    ,.s_wdata_i(accw_wdata), .s_wstrb_i(accw_wstrb), .s_wlast_i(accw_wlast), .s_wvalid_i(accw_wvalid), .s_wready_o(accw_wready)
    ,.s_bid_o(accw_bid), .s_bresp_o(accw_bresp), .s_bvalid_o(accw_bvalid), .s_bready_i(accw_bready)
    ,.s_arid_i(accw_arid), .s_araddr_i(accw_araddr), .s_arlen_i(accw_arlen)
    ,.s_arsize_i(accw_arsize), .s_arburst_i(accw_arburst), .s_arvalid_i(accw_arvalid), .s_arready_o(accw_arready)
    ,.s_rid_o(accw_rid), .s_rdata_o(accw_rdata), .s_rresp_o(accw_rresp), .s_rlast_o(accw_rlast), .s_rvalid_o(accw_rvalid), .s_rready_i(accw_rready)
    ,.m_awid_o(w128_awid), .m_awaddr_o(w128_awaddr), .m_awlen_o(w128_awlen), .m_awsize_o(w128_awsize), .m_awburst_o(w128_awburst), .m_awvalid_o(w128_awvalid), .m_awready_i(w128_awready)
    ,.m_wdata_o(w128_wdata), .m_wstrb_o(w128_wstrb), .m_wlast_o(w128_wlast), .m_wvalid_o(w128_wvalid), .m_wready_i(w128_wready)
    ,.m_bid_i(w128_bid), .m_bresp_i(w128_bresp), .m_bvalid_i(w128_bvalid), .m_bready_o(w128_bready)
    ,.m_arid_o(w128_arid), .m_araddr_o(w128_araddr), .m_arlen_o(w128_arlen), .m_arsize_o(w128_arsize), .m_arburst_o(w128_arburst), .m_arvalid_o(w128_arvalid), .m_arready_i(w128_arready)
    ,.m_rid_i(w128_rid), .m_rdata_i(w128_rdata), .m_rresp_i(w128_rresp), .m_rlast_i(w128_rlast), .m_rvalid_i(w128_rvalid), .m_rready_o(w128_rready)
)
;

//=================================================================
// 5) 128 -> DMA_DW 宽度转换 u_dma_wide。
//=================================================================
wire [M_AXI_ID_WIDTH-1:0]    w128_awid;   wire [31:0] w128_awaddr; wire [7:0] w128_awlen;
wire [2:0] w128_awsize; wire [1:0] w128_awburst; wire w128_awlock;
wire [3:0] w128_awcache; wire [2:0] w128_awprot; wire [3:0] w128_awqos;
wire w128_awvalid; wire w128_awready;
wire [M_AXI_DATA_WIDTH-1:0]  w128_wdata;  wire [M_AXI_DATA_WIDTH/8-1:0] w128_wstrb;
wire w128_wlast; wire w128_wvalid; wire w128_wready;
wire [M_AXI_ID_WIDTH-1:0]    w128_bid;    wire [1:0] w128_bresp; wire w128_bvalid; wire w128_bready;
wire [M_AXI_ID_WIDTH-1:0]    w128_arid;   wire [31:0] w128_araddr; wire [7:0] w128_arlen;
wire [2:0] w128_arsize; wire [1:0] w128_arburst; wire w128_arlock;
wire [3:0] w128_arcache; wire [2:0] w128_arprot; wire [3:0] w128_arqos;
wire w128_arvalid; wire w128_arready;
wire [M_AXI_ID_WIDTH-1:0]    w128_rid;    wire [M_AXI_DATA_WIDTH-1:0] w128_rdata;
wire [1:0] w128_rresp; wire w128_rlast; wire w128_rvalid; wire w128_rready;

wire [2:0] dma_awsize_nc, dma_arsize_nc;
axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(M_AXI_DATA_WIDTH), .M_DW(DMA_DW), .DBG_PROBE(1), .UP_RD_PIPE(1)) u_dma_wide
(
     .clk_i(clk_i) ,.rst_i(rst_i)
    ,.s_awid_i(w128_awid)     ,.s_awaddr_i(w128_awaddr) ,.s_awlen_i(w128_awlen)
    ,.s_awsize_i(w128_awsize) ,.s_awburst_i(w128_awburst) ,.s_awvalid_i(w128_awvalid)
    ,.s_awready_o(w128_awready)
    ,.s_wdata_i(w128_wdata)   ,.s_wstrb_i(w128_wstrb) ,.s_wlast_i(w128_wlast)
    ,.s_wvalid_i(w128_wvalid) ,.s_wready_o(w128_wready)
    ,.s_bid_o(w128_bid)       ,.s_bresp_o(w128_bresp) ,.s_bvalid_o(w128_bvalid) ,.s_bready_i(w128_bready)
    ,.s_arid_i(w128_arid)     ,.s_araddr_i(w128_araddr) ,.s_arlen_i(w128_arlen)
    ,.s_arsize_i(w128_arsize) ,.s_arburst_i(w128_arburst) ,.s_arvalid_i(w128_arvalid)
    ,.s_arready_o(w128_arready)
    ,.s_rid_o(w128_rid)       ,.s_rdata_o(w128_rdata) ,.s_rresp_o(w128_rresp)
    ,.s_rlast_o(w128_rlast)   ,.s_rvalid_o(w128_rvalid) ,.s_rready_i(w128_rready)
    ,.m_awid_o(dma_awid_o)     ,.m_awaddr_o(dma_awaddr_o) ,.m_awlen_o(dma_awlen_o)
    ,.m_awsize_o(dma_awsize_nc) ,.m_awburst_o(dma_awburst_o) ,.m_awvalid_o(dma_awvalid_o) ,.m_awready_i(dma_awready_i)
    ,.m_wdata_o(dma_wdata_o)   ,.m_wstrb_o(dma_wstrb_o) ,.m_wlast_o(dma_wlast_o)
    ,.m_wvalid_o(dma_wvalid_o) ,.m_wready_i(dma_wready_i)
    ,.m_bid_i(dma_bid_i)       ,.m_bresp_i(dma_bresp_i) ,.m_bvalid_i(dma_bvalid_i) ,.m_bready_o(dma_bready_o)
    ,.m_arid_o(dma_arid_o)     ,.m_araddr_o(dma_araddr_o) ,.m_arlen_o(dma_arlen_o)
    ,.m_arsize_o(dma_arsize_nc) ,.m_arburst_o(dma_arburst_o) ,.m_arvalid_o(dma_arvalid_o) ,.m_arready_i(dma_arready_i)
    ,.m_rid_i(dma_rid_i)       ,.m_rdata_i(dma_rdata_i) ,.m_rresp_i(dma_rresp_i)
    ,.m_rlast_i(dma_rlast_i)   ,.m_rvalid_i(dma_rvalid_i) ,.m_rready_o(dma_rready_o)
)
;

//=================================================================
// 6) 算子 done 中断逻辑。
//=================================================================
reg  [ACC_NWIN-1:0] acc_op_done_d;
wire [ACC_NWIN-1:0] done_rise = acc_op_done & ~acc_op_done_d;
reg  [ACC_NWIN-1:0] irq_pend_q;
reg  [ACC_NWIN-1:0] irq_en_q;
wire irq_en_wr  = l_accept_wr & (csr_awaddr_i[11:0]==IRQ_EN_OFF);
wire irq_clr_wr = l_accept_wr & (csr_awaddr_i[11:0]==IRQ_CLR_OFF);

always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) begin
        acc_op_done_d <= {ACC_NWIN{1'b0}};
        irq_pend_q    <= {ACC_NWIN{1'b0}};
        irq_en_q      <= {ACC_NWIN{1'b0}};
    end else begin
        acc_op_done_d <= acc_op_done;
        irq_pend_q <= (irq_pend_q & ~(irq_clr_wr ? csr_wdata_i[ACC_NWIN-1:0] : {ACC_NWIN{1'b0}})) | done_rise;
        if (irq_en_wr) irq_en_q <= csr_wdata_i[ACC_NWIN-1:0];
    end
end

assign intr_o = |(irq_pend_q & irq_en_q);

endmodule
