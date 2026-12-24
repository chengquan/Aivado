//-----------------------------------------------------------------
// aivado_acc_flat.v  —— 【平铺版加速器顶层】
//-----------------------------------------------------------------
// 单层结构:crossbar / 5 算子壳 / per-op resizer / 数据 xbar 全部平铺在本模块内,
//   与 CSR-intercept FSM、acc_sram256_mmio_ctrl_8mem、IRQ 边沿检测、
//   u_rsz_out(ACC_DW→128)、u_dma_wide(128→DMA_DW)同级。
// 这样 GUI 画布(每个框=一个平级模块)与 RTL 例化层次一一对应。
//
//   * CSR face  (PERIPH6 @ 0x96000000) -> 控制 crossbar -> 各算子 S_AXI
//   * MMIO face (PERIPH7 @ 0x97000000) -> mmio ctrl -> 8 个片上 mem 口
//   * DMA master (DMA_DW 宽) -> 片外 DRAM
//
// 控制地址窗口(CSR 地址 [21:18] 选窗口,每窗 0x40000;窗口内布局见 docs/csr/<op>_csr.md):
//   0 conv(FP)    1 conv(INT8)   2 elem(elem_group)       3 gemm(matrix_group)
//   4 pool(ACC_TOP_5OP)或 mx(ACC_MX_OP)                    5 空(dw 只在 _pc / _fuse 顶层里有)
//   6 softmax     7 ln           8 chpool(这三个都在 matrix_group 里)      9 filter(elem_group)
//   没有算子的窗口(含 DISABLE_* 裁掉的)接 common_axi_lite_stub:写丢弃,读回 0(ID 寄存器读 0 = 没有算子)。
// 数据口(u_data_xbar 的主口号)与窗口号无关:0 conv(FP)/ 1 conv(INT8)/ 2 elem_group / 3 matrix_group / 4 pool 或 mx。
//-----------------------------------------------------------------
`include "TOP_defines.vh"
`include "CONV_defines.vh"
`include "POOL_defines.vh"
// 下面两段按 MATRIX_TOUT_T* / EL_TOUT_T* 定位宽;只给全局 TOUT_T* 时这两组标志由 acc_tier_flags.vh 推出来。
//   必须在这里 include:否则标志要等 MATRIX_defines / ELEM_defines 被别的文件读过才有,本文件排在前面编译时
//   就会按 *8 接(台账第 2 节)。这个头只有标志、没有取值宏,不会改本文件看到的 `Tout。
`include "acc_tier_flags.vh"
`include "acc_rd512.vh"     // ACC_RD512 = ACC_MX_RD512 或 ACC_GEMM_WT_RD512:平台的 512 位读口 dmax_*
// matrix 私有对外位宽 MATRIX_AXI_DAT_WIDTH:顶层 include TOP_defines(全局 Tout=8)但 matrix 算子
//   内部按 MATRIX_TOUT_T16→256 跑;若接线用全局 `AXI_DAT_WIDTH=128 → 写命令包 295bit 截到 167bit →
//   LN 挂死(Tout8 时两者相等看不出,Tout16 起不等)。独立按 matrix 档算,不 include MATRIX_defines(避冲突)。
`ifdef MATRIX_TOUT_T4
    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*4*`Tb)
`elsif MATRIX_TOUT_T16
    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*16*`Tb)
`elsif MATRIX_TOUT_T32
    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*32*`Tb)
`else
    `define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*8*`Tb)
`endif
// elem 私有对外位宽 EL_AXI_DAT_WIDTH(与 MATRIX_AXI_DAT_WIDTH 完全对称):
//   混合档 bit(如 pt8_mx16)默认 conv/elem 仍 Tout8=128;若要 elem 也跑 Tout16(256),
//   build.sh 传 +define+EL_TOUT_T16(独立于 conv,不污染全局 `Tout)。
//   顶层接 elem 数据线/resizer 用本宏(不用全局 `AXI_DAT_WIDTH),否则 elem 内部 256 而接线 128
//   → 写命令/数据包被截 → 挂死(照 matrix 前科,Tout8 巧合成立/Tout16 暴露)。
`ifdef EL_TOUT_T4
    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*4*`Tb)
`elsif EL_TOUT_T16
    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*16*`Tb)
`elsif EL_TOUT_T32
    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*32*`Tb)
`else
    `define EL_AXI_DAT_WIDTH (`MAX_DAT_DW*8*`Tb)
`endif
module aivado_acc_flat
#(
     parameter integer M_AXI_ID_WIDTH = 4  // 各算子 M_AXI 与 dma_* 的 ID 位宽
    ,parameter integer M_AXI_DATA_WIDTH = 128  // u_rsz_out 输出 / u_dma_wide 输入的位宽;soc.v 覆盖
    ,parameter integer DMA_DW           = 32  // dma_* 数据位宽;soc.v 传 DRAM_DW
    // 数据 xbar 的写授权方式(见 axi_xbar_Nto1 的 AW_ONLY_GRANT)。AUTO=1:算子位宽 != 总线位宽
    //   (走升宽 / 降宽 resizer)的主口自动置 1;AUTO=0:直接用 MASK(bit i = 主口 i)。
    ,parameter integer XBAR_AW_ONLY_AUTO = 1  // 默认 1 = 按位宽自动算
    ,parameter [4:0]   XBAR_AW_ONLY_MASK = 5'b0  // AUTO=0 时才用,只取低 ACC_NOP 位
)
(
     input clk_i  // 时钟
    ,input          rst_i  // 高有效;取反成 rst_n 给算子和两个 xbar

    // ---- CSR face: AXI4-Lite slave (control registers) ----
    ,input          csr_awvalid_i                  // 写地址通道:有效
    ,input  [31:0]  csr_awaddr_i  // 低 12 位 = 0x400/0x404/0x40C 本地收;其余经 u_ctrl_xbar 从 [18] 起选窗口
    ,input          csr_wvalid_i                   // 写数据通道:有效
    ,input  [31:0]  csr_wdata_i  // 本地写:0x400 取 [0],0x404 / 0x40C 取 [9:0](bit w = 窗口 w)
    ,input  [ 3:0]  csr_wstrb_i  // 只给算子,本地寄存器不看
    ,input          csr_bready_i                   // 写响应通道:就绪
    ,input          csr_arvalid_i                  // 读地址通道:有效
    ,input  [31:0]  csr_araddr_i  // 低 12 位 = 0x400..0x40C 本地读;其余经 u_ctrl_xbar 从 [18] 起选窗口
    ,input          csr_rready_i                   // 读数据通道:就绪
    ,output         csr_awready_o                  // 写地址通道:就绪
    ,output         csr_wready_o                   // 写数据通道:就绪
    ,output         csr_bvalid_o                   // 写响应通道:有效
    ,output [ 1:0]  csr_bresp_o  // 本地写恒 OKAY,否则透传算子的
    ,output         csr_arready_o                  // 读地址通道:就绪
    ,output         csr_rvalid_o                   // 读数据通道:有效
    ,output [31:0]  csr_rdata_o  // 本地读:0x404 IRQ_EN,0x408 IRQ_PEND,0x400 / 0x40C 都回 model_sw
    ,output [ 1:0]  csr_rresp_o  // 本地读恒 OKAY,否则透传算子的

    // ---- MMIO face: AXI4-Lite slave (on-chip buffer window) ----
    ,input          mem_awvalid_i                  // 写地址通道:有效
    ,input  [31:0]  mem_awaddr_i  // MMIO 寄存器偏移,只看 [11:0](表见 sysmemctrl.sv)
    ,input          mem_wvalid_i                   // 写数据通道:有效
    ,input  [31:0]  mem_wdata_i                    // 写数据通道:数据
    ,input  [ 3:0]  mem_wstrb_i  // MMIO 寄存器按字节写
    ,input          mem_bready_i                   // 写响应通道:就绪
    ,input          mem_arvalid_i                  // 读地址通道:有效
    ,input  [31:0]  mem_araddr_i  // MMIO 寄存器偏移,只看 [11:0]
    ,input          mem_rready_i                   // 读数据通道:就绪
    ,output         mem_awready_o                  // 写地址通道:就绪
    ,output         mem_wready_o                   // 写数据通道:就绪
    ,output         mem_bvalid_o                   // 写响应通道:有效
    ,output [ 1:0]  mem_bresp_o  // 恒 OKAY
    ,output         mem_arready_o                  // 读地址通道:就绪
    ,output         mem_rvalid_o                   // 读数据通道:有效
    ,output [31:0]  mem_rdata_o                    // 读数据通道:数据
    ,output [ 1:0]  mem_rresp_o  // 恒 OKAY

    // ---- AXI4 DMA master (位宽 = DMA_DW) ----
    ,output [M_AXI_ID_WIDTH-1:0]    dma_awid_o  // {来源算子号, 算子原 ID 低位},u_data_xbar 打的标签
    ,output [31:0]                  dma_awaddr_o   // 写地址通道:首拍地址
    ,output [7:0]                   dma_awlen_o  // 突发拍数-1,按 DMA_DW 计
    ,output [1:0]                   dma_awburst_o  // 写地址通道:突发类型
    ,output                         dma_awvalid_o  // 写地址通道:有效
    ,input                          dma_awready_i  // 写地址通道:就绪
    ,output [DMA_DW-1:0]            dma_wdata_o    // 写数据通道:数据
    ,output [DMA_DW/8-1:0]          dma_wstrb_o    // 写数据通道:字节选通
    ,output                         dma_wlast_o    // 写数据通道:突发的最后一拍
    ,output                         dma_wvalid_o   // 写数据通道:有效
    ,input                          dma_wready_i   // 写数据通道:就绪
    ,input  [M_AXI_ID_WIDTH-1:0]    dma_bid_i      // 写响应通道:事务 ID
    ,input  [1:0]                   dma_bresp_i    // 写响应通道:响应码
    ,input                          dma_bvalid_i   // 写响应通道:有效
    ,output                         dma_bready_o   // 写响应通道:就绪
    ,output [M_AXI_ID_WIDTH-1:0]    dma_arid_o  // {来源算子号, 算子原 ID 低位},u_data_xbar 打的标签
    ,output [31:0]                  dma_araddr_o   // 读地址通道:首拍地址
    ,output [7:0]                   dma_arlen_o  // 突发拍数-1,按 DMA_DW 计
    ,output [1:0]                   dma_arburst_o  // 读地址通道:突发类型
    ,output                         dma_arvalid_o  // 读地址通道:有效
    ,input                          dma_arready_i  // 读地址通道:就绪
    ,input  [M_AXI_ID_WIDTH-1:0]    dma_rid_i      // 读数据通道:事务 ID
    ,input  [DMA_DW-1:0]            dma_rdata_i    // 读数据通道:数据
    ,input  [1:0]                   dma_rresp_i    // 读数据通道:响应码
    ,input                          dma_rlast_i    // 读数据通道:突发的最后一拍
    ,input                          dma_rvalid_i   // 读数据通道:有效
    ,output                         dma_rready_o   // 读数据通道:就绪
`ifdef ACC_RD512
    // ---- 平台的 512 位只读主口(ACC_RD512,见 acc_rd512.vh;默认不编):不进 u_data_xbar,板级顶层经 axi_rd_2path 拆到两条 256 位链(HP2 / HP3)。
    //      用它的:MX 算子(窗口 4,ACC_MX_RD512,mx_shell 的 RD_DW = 512;写口照旧走 u_data_xbar 的 4 号口)、
    //      矩阵组 GEMM 的宽装载(ACC_GEMM_WT_RD512,F2W + FP16 权重一拍两行)。两家都编进来时 u_rd512_arb 分时 ----
    ,output [M_AXI_ID_WIDTH-1:0]    dmax_arid_o    // 读 DMA 的 ARID(恒 0)
    ,output [31:0]                  dmax_araddr_o  // 读地址通道:首拍地址(64 字节对齐)
    ,output [7:0]                   dmax_arlen_o   // 512 位拍数 - 1(两家的读 DMA 都保证不跨 4 KB)
    ,output                         dmax_arvalid_o // 读地址通道:有效
    ,input                          dmax_arready_i // 读地址通道:就绪
    ,input  [511:0]                 dmax_rdata_i   // 读数据通道:数据
    ,input  [1:0]                   dmax_rresp_i   // 读数据通道:响应码(两条链里较重的那个,axi_rd_2path 给)
    ,input                          dmax_rlast_i   // 读数据通道:突发末拍
    ,input                          dmax_rvalid_i  // 读数据通道:有效
    ,output                         dmax_rready_o  // 读数据通道:就绪
`endif
`ifdef ACC_WT_HP3
    // ---- 第二个只读主口(multi-hp 研究,默认不编):矩阵组读口 1(权重)单独出去,不进 u_data_xbar;板级顶层接 PS 的 HP3 ----
    ,output [M_AXI_ID_WIDTH-1:0]    dmaw_arid_o    // 恒 0
    ,output [31:0]                  dmaw_araddr_o  // 读地址通道:首拍地址
    ,output [7:0]                   dmaw_arlen_o   // 突发拍数-1,按 DMA_DW 计(要求矩阵组位宽 = DMA_DW)
    ,output                         dmaw_arvalid_o // 读地址通道:有效
    ,input                          dmaw_arready_i // 读地址通道:就绪
    ,input  [DMA_DW-1:0]            dmaw_rdata_i   // 读数据通道:数据
    ,input  [1:0]                   dmaw_rresp_i   // 读数据通道:响应码(进矩阵组的 STATUS.berr)
    ,input                          dmaw_rvalid_i  // 读数据通道:有效
    ,output                         dmaw_rready_o  // 读数据通道:就绪
`endif

    // ---- interrupt ----
    ,output         intr_o  // = |(IRQ_PEND & IRQ_EN),电平
);

wire rst_n = ~rst_i;
localparam integer ACC_DW = `AXI_DAT_WIDTH;

//=================================================================
// 1) CSR intercept FSM (model_sw @0x400 + IRQ CSR @0x404/0x408/0x40C)
//    命中本地寄存器的事务被拦下,其余透传给算子。
//=================================================================
localparam [31:0] MODEL_SW_OFF = 32'h400;
localparam [11:0] IRQ_EN_OFF   = 12'h404;
localparam [11:0] IRQ_PEND_OFF = 12'h408;
localparam [11:0] IRQ_CLR_OFF  = 12'h40C;

// 窗口 4 的两种用法,互斥:ACC_TOP_5OP = pool_shell;ACC_MX_OP = mx_shell(ops/mx,GEMM 的 MX 档,MX 矩阵 × 向量)。
//   两个都不定义时窗口 4 不例化(LLM / DeiT bit 的现状)。ACC_SLOT4_USED 只在本文件里用来合并这两个条件。
`ifdef ACC_TOP_5OP
`ifdef ACC_MX_OP
`ACC_TOP_5OP_and_ACC_MX_OP_are_mutually_exclusive   // 故意引用未定义的宏,让编译报错
`endif
`define ACC_SLOT4_USED
`endif
`ifdef ACC_MX_OP
`define ACC_SLOT4_USED
`endif
`ifdef ACC_SLOT4_USED
localparam integer ACC_NOP  = 5;
`else
localparam integer ACC_NOP  = 4;
`endif
`ifdef ACC_MX_OP
localparam integer SLOT4_DW = 256;  // mx_shell 只支持 256
`else
localparam integer SLOT4_DW = `POOL_AXI_DAT_WIDTH;
`endif
localparam integer ACC_NWIN = 10;  // 控制窗口数(窗口号 0..9,见文件头)
wire [ACC_NWIN-1:0] acc_op_done;   // bit w = 窗口 w 那个算子的 STATUS.done 电平;没有算子的窗口恒 0

reg model_sw_q;

wire aw_hit_msw = (csr_awaddr_i[11:0] == MODEL_SW_OFF[11:0]);
wire ar_hit_msw = (csr_araddr_i[11:0] == MODEL_SW_OFF[11:0]);
wire aw_hit_irq = (csr_awaddr_i[11:0] == IRQ_EN_OFF) || (csr_awaddr_i[11:0] == IRQ_CLR_OFF);
wire ar_hit_irq = (csr_araddr_i[11:0] == IRQ_EN_OFF) || (csr_araddr_i[11:0] == IRQ_PEND_OFF)
                  || (csr_araddr_i[11:0] == IRQ_CLR_OFF);
wire aw_hit_local = aw_hit_msw | aw_hit_irq;
wire ar_hit_local = ar_hit_msw | ar_hit_irq;

localparam [1:0] L_IDLE = 2'd0, L_WR = 2'd1, L_RD = 2'd2;
reg [1:0] l_state_q;

wire l_accept_rd = (l_state_q == L_IDLE) &&  csr_arvalid_i && ar_hit_local;
wire l_accept_wr = (l_state_q == L_IDLE) && ~csr_arvalid_i && csr_awvalid_i && csr_wvalid_i && aw_hit_local;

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

wire wr_is_local = l_accept_wr || (l_state_q == L_WR);
wire rd_is_local = l_accept_rd || (l_state_q == L_RD);

wire        acc_awvalid = csr_awvalid_i & ~(csr_awvalid_i & aw_hit_local);
wire        acc_wvalid = csr_wvalid_i  & ~(csr_awvalid_i & aw_hit_local);
wire        acc_arvalid = csr_arvalid_i & ~ar_hit_local;
wire        acc_awready, acc_wready, acc_bvalid, acc_arready, acc_rvalid;
wire [31:0] acc_rdata;
wire [1:0]  acc_bresp, acc_rresp;

assign csr_awready_o = wr_is_local ? l_accept_wr             : acc_awready;
assign csr_wready_o = wr_is_local ? l_accept_wr               : acc_wready;
assign csr_bvalid_o = wr_is_local ? (l_state_q == L_WR)       : acc_bvalid;
assign csr_bresp_o = wr_is_local ? 2'b00                   : acc_bresp;
assign csr_arready_o = rd_is_local ? l_accept_rd             : acc_arready;
assign csr_rvalid_o = rd_is_local ? (l_state_q == L_RD)       : acc_rvalid;
wire [31:0] local_rdata =
      (csr_araddr_i[11:0] == IRQ_PEND_OFF) ? {{(32-ACC_NWIN){1'b0}}, irq_pend_q} :
      (csr_araddr_i[11:0] == IRQ_EN_OFF)   ? {{(32-ACC_NWIN){1'b0}}, irq_en_q}   :
                                             {31'b0, model_sw_q};
assign csr_rdata_o = rd_is_local ? local_rdata             : acc_rdata;
assign csr_rresp_o = rd_is_local ? 2'b00                   : acc_rresp;

//=================================================================
// 2) MMIO ctrl —— 8 个片上 mem 口共享给算子。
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
     .clk_i (clk_i)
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
// 3) 加速器主体 —— crossbar + 算子 + per-op resizer + 数据 xbar,全部平铺在此。
//    ACC_NOP=5 时窗口 4 例化 Pool(ACC_TOP_5OP)或 MX(ACC_MX_OP);=4(默认) 不例化(用 `ifdef 选,不是 generate)。
//    S_AXI ← 上方 CSR intercept 的 acc_* 信号;M_AXI → accw_* 宽口(下方 u_rsz_out 收窄)。
//=================================================================
localparam integer ACC_TOP_DW = ACC_DW;  // 加速器主体对外统一总线宽 = ACC_DW

// ---- 控制 crossbar:一个窗口一个从口(flatten,窗口 w 占第 w 片)----
wire [ACC_NWIN-1:0]    c_awvalid, c_awready, c_wvalid, c_wready, c_bvalid, c_bready;
wire [ACC_NWIN-1:0]    c_arvalid, c_arready, c_rvalid, c_rready;
wire [ACC_NWIN*32-1:0] c_awaddr, c_wdata, c_araddr, c_rdata;
wire [ACC_NWIN*4-1:0]  c_wstrb;
wire [ACC_NWIN*2-1:0]  c_bresp, c_rresp;

common_axi_lite_xbar_1ton #(.N_SLV(ACC_NWIN), .SEL_LO(18)) u_ctrl_xbar
(
    .clk(clk_i), .rst_n(rst_n),
    .S_AWVALID(acc_awvalid), .S_AWREADY(acc_awready), .S_AWADDR(csr_awaddr_i),
    .S_WDATA(csr_wdata_i), .S_WVALID(acc_wvalid), .S_WREADY(acc_wready), .S_WSTRB(csr_wstrb_i),
    .S_BRESP(acc_bresp), .S_BVALID(acc_bvalid), .S_BREADY(csr_bready_i),
    .S_ARVALID(acc_arvalid), .S_ARREADY(acc_arready), .S_ARADDR(csr_araddr_i),
    .S_RDATA(acc_rdata), .S_RRESP(acc_rresp), .S_RVALID(acc_rvalid), .S_RREADY(csr_rready_i),
    .M_AWVALID(c_awvalid), .M_AWREADY(c_awready), .M_AWADDR(c_awaddr),
    .M_WDATA(c_wdata), .M_WVALID(c_wvalid), .M_WREADY(c_wready), .M_WSTRB(c_wstrb),
    .M_BRESP(c_bresp), .M_BVALID(c_bvalid), .M_BREADY(c_bready),
    .M_ARVALID(c_arvalid), .M_ARREADY(c_arready), .M_ARADDR(c_araddr),
    .M_RDATA(c_rdata), .M_RRESP(c_rresp), .M_RVALID(c_rvalid), .M_RREADY(c_rready)
);

// ---- 各算子 M_AXI 北向(控制/地址类 flatten;数据 W/R per-op 宽单独声明)----
wire [5*M_AXI_ID_WIDTH-1:0] d_awid, d_bid, d_arid, d_rid;
wire [5*32-1:0]             d_awaddr, d_araddr;
wire [5*8-1:0]              d_awlen, d_arlen;
wire [5*3-1:0]              d_awsize, d_awprot, d_arsize, d_arprot;
wire [5*2-1:0]              d_awburst, d_bresp, d_arburst, d_rresp;
wire [5*4-1:0]              d_awcache, d_awqos, d_arcache, d_arqos;
wire [5-1:0]                d_awlock, d_awvalid, d_awready, d_arlock, d_arvalid, d_arready;
wire [5-1:0]                d_wlast, d_wvalid, d_wready, d_bvalid, d_bready, d_rlast, d_rvalid, d_rready;
wire [`AXI_DAT_WIDTH-1:0]     d0_wdata, d0_rdata;   wire [(`AXI_DAT_WIDTH)/8-1:0]    d0_wstrb;   // Conv
wire [`I8_AXI_DAT_WIDTH-1:0]  d1_wdata, d1_rdata;   wire [(`I8_AXI_DAT_WIDTH)/8-1:0] d1_wstrb;   // ConvInt8
wire [`EL_AXI_DAT_WIDTH-1:0]     d2_wdata, d2_rdata;   wire [(`EL_AXI_DAT_WIDTH)/8-1:0]    d2_wstrb;   // Elem(私有,EL_TOUT_T16→256)
wire [`MATRIX_AXI_DAT_WIDTH-1:0]     d3_wdata, d3_rdata;   wire [(`MATRIX_AXI_DAT_WIDTH)/8-1:0]    d3_wstrb;   // Matrix(私有256)
wire [SLOT4_DW-1:0]  d4_wdata, d4_rdata;   wire [SLOT4_DW/8-1:0] d4_wstrb;   // 窗口 4:Pool 或 MX

// ---- per-op resizer 输出(统一 ACC_TOP_DW),flatten 接数据 xbar slave 侧 ----
wire [5*M_AXI_ID_WIDTH-1:0] b_awid, b_bid, b_arid, b_rid;
wire [5*32-1:0]             b_awaddr, b_araddr;
wire [5*8-1:0]              b_awlen, b_arlen;
wire [5*3-1:0]              b_awsize, b_arsize;
wire [5*2-1:0]              b_awburst, b_bresp, b_arburst, b_rresp;
wire [5*3-1:0]              b_awprot, b_arprot;
wire [5*4-1:0]              b_awcache, b_awqos, b_arcache, b_arqos;
wire [5-1:0]                b_awlock, b_arlock;
wire [5-1:0]                b_awvalid, b_awready, b_arvalid, b_arready;
wire [5*ACC_TOP_DW-1:0]     b_wdata, b_rdata;
wire [5*(ACC_TOP_DW/8)-1:0] b_wstrb;
wire [5-1:0]                b_wlast, b_wvalid, b_wready, b_bvalid, b_bready, b_rlast, b_rvalid, b_rready;

// ===== 算子 0:conv_shell 的 FP16×INT4 档 (窗口 0) =====
`ifndef DISABLE_CONV
conv_shell #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(`AXI_DAT_WIDTH), .PREC("FP16_INT4")) u_conv
(
    .clk(clk_i), .rst_n(rst_n), .model_sw(model_sw_q),
    .S_AXI_AWVALID(c_awvalid[0]), .S_AXI_AWREADY(c_awready[0]), .S_AXI_AWADDR(c_awaddr[0*32 +: 32]), .S_AXI_WDATA(c_wdata[0*32 +: 32]), .S_AXI_WVALID(c_wvalid[0]), .S_AXI_WREADY(c_wready[0]), .S_AXI_WSTRB(c_wstrb[0*4 +: 4]), .S_AXI_BRESP(c_bresp[0*2 +: 2]), .S_AXI_BVALID(c_bvalid[0]), .S_AXI_BREADY(c_bready[0]), .S_AXI_ARVALID(c_arvalid[0]), .S_AXI_ARREADY(c_arready[0]), .S_AXI_ARADDR(c_araddr[0*32 +: 32]), .S_AXI_RDATA(c_rdata[0*32 +: 32]), .S_AXI_RRESP(c_rresp[0*2 +: 2]), .S_AXI_RVALID(c_rvalid[0]), .S_AXI_RREADY(c_rready[0]),
    .mem0_wen(acc_mem0_wen), .mem0_waddr(acc_mem0_waddr), .mem0_wdata(acc_mem0_wdata), .mem0_ren(acc_mem0_ren), .mem0_raddr(acc_mem0_raddr), .mem0_rdata(acc_mem0_rdata),
    .mem1_wen(acc_mem1_wen), .mem1_waddr(acc_mem1_waddr), .mem1_wdata(acc_mem1_wdata), .mem1_ren(acc_mem1_ren), .mem1_raddr(acc_mem1_raddr), .mem1_rdata(acc_mem1_rdata),
    .M_AXI_AWID(d_awid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_AWADDR(d_awaddr[0*32 +: 32]), .M_AXI_AWLEN(d_awlen[0*8 +: 8]), .M_AXI_AWSIZE(d_awsize[0*3 +: 3]), .M_AXI_AWBURST(d_awburst[0*2 +: 2]), .M_AXI_AWLOCK(d_awlock[0]), .M_AXI_AWCACHE(d_awcache[0*4 +: 4]), .M_AXI_AWPROT(d_awprot[0*3 +: 3]), .M_AXI_AWQOS(d_awqos[0*4 +: 4]), .M_AXI_AWVALID(d_awvalid[0]), .M_AXI_AWREADY(d_awready[0]),
    .M_AXI_WDATA(d0_wdata), .M_AXI_WSTRB(d0_wstrb), .M_AXI_WLAST(d_wlast[0]), .M_AXI_WVALID(d_wvalid[0]), .M_AXI_WREADY(d_wready[0]), .M_AXI_BID(d_bid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_BRESP(d_bresp[0*2 +: 2]), .M_AXI_BVALID(d_bvalid[0]), .M_AXI_BREADY(d_bready[0]),
    .M_AXI_ARID(d_arid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_ARADDR(d_araddr[0*32 +: 32]), .M_AXI_ARLEN(d_arlen[0*8 +: 8]), .M_AXI_ARSIZE(d_arsize[0*3 +: 3]), .M_AXI_ARBURST(d_arburst[0*2 +: 2]), .M_AXI_ARLOCK(d_arlock[0]), .M_AXI_ARCACHE(d_arcache[0*4 +: 4]), .M_AXI_ARPROT(d_arprot[0*3 +: 3]), .M_AXI_ARQOS(d_arqos[0*4 +: 4]), .M_AXI_ARVALID(d_arvalid[0]), .M_AXI_ARREADY(d_arready[0]),
    .M_AXI_RID(d_rid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_RDATA(d0_rdata), .M_AXI_RRESP(d_rresp[0*2 +: 2]), .M_AXI_RLAST(d_rlast[0]), .M_AXI_RVALID(d_rvalid[0]), .M_AXI_RREADY(d_rready[0]),
    .done_o (acc_op_done[0])
);
`else
// ================================================================
// 【编译期裁剪 FP16 conv】(+define+DISABLE_CONV)
//   TinyStories LLM 只用 matrix+elem;FP16 CONV 脉动阵列是面积/拥塞大户
//   (内部路径余量仅约 0.03ns)。裁掉给 P&R 腾地,让系统域 clk_pll_i 的 WNS≥0
//   (不裁时 -2.2ns×223 端点,表现为 CPU 写回出错、引擎偶发错误)。
//   模式照 DISABLE_CONVINT8:①窗口 0 接 common_axi_lite_stub(AXI-Lite 握手不挂死);
//   ②done[0]=0;③mem0/1 加速器侧口 tie-off;④u_rsz_0 一并裁+b_*[0] tie-off(见下)。
// ================================================================
// 窗口 0:conv 的 FP 档被裁掉
common_axi_lite_stub u_win0_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[0]), .S_AXI_AWREADY(c_awready[0]), .S_AXI_AWADDR(c_awaddr[0*32 +: 32]), .S_AXI_WDATA(c_wdata[0*32 +: 32]), .S_AXI_WVALID(c_wvalid[0]), .S_AXI_WREADY(c_wready[0]), .S_AXI_WSTRB(c_wstrb[0*4 +: 4]), .S_AXI_BRESP(c_bresp[0*2 +: 2]), .S_AXI_BVALID(c_bvalid[0]), .S_AXI_BREADY(c_bready[0]), .S_AXI_ARVALID(c_arvalid[0]), .S_AXI_ARREADY(c_arready[0]), .S_AXI_ARADDR(c_araddr[0*32 +: 32]), .S_AXI_RDATA(c_rdata[0*32 +: 32]), .S_AXI_RRESP(c_rresp[0*2 +: 2]), .S_AXI_RVALID(c_rvalid[0]), .S_AXI_RREADY(c_rready[0])
);
assign acc_op_done[0] = 1'b0;
assign acc_mem0_wen = 1'b0; assign acc_mem0_waddr = 12'b0; assign acc_mem0_wdata = 256'b0;
assign acc_mem0_ren = 1'b0; assign acc_mem0_raddr = 12'b0;
assign acc_mem1_wen = 1'b0; assign acc_mem1_waddr = 13'b0; assign acc_mem1_wdata = 128'b0;
assign acc_mem1_ren = 1'b0; assign acc_mem1_raddr = 13'b0;
`endif // DISABLE_CONV

// ===== 算子 1:conv_shell 的 INT8 档 (窗口 1) =====
// 逐通道重量化(pc_mode = mode.act 的一位,0 = 整层一个 shift)。
//   FP 档和 INT8 档是同一个壳 conv_shell,只靠 PREC 区分。
`ifndef DISABLE_CONVINT8
conv_shell #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(`I8_AXI_DAT_WIDTH), .PREC("INT8")) u_convint8
(
    .clk(clk_i), .rst_n(rst_n), .model_sw(model_sw_q),
    .S_AXI_AWVALID(c_awvalid[1]), .S_AXI_AWREADY(c_awready[1]), .S_AXI_AWADDR(c_awaddr[1*32 +: 32]), .S_AXI_WDATA(c_wdata[1*32 +: 32]), .S_AXI_WVALID(c_wvalid[1]), .S_AXI_WREADY(c_wready[1]), .S_AXI_WSTRB(c_wstrb[1*4 +: 4]), .S_AXI_BRESP(c_bresp[1*2 +: 2]), .S_AXI_BVALID(c_bvalid[1]), .S_AXI_BREADY(c_bready[1]), .S_AXI_ARVALID(c_arvalid[1]), .S_AXI_ARREADY(c_arready[1]), .S_AXI_ARADDR(c_araddr[1*32 +: 32]), .S_AXI_RDATA(c_rdata[1*32 +: 32]), .S_AXI_RRESP(c_rresp[1*2 +: 2]), .S_AXI_RVALID(c_rvalid[1]), .S_AXI_RREADY(c_rready[1]),
    .mem0_wen(acc_mem6_wen), .mem0_waddr(acc_mem6_waddr), .mem0_wdata(acc_mem6_wdata), .mem0_ren(acc_mem6_ren), .mem0_raddr(acc_mem6_raddr), .mem0_rdata(acc_mem6_rdata),
    .mem1_wen(acc_mem7_wen), .mem1_waddr(acc_mem7_waddr), .mem1_wdata(acc_mem7_wdata), .mem1_ren(acc_mem7_ren), .mem1_raddr(acc_mem7_raddr), .mem1_rdata(acc_mem7_rdata),
    .M_AXI_AWID(d_awid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_AWADDR(d_awaddr[1*32 +: 32]), .M_AXI_AWLEN(d_awlen[1*8 +: 8]), .M_AXI_AWSIZE(d_awsize[1*3 +: 3]), .M_AXI_AWBURST(d_awburst[1*2 +: 2]), .M_AXI_AWLOCK(d_awlock[1]), .M_AXI_AWCACHE(d_awcache[1*4 +: 4]), .M_AXI_AWPROT(d_awprot[1*3 +: 3]), .M_AXI_AWQOS(d_awqos[1*4 +: 4]), .M_AXI_AWVALID(d_awvalid[1]), .M_AXI_AWREADY(d_awready[1]),
    .M_AXI_WDATA(d1_wdata), .M_AXI_WSTRB(d1_wstrb), .M_AXI_WLAST(d_wlast[1]), .M_AXI_WVALID(d_wvalid[1]), .M_AXI_WREADY(d_wready[1]), .M_AXI_BID(d_bid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_BRESP(d_bresp[1*2 +: 2]), .M_AXI_BVALID(d_bvalid[1]), .M_AXI_BREADY(d_bready[1]),
    .M_AXI_ARID(d_arid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_ARADDR(d_araddr[1*32 +: 32]), .M_AXI_ARLEN(d_arlen[1*8 +: 8]), .M_AXI_ARSIZE(d_arsize[1*3 +: 3]), .M_AXI_ARBURST(d_arburst[1*2 +: 2]), .M_AXI_ARLOCK(d_arlock[1]), .M_AXI_ARCACHE(d_arcache[1*4 +: 4]), .M_AXI_ARPROT(d_arprot[1*3 +: 3]), .M_AXI_ARQOS(d_arqos[1*4 +: 4]), .M_AXI_ARVALID(d_arvalid[1]), .M_AXI_ARREADY(d_arready[1]),
    .M_AXI_RID(d_rid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_RDATA(d1_rdata), .M_AXI_RRESP(d_rresp[1*2 +: 2]), .M_AXI_RLAST(d_rlast[1]), .M_AXI_RVALID(d_rvalid[1]), .M_AXI_RREADY(d_rready[1]),
    .done_o (acc_op_done[1])
);
`else
// ================================================================
// 【编译期裁剪 convint8】(+define+DISABLE_CONVINT8)
//   TinyStories LLM 全程不用 INT8 卷积(逻辑大户,~几千 LUT)。裁掉后:
//   ①CSR 窗口 1 接 common_axi_lite_stub(写丢弃回 OKAY / 读回 0),CPU 误访问窗口 1 时握手照样完成、不挂死;
//   ②done[1]=0(中断链不误触发);
//   ③mem6/7 写口 tie-off(convint8 是唯一读者/写者,悬空写口须归 0 防乱片上 mem);
//   ④u_rsz_1 也一并裁(见下方 ifndef),连带数据 xbar slave 端口 b_*[1] tie-off。
// ================================================================
// 窗口 1:conv 的 INT8 档被裁掉
common_axi_lite_stub u_win1_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[1]), .S_AXI_AWREADY(c_awready[1]), .S_AXI_AWADDR(c_awaddr[1*32 +: 32]), .S_AXI_WDATA(c_wdata[1*32 +: 32]), .S_AXI_WVALID(c_wvalid[1]), .S_AXI_WREADY(c_wready[1]), .S_AXI_WSTRB(c_wstrb[1*4 +: 4]), .S_AXI_BRESP(c_bresp[1*2 +: 2]), .S_AXI_BVALID(c_bvalid[1]), .S_AXI_BREADY(c_bready[1]), .S_AXI_ARVALID(c_arvalid[1]), .S_AXI_ARREADY(c_arready[1]), .S_AXI_ARADDR(c_araddr[1*32 +: 32]), .S_AXI_RDATA(c_rdata[1*32 +: 32]), .S_AXI_RRESP(c_rresp[1*2 +: 2]), .S_AXI_RVALID(c_rvalid[1]), .S_AXI_RREADY(c_rready[1])
);
assign acc_op_done[1] = 1'b0;
// ---- mem6/7 写/读口 tie-off(convint8 是唯一读者/写者)----
assign acc_mem6_wen = 1'b0; assign acc_mem6_waddr = 12'b0; assign acc_mem6_wdata = 128'b0;
assign acc_mem6_ren = 1'b0; assign acc_mem6_raddr = 12'b0;
assign acc_mem7_wen = 1'b0; assign acc_mem7_waddr = 13'b0; assign acc_mem7_wdata = 128'b0;
assign acc_mem7_ren = 1'b0; assign acc_mem7_raddr = 13'b0;
`endif // DISABLE_CONVINT8

// ===== 数据口 2:elem_group(elem 在窗口 2,filter 在窗口 9;两个算子共用一个 MCIF,放行与仲裁在组里) =====
elem_group #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(`EL_AXI_DAT_WIDTH)) u_elem
(
    .clk(clk_i), .rst_n(rst_n),
    .elem_S_AXI_AWVALID(c_awvalid[2]), .elem_S_AXI_AWREADY(c_awready[2]), .elem_S_AXI_AWADDR(c_awaddr[2*32 +: 32]), .elem_S_AXI_WDATA(c_wdata[2*32 +: 32]), .elem_S_AXI_WVALID(c_wvalid[2]), .elem_S_AXI_WREADY(c_wready[2]), .elem_S_AXI_WSTRB(c_wstrb[2*4 +: 4]), .elem_S_AXI_BRESP(c_bresp[2*2 +: 2]), .elem_S_AXI_BVALID(c_bvalid[2]), .elem_S_AXI_BREADY(c_bready[2]), .elem_S_AXI_ARVALID(c_arvalid[2]), .elem_S_AXI_ARREADY(c_arready[2]), .elem_S_AXI_ARADDR(c_araddr[2*32 +: 32]), .elem_S_AXI_RDATA(c_rdata[2*32 +: 32]), .elem_S_AXI_RRESP(c_rresp[2*2 +: 2]), .elem_S_AXI_RVALID(c_rvalid[2]), .elem_S_AXI_RREADY(c_rready[2]),
    .filter_S_AXI_AWVALID(c_awvalid[9]), .filter_S_AXI_AWREADY(c_awready[9]), .filter_S_AXI_AWADDR(c_awaddr[9*32 +: 32]), .filter_S_AXI_WDATA(c_wdata[9*32 +: 32]), .filter_S_AXI_WVALID(c_wvalid[9]), .filter_S_AXI_WREADY(c_wready[9]), .filter_S_AXI_WSTRB(c_wstrb[9*4 +: 4]), .filter_S_AXI_BRESP(c_bresp[9*2 +: 2]), .filter_S_AXI_BVALID(c_bvalid[9]), .filter_S_AXI_BREADY(c_bready[9]), .filter_S_AXI_ARVALID(c_arvalid[9]), .filter_S_AXI_ARREADY(c_arready[9]), .filter_S_AXI_ARADDR(c_araddr[9*32 +: 32]), .filter_S_AXI_RDATA(c_rdata[9*32 +: 32]), .filter_S_AXI_RRESP(c_rresp[9*2 +: 2]), .filter_S_AXI_RVALID(c_rvalid[9]), .filter_S_AXI_RREADY(c_rready[9]),
    .elem_done_o(acc_op_done[2]), .filter_done_o(acc_op_done[9]),
    .M_AXI_AWID(d_awid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_AWADDR(d_awaddr[2*32 +: 32]), .M_AXI_AWLEN(d_awlen[2*8 +: 8]), .M_AXI_AWSIZE(d_awsize[2*3 +: 3]), .M_AXI_AWBURST(d_awburst[2*2 +: 2]), .M_AXI_AWLOCK(d_awlock[2]), .M_AXI_AWCACHE(d_awcache[2*4 +: 4]), .M_AXI_AWPROT(d_awprot[2*3 +: 3]), .M_AXI_AWQOS(d_awqos[2*4 +: 4]), .M_AXI_AWVALID(d_awvalid[2]), .M_AXI_AWREADY(d_awready[2]),
    .M_AXI_WDATA(d2_wdata), .M_AXI_WSTRB(d2_wstrb), .M_AXI_WLAST(d_wlast[2]), .M_AXI_WVALID(d_wvalid[2]), .M_AXI_WREADY(d_wready[2]), .M_AXI_BID(d_bid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_BRESP(d_bresp[2*2 +: 2]), .M_AXI_BVALID(d_bvalid[2]), .M_AXI_BREADY(d_bready[2]),
    .M_AXI_ARID(d_arid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_ARADDR(d_araddr[2*32 +: 32]), .M_AXI_ARLEN(d_arlen[2*8 +: 8]), .M_AXI_ARSIZE(d_arsize[2*3 +: 3]), .M_AXI_ARBURST(d_arburst[2*2 +: 2]), .M_AXI_ARLOCK(d_arlock[2]), .M_AXI_ARCACHE(d_arcache[2*4 +: 4]), .M_AXI_ARPROT(d_arprot[2*3 +: 3]), .M_AXI_ARQOS(d_arqos[2*4 +: 4]), .M_AXI_ARVALID(d_arvalid[2]), .M_AXI_ARREADY(d_arready[2]),
    .M_AXI_RID(d_rid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_RDATA(d2_rdata), .M_AXI_RRESP(d_rresp[2*2 +: 2]), .M_AXI_RLAST(d_rlast[2]), .M_AXI_RVALID(d_rvalid[2]), .M_AXI_RREADY(d_rready[2])
);

// ===== 数据口 3:matrix_group(gemm 3 / softmax 6 / ln 7 / chpool 8;四个算子共用一个 MCIF,放行与仲裁在组里) =====
`ifdef ACC_GEMM_WT_RD512
// GEMM 宽装载的 512 位读口(矩阵组的 G_AXI_*):只有 MX 不在时直接就是 dmax_*;两家都在时经 u_rd512_arb
wire [M_AXI_ID_WIDTH-1:0] g5_arid;  wire [31:0] g5_araddr;  wire [7:0] g5_arlen;  wire g5_arvalid, g5_arready;
wire [511:0]              g5_rdata; wire [1:0]  g5_rresp;   wire g5_rlast, g5_rvalid, g5_rready;
generate if (2 * `MATRIX_AXI_DAT_WIDTH != 512) begin : g_gemm_rd512_width_check
    ACC_GEMM_WT_RD512_needs_MATRIX_TOUT_T16 u_width_check ();   // 故意不存在的模块:宽装载一拍两行 = 512 位只在 Tout 16 成立
end endgenerate
`endif
`ifdef ACC_MX_RD512
`ifdef ACC_GEMM_WT_RD512
// MX 的 512 位读口:两家都在时经 u_rd512_arb
wire [M_AXI_ID_WIDTH-1:0] x5_arid;  wire [31:0] x5_araddr;  wire [7:0] x5_arlen;  wire x5_arvalid, x5_arready;
wire [511:0]              x5_rdata; wire [1:0]  x5_rresp;   wire x5_rlast, x5_rvalid, x5_rready;
`endif
`endif
matrix_group #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(`MATRIX_AXI_DAT_WIDTH)) u_matrix
(
    .clk(clk_i), .rst_n(rst_n),
    .ln_S_AXI_AWVALID(c_awvalid[7]), .ln_S_AXI_AWREADY(c_awready[7]), .ln_S_AXI_AWADDR(c_awaddr[7*32 +: 32]), .ln_S_AXI_WDATA(c_wdata[7*32 +: 32]), .ln_S_AXI_WVALID(c_wvalid[7]), .ln_S_AXI_WREADY(c_wready[7]), .ln_S_AXI_WSTRB(c_wstrb[7*4 +: 4]), .ln_S_AXI_BRESP(c_bresp[7*2 +: 2]), .ln_S_AXI_BVALID(c_bvalid[7]), .ln_S_AXI_BREADY(c_bready[7]), .ln_S_AXI_ARVALID(c_arvalid[7]), .ln_S_AXI_ARREADY(c_arready[7]), .ln_S_AXI_ARADDR(c_araddr[7*32 +: 32]), .ln_S_AXI_RDATA(c_rdata[7*32 +: 32]), .ln_S_AXI_RRESP(c_rresp[7*2 +: 2]), .ln_S_AXI_RVALID(c_rvalid[7]), .ln_S_AXI_RREADY(c_rready[7]),
    .gemm_S_AXI_AWVALID(c_awvalid[3]), .gemm_S_AXI_AWREADY(c_awready[3]), .gemm_S_AXI_AWADDR(c_awaddr[3*32 +: 32]), .gemm_S_AXI_WDATA(c_wdata[3*32 +: 32]), .gemm_S_AXI_WVALID(c_wvalid[3]), .gemm_S_AXI_WREADY(c_wready[3]), .gemm_S_AXI_WSTRB(c_wstrb[3*4 +: 4]), .gemm_S_AXI_BRESP(c_bresp[3*2 +: 2]), .gemm_S_AXI_BVALID(c_bvalid[3]), .gemm_S_AXI_BREADY(c_bready[3]), .gemm_S_AXI_ARVALID(c_arvalid[3]), .gemm_S_AXI_ARREADY(c_arready[3]), .gemm_S_AXI_ARADDR(c_araddr[3*32 +: 32]), .gemm_S_AXI_RDATA(c_rdata[3*32 +: 32]), .gemm_S_AXI_RRESP(c_rresp[3*2 +: 2]), .gemm_S_AXI_RVALID(c_rvalid[3]), .gemm_S_AXI_RREADY(c_rready[3]),
    .softmax_S_AXI_AWVALID(c_awvalid[6]), .softmax_S_AXI_AWREADY(c_awready[6]), .softmax_S_AXI_AWADDR(c_awaddr[6*32 +: 32]), .softmax_S_AXI_WDATA(c_wdata[6*32 +: 32]), .softmax_S_AXI_WVALID(c_wvalid[6]), .softmax_S_AXI_WREADY(c_wready[6]), .softmax_S_AXI_WSTRB(c_wstrb[6*4 +: 4]), .softmax_S_AXI_BRESP(c_bresp[6*2 +: 2]), .softmax_S_AXI_BVALID(c_bvalid[6]), .softmax_S_AXI_BREADY(c_bready[6]), .softmax_S_AXI_ARVALID(c_arvalid[6]), .softmax_S_AXI_ARREADY(c_arready[6]), .softmax_S_AXI_ARADDR(c_araddr[6*32 +: 32]), .softmax_S_AXI_RDATA(c_rdata[6*32 +: 32]), .softmax_S_AXI_RRESP(c_rresp[6*2 +: 2]), .softmax_S_AXI_RVALID(c_rvalid[6]), .softmax_S_AXI_RREADY(c_rready[6]),
    .chpool_S_AXI_AWVALID(c_awvalid[8]), .chpool_S_AXI_AWREADY(c_awready[8]), .chpool_S_AXI_AWADDR(c_awaddr[8*32 +: 32]), .chpool_S_AXI_WDATA(c_wdata[8*32 +: 32]), .chpool_S_AXI_WVALID(c_wvalid[8]), .chpool_S_AXI_WREADY(c_wready[8]), .chpool_S_AXI_WSTRB(c_wstrb[8*4 +: 4]), .chpool_S_AXI_BRESP(c_bresp[8*2 +: 2]), .chpool_S_AXI_BVALID(c_bvalid[8]), .chpool_S_AXI_BREADY(c_bready[8]), .chpool_S_AXI_ARVALID(c_arvalid[8]), .chpool_S_AXI_ARREADY(c_arready[8]), .chpool_S_AXI_ARADDR(c_araddr[8*32 +: 32]), .chpool_S_AXI_RDATA(c_rdata[8*32 +: 32]), .chpool_S_AXI_RRESP(c_rresp[8*2 +: 2]), .chpool_S_AXI_RVALID(c_rvalid[8]), .chpool_S_AXI_RREADY(c_rready[8]),
    .ln_done_o(acc_op_done[7]), .gemm_done_o(acc_op_done[3]), .softmax_done_o(acc_op_done[6]), .chpool_done_o(acc_op_done[8]),
    .model_sw(model_sw_q),
    .mem2_wen(acc_mem2_wen), .mem2_waddr(acc_mem2_waddr), .mem2_wdata(acc_mem2_wdata), .mem2_ren(acc_mem2_ren), .mem2_raddr(acc_mem2_raddr), .mem2_rdata(acc_mem2_rdata),
    .mem3_wen(acc_mem3_wen), .mem3_waddr(acc_mem3_waddr), .mem3_wdata(acc_mem3_wdata), .mem3_ren(acc_mem3_ren), .mem3_raddr(acc_mem3_raddr), .mem3_rdata(acc_mem3_rdata),
    .mem4_wen(acc_mem4_wen), .mem4_waddr(acc_mem4_waddr), .mem4_wdata(acc_mem4_wdata), .mem4_ren(acc_mem4_ren), .mem4_raddr(acc_mem4_raddr), .mem4_rdata(acc_mem4_rdata),
    .mem5_wen(acc_mem5_wen), .mem5_waddr(acc_mem5_waddr), .mem5_wdata(acc_mem5_wdata), .mem5_ren(acc_mem5_ren), .mem5_raddr(acc_mem5_raddr), .mem5_rdata(acc_mem5_rdata),
    .M_AXI_AWID(d_awid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_AWADDR(d_awaddr[3*32 +: 32]), .M_AXI_AWLEN(d_awlen[3*8 +: 8]), .M_AXI_AWSIZE(d_awsize[3*3 +: 3]), .M_AXI_AWBURST(d_awburst[3*2 +: 2]), .M_AXI_AWLOCK(d_awlock[3]), .M_AXI_AWCACHE(d_awcache[3*4 +: 4]), .M_AXI_AWPROT(d_awprot[3*3 +: 3]), .M_AXI_AWQOS(d_awqos[3*4 +: 4]), .M_AXI_AWVALID(d_awvalid[3]), .M_AXI_AWREADY(d_awready[3]),
    .M_AXI_WDATA(d3_wdata), .M_AXI_WSTRB(d3_wstrb), .M_AXI_WLAST(d_wlast[3]), .M_AXI_WVALID(d_wvalid[3]), .M_AXI_WREADY(d_wready[3]), .M_AXI_BID(d_bid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_BRESP(d_bresp[3*2 +: 2]), .M_AXI_BVALID(d_bvalid[3]), .M_AXI_BREADY(d_bready[3]),
    .M_AXI_ARID(d_arid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_ARADDR(d_araddr[3*32 +: 32]), .M_AXI_ARLEN(d_arlen[3*8 +: 8]), .M_AXI_ARSIZE(d_arsize[3*3 +: 3]), .M_AXI_ARBURST(d_arburst[3*2 +: 2]), .M_AXI_ARLOCK(d_arlock[3]), .M_AXI_ARCACHE(d_arcache[3*4 +: 4]), .M_AXI_ARPROT(d_arprot[3*3 +: 3]), .M_AXI_ARQOS(d_arqos[3*4 +: 4]), .M_AXI_ARVALID(d_arvalid[3]), .M_AXI_ARREADY(d_arready[3]),
    .M_AXI_RID(d_rid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_RDATA(d3_rdata), .M_AXI_RRESP(d_rresp[3*2 +: 2]), .M_AXI_RLAST(d_rlast[3]), .M_AXI_RVALID(d_rvalid[3]), .M_AXI_RREADY(d_rready[3])
`ifdef ACC_GEMM_WT_RD512
   ,.G_AXI_ARID(g5_arid), .G_AXI_ARADDR(g5_araddr), .G_AXI_ARLEN(g5_arlen), .G_AXI_ARVALID(g5_arvalid), .G_AXI_ARREADY(g5_arready),
    .G_AXI_RDATA(g5_rdata), .G_AXI_RRESP(g5_rresp), .G_AXI_RLAST(g5_rlast), .G_AXI_RVALID(g5_rvalid), .G_AXI_RREADY(g5_rready)
`endif
`ifdef ACC_WT_HP3
   ,.W_AXI_ARID(dmaw_arid_o), .W_AXI_ARADDR(dmaw_araddr_o), .W_AXI_ARLEN(dmaw_arlen_o), .W_AXI_ARVALID(dmaw_arvalid_o), .W_AXI_ARREADY(dmaw_arready_i),
    .W_AXI_RDATA(dmaw_rdata_i), .W_AXI_RRESP(dmaw_rresp_i), .W_AXI_RVALID(dmaw_rvalid_i), .W_AXI_RREADY(dmaw_rready_o)
`endif
);
`ifdef ACC_WT_HP3
// 权重口不经过位宽转换,要求矩阵组的位宽就是 DMA_DW(交付的 LLM 宏集:MATRIX_TOUT_T16 × FP16 = 256 = DMA_DW)
generate if (`MATRIX_AXI_DAT_WIDTH != DMA_DW) begin : g_wt_hp3_width_check
    ACC_WT_HP3_needs_matrix_width_equal_to_DMA_DW u_width_check ();   // 故意不存在的模块:位宽不等时编译报错
end endgenerate
`endif

// ===== 算子 4:pool_shell (窗口 4,仅 5op) =====
`ifdef ACC_TOP_5OP
pool_shell #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(`POOL_AXI_DAT_WIDTH)) u_pool
(
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[4]), .S_AXI_AWREADY(c_awready[4]), .S_AXI_AWADDR(c_awaddr[4*32 +: 32]), .S_AXI_WDATA(c_wdata[4*32 +: 32]), .S_AXI_WVALID(c_wvalid[4]), .S_AXI_WREADY(c_wready[4]), .S_AXI_WSTRB(c_wstrb[4*4 +: 4]), .S_AXI_BRESP(c_bresp[4*2 +: 2]), .S_AXI_BVALID(c_bvalid[4]), .S_AXI_BREADY(c_bready[4]), .S_AXI_ARVALID(c_arvalid[4]), .S_AXI_ARREADY(c_arready[4]), .S_AXI_ARADDR(c_araddr[4*32 +: 32]), .S_AXI_RDATA(c_rdata[4*32 +: 32]), .S_AXI_RRESP(c_rresp[4*2 +: 2]), .S_AXI_RVALID(c_rvalid[4]), .S_AXI_RREADY(c_rready[4]),
    .M_AXI_AWID(d_awid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_AWADDR(d_awaddr[4*32 +: 32]), .M_AXI_AWLEN(d_awlen[4*8 +: 8]), .M_AXI_AWSIZE(d_awsize[4*3 +: 3]), .M_AXI_AWBURST(d_awburst[4*2 +: 2]), .M_AXI_AWLOCK(d_awlock[4]), .M_AXI_AWCACHE(d_awcache[4*4 +: 4]), .M_AXI_AWPROT(d_awprot[4*3 +: 3]), .M_AXI_AWQOS(d_awqos[4*4 +: 4]), .M_AXI_AWVALID(d_awvalid[4]), .M_AXI_AWREADY(d_awready[4]),
    .M_AXI_WDATA(d4_wdata), .M_AXI_WSTRB(d4_wstrb), .M_AXI_WLAST(d_wlast[4]), .M_AXI_WVALID(d_wvalid[4]), .M_AXI_WREADY(d_wready[4]), .M_AXI_BID(d_bid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_BRESP(d_bresp[4*2 +: 2]), .M_AXI_BVALID(d_bvalid[4]), .M_AXI_BREADY(d_bready[4]),
    .M_AXI_ARID(d_arid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_ARADDR(d_araddr[4*32 +: 32]), .M_AXI_ARLEN(d_arlen[4*8 +: 8]), .M_AXI_ARSIZE(d_arsize[4*3 +: 3]), .M_AXI_ARBURST(d_arburst[4*2 +: 2]), .M_AXI_ARLOCK(d_arlock[4]), .M_AXI_ARCACHE(d_arcache[4*4 +: 4]), .M_AXI_ARPROT(d_arprot[4*3 +: 3]), .M_AXI_ARQOS(d_arqos[4*4 +: 4]), .M_AXI_ARVALID(d_arvalid[4]), .M_AXI_ARREADY(d_arready[4]),
    .M_AXI_RID(d_rid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_RDATA(d4_rdata), .M_AXI_RRESP(d_rresp[4*2 +: 2]), .M_AXI_RLAST(d_rlast[4]), .M_AXI_RVALID(d_rvalid[4]), .M_AXI_RREADY(d_rready[4]),
    .done_o (acc_op_done[4])
);
`elsif ACC_MX_OP
// ===== 算子 4:mx_shell (窗口 4,ACC_MX_OP) =====
//   读口也是 SLOT4_DW:mx_shell 的 RD_DW = 512 要一条 512 位的读通路(多 HP 口那一路),平铺顶层的窗口 4 只有 256 位
`ifdef ACC_MX_RD512
//   ACC_MX_RD512(multi-hp 研究):读口 512 位,从 dmax_* 单独出去;写口照旧 SLOT4_DW 进 u_data_xbar 的 4 号口,4 号口的读通道接死
mx_shell #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(SLOT4_DW), .RD_DW(512)) u_mx
`else
mx_shell #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(SLOT4_DW), .RD_DW(SLOT4_DW)) u_mx
`endif
(
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[4]), .S_AXI_AWREADY(c_awready[4]), .S_AXI_AWADDR(c_awaddr[4*32 +: 32]), .S_AXI_WDATA(c_wdata[4*32 +: 32]), .S_AXI_WVALID(c_wvalid[4]), .S_AXI_WREADY(c_wready[4]), .S_AXI_WSTRB(c_wstrb[4*4 +: 4]), .S_AXI_BRESP(c_bresp[4*2 +: 2]), .S_AXI_BVALID(c_bvalid[4]), .S_AXI_BREADY(c_bready[4]), .S_AXI_ARVALID(c_arvalid[4]), .S_AXI_ARREADY(c_arready[4]), .S_AXI_ARADDR(c_araddr[4*32 +: 32]), .S_AXI_RDATA(c_rdata[4*32 +: 32]), .S_AXI_RRESP(c_rresp[4*2 +: 2]), .S_AXI_RVALID(c_rvalid[4]), .S_AXI_RREADY(c_rready[4]),
    .M_AXI_AWID(d_awid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_AWADDR(d_awaddr[4*32 +: 32]), .M_AXI_AWLEN(d_awlen[4*8 +: 8]), .M_AXI_AWSIZE(d_awsize[4*3 +: 3]), .M_AXI_AWBURST(d_awburst[4*2 +: 2]), .M_AXI_AWLOCK(d_awlock[4]), .M_AXI_AWCACHE(d_awcache[4*4 +: 4]), .M_AXI_AWPROT(d_awprot[4*3 +: 3]), .M_AXI_AWQOS(d_awqos[4*4 +: 4]), .M_AXI_AWVALID(d_awvalid[4]), .M_AXI_AWREADY(d_awready[4]),
    .M_AXI_WDATA(d4_wdata), .M_AXI_WSTRB(d4_wstrb), .M_AXI_WLAST(d_wlast[4]), .M_AXI_WVALID(d_wvalid[4]), .M_AXI_WREADY(d_wready[4]), .M_AXI_BID(d_bid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_BRESP(d_bresp[4*2 +: 2]), .M_AXI_BVALID(d_bvalid[4]), .M_AXI_BREADY(d_bready[4]),
`ifdef ACC_MX_RD512
`ifdef ACC_GEMM_WT_RD512
    .M_AXI_ARID(x5_arid), .M_AXI_ARADDR(x5_araddr), .M_AXI_ARLEN(x5_arlen), .M_AXI_ARSIZE(), .M_AXI_ARBURST(), .M_AXI_ARLOCK(), .M_AXI_ARCACHE(), .M_AXI_ARPROT(), .M_AXI_ARQOS(), .M_AXI_ARVALID(x5_arvalid), .M_AXI_ARREADY(x5_arready),
    .M_AXI_RID({M_AXI_ID_WIDTH{1'b0}}), .M_AXI_RDATA(x5_rdata), .M_AXI_RRESP(x5_rresp), .M_AXI_RLAST(x5_rlast), .M_AXI_RVALID(x5_rvalid), .M_AXI_RREADY(x5_rready),
`else
    .M_AXI_ARID(dmax_arid_o), .M_AXI_ARADDR(dmax_araddr_o), .M_AXI_ARLEN(dmax_arlen_o), .M_AXI_ARSIZE(), .M_AXI_ARBURST(), .M_AXI_ARLOCK(), .M_AXI_ARCACHE(), .M_AXI_ARPROT(), .M_AXI_ARQOS(), .M_AXI_ARVALID(dmax_arvalid_o), .M_AXI_ARREADY(dmax_arready_i),
    .M_AXI_RID({M_AXI_ID_WIDTH{1'b0}}), .M_AXI_RDATA(dmax_rdata_i), .M_AXI_RRESP(dmax_rresp_i), .M_AXI_RLAST(dmax_rlast_i), .M_AXI_RVALID(dmax_rvalid_i), .M_AXI_RREADY(dmax_rready_o),
`endif
`else
    .M_AXI_ARID(d_arid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_ARADDR(d_araddr[4*32 +: 32]), .M_AXI_ARLEN(d_arlen[4*8 +: 8]), .M_AXI_ARSIZE(d_arsize[4*3 +: 3]), .M_AXI_ARBURST(d_arburst[4*2 +: 2]), .M_AXI_ARLOCK(d_arlock[4]), .M_AXI_ARCACHE(d_arcache[4*4 +: 4]), .M_AXI_ARPROT(d_arprot[4*3 +: 3]), .M_AXI_ARQOS(d_arqos[4*4 +: 4]), .M_AXI_ARVALID(d_arvalid[4]), .M_AXI_ARREADY(d_arready[4]),
    .M_AXI_RID(d_rid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .M_AXI_RDATA(d4_rdata), .M_AXI_RRESP(d_rresp[4*2 +: 2]), .M_AXI_RLAST(d_rlast[4]), .M_AXI_RVALID(d_rvalid[4]), .M_AXI_RREADY(d_rready[4]),
`endif
    .done_o (acc_op_done[4])
);
`ifdef ACC_MX_RD512
// u_data_xbar 的 4 号口只剩写:读通道不发请求,读响应也到不了这里
assign d_arid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH] = {M_AXI_ID_WIDTH{1'b0}};
assign d_araddr[4*32 +: 32] = 32'd0;  assign d_arlen[4*8 +: 8] = 8'd0;  assign d_arsize[4*3 +: 3] = 3'd0;  assign d_arburst[4*2 +: 2] = 2'd1;
assign d_arlock[4] = 1'b0;  assign d_arcache[4*4 +: 4] = 4'd0;  assign d_arprot[4*3 +: 3] = 3'd0;  assign d_arqos[4*4 +: 4] = 4'd0;
assign d_arvalid[4] = 1'b0;  assign d_rready[4] = 1'b1;
`endif
`else
// 4op:窗口 4 / 数据口 4 都不例化;数据口 4 的线 tie-off(不进 xbar)
// 窗口 4:没有 pool / mx
common_axi_lite_stub u_win4_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[4]), .S_AXI_AWREADY(c_awready[4]), .S_AXI_AWADDR(c_awaddr[4*32 +: 32]), .S_AXI_WDATA(c_wdata[4*32 +: 32]), .S_AXI_WVALID(c_wvalid[4]), .S_AXI_WREADY(c_wready[4]), .S_AXI_WSTRB(c_wstrb[4*4 +: 4]), .S_AXI_BRESP(c_bresp[4*2 +: 2]), .S_AXI_BVALID(c_bvalid[4]), .S_AXI_BREADY(c_bready[4]), .S_AXI_ARVALID(c_arvalid[4]), .S_AXI_ARREADY(c_arready[4]), .S_AXI_ARADDR(c_araddr[4*32 +: 32]), .S_AXI_RDATA(c_rdata[4*32 +: 32]), .S_AXI_RRESP(c_rresp[4*2 +: 2]), .S_AXI_RVALID(c_rvalid[4]), .S_AXI_RREADY(c_rready[4])
);
assign acc_op_done[4] = 1'b0;
assign d4_wdata = {SLOT4_DW{1'b0}}; assign d4_wstrb = {(SLOT4_DW/8){1'b0}}; assign d4_rdata = {SLOT4_DW{1'b0}};
`endif

`ifdef ACC_GEMM_WT_RD512
// ---- 平台 512 位读口的归属:只有 GEMM → 直连;MX 和 GEMM 都在 → u_rd512_arb(按突发轮流) ----
`ifdef ACC_MX_RD512
axi_rd_arb2_rr #(.IDW(M_AXI_ID_WIDTH), .DW(512)) u_rd512_arb (
    .clk(clk_i), .rst_n(rst_n),
    .s0_arid(x5_arid), .s0_araddr(x5_araddr), .s0_arlen(x5_arlen), .s0_arvalid(x5_arvalid), .s0_arready(x5_arready),
    .s0_rdata(x5_rdata), .s0_rresp(x5_rresp), .s0_rlast(x5_rlast), .s0_rvalid(x5_rvalid), .s0_rready(x5_rready),
    .s1_arid(g5_arid), .s1_araddr(g5_araddr), .s1_arlen(g5_arlen), .s1_arvalid(g5_arvalid), .s1_arready(g5_arready),
    .s1_rdata(g5_rdata), .s1_rresp(g5_rresp), .s1_rlast(g5_rlast), .s1_rvalid(g5_rvalid), .s1_rready(g5_rready),
    .m_arid(dmax_arid_o), .m_araddr(dmax_araddr_o), .m_arlen(dmax_arlen_o), .m_arvalid(dmax_arvalid_o), .m_arready(dmax_arready_i),
    .m_rdata(dmax_rdata_i), .m_rresp(dmax_rresp_i), .m_rlast(dmax_rlast_i), .m_rvalid(dmax_rvalid_i), .m_rready(dmax_rready_o)
);
`else
assign dmax_arid_o = g5_arid;  assign dmax_araddr_o = g5_araddr;  assign dmax_arlen_o = g5_arlen;
assign dmax_arvalid_o = g5_arvalid;  assign g5_arready = dmax_arready_i;
assign g5_rdata = dmax_rdata_i;  assign g5_rresp = dmax_rresp_i;  assign g5_rlast = dmax_rlast_i;
assign g5_rvalid = dmax_rvalid_i;  assign dmax_rready_o = g5_rready;
`endif
`endif

// 窗口 5:本顶层没有 dw(dw 只在 aivado_acc_flat_pc.v / _fuse.v 里)
common_axi_lite_stub u_win5_stub (
    .clk(clk_i), .rst_n(rst_n),
    .S_AXI_AWVALID(c_awvalid[5]), .S_AXI_AWREADY(c_awready[5]), .S_AXI_AWADDR(c_awaddr[5*32 +: 32]), .S_AXI_WDATA(c_wdata[5*32 +: 32]), .S_AXI_WVALID(c_wvalid[5]), .S_AXI_WREADY(c_wready[5]), .S_AXI_WSTRB(c_wstrb[5*4 +: 4]), .S_AXI_BRESP(c_bresp[5*2 +: 2]), .S_AXI_BVALID(c_bvalid[5]), .S_AXI_BREADY(c_bready[5]), .S_AXI_ARVALID(c_arvalid[5]), .S_AXI_ARREADY(c_arready[5]), .S_AXI_ARADDR(c_araddr[5*32 +: 32]), .S_AXI_RDATA(c_rdata[5*32 +: 32]), .S_AXI_RRESP(c_rresp[5*2 +: 2]), .S_AXI_RVALID(c_rvalid[5]), .S_AXI_RREADY(c_rready[5])
);
assign acc_op_done[5] = 1'b0;

// ===== per-op AXI 宽度转换器:各算子天然宽 → 统一 ACC_TOP_DW =====
`ifndef DISABLE_CONV
axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(`AXI_DAT_WIDTH), .M_DW(ACC_TOP_DW)) u_rsz_0
(
    .clk_i(clk_i), .rst_i(rst_i),
    .s_awid_i(d_awid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_awaddr_i(d_awaddr[0*32 +: 32]), .s_awlen_i(d_awlen[0*8 +: 8]), .s_awsize_i(d_awsize[0*3 +: 3]), .s_awburst_i(d_awburst[0*2 +: 2]), .s_awvalid_i(d_awvalid[0]), .s_awready_o(d_awready[0]),
    .s_wdata_i(d0_wdata), .s_wstrb_i(d0_wstrb), .s_wlast_i(d_wlast[0]), .s_wvalid_i(d_wvalid[0]), .s_wready_o(d_wready[0]),
    .s_bid_o(d_bid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_bresp_o(d_bresp[0*2 +: 2]), .s_bvalid_o(d_bvalid[0]), .s_bready_i(d_bready[0]),
    .s_arid_i(d_arid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_araddr_i(d_araddr[0*32 +: 32]), .s_arlen_i(d_arlen[0*8 +: 8]), .s_arsize_i(d_arsize[0*3 +: 3]), .s_arburst_i(d_arburst[0*2 +: 2]), .s_arvalid_i(d_arvalid[0]), .s_arready_o(d_arready[0]),
    .s_rid_o(d_rid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_rdata_o(d0_rdata), .s_rresp_o(d_rresp[0*2 +: 2]), .s_rlast_o(d_rlast[0]), .s_rvalid_o(d_rvalid[0]), .s_rready_i(d_rready[0]),
    .m_awid_o(b_awid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_awaddr_o(b_awaddr[0*32 +: 32]), .m_awlen_o(b_awlen[0*8 +: 8]), .m_awsize_o(b_awsize[0*3 +: 3]), .m_awburst_o(b_awburst[0*2 +: 2]), .m_awvalid_o(b_awvalid[0]), .m_awready_i(b_awready[0]),
    .m_wdata_o(b_wdata[0*ACC_TOP_DW +: ACC_TOP_DW]), .m_wstrb_o(b_wstrb[0*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]), .m_wlast_o(b_wlast[0]), .m_wvalid_o(b_wvalid[0]), .m_wready_i(b_wready[0]),
    .m_bid_i(b_bid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_bresp_i(b_bresp[0*2 +: 2]), .m_bvalid_i(b_bvalid[0]), .m_bready_o(b_bready[0]),
    .m_arid_o(b_arid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_araddr_o(b_araddr[0*32 +: 32]), .m_arlen_o(b_arlen[0*8 +: 8]), .m_arsize_o(b_arsize[0*3 +: 3]), .m_arburst_o(b_arburst[0*2 +: 2]), .m_arvalid_o(b_arvalid[0]), .m_arready_i(b_arready[0]),
    .m_rid_i(b_rid[0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_rdata_i(b_rdata[0*ACC_TOP_DW +: ACC_TOP_DW]), .m_rresp_i(b_rresp[0*2 +: 2]), .m_rlast_i(b_rlast[0]), .m_rvalid_i(b_rvalid[0]), .m_rready_o(b_rready[0])
);
`else
// 【裁 conv】u_rsz_0 一并裁 → 数据 xbar slave 端口 b_*[0] tie-off(全静止,不进仲裁)
assign b_awid  [0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH] = {M_AXI_ID_WIDTH{1'b0}};
assign b_awaddr[0*32 +: 32] = 32'b0;
assign b_awlen [0*8  +: 8] = 8'b0;
assign b_awsize[0*3  +: 3] = 3'b0;
assign b_awburst[0*2 +: 2] = 2'b0;
assign b_awvalid[0] = 1'b0;
assign b_wdata [0*ACC_TOP_DW +: ACC_TOP_DW] = {ACC_TOP_DW{1'b0}};
assign b_wstrb [0*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)] = {(ACC_TOP_DW/8){1'b0}};
assign b_wlast [0] = 1'b0;
assign b_wvalid[0] = 1'b0;
assign b_bready[0] = 1'b0;
assign b_arid  [0*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH] = {M_AXI_ID_WIDTH{1'b0}};
assign b_araddr[0*32 +: 32] = 32'b0;
assign b_arlen [0*8  +: 8] = 8'b0;
assign b_arsize[0*3  +: 3] = 3'b0;
assign b_arburst[0*2 +: 2] = 2'b0;
assign b_arvalid[0] = 1'b0;
assign b_rready[0] = 1'b0;
`endif // DISABLE_CONV

`ifndef DISABLE_CONVINT8
axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(`I8_AXI_DAT_WIDTH), .M_DW(ACC_TOP_DW)) u_rsz_1
(
    .clk_i(clk_i), .rst_i(rst_i),
    .s_awid_i(d_awid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_awaddr_i(d_awaddr[1*32 +: 32]), .s_awlen_i(d_awlen[1*8 +: 8]), .s_awsize_i(d_awsize[1*3 +: 3]), .s_awburst_i(d_awburst[1*2 +: 2]), .s_awvalid_i(d_awvalid[1]), .s_awready_o(d_awready[1]),
    .s_wdata_i(d1_wdata), .s_wstrb_i(d1_wstrb), .s_wlast_i(d_wlast[1]), .s_wvalid_i(d_wvalid[1]), .s_wready_o(d_wready[1]),
    .s_bid_o(d_bid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_bresp_o(d_bresp[1*2 +: 2]), .s_bvalid_o(d_bvalid[1]), .s_bready_i(d_bready[1]),
    .s_arid_i(d_arid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_araddr_i(d_araddr[1*32 +: 32]), .s_arlen_i(d_arlen[1*8 +: 8]), .s_arsize_i(d_arsize[1*3 +: 3]), .s_arburst_i(d_arburst[1*2 +: 2]), .s_arvalid_i(d_arvalid[1]), .s_arready_o(d_arready[1]),
    .s_rid_o(d_rid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_rdata_o(d1_rdata), .s_rresp_o(d_rresp[1*2 +: 2]), .s_rlast_o(d_rlast[1]), .s_rvalid_o(d_rvalid[1]), .s_rready_i(d_rready[1]),
    .m_awid_o(b_awid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_awaddr_o(b_awaddr[1*32 +: 32]), .m_awlen_o(b_awlen[1*8 +: 8]), .m_awsize_o(b_awsize[1*3 +: 3]), .m_awburst_o(b_awburst[1*2 +: 2]), .m_awvalid_o(b_awvalid[1]), .m_awready_i(b_awready[1]),
    .m_wdata_o(b_wdata[1*ACC_TOP_DW +: ACC_TOP_DW]), .m_wstrb_o(b_wstrb[1*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]), .m_wlast_o(b_wlast[1]), .m_wvalid_o(b_wvalid[1]), .m_wready_i(b_wready[1]),
    .m_bid_i(b_bid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_bresp_i(b_bresp[1*2 +: 2]), .m_bvalid_i(b_bvalid[1]), .m_bready_o(b_bready[1]),
    .m_arid_o(b_arid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_araddr_o(b_araddr[1*32 +: 32]), .m_arlen_o(b_arlen[1*8 +: 8]), .m_arsize_o(b_arsize[1*3 +: 3]), .m_arburst_o(b_arburst[1*2 +: 2]), .m_arvalid_o(b_arvalid[1]), .m_arready_i(b_arready[1]),
    .m_rid_i(b_rid[1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_rdata_i(b_rdata[1*ACC_TOP_DW +: ACC_TOP_DW]), .m_rresp_i(b_rresp[1*2 +: 2]), .m_rlast_i(b_rlast[1]), .m_rvalid_i(b_rvalid[1]), .m_rready_o(b_rready[1])
);
`else
// 【裁 convint8】u_rsz_1 一并裁 → 数据 xbar slave 端口 b_*[1] tie-off(全静止,不进仲裁,防 X 传播)
assign b_awid  [1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH] = {M_AXI_ID_WIDTH{1'b0}};
assign b_awaddr[1*32 +: 32] = 32'b0;
assign b_awlen [1*8  +: 8] = 8'b0;
assign b_awsize[1*3  +: 3] = 3'b0;
assign b_awburst[1*2 +: 2] = 2'b0;
assign b_awvalid[1] = 1'b0;
assign b_wdata [1*ACC_TOP_DW +: ACC_TOP_DW] = {ACC_TOP_DW{1'b0}};
assign b_wstrb [1*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)] = {(ACC_TOP_DW/8){1'b0}};
assign b_wlast [1] = 1'b0;
assign b_wvalid[1] = 1'b0;
assign b_bready[1] = 1'b0;
assign b_arid  [1*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH] = {M_AXI_ID_WIDTH{1'b0}};
assign b_araddr[1*32 +: 32] = 32'b0;
assign b_arlen [1*8  +: 8] = 8'b0;
assign b_arsize[1*3  +: 3] = 3'b0;
assign b_arburst[1*2 +: 2] = 2'b0;
assign b_arvalid[1] = 1'b0;
assign b_rready[1] = 1'b0;
`endif // DISABLE_CONVINT8

axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(`EL_AXI_DAT_WIDTH), .M_DW(ACC_TOP_DW)) u_rsz_2
(
    .clk_i(clk_i), .rst_i(rst_i),
    .s_awid_i(d_awid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_awaddr_i(d_awaddr[2*32 +: 32]), .s_awlen_i(d_awlen[2*8 +: 8]), .s_awsize_i(d_awsize[2*3 +: 3]), .s_awburst_i(d_awburst[2*2 +: 2]), .s_awvalid_i(d_awvalid[2]), .s_awready_o(d_awready[2]),
    .s_wdata_i(d2_wdata), .s_wstrb_i(d2_wstrb), .s_wlast_i(d_wlast[2]), .s_wvalid_i(d_wvalid[2]), .s_wready_o(d_wready[2]),
    .s_bid_o(d_bid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_bresp_o(d_bresp[2*2 +: 2]), .s_bvalid_o(d_bvalid[2]), .s_bready_i(d_bready[2]),
    .s_arid_i(d_arid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_araddr_i(d_araddr[2*32 +: 32]), .s_arlen_i(d_arlen[2*8 +: 8]), .s_arsize_i(d_arsize[2*3 +: 3]), .s_arburst_i(d_arburst[2*2 +: 2]), .s_arvalid_i(d_arvalid[2]), .s_arready_o(d_arready[2]),
    .s_rid_o(d_rid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_rdata_o(d2_rdata), .s_rresp_o(d_rresp[2*2 +: 2]), .s_rlast_o(d_rlast[2]), .s_rvalid_o(d_rvalid[2]), .s_rready_i(d_rready[2]),
    .m_awid_o(b_awid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_awaddr_o(b_awaddr[2*32 +: 32]), .m_awlen_o(b_awlen[2*8 +: 8]), .m_awsize_o(b_awsize[2*3 +: 3]), .m_awburst_o(b_awburst[2*2 +: 2]), .m_awvalid_o(b_awvalid[2]), .m_awready_i(b_awready[2]),
    .m_wdata_o(b_wdata[2*ACC_TOP_DW +: ACC_TOP_DW]), .m_wstrb_o(b_wstrb[2*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]), .m_wlast_o(b_wlast[2]), .m_wvalid_o(b_wvalid[2]), .m_wready_i(b_wready[2]),
    .m_bid_i(b_bid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_bresp_i(b_bresp[2*2 +: 2]), .m_bvalid_i(b_bvalid[2]), .m_bready_o(b_bready[2]),
    .m_arid_o(b_arid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_araddr_o(b_araddr[2*32 +: 32]), .m_arlen_o(b_arlen[2*8 +: 8]), .m_arsize_o(b_arsize[2*3 +: 3]), .m_arburst_o(b_arburst[2*2 +: 2]), .m_arvalid_o(b_arvalid[2]), .m_arready_i(b_arready[2]),
    .m_rid_i(b_rid[2*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_rdata_i(b_rdata[2*ACC_TOP_DW +: ACC_TOP_DW]), .m_rresp_i(b_rresp[2*2 +: 2]), .m_rlast_i(b_rlast[2]), .m_rvalid_i(b_rvalid[2]), .m_rready_o(b_rready[2])
);

axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(`MATRIX_AXI_DAT_WIDTH), .M_DW(ACC_TOP_DW)) u_rsz_3
(
    .clk_i(clk_i), .rst_i(rst_i),
    .s_awid_i(d_awid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_awaddr_i(d_awaddr[3*32 +: 32]), .s_awlen_i(d_awlen[3*8 +: 8]), .s_awsize_i(d_awsize[3*3 +: 3]), .s_awburst_i(d_awburst[3*2 +: 2]), .s_awvalid_i(d_awvalid[3]), .s_awready_o(d_awready[3]),
    .s_wdata_i(d3_wdata), .s_wstrb_i(d3_wstrb), .s_wlast_i(d_wlast[3]), .s_wvalid_i(d_wvalid[3]), .s_wready_o(d_wready[3]),
    .s_bid_o(d_bid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_bresp_o(d_bresp[3*2 +: 2]), .s_bvalid_o(d_bvalid[3]), .s_bready_i(d_bready[3]),
    .s_arid_i(d_arid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_araddr_i(d_araddr[3*32 +: 32]), .s_arlen_i(d_arlen[3*8 +: 8]), .s_arsize_i(d_arsize[3*3 +: 3]), .s_arburst_i(d_arburst[3*2 +: 2]), .s_arvalid_i(d_arvalid[3]), .s_arready_o(d_arready[3]),
    .s_rid_o(d_rid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_rdata_o(d3_rdata), .s_rresp_o(d_rresp[3*2 +: 2]), .s_rlast_o(d_rlast[3]), .s_rvalid_o(d_rvalid[3]), .s_rready_i(d_rready[3]),
    .m_awid_o(b_awid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_awaddr_o(b_awaddr[3*32 +: 32]), .m_awlen_o(b_awlen[3*8 +: 8]), .m_awsize_o(b_awsize[3*3 +: 3]), .m_awburst_o(b_awburst[3*2 +: 2]), .m_awvalid_o(b_awvalid[3]), .m_awready_i(b_awready[3]),
    .m_wdata_o(b_wdata[3*ACC_TOP_DW +: ACC_TOP_DW]), .m_wstrb_o(b_wstrb[3*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]), .m_wlast_o(b_wlast[3]), .m_wvalid_o(b_wvalid[3]), .m_wready_i(b_wready[3]),
    .m_bid_i(b_bid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_bresp_i(b_bresp[3*2 +: 2]), .m_bvalid_i(b_bvalid[3]), .m_bready_o(b_bready[3]),
    .m_arid_o(b_arid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_araddr_o(b_araddr[3*32 +: 32]), .m_arlen_o(b_arlen[3*8 +: 8]), .m_arsize_o(b_arsize[3*3 +: 3]), .m_arburst_o(b_arburst[3*2 +: 2]), .m_arvalid_o(b_arvalid[3]), .m_arready_i(b_arready[3]),
    .m_rid_i(b_rid[3*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_rdata_i(b_rdata[3*ACC_TOP_DW +: ACC_TOP_DW]), .m_rresp_i(b_rresp[3*2 +: 2]), .m_rlast_i(b_rlast[3]), .m_rvalid_i(b_rvalid[3]), .m_rready_o(b_rready[3])
);

`ifdef ACC_SLOT4_USED
axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(SLOT4_DW), .M_DW(ACC_TOP_DW)) u_rsz_4
(
    .clk_i(clk_i), .rst_i(rst_i),
    .s_awid_i(d_awid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_awaddr_i(d_awaddr[4*32 +: 32]), .s_awlen_i(d_awlen[4*8 +: 8]), .s_awsize_i(d_awsize[4*3 +: 3]), .s_awburst_i(d_awburst[4*2 +: 2]), .s_awvalid_i(d_awvalid[4]), .s_awready_o(d_awready[4]),
    .s_wdata_i(d4_wdata), .s_wstrb_i(d4_wstrb), .s_wlast_i(d_wlast[4]), .s_wvalid_i(d_wvalid[4]), .s_wready_o(d_wready[4]),
    .s_bid_o(d_bid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_bresp_o(d_bresp[4*2 +: 2]), .s_bvalid_o(d_bvalid[4]), .s_bready_i(d_bready[4]),
    .s_arid_i(d_arid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_araddr_i(d_araddr[4*32 +: 32]), .s_arlen_i(d_arlen[4*8 +: 8]), .s_arsize_i(d_arsize[4*3 +: 3]), .s_arburst_i(d_arburst[4*2 +: 2]), .s_arvalid_i(d_arvalid[4]), .s_arready_o(d_arready[4]),
    .s_rid_o(d_rid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .s_rdata_o(d4_rdata), .s_rresp_o(d_rresp[4*2 +: 2]), .s_rlast_o(d_rlast[4]), .s_rvalid_o(d_rvalid[4]), .s_rready_i(d_rready[4]),
    .m_awid_o(b_awid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_awaddr_o(b_awaddr[4*32 +: 32]), .m_awlen_o(b_awlen[4*8 +: 8]), .m_awsize_o(b_awsize[4*3 +: 3]), .m_awburst_o(b_awburst[4*2 +: 2]), .m_awvalid_o(b_awvalid[4]), .m_awready_i(b_awready[4]),
    .m_wdata_o(b_wdata[4*ACC_TOP_DW +: ACC_TOP_DW]), .m_wstrb_o(b_wstrb[4*(ACC_TOP_DW/8) +: (ACC_TOP_DW/8)]), .m_wlast_o(b_wlast[4]), .m_wvalid_o(b_wvalid[4]), .m_wready_i(b_wready[4]),
    .m_bid_i(b_bid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_bresp_i(b_bresp[4*2 +: 2]), .m_bvalid_i(b_bvalid[4]), .m_bready_o(b_bready[4]),
    .m_arid_o(b_arid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_araddr_o(b_araddr[4*32 +: 32]), .m_arlen_o(b_arlen[4*8 +: 8]), .m_arsize_o(b_arsize[4*3 +: 3]), .m_arburst_o(b_arburst[4*2 +: 2]), .m_arvalid_o(b_arvalid[4]), .m_arready_i(b_arready[4]),
    .m_rid_i(b_rid[4*M_AXI_ID_WIDTH +: M_AXI_ID_WIDTH]), .m_rdata_i(b_rdata[4*ACC_TOP_DW +: ACC_TOP_DW]), .m_rresp_i(b_rresp[4*2 +: 2]), .m_rlast_i(b_rlast[4]), .m_rvalid_i(b_rvalid[4]), .m_rready_o(b_rready[4])
);
`endif

// ---- 辅助信号(awlock/cache/prot/qos/ar*)绕过 resizer 直连 xbar ----
assign b_awlock = d_awlock;
assign b_awcache = d_awcache;
assign b_awprot = d_awprot;
assign b_awqos = d_awqos;
assign b_arlock = d_arlock;
assign b_arcache = d_arcache;
assign b_arprot = d_arprot;
assign b_arqos = d_arqos;

// ===== 数据互联:ACC_NOP 路(统一 ACC_TOP_DW)→ N→1 仲裁 → accw_* 宽口 =====
// 变宽主口(算子位宽 != ACC_TOP_DW,经 resizer 升宽或降宽)要 AW-only 授权,否则与 resizer 的「AW 握手后才给 W」互等死锁;
//   等宽的口走直通(W 不等 AW),置 0。
//   被 DISABLE_* 裁掉的主口恒 0(其位宽宏在裁剪构建里可能根本没定义)。
`ifndef DISABLE_CONV
localparam [0:0]         XAW_0              = (`AXI_DAT_WIDTH != ACC_TOP_DW);
`else
localparam [0:0]         XAW_0              = 1'b0;
`endif
`ifndef DISABLE_CONVINT8
localparam [0:0]         XAW_1              = (`I8_AXI_DAT_WIDTH != ACC_TOP_DW);
`else
localparam [0:0]         XAW_1              = 1'b0;
`endif
localparam [0:0]         XAW_2              = (`EL_AXI_DAT_WIDTH != ACC_TOP_DW);
localparam [0:0]         XAW_3              = (`MATRIX_AXI_DAT_WIDTH != ACC_TOP_DW);
`ifdef ACC_SLOT4_USED
localparam [0:0]         XAW_4              = (SLOT4_DW != ACC_TOP_DW);
localparam [ACC_NOP-1:0] XBAR_AW_ONLY_AUTOV = {XAW_4, XAW_3, XAW_2, XAW_1, XAW_0};
`else
localparam [ACC_NOP-1:0] XBAR_AW_ONLY_AUTOV = {XAW_3, XAW_2, XAW_1, XAW_0};
`endif
localparam [ACC_NOP-1:0] XBAR_AW_ONLY       = XBAR_AW_ONLY_AUTO ? XBAR_AW_ONLY_AUTOV : XBAR_AW_ONLY_MASK[ACC_NOP-1:0];
axi_xbar_Nto1 #(.N_MST(ACC_NOP), .ID_WIDTH(M_AXI_ID_WIDTH), .DATA_WIDTH(ACC_TOP_DW), .AW_ONLY_GRANT(XBAR_AW_ONLY)) u_data_xbar
(
    .clk(clk_i), .rst_n(rst_n),
    .S_AWID(b_awid[ACC_NOP*M_AXI_ID_WIDTH-1:0]), .S_AWADDR(b_awaddr[ACC_NOP*32-1:0]), .S_AWLEN(b_awlen[ACC_NOP*8-1:0]), .S_AWSIZE(b_awsize[ACC_NOP*3-1:0]), .S_AWBURST(b_awburst[ACC_NOP*2-1:0]), .S_AWLOCK(b_awlock[ACC_NOP-1:0]), .S_AWCACHE(b_awcache[ACC_NOP*4-1:0]), .S_AWPROT(b_awprot[ACC_NOP*3-1:0]), .S_AWQOS(b_awqos[ACC_NOP*4-1:0]), .S_AWVALID(b_awvalid[ACC_NOP-1:0]), .S_AWREADY(b_awready[ACC_NOP-1:0]),
    .S_WDATA(b_wdata[ACC_NOP*ACC_TOP_DW-1:0]), .S_WSTRB(b_wstrb[ACC_NOP*(ACC_TOP_DW/8)-1:0]), .S_WLAST(b_wlast[ACC_NOP-1:0]), .S_WVALID(b_wvalid[ACC_NOP-1:0]), .S_WREADY(b_wready[ACC_NOP-1:0]),
    .S_BID(b_bid[ACC_NOP*M_AXI_ID_WIDTH-1:0]), .S_BRESP(b_bresp[ACC_NOP*2-1:0]), .S_BVALID(b_bvalid[ACC_NOP-1:0]), .S_BREADY(b_bready[ACC_NOP-1:0]),
    .S_ARID(b_arid[ACC_NOP*M_AXI_ID_WIDTH-1:0]), .S_ARADDR(b_araddr[ACC_NOP*32-1:0]), .S_ARLEN(b_arlen[ACC_NOP*8-1:0]), .S_ARSIZE(b_arsize[ACC_NOP*3-1:0]), .S_ARBURST(b_arburst[ACC_NOP*2-1:0]), .S_ARLOCK(b_arlock[ACC_NOP-1:0]), .S_ARCACHE(b_arcache[ACC_NOP*4-1:0]), .S_ARPROT(b_arprot[ACC_NOP*3-1:0]), .S_ARQOS(b_arqos[ACC_NOP*4-1:0]), .S_ARVALID(b_arvalid[ACC_NOP-1:0]), .S_ARREADY(b_arready[ACC_NOP-1:0]),
    .S_RID(b_rid[ACC_NOP*M_AXI_ID_WIDTH-1:0]), .S_RDATA(b_rdata[ACC_NOP*ACC_TOP_DW-1:0]), .S_RRESP(b_rresp[ACC_NOP*2-1:0]), .S_RLAST(b_rlast[ACC_NOP-1:0]), .S_RVALID(b_rvalid[ACC_NOP-1:0]), .S_RREADY(b_rready[ACC_NOP-1:0]),
    .M_AWID(accw_awid), .M_AWADDR(accw_awaddr), .M_AWLEN(accw_awlen), .M_AWSIZE(accw_awsize), .M_AWBURST(accw_awburst), .M_AWLOCK(accw_awlock), .M_AWCACHE(accw_awcache), .M_AWPROT(accw_awprot), .M_AWQOS(accw_awqos), .M_AWVALID(accw_awvalid), .M_AWREADY(accw_awready),
    .M_WDATA(accw_wdata), .M_WSTRB(accw_wstrb), .M_WLAST(accw_wlast), .M_WVALID(accw_wvalid), .M_WREADY(accw_wready),
    .M_BID(accw_bid), .M_BRESP(accw_bresp), .M_BVALID(accw_bvalid), .M_BREADY(accw_bready),
    .M_ARID(accw_arid), .M_ARADDR(accw_araddr), .M_ARLEN(accw_arlen), .M_ARSIZE(accw_arsize), .M_ARBURST(accw_arburst), .M_ARLOCK(accw_arlock), .M_ARCACHE(accw_arcache), .M_ARPROT(accw_arprot), .M_ARQOS(accw_arqos), .M_ARVALID(accw_arvalid), .M_ARREADY(accw_arready),
    .M_RID(accw_rid), .M_RDATA(accw_rdata), .M_RRESP(accw_rresp), .M_RLAST(accw_rlast), .M_RVALID(accw_rvalid), .M_RREADY(accw_rready)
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

assign w128_awlock = accw_awlock; assign w128_awcache = accw_awcache;
assign w128_awprot = accw_awprot; assign w128_awqos = accw_awqos;
assign w128_arlock = accw_arlock; assign w128_arcache = accw_arcache;
assign w128_arprot = accw_arprot; assign w128_arqos = accw_arqos;
// RSZ_OUT_RD_PIPE:加速器主存降位口的读流水深度开关(默认 0 = 严格单笔在途)。
//   +define+RSZ_OUT_RD_PIPE=1 时下游同时挂多笔读,取数往返重叠 —— LLM 构建要开:GPT-2 5.53 tok/s
//   依赖它,不开约慢 15%(docs/from-src-fabric性能缺口-定位与修复.md)。
//   CNN 路不设此宏(PL-DDR 侧 cdc256/dwconv IP 真串行,多笔在途没有收益)。
`ifndef RSZ_OUT_RD_PIPE
`define RSZ_OUT_RD_PIPE 0
`endif
axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(ACC_DW), .M_DW(M_AXI_DATA_WIDTH), .RD_PIPE(`RSZ_OUT_RD_PIPE)) u_rsz_out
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
);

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
axi_width_resizer #(.ID_WIDTH(M_AXI_ID_WIDTH), .S_DW(M_AXI_DATA_WIDTH), .M_DW(DMA_DW), .UP_RD_PIPE(1)) u_dma_wide
(
     .clk_i(clk_i) , .rst_i(rst_i)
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
);

//=================================================================
// 6) 算子 done 中断逻辑。
//=================================================================
// bit w = 窗口 w(按窗口号排,不是数据口号)。
reg  [ACC_NWIN-1:0] acc_op_done_d;
wire [ACC_NWIN-1:0] done_rise = acc_op_done & ~acc_op_done_d;
reg  [ACC_NWIN-1:0] irq_pend_q;
reg  [ACC_NWIN-1:0] irq_en_q;
wire       irq_en_wr = l_accept_wr & (csr_awaddr_i[11:0] == IRQ_EN_OFF);
wire       irq_clr_wr = l_accept_wr & (csr_awaddr_i[11:0] == IRQ_CLR_OFF);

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
