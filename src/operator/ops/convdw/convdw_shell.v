`include "CONV_defines.vh"
//=================================================================
// convdw_shell -- 算子融合(conv 1x1 -> depthwise)的顶层壳:一个 convint8 核 + 一个 depthwise 引擎,
//   共用一个 AXI-Lite 控制口和一个 AXI4 主口。
//
// 谁例化它:gen_acc_top.py 生成的 aivado_acc_flat_fuse.v(当成一个普通算子)、tb/tb_convdw_fuse.v;
//   tb/run_convdw_e2e.sh 把 convint8_pc 的 tb 里的 DUT 换成它来跑。
// 它例化(实例名  模块):
//   u_sync_async_reset  common_misc_sync_async_reset          rst_n → sync_async_rst_n
//   u_top          conv_top            convint8 核,带 fuse_en / fo_* 流输出
//   u_mcif          conv_mcif          conv 的 4 读 1 写 MCIF → 内部 AXI 线 c_*
//   u_dw_csr            dw_csr                    dw 的寄存器文件(生成的,与独立 dw_shell 同一个)
//   u_dw_eng            dw_engine #(K=3, MAX_W=128, DW_LANES=M_AXI_DATA_WIDTH/8)
//   u_dw_rd / u_dw_wr   mcif_rd_1r / mcif_wr_1w   dw 的读 / 写 → 内部 AXI 线 dw_*
//   u_op_xbar           axi_xbar_Nto1 #(N_MST=2)  只合流【读】:从口 0 = conv(c_*),从口 1 = dw(dw_*)
//
// 对外端口 = conv_shell 的端口 + 第二个 CSR 口 dw_S_AXI_* 和第二个完成信号 dw_done_o。
//
// 寄存器:两个 AXI-Lite 窗口,各是一份生成的寄存器文件(布局见 docs/csr/)
//   S_AXI_*     窗口 1(convi8):conv 的 convi8_csr,在 u_top 里;done_o = 它的 STATUS.done
//   dw_S_AXI_*  窗口 5(dw):u_dw_csr;dw_done_o = 它的 STATUS.done
//   dw 的 mode.route 选工作方式,整次调用期间必须不变:
//     route = 0            只跑 conv。写通道归 conv。
//     route.fuse_en = 1    融合:conv 的输出经 fo_* 流直接进 dw_engine,不落 DRAM。写通道归 dw,
//                          conv 的 AW/W 在壳里被吞掉、B 在壳里造;整组完成看 dw 的 STATUS.done。
//     route.dw_solo = 1    dw 独立跑,输入从 DRAM 读。写通道归 dw,conv 的写口被钉住。
//   读通道在三种方式下都经 u_op_xbar。
//   两个窗口各报各的 done,中断位 = 窗口号,done_o 不按 route 切换。
//
// 时钟 / 复位:只有 clk;rst_n 经 u_sync_async_reset 得到 sync_async_rst_n,本壳所有子模块和寄存器都用后者
//   (含 u_op_xbar 与 fuse_sink_b_pending)。
//
// ⚠ 本文件多处【先用后声明】(fuse_en、fo_*、dw_wr_own、dw_done、c_*、xb_*_nc、dw_* 的 AXI 线):
//   找声明要往文件后面找。
//
// 文件分段:
//   1. 内部线声明(conv 的 MCIF 请求/应答)
//   2. 复位同步
//   3. conv 核 u_top
//   4. conv 的 MCIF u_mcif → c_*
//   5. 读合流 u_op_xbar
//   6. depthwise 侧:u_dw_csr + u_dw_eng + u_dw_rd / u_dw_wr
//   7. 写通道静态 mux + 融合时吞掉 conv 的写
//
//=== 结构与取舍 ==================================================
// 本壳由 conv_shell.v 【程序化派生】(不手抄 500 行端口,避免位宽 / 漏连这类静默错),
//   派生只做四类机械改动,每步 iverilog 编译校验;配方与依据见 docs/archive/交接-MobileNetV2-2026-09-08.md §8.11。
//   ⚠ 派生的正则只能改【端口连接】.M_AXI_X(M_AXI_X),不能碰【参数覆盖】
//     .M_AXI_ID_WIDTH(...) / .M_AXI_DATA_WIDTH(...)(改成 c_* 时 iverilog 报 "Unable to bind parameter c_ID_WIDTH")。
//
// 为什么"替换"而不是"新增":独立的融合算子要再复制一套 1x1 通路,OOC 综合
//   79,352 LUT / 1,120 DSP -> 整片 DSP 93.8%,布不下。本模块替换
//   conv_shell + dw_shell,阵列只有一套,面积基本中性。
//
// 对外端口与 conv_shell 的 INT8 档完全一致(含 mem0_* / mem1_*),【只有一个 M_AXI】:
//   gen_acc_top.py 的 N=len(ops) 要求每算子一个主口,所以内部用
//   axi_xbar_Nto1 #(N_MST=2) 把 conv 的 MCIF(从口 0)与 dw 的 mcif(从口 1)的【读】合流
//   (写不经它,走 7 段的静态 mux,原因写在 5 段)。
//   那个 crossbar 正是加速器顶层在用的同一个(生成的两份顶层 N_MST=5/6,手工那份 4 或 5),
//   带 in-order ID FIFO(见 axi_xbar_Nto1.v)。
//
// 只看 conv 一侧时(route = 0),本壳与 conv_shell 功能一致:conv 的 MCIF 改接内部线 c_*、经 xbar 出去,
//   合流接线由 convint8 端到端 tb 逐字节对照 conv_shell;dw 侧(dw 的寄存器 → dw_engine → 两个 MCIF)在此之上。
//=================================================================

/*
This is the TOP module.
AXI-lite for the register
AXI-full channels for the data flow.

***********       ***********       **********
*         *  AXI  *  CNN    *==dat==*        *
*   ARM   *-------* module  *===wt==*          *
*         * lite  *         *===bn==*  DDR   *
*         *       *         *       *        *
*         *       *         *       *        *
***********       ***********       **********
*/
module convdw_shell #
(
    parameter M_AXI_ID_WIDTH        = 4,                                         // 4, Datawith= Feature; for Input image or bias or resadder
    parameter CONVINT8_TOUT_FOR_AXI = `Tout,                                     // 默认=全局Tout;per-op 时由上层覆盖,与下方 CONVINT8_TOUT 同源
    parameter M_AXI_DATA_WIDTH      = `I8_DAT_DW * CONVINT8_TOUT_FOR_AXI * `Tb,  // INT8 算子对外物理总线 = 8*Tout(紧密,不传0)
    parameter SRAM_AW               = `ACC_SRAM_AW,                              // 本壳没有用到
    // INT8 conv 阵列尺寸 Tout —— 独立模块参数,默认 = 全局 `Tout(=8),可外部覆盖。
    // 透传给 conv_top 的 TOUT,使 INT8 算子可用与全局 `Tout 不同的 Tout。
    parameter CONVINT8_TOUT = `Tout,  // 传给 u_top 的 TOUT
    // INT8 conv 阵列输入并行度 Tin —— 独立模块参数,默认 = 全局 `base_Tin(=16),可外部覆盖。
    // 透传给 conv_top 的 TIN,使 INT8 算子可用 per-op Tin。约束 Tout<=Tin<=2*Tout。
    parameter CONVINT8_TIN = `base_Tin,  // 传给 u_top 的 TIN
    // INT8 conv 片上缓存容量 —— 独立模块参数(每算子可设),透传给 conv_top。
    //   CONVINT8_DAT_BRAM_NUM    : 激活 BRAM 块数(自由旋钮,默认全局 `DAT_BRAM_NUM=1)。
    //   CONVINT8_DAT_BUF_LOG2BITS: 激活总位预算 log2(默认 20 → (1<<20)=256Kb,与原宏一致)。
    //   CONVINT8_WT_BUF_LOG2BITS : 权重总位预算 log2(默认 20)。WT_BRAM_NUM 仍由 TOUT 推导,非旋钮。
    parameter CONVINT8_DAT_BRAM_NUM = `DAT_BRAM_NUM,  // 传给 u_top 的 DAT_BRAM_NUM
    // CI8_DAT_BUF_L2B:激活缓存位预算 build 时可覆盖,不定义则是 20。
    //   默认 (1<<20)=1Mbit=128KB。算子没有空间分块,一层的输入平面必须整个进缓存:
    //   VGG16/ResNet20 是 CIFAR 32x32(最大约 65KB),默认够用;
    //   MobileNetV2 是 224x224,stem 输入 224*224*32=1.6MB,默认放不下 → conv 等不到数据 → [ci8 TIMEOUT]。
    //   ZU9EG 有 912 个 BRAM tile(32.8Mbit),当前 CNN build 只用 109 个(12%),余量很大:
    //   -verilog_define CI8_DAT_BUF_L2B=24 → 16Mbit=2MB(约 +445 tile,合计约 58%),stem 和
    //   最大中间激活(1.15MB)都装得下。⚠该 build 的 100MHz 是靠 retiming+phys_opt 收在
    //   WNS +0.056ns 的,加大 BRAM 会增加布线拥塞,收不收敛要看综合结果。
`ifdef CI8_DAT_BUF_L2B
    parameter CONVINT8_DAT_BUF_LOG2BITS = `CI8_DAT_BUF_L2B,  // 宏 CI8_DAT_BUF_L2B 覆盖激活缓存位数的 log2
`else
    parameter CONVINT8_DAT_BUF_LOG2BITS = 20,                // 默认 2^20 位 = 128KB
`endif
    // 权重 buffer 随 Tout 缩放。per_cog(一输出组权重)=CHIN_max×9×Tout,Tout32=512×9×32=147456
    //   > 2^20/8=128KB → CHIN=512 层(L8+)一组权重装不下=L8-L12 错。Tout32 需 2^21=256KB。Tout16=73728 fit 不变。
`ifdef WT_BUF_LOG2_OVR
    parameter CONVINT8_WT_BUF_LOG2BITS = `WT_BUF_LOG2_OVR,                              // 可覆盖:批处理/权重驻留用更大权重缓存(如 23=1MB)
`else
    parameter CONVINT8_WT_BUF_LOG2BITS = (`Tout <= 16) ? 20 : (`Tout <= 32) ? 21 : 22,  // 权重缓存位数的 log2,按 Tout 取 20 / 21 / 22
`endif
    // 真parameter化(2026-07):壳级数值参数,默认挂私有宏,向下传给 conv_top / MCIF。
    parameter I8_DAT_DW          = `I8_DAT_DW,          // INT8 激活位宽(8)
    parameter Tb                 = `Tb,                 // 批维并行份数,恒 1
    parameter AXI_DAT_WIDTH      = `AXI_DAT_WIDTH,      // conv 核内部宽(16*Tout):mem1、BN / ResAdd 读回包用它
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN  // MCIF 包里拍数-1 字段的位宽(7)
)
(
    input                                    clk,               // 时钟
    input                                    rst_n,             // 复位,低有效

    // ---- 窗口 1:conv 的 CSR(convi8_csr,在 u_top 里)----
    input wire                               S_AXI_AWVALID,     // 写地址通道:有效
    output wire                              S_AXI_AWREADY,     // 写地址通道:就绪
    input wire  [31:0]                       S_AXI_AWADDR,      // 窗口内偏移
    input wire  [31:0]                       S_AXI_WDATA,       // 写数据通道:数据
    input wire                               S_AXI_WVALID,      // 写数据通道:有效
    output wire                              S_AXI_WREADY,      // 写数据通道:就绪
    input wire  [3:0]                        S_AXI_WSTRB,       // 忽略,一律整字写
    output wire [1:0]                        S_AXI_BRESP,       // 恒 OKAY
    output wire                              S_AXI_BVALID,      // 写响应通道:有效
    input wire                               S_AXI_BREADY,      // 写响应通道:就绪
    input wire                               S_AXI_ARVALID,     // 读地址通道:有效
    output wire                              S_AXI_ARREADY,     // 读地址通道:就绪
    input wire  [31:0]                       S_AXI_ARADDR,      // 窗口内偏移
    output wire [31:0]                       S_AXI_RDATA,       // 读数据,映射外读 0
    output wire [1:0]                        S_AXI_RRESP,       // 恒 OKAY
    output wire                              S_AXI_RVALID,      // 读数据通道:有效
    input wire                               S_AXI_RREADY,      // 读数据通道:就绪

    // ---- 窗口 5:dw 的 CSR(u_dw_csr)----
    input wire                               dw_S_AXI_AWVALID,  // 写地址通道:有效
    output wire                              dw_S_AXI_AWREADY,  // 写地址通道:就绪
    input wire  [31:0]                       dw_S_AXI_AWADDR,   // 窗口内偏移
    input wire  [31:0]                       dw_S_AXI_WDATA,    // 写数据通道:数据
    input wire                               dw_S_AXI_WVALID,   // 写数据通道:有效
    output wire                              dw_S_AXI_WREADY,   // 写数据通道:就绪
    input wire  [3:0]                        dw_S_AXI_WSTRB,    // 忽略,一律整字写
    output wire [1:0]                        dw_S_AXI_BRESP,    // 恒 OKAY
    output wire                              dw_S_AXI_BVALID,   // 写响应通道:有效
    input wire                               dw_S_AXI_BREADY,   // 写响应通道:就绪
    input wire                               dw_S_AXI_ARVALID,  // 读地址通道:有效
    output wire                              dw_S_AXI_ARREADY,  // 读地址通道:就绪
    input wire  [31:0]                       dw_S_AXI_ARADDR,   // 窗口内偏移
    output wire [31:0]                       dw_S_AXI_RDATA,    // 读数据,映射外读 0
    output wire [1:0]                        dw_S_AXI_RRESP,    // 恒 OKAY
    output wire                              dw_S_AXI_RVALID,   // 读数据通道:有效
    input wire                               dw_S_AXI_RREADY,   // 读数据通道:就绪

    // revised by chengquan
    input                                    model_sw,          // 顶层 0x400 的 model_sw_q,只透传给 u_top
    // ============================================================
    // 私有 SRAM 口,口名与 conv_shell 相同(mem0 激活 / mem1 权重);生成的顶层把它们接到 acc_mem6 / acc_mem7
    //   (gui/ops_builtin.json 的 gen.mems[].port),与 FP 档 conv 的 acc_mem0 / acc_mem1 各占独立的物理口。
    // ============================================================
    // ACC MEM6: 128(W) x 4096(D) —— ConvInt8 激活 SRAM
    // ============================================================
    input                                    mem0_wen,          // 来自 u_acc_mmio,接 conv 核的 mem0 口
    input       [11:0]                       mem0_waddr,        // 项地址(4096 项)
    input       [CONVINT8_TIN*I8_DAT_DW-1:0] mem0_wdata,        // INT8 激活 SRAM:CONVINT8_TIN*8(Tin16→128,Tin32→256)
    input                                    mem0_ren,          // 来自 u_acc_mmio,接 conv 核的 mem0 口
    input       [11:0]                       mem0_raddr,        // 项地址(4096 项)
    output      [CONVINT8_TIN*I8_DAT_DW-1:0] mem0_rdata,        // 读回一项,给 u_acc_mmio

    // ============================================================
    // ACC MEM7(权重): 宽度 = AXI_DAT_WIDTH(=16*Tout). 原写死128(Tout8巧合)
    // ============================================================
    input                                    mem1_wen,          // 来自 u_acc_mmio,接 conv 核的 mem1 口
    input       [12:0]                       mem1_waddr,        // 项地址(8192 项)
    input       [AXI_DAT_WIDTH-1:0]          mem1_wdata,        // 一项数据,AXI_DAT_WIDTH 位
    input                                    mem1_ren,          // 来自 u_acc_mmio,接 conv 核的 mem1 口
    input       [12:0]                       mem1_raddr,        // 项地址(8192 项)
    output      [AXI_DAT_WIDTH-1:0]          mem1_rdata,        // 读回一项,给 u_acc_mmio

    // AXI to Mem for Input image or bias or resadder
    output      [M_AXI_ID_WIDTH-1:0]         M_AXI_AWID,        // 静态写 mux:dw_wr_own ? dw : conv
    output      [32-1:0]                     M_AXI_AWADDR,      // 静态写 mux:dw_wr_own ? dw : conv
    output      [7:0]                        M_AXI_AWLEN,       // 高位补零,低位走静态写 mux
    output      [2:0]                        M_AXI_AWSIZE,      //=clogb2((M_AXI_DATA_WIDTH/8)-1);
    output      [1:0]                        M_AXI_AWBURST,     //=2'b01;
    output                                   M_AXI_AWLOCK,      // 1'b0;
    output      [3:0]                        M_AXI_AWCACHE,     //=4'b10
    output      [2:0]                        M_AXI_AWPROT,      //=3'h0;
    output      [3:0]                        M_AXI_AWQOS,       //=4'h0;
    output                                   M_AXI_AWVALID,     // 写地址通道:有效
    input                                    M_AXI_AWREADY,     // 写地址通道:就绪
    output      [M_AXI_DATA_WIDTH-1:0]       M_AXI_WDATA,       // 静态写 mux:dw_wr_own ? dw : conv
    output      [M_AXI_DATA_WIDTH/8-1:0]     M_AXI_WSTRB,       // 静态写 mux:dw_wr_own ? dw : conv
    output                                   M_AXI_WLAST,       // 静态写 mux:dw_wr_own ? dw : conv
    output                                   M_AXI_WVALID,      // 写数据通道:有效
    input                                    M_AXI_WREADY,      // 写数据通道:就绪
    input       [M_AXI_ID_WIDTH-1:0]         M_AXI_BID,         // ignore
    input       [1:0]                        M_AXI_BRESP,       // [1] 为 1 进 bus_err
    input                                    M_AXI_BVALID,      // Bvalid and Bread means a a write response.
    output                                   M_AXI_BREADY,      // Bvalid and Bread means a a write response.
    output      [M_AXI_ID_WIDTH-1:0]         M_AXI_ARID,        // u_op_xbar 打标签:{来源口(0 conv / 1 dw), 原 ARID 低位}
    output      [32-1:0]                     M_AXI_ARADDR,      // u_op_xbar 固定优先级选出:conv 先,dw 后
    output      [7:0]                        M_AXI_ARLEN,       // u_op_xbar 整根驱动,两个从口已补高位零
    output      [2:0]                        M_AXI_ARSIZE,      //=clogb2((M_AXI_DATA_WIDTH/8)-1);
    output      [1:0]                        M_AXI_ARBURST,     //=2'b01;
    output                                   M_AXI_ARLOCK,      //=1'b0;
    output      [3:0]                        M_AXI_ARCACHE,     //=4'b10;
    output      [2:0]                        M_AXI_ARPROT,      //=3'h0;
    output      [3:0]                        M_AXI_ARQOS,       //=4'h0;
    output                                   M_AXI_ARVALID,     // 读地址通道:有效
    input                                    M_AXI_ARREADY,     // 读地址通道:就绪
    input       [M_AXI_ID_WIDTH-1:0]         M_AXI_RID,         // u_op_xbar 不看,按发出顺序路由 R
    input       [M_AXI_DATA_WIDTH-1:0]       M_AXI_RDATA,       // 经 u_op_xbar 广播给两个从口
    input       [1:0]                        M_AXI_RRESP,       // [1] 为 1 进 bus_err
    input                                    M_AXI_RLAST,       // 读数据通道:突发的最后一拍
    input                                    M_AXI_RVALID,      // 读数据通道:有效
    output                                   M_AXI_RREADY,      // 读数据通道:就绪

    output                                   done_o,            // 窗口 1 的 STATUS.done(conv)
    output                                   dw_done_o          // 窗口 5 的 STATUS.done(dw)
);

// 主口的读 / 写响应出错:R 或 B 握手那一拍 RESP[1] = 1(SLVERR / DECERR);conv 和 dw 两个 CSR 各在自己 busy 期间 锁进 STATUS.berr。
wire bus_err = (M_AXI_RVALID & M_AXI_RREADY & M_AXI_RRESP[1]) | (M_AXI_BVALID & M_AXI_BREADY & M_AXI_BRESP[1]);


//=== 1. 内部线声明:conv 的 MCIF 请求/应答 ======================================
// rd CMD to MCIF (Conv_dma dat)
wire                                Conv2mcif_dat_rd_req_vld;
wire                                Conv2mcif_dat_rd_req_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] Conv2mcif_dat_rd_req_pkt;

// rd response from MCIF (Conv_dma dat)
wire                        mcif2Conv_dat_rd_resp_vld;
wire                        mcif2Conv_dat_rd_resp_rdy;
wire [M_AXI_DATA_WIDTH-1:0] mcif2Conv_dat_rd_resp_pkt;
wire                        Conv2mcif_dat_rd_fifo_pop;

// rd CMD to MCIF (Conv_dma wt)
wire                                Conv2mcif_wt_rd_req_vld;
wire                                Conv2mcif_wt_rd_req_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] Conv2mcif_wt_rd_req_pkt;

// rd response from MCIF (Conv_dma wt)
wire                        mcif2Conv_wt_rd_resp_vld;
wire                        mcif2Conv_wt_rd_resp_rdy;
wire [M_AXI_DATA_WIDTH-1:0] mcif2Conv_wt_rd_resp_pkt;
wire                        Conv2mcif_wt_rd_fifo_pop;

// write path to MCIF (CONV)
wire Conv2mcif_wr_req_vld;
wire Conv2mcif_wr_req_rdy;
wire [2+log2_AXI_BURST_LEN+32+M_AXI_DATA_WIDTH-1:0] Conv2mcif_wr_req_pkt;
wire Conv2mcif_wr_rsp_complete;

//////////////////////////////
// rd CMD to MCIF (ConvBN)
wire                                ConvBN2mcif_rd_req_vld;
wire                                ConvBN2mcif_rd_req_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] ConvBN2mcif_rd_req_pkt;

// rd response from MCIF (ConvBN)
wire                     mcif2ConvBN_rd_resp_vld;
wire                     mcif2ConvBN_rd_resp_rdy;
wire [AXI_DAT_WIDTH-1:0] mcif2ConvBN_rd_resp_pkt;
wire                     ConvBN2mcif_rd_fifo_pop;

//////////////////////////////////////////////////////////////////
// rd CMD to MCIF (ConvResAdd)
wire                                ConvResAdd2mcif_rd_req_vld;
wire                                ConvResAdd2mcif_rd_req_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] ConvResAdd2mcif_rd_req_pkt;

// rd response from MCIF (ConvResAdd)
wire                     mcif2ConvResAdd_rd_resp_vld;
wire                     mcif2ConvResAdd_rd_resp_rdy;
wire [AXI_DAT_WIDTH-1:0] mcif2ConvResAdd_rd_resp_pkt;
wire                     ConvResAdd2mcif_rd_fifo_pop;

// (Elementwise / Matrix 数据口信号已全部删除:本单算子顶层只接 Conv 专用 MCIF)

//=== 2. 复位同步 ===============================================================
wire sync_async_rst_n;
common_misc_sync_async_reset u_sync_async_reset
(
    .clk              (clk),
    .rst_n            (rst_n),
    .sync_async_rst_n (sync_async_rst_n)
);

// Conv 写完成 / 读响应别名(接 conv_top 实例)
wire                     Conv_AXI_wr_done = Conv2mcif_wr_rsp_complete;
wire [AXI_DAT_WIDTH-1:0] Conv_dat_rd_resp_pkt;
wire                     Conv_dat_rd_req_rdy = Conv2mcif_dat_rd_req_rdy;
wire                     Conv_dat_rd_resp_vld = mcif2Conv_dat_rd_resp_vld;
assign Conv_dat_rd_resp_pkt = mcif2Conv_dat_rd_resp_pkt;

//=== 3. conv 核 u_top ==================================================
// final_Conv_done_o 接着核的同名输出,本壳里没有读者(tb 按层次路径看它)。
wire final_Conv_done_o;

conv_top #(
    .PREC               ("INT8"),
    .TOUT               (CONVINT8_TOUT),
    .TIN                (CONVINT8_TIN),
    .DAT_BRAM_NUM       (CONVINT8_DAT_BRAM_NUM),
    .DAT_BUF_LOG2BITS   (CONVINT8_DAT_BUF_LOG2BITS),
    .WT_BUF_LOG2BITS    (CONVINT8_WT_BUF_LOG2BITS),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN)
) u_top
(
    // 融合分叉口:本壳接的是真的 —— fuse_en 来自 dw 的 mode.route,fo_* 这条流直接进 u_dw_eng 的流输入口
    //   (独立算子壳 conv_shell 里这组口恒 tie-off,输出恒走 DRAM)。
    //   fo_vld / fo_dat 由 conv 核给,fo_rdy 由 dw_engine 的行信用给;三根线的声明在 6 段。
    //   ⚠ 必须显式连,悬空在仿真里是 z(总账 §9.7)。
    .fuse_en                         (fuse_en),
    .fo_vld                          (fo_vld),
    .fo_dat                          (fo_dat),
    .fo_rdy                          (fo_rdy),
    .clk                             (clk),
    .rst_n                           (sync_async_rst_n),

    // CSR(窗口 1,直通 u_top 里的 u_csr)
    .S_AXI_AWVALID                   (S_AXI_AWVALID),
    .S_AXI_AWREADY                   (S_AXI_AWREADY),
    .S_AXI_AWADDR                    (S_AXI_AWADDR),
    .S_AXI_WDATA                     (S_AXI_WDATA),
    .S_AXI_WVALID                    (S_AXI_WVALID),
    .S_AXI_WREADY                    (S_AXI_WREADY),
    .S_AXI_WSTRB                     (S_AXI_WSTRB),
    .S_AXI_BRESP                     (S_AXI_BRESP),
    .S_AXI_BVALID                    (S_AXI_BVALID),
    .S_AXI_BREADY                    (S_AXI_BREADY),
    .S_AXI_ARVALID                   (S_AXI_ARVALID),
    .S_AXI_ARREADY                   (S_AXI_ARREADY),
    .S_AXI_ARADDR                    (S_AXI_ARADDR),
    .S_AXI_RDATA                     (S_AXI_RDATA),
    .S_AXI_RRESP                     (S_AXI_RRESP),
    .S_AXI_RVALID                    (S_AXI_RVALID),
    .S_AXI_RREADY                    (S_AXI_RREADY),
    .done_o                          (done_o),
    .bus_err_i                       (bus_err),

    // rd CMD to MCIF (dat)
    .dma2mcif_dat_rd_req_vld         (Conv2mcif_dat_rd_req_vld),
    .dma2mcif_dat_rd_req_rdy         (Conv_dat_rd_req_rdy),
    .dma2mcif_dat_rd_req_pkt         (Conv2mcif_dat_rd_req_pkt),

    // rd response from MCIF (dat)
    .mcif2dma_dat_rd_resp_vld        (Conv_dat_rd_resp_vld),
    .mcif2dma_dat_rd_resp_rdy        (mcif2Conv_dat_rd_resp_rdy),
    .mcif2dma_dat_rd_resp_pkt        (Conv_dat_rd_resp_pkt),
    .dma2mcif_dat_rd_fifo_pop        (Conv2mcif_dat_rd_fifo_pop),

    // rd CMD to MCIF (wt)
    .dma2mcif_wt_rd_req_vld          (Conv2mcif_wt_rd_req_vld),
    .dma2mcif_wt_rd_req_rdy          (Conv2mcif_wt_rd_req_rdy),
    .dma2mcif_wt_rd_req_pkt          (Conv2mcif_wt_rd_req_pkt),

    // rd response from MCIF (wt)
    .mcif2dma_wt_rd_resp_vld         (mcif2Conv_wt_rd_resp_vld),
    .mcif2dma_wt_rd_resp_rdy         (mcif2Conv_wt_rd_resp_rdy),
    .mcif2dma_wt_rd_resp_pkt         (mcif2Conv_wt_rd_resp_pkt),
    .dma2mcif_wt_rd_fifo_pop         (Conv2mcif_wt_rd_fifo_pop),

    //////////////////////////////////////////////////

    // rd CMD to MCIF (ConvBN)
    .Activation_BN2mcif_rd_req_vld   (ConvBN2mcif_rd_req_vld),
    .Activation_BN2mcif_rd_req_rdy   (ConvBN2mcif_rd_req_rdy),
    .Activation_BN2mcif_rd_req_pkt   (ConvBN2mcif_rd_req_pkt),

    // rd response from MCIF (ConvBN)
    .mcif2Activation_BN_rd_resp_vld  (mcif2ConvBN_rd_resp_vld),
    .mcif2Activation_BN_rd_resp_rdy  (mcif2ConvBN_rd_resp_rdy),
    .mcif2Activation_BN_rd_resp_pkt  (mcif2ConvBN_rd_resp_pkt),
    .Activation2mcif_BN_rd_fifo_pop  (ConvBN2mcif_rd_fifo_pop),

    // rd CMD to MCIF (ConvResAdd)
    .Activation_ResAdd2mcif_rd_req_vld (ConvResAdd2mcif_rd_req_vld),
    .Activation_ResAdd2mcif_rd_req_rdy (ConvResAdd2mcif_rd_req_rdy),
    .Activation_ResAdd2mcif_rd_req_pkt (ConvResAdd2mcif_rd_req_pkt),

    // rd response from MCIF (ConvResAdd)
    .mcif2Activation_ResAdd_rd_resp_vld (mcif2ConvResAdd_rd_resp_vld),
    .mcif2Activation_ResAdd_rd_resp_rdy (mcif2ConvResAdd_rd_resp_rdy),
    .mcif2Activation_ResAdd_rd_resp_pkt (mcif2ConvResAdd_rd_resp_pkt),
    .Activation2mcif_ResAdd_rd_fifo_pop (ConvResAdd2mcif_rd_fifo_pop),

    // write path to MCIF
    .Activation2mcif_wr_req_vld      (Conv2mcif_wr_req_vld),
    .Activation2mcif_wr_req_rdy      (Conv2mcif_wr_req_rdy),
    .Activation2mcif_wr_req_pkt      (Conv2mcif_wr_req_pkt),
    .Activation2mcif_wr_rsp_complete (Conv_AXI_wr_done),

    .final_Conv_done_o               (final_Conv_done_o),

    // revised by chengquan
    .model_sw                        (model_sw),

    // ============================================================
    // MEM0: 256(W) x 4096(D)
    // ============================================================
    .mem0_wen                        (mem0_wen),
    .mem0_waddr                      (mem0_waddr),
    .mem0_wdata                      (mem0_wdata),
    .mem0_ren                        (mem0_ren),
    .mem0_raddr                      (mem0_raddr),
    .mem0_rdata                      (mem0_rdata),

    // ============================================================
    // MEM1: 128(W) x 8192(D)
    // ============================================================
    .mem1_wen                        (mem1_wen),
    .mem1_waddr                      (mem1_waddr),
    .mem1_wdata                      (mem1_wdata),
    .mem1_ren                        (mem1_ren),
    .mem1_raddr                      (mem1_raddr),
    .mem1_rdata                      (mem1_rdata)
);


//=== 4. conv 的 MCIF u_mcif → 内部 AXI 线 c_* =============================
// Conv 专用 MCIF(4 读 + 1 写,无复用、无 tie-0):rd0=dat rd1=wt rd2=ResAdd rd3=BN,wr0=Conv写。
// AXI 侧不直接出片:读通道 c_AR* / c_R* 去 5 段的 u_op_xbar 从口 0,写通道 c_AW* / c_W* / c_B* 去 7 段的 mux。
conv_mcif #
(
    .M_AXI_ID_WIDTH     (M_AXI_ID_WIDTH),
    .M_AXI_DATA_WIDTH   (M_AXI_DATA_WIDTH),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN)
)u_mcif
(
    .clk              (clk),
    .rst_n            (sync_async_rst_n),

    // rd0 = dat
    .rd_req_vld0      (Conv2mcif_dat_rd_req_vld),
    .rd_req_rdy0      (Conv2mcif_dat_rd_req_rdy),
    .rd_req_pkt0      (Conv2mcif_dat_rd_req_pkt),
    .rd_resp_vld0     (mcif2Conv_dat_rd_resp_vld),
    .rd_resp_rdy0     (mcif2Conv_dat_rd_resp_rdy),
    .rd_resp_pkt0     (mcif2Conv_dat_rd_resp_pkt),
    .rd_fifo_pop0     (Conv2mcif_dat_rd_fifo_pop),

    // rd1 = wt
    .rd_req_vld1      (Conv2mcif_wt_rd_req_vld),
    .rd_req_rdy1      (Conv2mcif_wt_rd_req_rdy),
    .rd_req_pkt1      (Conv2mcif_wt_rd_req_pkt),
    .rd_resp_vld1     (mcif2Conv_wt_rd_resp_vld),
    .rd_resp_rdy1     (mcif2Conv_wt_rd_resp_rdy),
    .rd_resp_pkt1     (mcif2Conv_wt_rd_resp_pkt),
    .rd_fifo_pop1     (Conv2mcif_wt_rd_fifo_pop),

    // rd2 = ResAdd
    .rd_req_vld2      (ConvResAdd2mcif_rd_req_vld),
    .rd_req_rdy2      (ConvResAdd2mcif_rd_req_rdy),
    .rd_req_pkt2      (ConvResAdd2mcif_rd_req_pkt),
    .rd_resp_vld2     (mcif2ConvResAdd_rd_resp_vld),
    .rd_resp_rdy2     (mcif2ConvResAdd_rd_resp_rdy),
    .rd_resp_pkt2     (mcif2ConvResAdd_rd_resp_pkt),
    .rd_fifo_pop2     (ConvResAdd2mcif_rd_fifo_pop),

    // rd3 = BN
    .rd_req_vld3      (ConvBN2mcif_rd_req_vld),
    .rd_req_rdy3      (ConvBN2mcif_rd_req_rdy),
    .rd_req_pkt3      (ConvBN2mcif_rd_req_pkt),
    .rd_resp_vld3     (mcif2ConvBN_rd_resp_vld),
    .rd_resp_rdy3     (mcif2ConvBN_rd_resp_rdy),
    .rd_resp_pkt3     (mcif2ConvBN_rd_resp_pkt),
    .rd_fifo_pop3     (ConvBN2mcif_rd_fifo_pop),

    // wr0 = Conv 写回
    .wr_req_vld0      (Conv2mcif_wr_req_vld),
    .wr_req_rdy0      (Conv2mcif_wr_req_rdy),
    .wr_req_pkt0      (Conv2mcif_wr_req_pkt),
    .wr_rsp_complete0 (Conv2mcif_wr_rsp_complete),

    // AW channel
    .M_AXI_AWID       (c_AWID),
    .M_AXI_AWADDR     (c_AWADDR),
    .M_AXI_AWLEN      (c_AWLEN_i),
    .M_AXI_AWSIZE     (c_AWSIZE),   //=clogb2((`HBM_AXI_DATA_WIDTH/8)-1);
    .M_AXI_AWBURST    (c_AWBURST),  //=2'b01;
    .M_AXI_AWLOCK     (c_AWLOCK),   // 1'b0;
    .M_AXI_AWCACHE    (c_AWCACHE),  //=4'b10
    .M_AXI_AWPROT     (c_AWPROT),   //=3'h0;
    .M_AXI_AWQOS      (c_AWQOS),    //=4'h0;
    .M_AXI_AWVALID    (c_AWVALID),
    .M_AXI_AWREADY    (c_AWREADY),

    // Wr channel
    .M_AXI_WDATA      (c_WDATA),
    .M_AXI_WSTRB      (c_WSTRB),
    .M_AXI_WLAST      (c_WLAST),
    .M_AXI_WVALID     (c_WVALID),
    .M_AXI_WREADY     (c_WREADY),
    .M_AXI_BID        (c_BID),      // ignore
    .M_AXI_BRESP      (c_BRESP),    // ignore
    .M_AXI_BVALID     (c_BVALID),   // Bvalid and Bread means a a write response.
    .M_AXI_BREADY     (c_BREADY),   // Bvalid and Bread means a a write response.

    // AR channel
    .M_AXI_ARID       (c_ARID),
    .M_AXI_ARADDR     (c_ARADDR),
    .M_AXI_ARLEN      (c_ARLEN_i),
    .M_AXI_ARSIZE     (c_ARSIZE),   //=clogb2((`HBM_AXI_DATA_WIDTH/8)-1);
    .M_AXI_ARBURST    (c_ARBURST),  //=2'b01;
    .M_AXI_ARLOCK     (c_ARLOCK),   //=1'b0;
    .M_AXI_ARCACHE    (c_ARCACHE),  //=4'b10;
    .M_AXI_ARPROT     (c_ARPROT),   //=3'h0;
    .M_AXI_ARQOS      (c_ARQOS),    //=4'h0;
    .M_AXI_ARVALID    (c_ARVALID),
    .M_AXI_ARREADY    (c_ARREADY),

    // Rd channel
    .M_AXI_RID        (c_RID),
    .M_AXI_RDATA      (c_RDATA),
    .M_AXI_RRESP      (c_RRESP),    // ignore
    .M_AXI_RLAST      (c_RLAST),
    .M_AXI_RVALID     (c_RVALID),
    .M_AXI_RREADY     (c_RREADY)
);

// ⚠ 这里【不要】加 conv_shell 里那种高位补零:
//     assign M_AXI_AWLEN[7:log2_AXI_BURST_LEN] = 0;
//     assign M_AXI_ARLEN[7:log2_AXI_BURST_LEN] = 0;
//   单算子壳里 conv 的 MCIF 只驱动 LEN 低位,由壳补高位。融合壳不一样:
//     AWLEN 由 7 段的静态写 mux 整根驱动(assign M_AXI_AWLEN = {0, dw_wr_own ? dw_AWLEN_i : c_AWLEN_i});
//     ARLEN 由 u_op_xbar 整根驱动(两个从口在 S_ARLEN 上已各自补过零)。
//   再补零就是【双驱动】。Vivado 的说法是 'connected to at least one constant driver
//   which has been preserved, other driver is ignored' —— GND 赢,crossbar 那根被【丢掉】。
//   突发长度 <=128 时恰好无害(ARLEN[7] 本来恒 0),iverilog 照过、综合也只是 CRITICAL WARNING
//   不是 ERROR —— 正因为「两个驱动碰巧不冲突」最难发现:突发拉长到 >128 拍时长度位被静默清零,读回来的是错数据。


//=== 5. 读合流 u_op_xbar ======================================================
// conv 的 MCIF(从口 0,c_*)+ dw 的 mcif_rd_1r(从口 1,dw_*)的【读通道】-> 对外 M_AXI 的 AR / R。
//   写通道不经它:从口侧写输入全接 0,主口侧写输出不接,见实例里的 注释。
//   ⚠ 没用到的从口输入必须【显式接常数】:悬空在仿真里是 z,会静默改变仲裁行为(总账 §9.7)。
//=================================================================
wire [M_AXI_ID_WIDTH-1:0]     c_AWID, c_BID, c_ARID, c_RID;
wire [31:0]                   c_AWADDR, c_ARADDR;
wire [log2_AXI_BURST_LEN-1:0] c_AWLEN_i, c_ARLEN_i;
wire [2:0]                    c_AWSIZE, c_AWPROT, c_ARSIZE, c_ARPROT;
wire [1:0]                    c_AWBURST, c_BRESP, c_ARBURST, c_RRESP;
wire                          c_AWLOCK, c_ARLOCK;
wire [3:0]                    c_AWCACHE, c_AWQOS, c_ARCACHE, c_ARQOS;
wire                          c_AWVALID, c_AWREADY, c_WLAST, c_WVALID, c_WREADY;
wire                          c_BVALID, c_BREADY, c_ARVALID, c_ARREADY;
wire                          c_RLAST, c_RVALID, c_RREADY;
wire [M_AXI_DATA_WIDTH-1:0]   c_WDATA, c_RDATA;
wire [M_AXI_DATA_WIDTH/8-1:0] c_WSTRB;

axi_xbar_Nto1 #(.N_MST(2), .ID_WIDTH(M_AXI_ID_WIDTH), .DATA_WIDTH(M_AXI_DATA_WIDTH)) u_op_xbar (
    .clk       (clk),
    .rst_n     (sync_async_rst_n),
    // 写通道【不经 xbar】:axi_xbar_Nto1 的写授权要求 AW 与 W【同拍】有效
    //   (它的 wr_grant 那个 always:`if (S_AWVALID[k] & (S_WVALID[k] | AW_ONLY_GRANT[k]))`,
    //    这里没有覆盖 AW_ONLY_GRANT,取默认全 0),而 MCIF 不这么发 ——
    //   顶层之所以能用它,是因为每个算子的主口都先过一级【降位】resizer(256->128),
    //   那一级会缓冲 W,于是 AW/W 天然一起出现。
    //   ⚠ 上面两行对「顶层为什么能用」的解释与现在的代码对不上(读代码得出,没有仿真):现在的平铺顶层里
    //     各算子前面的 resizer 多数是等宽直通;axi_width_resizer 的降宽分支也是 AW 握手之后才出 W。
    //     下面的仿真结论(本壳直连时写不出去)不受影响。详见 docs/rtl/common.md 第 9 节第 11 条。
    //   仿真:MCIF 直连 xbar 写口时 M_AXI 读 20 笔正常、写 0 笔,wdma 卡在交不出请求
    //   (pack outV=1 inR=0 / wdma req v0)。
    //   不改 xbar(所有交付 bit 都在用它),改用静态 mux —— 依据是
    //     【两个主口从不同时写出片】:融合时 conv 的写在 7 段被就地吞掉(输出走流),
    //     dw 独立跑时 conv 的写口被钉住,只跑 conv 时 dw 空闲。
    //   所以 xbar 只负责【读】:它的从口写通道全接 0,主口写通道不接。
    .S_AWID    ({(2*M_AXI_ID_WIDTH){1'b0}}),
    .S_AWADDR  ({(2*32){1'b0}}),
    .S_AWLEN   ({(2*8){1'b0}}),
    .S_AWSIZE  ({(2*3){1'b0}}),
    .S_AWBURST ({(2*2){1'b0}}),
    .S_AWLOCK  (2'b0),
    .S_AWCACHE ({(2*4){1'b0}}),
    .S_AWPROT  ({(2*3){1'b0}}),
    .S_AWQOS   ({(2*4){1'b0}}),
    .S_AWVALID (2'b0),
    .S_AWREADY (xb_awready_nc),
    .S_WDATA   ({(2*M_AXI_DATA_WIDTH){1'b0}}),
    .S_WSTRB   ({(2*M_AXI_DATA_WIDTH/8){1'b0}}),
    .S_WLAST   (2'b0),
    .S_WVALID  (2'b0),
    .S_WREADY  (xb_wready_nc),
    .S_BID     (xb_bid_nc),
    .S_BRESP   (xb_bresp_nc),
    .S_BVALID  (xb_bvalid_nc),
    .S_BREADY  (2'b0),
    .S_ARID    ({dw_ARID,   c_ARID}),
    .S_ARADDR  ({dw_ARADDR, c_ARADDR}),
    .S_ARLEN  ({{{(8-log2_AXI_BURST_LEN){1'b0}}, dw_ARLEN_i},
                {{(8-log2_AXI_BURST_LEN){1'b0}}, c_ARLEN_i}}),
    .S_ARSIZE  ({dw_ARSIZE, c_ARSIZE}),
    .S_ARBURST ({dw_ARBURST, c_ARBURST}),
    .S_ARLOCK  ({dw_ARLOCK, c_ARLOCK}),
    .S_ARCACHE ({dw_ARCACHE, c_ARCACHE}),
    .S_ARPROT  ({dw_ARPROT, c_ARPROT}),
    .S_ARQOS   ({dw_ARQOS,  c_ARQOS}),
    .S_ARVALID ({dw_ARVALID, c_ARVALID}),
    .S_ARREADY ({dw_ARREADY,        c_ARREADY}),
    .S_RID     ({dw_RID,            c_RID}),
    .S_RDATA   ({dw_RDATA,          c_RDATA}),
    .S_RRESP   ({dw_RRESP,          c_RRESP}),
    .S_RLAST   ({dw_RLAST,          c_RLAST}),
    .S_RVALID  ({dw_RVALID,         c_RVALID}),
    .S_RREADY  ({dw_RREADY,          c_RREADY}),
    // 主口写通道不接(写由下方静态 mux 直接驱动 M_AXI_*)
    .M_AWID    (),
    .M_AWADDR  (),
    .M_AWLEN   (),
    .M_AWSIZE  (),
    .M_AWBURST (),
    .M_AWLOCK  (),
    .M_AWCACHE (),
    .M_AWPROT  (),
    .M_AWQOS   (),
    .M_AWVALID (),
    .M_AWREADY (1'b0),
    .M_WDATA   (),
    .M_WSTRB   (),
    .M_WLAST   (),
    .M_WVALID  (),
    .M_WREADY  (1'b0),
    .M_BID     ({M_AXI_ID_WIDTH{1'b0}}),
    .M_BRESP   (2'b0),
    .M_BVALID  (1'b0),
    .M_BREADY  (),
    .M_ARID    (M_AXI_ARID),
    .M_ARADDR  (M_AXI_ARADDR),
    .M_ARLEN   (M_AXI_ARLEN),
    .M_ARSIZE  (M_AXI_ARSIZE),
    .M_ARBURST (M_AXI_ARBURST),
    .M_ARLOCK  (M_AXI_ARLOCK),
    .M_ARCACHE (M_AXI_ARCACHE),
    .M_ARPROT  (M_AXI_ARPROT),
    .M_ARQOS   (M_AXI_ARQOS),
    .M_ARVALID (M_AXI_ARVALID),
    .M_ARREADY (M_AXI_ARREADY),
    .M_RID     (M_AXI_RID),
    .M_RDATA   (M_AXI_RDATA),
    .M_RRESP   (M_AXI_RRESP),
    .M_RLAST   (M_AXI_RLAST),
    .M_RVALID  (M_AXI_RVALID),
    .M_RREADY  (M_AXI_RREADY));

// xbar 未使用的输出(写通道从口侧):显式引出,别悬空(总账 §9.7)
wire [1:0]                  xb_awready_nc, xb_wready_nc, xb_bvalid_nc;
wire [2*M_AXI_ID_WIDTH-1:0] xb_bid_nc;
wire [2*2-1:0]              xb_bresp_nc;
// 从口 1(dw)读通道里由 xbar 驱动的那几根:去 6 段的 u_dw_rd(mcif_rd_1r)
wire                        dw_ARREADY, dw_RLAST, dw_RVALID;
wire [M_AXI_ID_WIDTH-1:0]   dw_RID;
wire [1:0]                  dw_RRESP;
wire [M_AXI_DATA_WIDTH-1:0] dw_RDATA;

//=== 6. depthwise 侧 ==========================================================
// CSR(u_dw_csr,窗口 5)+ 引擎(u_dw_eng)+ 它自己的两个 MCIF(u_dw_rd / u_dw_wr)。全部在 clk 上。
//=================================================================
wire                        fo_vld, fo_rdy;
wire [M_AXI_DATA_WIDTH-1:0] fo_dat;
wire                        dw_start, dw_done, dw_err;
wire                        dw_cfg_ok;   // dw_engine 的配置检查(组合),接 u_dw_csr 的起跑检查
wire                        fuse_en, dw_solo;
wire [31:0]                 dw_in_base, dw_out_base, dw_wt_base, dw_param_base;
wire [31:0]                 dw_Win, dw_Wout, dw_Hout, dw_Hin;
wire [3:0]                  dw_Sy, dw_Sx, dw_Px, dw_Py;
wire                        dw_relu;
wire [31:0]                 dw_in_line_stride, dw_out_line_stride;
wire [15:0]                 dw_NG;
wire [31:0]                 dw_ig_stride, dw_og_stride, dw_wg_stride, dw_pg_stride;
wire                        dw_RREADY;

dw_csr u_dw_csr (
    .start_ok_i      (dw_cfg_ok),        // 配置不合法(含融合时多组、一组多于一条像素):起跑时就拒、置 err、不 busy
    .clk             (clk),
    .rst_n           (sync_async_rst_n),
    .S_AXI_AWVALID   (dw_S_AXI_AWVALID),
    .S_AXI_AWREADY   (dw_S_AXI_AWREADY),
    .S_AXI_AWADDR    (dw_S_AXI_AWADDR),
    .S_AXI_WDATA     (dw_S_AXI_WDATA),
    .S_AXI_WVALID    (dw_S_AXI_WVALID),
    .S_AXI_WREADY    (dw_S_AXI_WREADY),
    .S_AXI_WSTRB     (dw_S_AXI_WSTRB),
    .S_AXI_BRESP     (dw_S_AXI_BRESP),
    .S_AXI_BVALID    (dw_S_AXI_BVALID),
    .S_AXI_BREADY    (dw_S_AXI_BREADY),
    .S_AXI_ARVALID   (dw_S_AXI_ARVALID),
    .S_AXI_ARREADY   (dw_S_AXI_ARREADY),
    .S_AXI_ARADDR    (dw_S_AXI_ARADDR),
    .S_AXI_RDATA     (dw_S_AXI_RDATA),
    .S_AXI_RRESP     (dw_S_AXI_RRESP),
    .S_AXI_RVALID    (dw_S_AXI_RVALID),
    .S_AXI_RREADY    (dw_S_AXI_RREADY),
    .start           (dw_start),
    .subfunc         (),  // 只有一个子功能
    .act_fmt         (),  // 只支持 INT8
    .wt_fmt          (),
    .out_fmt         (),
    .done_i          (dw_done),
    .err_i           (dw_err),
    .berr_i          (bus_err),
    .done_o          (dw_done_o),
    .in_base         (dw_in_base),
    .out_base        (dw_out_base),
    .wt_base         (dw_wt_base),
    .param_base      (dw_param_base),
    .in_line_stride  (dw_in_line_stride),
    .out_line_stride (dw_out_line_stride),
    .ig_stride       (dw_ig_stride),
    .og_stride       (dw_og_stride),
    .wg_stride       (dw_wg_stride),
    .pg_stride       (dw_pg_stride),
    .win             (dw_Win),
    .wout            (dw_Wout),
    .hout            (dw_Hout),
    .hin             (dw_Hin),
    .sy              (dw_Sy),
    .sx              (dw_Sx),
    .px              (dw_Px),
    .py              (dw_Py),
    .ng              (dw_NG),
    .relu            (dw_relu),
    .fuse_en         (fuse_en),
    .dw_solo         (dw_solo)
);

// fuse_en = dw 的 mode.route.fuse_en。整组调用期间必须恒定,所以用寄存器位而不是瞬时信号。
// mode.route.dw_solo:「dw 独立跑(不融合),但它要写 DRAM」。
//   为什么需要这一位:写通道是【静态 mux】,只看 fuse_en 就隐含假设「fuse_en=0 时 dw 空闲」。
//   这个假设在 MobileNetV2 上不成立 —— L1 和 L4 两个 depthwise 层的上游 conv 是多条带
//   (stem 224x224、以及 112x112 的 pw,整幅输入放不进 128KB 激活缓冲),没法融合,只能独立跑;
//   独立跑的 dw 需要写端口,若 fuse_en=0 时它的 AWREADY 被钉成 0 → 第一笔写永远等不到 ready,
//   dw 的 done 永远不来,固件停在 run_dw 的超时里(表现是挂死,且只在这类层上)。
//   为什么用显式 CSR 位而不是「dw 在忙就给它」:后者把正确性挂在「固件从不让 conv 和 dw 同时跑」
//   这条没写下来的约定上。显式位 = 契约写在寄存器里,而且整组调用期间恒定。
wire dw_wr_own = fuse_en | dw_solo;  // 写通道归 dw 的两种情形

wire                                dwrd_req_vld, dwrd_req_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] dwrd_req_pkt;
wire                                dwrd_resp_vld, dwrd_resp_rdy;
wire [M_AXI_DATA_WIDTH-1:0]         dwrd_resp_pkt;
wire                                dwwr_req_vld, dwwr_req_rdy;
wire [2+log2_AXI_BURST_LEN+32+M_AXI_DATA_WIDTH-1:0] dwwr_req_pkt;
wire                                dwwr_rsp_complete;

// K=3、MAX_W=128 是字面量(与 dw_shell 的 DW_K / DW_MAX_W 默认值相同,但两处各写各的)。
// ⚠ DW_LANES 在这里显式给成总线宽/8;它在 dw_engine 里的默认是 32、在 dw_mac_array 里的默认是 64,别依赖默认。
dw_engine #(.DW_LANES(M_AXI_DATA_WIDTH / 8), .K(3), .MAX_W(128)) u_dw_eng (
    .clk             (clk),
    .rst_n           (sync_async_rst_n),
    .start           (dw_start),
    .done            (dw_done),
    .err             (dw_err),
    .cfg_ok          (dw_cfg_ok),
    .in_base         (dw_in_base),
    .out_base        (dw_out_base),
    .wt_base         (dw_wt_base),
    .param_base      (dw_param_base),
    .Win             (dw_Win[`log2_W-1:0]),
    .Wout            (dw_Wout[`log2_W-1:0]),
    .Hout            (dw_Hout[`log2_H-1:0]),
    .Sy              (dw_Sy),
    .Sx              (dw_Sx),
    .Px              (dw_Px),
    .Py              (dw_Py),
    .Hin             (dw_Hin),
    .relu            (dw_relu),
    .in_line_stride  (dw_in_line_stride),
    .out_line_stride (dw_out_line_stride),
    .NG              (dw_NG),
    .ig_stride       (dw_ig_stride),
    .og_stride       (dw_og_stride),
    .wg_stride       (dw_wg_stride),
    .pg_stride       (dw_pg_stride),
    .stream_mode     (fuse_en),
    .stream_vld      (fo_vld),
    .stream_dat      (fo_dat),
    .stream_rdy      (fo_rdy),
    .rd_req_vld      (dwrd_req_vld),
    .rd_req_rdy      (dwrd_req_rdy),
    .rd_req_pkt      (dwrd_req_pkt),
    .rd_resp_vld     (dwrd_resp_vld),
    .rd_resp_rdy     (dwrd_resp_rdy),
    .rd_resp_pkt     (dwrd_resp_pkt),
    .wr_req_vld      (dwwr_req_vld),
    .wr_req_rdy      (dwwr_req_rdy),
    .wr_req_pkt      (dwwr_req_pkt),
    .wr_rsp_complete(dwwr_rsp_complete));

// dw 的读 -> xbar 从口 1
wire [M_AXI_ID_WIDTH-1:0] dw_ARID;  wire [31:0] dw_ARADDR;
wire [log2_AXI_BURST_LEN-1:0] dw_ARLEN_i;
wire [2:0] dw_ARSIZE, dw_ARPROT; wire [1:0] dw_ARBURST; wire dw_ARLOCK;
wire [3:0] dw_ARCACHE, dw_ARQOS; wire dw_ARVALID;
mcif_rd_1r #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH)) u_dw_rd (
    .clk           (clk),
    .rst_n         (sync_async_rst_n),
    .rd_req_vld0   (dwrd_req_vld),
    .rd_req_rdy0   (dwrd_req_rdy),
    .rd_req_pkt0   (dwrd_req_pkt),
    .rd_resp_vld0  (dwrd_resp_vld),
    .rd_resp_rdy0  (dwrd_resp_rdy),
    .rd_resp_pkt0  (dwrd_resp_pkt),
    .rd_fifo_pop0  (dwrd_resp_vld & dwrd_resp_rdy),
    .M_AXI_ARID    (dw_ARID),
    .M_AXI_ARADDR  (dw_ARADDR),
    .M_AXI_ARLEN   (dw_ARLEN_i),
    .M_AXI_ARSIZE  (dw_ARSIZE),
    .M_AXI_ARBURST (dw_ARBURST),
    .M_AXI_ARLOCK  (dw_ARLOCK),
    .M_AXI_ARCACHE (dw_ARCACHE),
    .M_AXI_ARPROT  (dw_ARPROT),
    .M_AXI_ARQOS   (dw_ARQOS),
    .M_AXI_ARVALID (dw_ARVALID),
    .M_AXI_ARREADY (dw_ARREADY),
    .M_AXI_RID     (dw_RID),
    .M_AXI_RDATA   (dw_RDATA),
    .M_AXI_RRESP   (dw_RRESP),
    .M_AXI_RLAST   (dw_RLAST),
    .M_AXI_RVALID  (dw_RVALID),
    .M_AXI_RREADY  (dw_RREADY));

// dw 的写 -> 下面的静态 mux
wire [M_AXI_ID_WIDTH-1:0] dw_AWID; wire [31:0] dw_AWADDR;
wire [log2_AXI_BURST_LEN-1:0] dw_AWLEN_i;
wire [2:0] dw_AWSIZE, dw_AWPROT; wire [1:0] dw_AWBURST; wire dw_AWLOCK;
wire [3:0] dw_AWCACHE, dw_AWQOS; wire dw_AWVALID;
wire [M_AXI_DATA_WIDTH-1:0] dw_WDATA; wire [M_AXI_DATA_WIDTH/8-1:0] dw_WSTRB;
wire dw_WLAST, dw_WVALID, dw_BREADY;
mcif_wr_1w #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH)) u_dw_wr (
    .clk              (clk),
    .rst_n            (sync_async_rst_n),
    .wr_req_vld0      (dwwr_req_vld),
    .wr_req_rdy0      (dwwr_req_rdy),
    .wr_req_pkt0      (dwwr_req_pkt),
    .wr_rsp_complete0 (dwwr_rsp_complete),
    .M_AXI_AWID       (dw_AWID),
    .M_AXI_AWADDR     (dw_AWADDR),
    .M_AXI_AWLEN      (dw_AWLEN_i),
    .M_AXI_AWSIZE     (dw_AWSIZE),
    .M_AXI_AWBURST    (dw_AWBURST),
    .M_AXI_AWLOCK     (dw_AWLOCK),
    .M_AXI_AWCACHE    (dw_AWCACHE),
    .M_AXI_AWPROT     (dw_AWPROT),
    .M_AXI_AWQOS      (dw_AWQOS),
    .M_AXI_AWVALID    (dw_AWVALID),
    .M_AXI_AWREADY    (M_AXI_AWREADY & dw_wr_own),
    .M_AXI_WDATA      (dw_WDATA),
    .M_AXI_WSTRB      (dw_WSTRB),
    .M_AXI_WLAST      (dw_WLAST),
    .M_AXI_WVALID     (dw_WVALID),
    .M_AXI_WREADY     (M_AXI_WREADY & dw_wr_own),
    .M_AXI_BID        (M_AXI_BID),
    .M_AXI_BRESP      (M_AXI_BRESP),
    .M_AXI_BVALID     (M_AXI_BVALID & dw_wr_own),
    .M_AXI_BREADY  (dw_BREADY));

//=== 7. 写通道静态 mux + 融合时吞掉 conv 的写 =================================
// 写通道:静态 mux(不是仲裁)。依据 = 两个主口从不同时写:
//   dw_wr_own=1 -> 归 dw:融合(conv 输出走流不落盘),或 dw 独立跑;
//   dw_wr_own=0 -> 归 conv:只有 conv 在跑。
//   判据是 dw_wr_own 不是 fuse_en:fuse_en=0 并不意味着 dw 空闲(见上面 dw_solo 的注释)。
//=================================================================
assign M_AXI_AWID = dw_wr_own ? dw_AWID   : c_AWID;
assign M_AXI_AWADDR = dw_wr_own ? dw_AWADDR : c_AWADDR;
assign M_AXI_AWLEN = {{(8-log2_AXI_BURST_LEN){1'b0}}, (dw_wr_own ? dw_AWLEN_i : c_AWLEN_i)};
assign M_AXI_AWSIZE = dw_wr_own ? dw_AWSIZE : c_AWSIZE;
assign M_AXI_AWBURST = dw_wr_own ? dw_AWBURST : c_AWBURST;
assign M_AXI_AWLOCK = dw_wr_own ? dw_AWLOCK : c_AWLOCK;
assign M_AXI_AWCACHE = dw_wr_own ? dw_AWCACHE : c_AWCACHE;
assign M_AXI_AWPROT = dw_wr_own ? dw_AWPROT : c_AWPROT;
assign M_AXI_AWQOS = dw_wr_own ? dw_AWQOS  : c_AWQOS;
assign M_AXI_AWVALID = dw_wr_own ? dw_AWVALID : c_AWVALID;
// 融合时 conv 的写通路【不能只是钉死 ready】—— 那样 wdma 永远等不到 ready、永远不 done,
//   conv 核里一族「start 置位 / wdma_done 清零」的模式位(common_conv_launch)就留在上一次的值上,
//   紧随其后的普通 conv 调用第一个像素块会算错(MobileNetV2 的 L8)。
//   所以【就地假 ready 吞掉】:AW/W 立即接受、B 自己造一拍,wdma 正常跑完并产生 done,
//   而这些写【一个字节都不出片】(M_AXI 此时归 dw)。省下的流量一分没少。
// ⚠ 下面是 if / else if:AW 握手与 B 握手落在同一拍时只加不减,之后会多欠一个 B。
//   两者能不能同拍取决于 conv 的 MCIF 连发 AW 的最小间隔,没有核实过。计数器 8 位,没有溢出保护。
//   仿真里没有出现过同拍:融合壳在约 130 组 DRAM 时序下(formal/cosim/run_fuseq.sh,
//     监视器 lean_fuse_monitor.v)AW 与 B 同拍 0 次,在途的最多 1 个,每次调用结束时都回到 0 —— conv 的写突发是整行整行发的,
//     两个 AW 之间隔着很多拍。按代码读(这一半没有仿真到):就算同拍,多出来的只是壳自己造的一个 B,mcif_wr_1w 对 B 收下即丢、不计数,
//     计数器随后照样回到 0。
reg [7:0] fuse_sink_b_pending;  // 已接受但还没回 B 的写事务数
always @(posedge clk or negedge sync_async_rst_n) begin
    if (~sync_async_rst_n) fuse_sink_b_pending <= 8'd0;
    else begin
        if (fuse_en & c_AWVALID & c_AWREADY) fuse_sink_b_pending <= fuse_sink_b_pending + 8'd1;
        else if (fuse_en & c_BVALID & c_BREADY & (fuse_sink_b_pending != 0)) fuse_sink_b_pending <= fuse_sink_b_pending - 8'd1;
    end
end
assign c_AWREADY = fuse_en ? 1'b1 : (dw_wr_own ? 1'b0 : M_AXI_AWREADY);
assign M_AXI_WDATA = dw_wr_own ? dw_WDATA : c_WDATA;
assign M_AXI_WSTRB = dw_wr_own ? dw_WSTRB : c_WSTRB;
assign M_AXI_WLAST = dw_wr_own ? dw_WLAST : c_WLAST;
assign M_AXI_WVALID = dw_wr_own ? dw_WVALID : c_WVALID;
assign c_WREADY = fuse_en ? 1'b1 : (dw_wr_own ? 1'b0 : M_AXI_WREADY);
assign c_BID = M_AXI_BID;
assign c_BRESP = M_AXI_BRESP;
assign c_BVALID = fuse_en ? (fuse_sink_b_pending != 0) : (dw_wr_own ? 1'b0 : M_AXI_BVALID);
assign M_AXI_BREADY = dw_wr_own ? dw_BREADY : c_BREADY;

endmodule
