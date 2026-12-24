`include "CONV_defines.vh"
//=================================================================
// conv_shell —— 卷积算子的外壳(INT8 档和 FP16×INT4 档共用这一个壳,PREC 选档)。
//
//   壳自己没有数据通路逻辑,只做三件事:
//     S_AXI(AXI4-Lite)直通 conv_top 里的寄存器文件(INT8 档 convi8_csr,FP 档 convfp_csr;布局见 docs/csr/);
//     conv_top 的 4 路读 + 1 路写请求 → conv_mcif → 一个 M_AXI 口(到 DRAM);WT_RD_DW ≠ M_AXI_DATA_WIDTH 时权重那一路
//       改走单独的只读口 M_AXI_WT_*(第 5 节),conv_mcif 的读槽 1 空着;
//     核的两个私有 SRAM 口 mem0(激活)/ mem1(权重)原样引出(model_sw = 1 时交给外部)。
//
//   两档(FP16×INT4 / INT8)共用这一个壳和一份参数化的核骨架,差别只在 core(MAC、累加)和 post(INT8 的输出打包、残差的算法)。
//   谁例化:平铺顶层 aivado_acc_flat*.v 和生成的顶层(INT8 档实例 u_convint8,FP 档实例 u_conv);端到端 tb tb_convint8_pc(u_dut)。
//           生成器按 gui/ops_builtin.json 的 gen 段给 PREC / TOUT / TIN 和缓存容量,并把 mem 口接到 acc_mem<idx>。
//   例化:common_misc_sync_async_reset(u_sync_async_reset)、conv_top(u_top)、conv_mcif(u_mcif);
//         权重单独读口时再加 mcif_rd_1r(g_wt_wide.u_wt_rd)和 axi_rd_4kb_split_mo(g_wt_wide.u_wt_split,在 src/soc,多笔在途)。
//
//   时钟 / 复位:只有 clk(数据通路、MCIF、CSR 同一个时钟)。rst_n 经 common_misc_sync_async_reset 得到 sync_async_rst_n,
//     另两个子模块都用后者。
//   MCIF 读槽:rd0 = 激活,rd1 = 权重,rd2 = ResAdd,rd3 = BN —— INT8 档 pc_mode = 1 时核把 rd3 让给参数表装载。
//   done_o = 核的 done_o(STATUS.done 的电平);final_Conv_done_o 在本壳里没有读者。
//
//   参数:
//     PREC                      "INT8"(激活 INT8 × 权重 INT8,逐层 / 逐通道重量化,交付的 CNN bit)
//                               或 "FP16_INT4"(激活 FP16 × 权重 INT4,FP20 累加;只是构建选项,不在任何交付 bit 里)
//     TOUT / TIN                阵列并行度;默认值取 CONV_defines.vh 里该档的档位宏(CONV_I8_TOUT / CONV_FP_TOUT …)
//     DAT_BRAM_NUM / DAT_BUF_LOG2BITS / WT_BUF_LOG2BITS   片上缓存容量;INT8 档可用宏 CI8_DAT_BUF_L2B、WT_BUF_LOG2_OVR 改默认值
//     M_AXI_DATA_WIDTH          M_AXI 数据宽 = 激活位宽 × TOUT(INT8 8·TOUT,FP 16·TOUT);生成器总是显式传
//     WT_RD_DW                  权重读口一拍几位;缺省 = M_AXI_DATA_WIDTH(网表和加这个参数以前逐位相同)。
//                               取别的值(研究用的是 512)时权重走 M_AXI_WT_*:基址要按一拍对齐、位数要是一拍的整数倍,
//                               不满足时起跑检查拒绝(STATUS.err)。DRAM 里权重的字节次序不变(宽拍 = 依次几个窄拍拼起来)
//
//   目录:
//     1. 内部连线(MCIF 读写通道)
//     2. 复位同步
//     3. conv_top
//     4. conv_mcif
//     5. 权重读口(共用 conv_mcif 的读槽 1,或单独的 WT_RD_DW 位只读口)
//
//   ⚠ 本壳里有两种「数据宽」:M_AXI_DATA_WIDTH(= DAT_DW·TOUT)和 MEM_WT_DW(= 16·TOUT,FP16 时代的宽度)。
//     INT8 档里后者是前者的两倍:mem1_*data、BN / ResAdd 的读响应线、Conv_dat_rd_resp_pkt 用的是后者,
//     而它们接的核端口和 MCIF 端口都是前者 → 高半截没有驱动 / 没人读(lint 的 WIDTHTRUNC / WIDTHEXPAND)。
//     B5b 照原样保留(INT8 档要与合并前的网表逐字节相同);FP 档两者相等。
//=================================================================
module conv_shell #
(
    parameter PREC           = "INT8",                // 档:"INT8" 或 "FP16_INT4"(见文件头)
    parameter M_AXI_ID_WIDTH = 4,  // AXI ID 位宽
    parameter TOUT           = (PREC == "INT8") ? `CONV_I8_TOUT : `CONV_FP_TOUT,  // 输出通道并行度,传给 conv_top
    parameter TIN            = (PREC == "INT8") ? `CONV_I8_TIN : `CONV_FP_TIN,    // 输入通道并行度,传给 conv_top;约束 TOUT ≤ TIN ≤ 2·TOUT
    parameter DAT_DW         = (PREC == "INT8") ? 8 : 16,                          // 激活位宽,由 PREC 定,不要单独覆盖
    parameter M_AXI_DATA_WIDTH = DAT_DW * TOUT,  // 对外 AXI 数据宽 = 一个像素的 TOUT 个激活
    // 权重读口一拍几位:缺省 = M_AXI_DATA_WIDTH,权重和激活一起走 conv_mcif → M_AXI;取别的值(研究用 512,INT8 档)时
    //   权重改走下面单独的只读口 M_AXI_WT_*(mcif_rd_1r + 4 KB 拆分),平台经两路读分发接到 HP2 / HP3,一拍权重 64 字节。
    //   各档 256 / 512 的拍数对比见 docs/rtl-cleanup/2026-12-09-conv-rd512.md。
    parameter WT_RD_DW         = M_AXI_DATA_WIDTH,
    // 片上缓存容量(每个实例可设),透传给 conv_top:
    //   DAT_BRAM_NUM     激活 SRAM 块数(默认 1)
    //   DAT_BUF_LOG2BITS 激活总位预算的 log2(默认 20 → 1 Mbit)。算子没有空间分块,一层的输入平面要整个装进来:
    //                    MobileNetV2 的 224×224 stem 要 2 MB,所以 INT8 档留了宏 CI8_DAT_BUF_L2B(例如 24 → 16 Mbit)改默认值。
    //   WT_BUF_LOG2BITS  权重总位预算的 log2。INT8 档随 TOUT 取 20 / 21 / 22(Tout32 时 CHin = 512 的一组权重要 2^21 位),
    //                    宏 WT_BUF_LOG2_OVR 可改(64×32 bit 用 23);FP 档默认 20。
    parameter DAT_BRAM_NUM = 1,
`ifdef CI8_DAT_BUF_L2B
    parameter DAT_BUF_LOG2BITS = (PREC == "INT8") ? `CI8_DAT_BUF_L2B : 20,
`else
    parameter DAT_BUF_LOG2BITS = 20,
`endif
`ifdef WT_BUF_LOG2_OVR
    parameter WT_BUF_LOG2BITS  = (PREC == "INT8") ? `WT_BUF_LOG2_OVR : 20,
`else
    parameter WT_BUF_LOG2BITS  = (PREC != "INT8") ? 20 : (TOUT <= 16) ? 20 : (TOUT <= 32) ? 21 : 22,
`endif
    parameter MEM_WT_DW          = 16 * TOUT,           // mem1_* 外部口的数据宽(见文件头 ⚠)
    parameter [7:0] WT_SCALE_SET = `CONV_WT_SCALE_SET,  // INT8 档编进来的权重缩放方式(位 1 TENSOR、位 2 CHANNEL,见 CONV_defines.vh)
    parameter [15:0] WT_FMT_SET  = `CONV_WT_FMT_SET,    // INT8 档的权重格式:16'h0002 INT8(缺省)或 16'h0001 INT4(见 CONV_defines.vh)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN  // 读写命令长度字段的位宽(128 拍 → 7)
)
(
    input                                clk,            // 时钟
    input                                rst_n,          // 复位,低有效


    // CSR(AXI4-Lite,窗口内偏移;布局见 docs/csr/)
    input wire                           S_AXI_AWVALID,  // 写地址通道:有效
    output wire                          S_AXI_AWREADY,  // 写地址通道:就绪
    input wire  [31:0]                   S_AXI_AWADDR,   // 写地址通道:首拍地址
    input wire  [31:0]                   S_AXI_WDATA,    // 写数据通道:数据
    input wire                           S_AXI_WVALID,   // 写数据通道:有效
    output wire                          S_AXI_WREADY,   // 写数据通道:就绪
    input wire  [3:0]                    S_AXI_WSTRB,    // 写数据通道:字节选通
    output wire [1:0]                    S_AXI_BRESP,    // 写响应通道:响应码
    output wire                          S_AXI_BVALID,   // 写响应通道:有效
    input wire                           S_AXI_BREADY,   // 写响应通道:就绪
    input wire                           S_AXI_ARVALID,  // 读地址通道:有效
    output wire                          S_AXI_ARREADY,  // 读地址通道:就绪
    input wire  [31:0]                   S_AXI_ARADDR,   // 读地址通道:首拍地址
    output wire [31:0]                   S_AXI_RDATA,    // 读数据通道:数据
    output wire [1:0]                    S_AXI_RRESP,    // 读数据通道:响应码
    output wire                          S_AXI_RVALID,   // 读数据通道:有效
    input wire                           S_AXI_RREADY,   // 读数据通道:就绪

    input                                model_sw,       // 1 = 两块 SRAM 交给 mem0_* / mem1_* 外部口;0 = 算子自用
    // ============================================================
    // 私有 SRAM 口。生成的顶层把它们接到 acc_mem<idx>:FP 档 idx 0 / 1,INT8 档 idx 6 / 7
    //   (两档各占独立的物理口,可以同时例化;端口名对应关系写在 gui/ops_builtin.json 的 gen.mems[].port)。
    // ⚠ 地址线写死 12 / 13 位,而缓存深度按 *_BUF_LOG2BITS 算;深度超过地址线能表示的范围时会怎样,没有验证过。
    // ============================================================
    input                                mem0_wen,       // 外部写激活 SRAM 的使能(model_sw=1 时才生效)
    input       [11:0]                   mem0_waddr,     // 外部写地址 = 激活 SRAM 行号
    input       [TIN*DAT_DW-1:0]         mem0_wdata,     // 一行激活:TIN 个(INT8 档 Tin16 → 128 位,FP 档 → 256 位)
    input                                mem0_ren,       // 外部读激活 SRAM 的使能(model_sw=1 时才生效)
    input       [11:0]                   mem0_raddr,     // 外部读地址 = 激活 SRAM 行号
    output      [TIN*DAT_DW-1:0]         mem0_rdata,     // 外部读数据,读使能后一拍;model_sw=0 时恒 0
    input                                mem1_wen,       // 外部写权重 SRAM 的使能,各块同时写(model_sw=1 时才生效)
    input       [12:0]                   mem1_waddr,     // 外部写地址 = 块内行号,各块共用
    input       [MEM_WT_DW-1:0]          mem1_wdata,     // 外部写数据(INT8 档比核那一侧宽一倍,见文件头 ⚠)
    input                                mem1_ren,       // 外部读权重 SRAM 的使能,各块同时读(model_sw=1 时才生效)
    input       [12:0]                   mem1_raddr,     // 外部读地址 = 块内行号,各块共用
    output      [MEM_WT_DW-1:0]          mem1_rdata,     // 外部读数据,读使能后一拍;model_sw=0 时恒 0(INT8 档高半截没有驱动)

    // AXI to Mem for Input image or bias or resadder
    output      [M_AXI_ID_WIDTH-1:0]     M_AXI_AWID,     // 写地址通道:事务 ID
    output      [32-1:0]                 M_AXI_AWADDR,   // 写地址通道:首拍地址
    output      [7:0]                    M_AXI_AWLEN,    // 拍数-1;低 log2_AXI_BURST_LEN 位来自 MCIF,高位补 0
    output      [2:0]                    M_AXI_AWSIZE,   //=clogb2((M_AXI_DATA_WIDTH/8)-1);
    output      [1:0]                    M_AXI_AWBURST,  //=2'b01;
    output                               M_AXI_AWLOCK,   // 1'b0;
    output      [3:0]                    M_AXI_AWCACHE,  //=4'b10
    output      [2:0]                    M_AXI_AWPROT,   //=3'h0;
    output      [3:0]                    M_AXI_AWQOS,    //=4'h0;
    output                               M_AXI_AWVALID,  // 写地址通道:有效
    input                                M_AXI_AWREADY,  // 写地址通道:就绪
    output      [M_AXI_DATA_WIDTH-1:0]   M_AXI_WDATA,    // 写数据通道:数据
    output      [M_AXI_DATA_WIDTH/8-1:0] M_AXI_WSTRB,    // 写数据通道:字节选通
    output                               M_AXI_WLAST,    // 写数据通道:突发的最后一拍
    output                               M_AXI_WVALID,   // 写数据通道:有效
    input                                M_AXI_WREADY,   // 写数据通道:就绪
    input       [M_AXI_ID_WIDTH-1:0]     M_AXI_BID,      // ignore
    input       [1:0]                    M_AXI_BRESP,    // [1] 为 1 进 bus_err
    input                                M_AXI_BVALID,   // Bvalid and Bread means a a write response.
    output                               M_AXI_BREADY,   // Bvalid and Bread means a a write response.
    output      [M_AXI_ID_WIDTH-1:0]     M_AXI_ARID,     // 读地址通道:事务 ID
    output      [32-1:0]                 M_AXI_ARADDR,   // 读地址通道:首拍地址
    output      [7:0]                    M_AXI_ARLEN,    // 拍数-1;低 log2_AXI_BURST_LEN 位来自 MCIF,高位补 0
    output      [2:0]                    M_AXI_ARSIZE,   //=clogb2((M_AXI_DATA_WIDTH/8)-1);
    output      [1:0]                    M_AXI_ARBURST,  //=2'b01;
    output                               M_AXI_ARLOCK,   //=1'b0;
    output      [3:0]                    M_AXI_ARCACHE,  //=4'b10;
    output      [2:0]                    M_AXI_ARPROT,   //=3'h0;
    output      [3:0]                    M_AXI_ARQOS,    //=4'h0;
    output                               M_AXI_ARVALID,  // 读地址通道:有效
    input                                M_AXI_ARREADY,  // 读地址通道:就绪
    input       [M_AXI_ID_WIDTH-1:0]     M_AXI_RID,      // 读数据通道:事务 ID
    input       [M_AXI_DATA_WIDTH-1:0]   M_AXI_RDATA,    // 读数据通道:数据
    input       [1:0]                    M_AXI_RRESP,    // [1] 为 1 进 bus_err
    input                                M_AXI_RLAST,    // 读数据通道:突发的最后一拍
    input                                M_AXI_RVALID,   // 读数据通道:有效
    output                               M_AXI_RREADY,   // 读数据通道:就绪

    // 权重的单独只读口(WT_RD_DW ≠ M_AXI_DATA_WIDTH 时才用;否则输出恒 0、输入不看)。
    //   每笔突发已按 4 KB 页拆好、首拍地址按一拍对齐(conv_top 的起跑检查保证基址对齐),拍数 ≤ 4096 / (WT_RD_DW/8)。
    output      [32-1:0]                 M_AXI_WT_ARADDR,   // 读地址通道:首拍地址(一拍对齐)
    output      [7:0]                    M_AXI_WT_ARLEN,    // 读地址通道:WT_RD_DW 位拍数 - 1(不跨 4 KB)
    output                               M_AXI_WT_ARVALID,  // 读地址通道:有效
    input                                M_AXI_WT_ARREADY,  // 读地址通道:就绪
    input       [WT_RD_DW-1:0]           M_AXI_WT_RDATA,    // 读数据通道:数据
    input       [1:0]                    M_AXI_WT_RRESP,    // 读数据通道:响应码;[1] 为 1 进 bus_err(STATUS.berr)
    input                                M_AXI_WT_RLAST,    // 读数据通道:突发末拍
    input                                M_AXI_WT_RVALID,   // 读数据通道:有效
    output                               M_AXI_WT_RREADY,   // 读数据通道:就绪

    output                               done_o          // STATUS.done 的电平,给中断
);

// 主口的读 / 写响应出错:R 或 B 握手那一拍 RESP[1] = 1(SLVERR / DECERR);busy 期间由 CSR 锁进 STATUS.berr。
//   单独的权重读口(第 5 节 g_wt_wide)的读响应出错同样算进来(wt_bus_err;共用读槽时恒 0)。
wire wt_bus_err;
wire bus_err = (M_AXI_RVALID & M_AXI_RREADY & M_AXI_RRESP[1]) | (M_AXI_BVALID & M_AXI_BREADY & M_AXI_BRESP[1]) | wt_bus_err;

// INT8 档能编进来的权重缩放全集(位号 = common/fmt/acc_fmt.vh 的 WT_SCALE 编码):TENSOR | CHANNEL。
//   WT_SCALE_SET 是它的非空子集;gui/ops_builtin.json 的 fmt_params.wt_scale 和 scripts/check_fmt_decl.py 按这一行核对。
localparam [7:0] WT_SCALE_SUPPORTED = 8'h06;
// INT8 档能编进来的权重格式全集(位号 = ACC_FMT):INT4 | INT8,一颗 bit 选其中一种(WT_FMT_SET)。
localparam [15:0] WT_FMT_SUPPORTED = 16'h0003;

//=== 1. 内部连线:MCIF 读写通道 =========================================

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

// rd response from MCIF (Conv_dma wt) —— 宽 WT_RD_DW,来自 conv_mcif 的读槽 1 或单独的权重读口(见第 5 节)
wire                        mcif2Conv_wt_rd_resp_vld;
wire                        mcif2Conv_wt_rd_resp_rdy;
wire [WT_RD_DW-1:0]         mcif2Conv_wt_rd_resp_pkt;
wire                        Conv2mcif_wt_rd_fifo_pop;
// conv_mcif 读槽 1 两头的线(权重走单独读口时,这个槽空着)
wire                        mcif_rd1_req_vld;
wire                        mcif_rd1_req_rdy;
wire                        mcif_rd1_resp_vld;
wire                        mcif_rd1_resp_rdy;
wire [M_AXI_DATA_WIDTH-1:0] mcif_rd1_resp_pkt;
wire                        mcif_rd1_fifo_pop;

// write path to MCIF (CONV)
wire Conv2mcif_wr_req_vld;
wire Conv2mcif_wr_req_rdy;
wire [2+log2_AXI_BURST_LEN+32+M_AXI_DATA_WIDTH-1:0] Conv2mcif_wr_req_pkt;
wire Conv2mcif_wr_rsp_complete;

//////////////////////////////
// rd CMD to MCIF (ConvBN)   —— pc_mode=1 时这一路走的是 per-channel 参数表的装载(核里切换)
wire                                ConvBN2mcif_rd_req_vld;
wire                                ConvBN2mcif_rd_req_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] ConvBN2mcif_rd_req_pkt;

// rd response from MCIF (ConvBN)
wire                 mcif2ConvBN_rd_resp_vld;
wire                 mcif2ConvBN_rd_resp_rdy;
wire [MEM_WT_DW-1:0] mcif2ConvBN_rd_resp_pkt;
wire                 ConvBN2mcif_rd_fifo_pop;

//////////////////////////////////////////////////////////////////
// rd CMD to MCIF (ConvResAdd)
wire                                ConvResAdd2mcif_rd_req_vld;
wire                                ConvResAdd2mcif_rd_req_rdy;
wire [log2_AXI_BURST_LEN+32+32-1:0] ConvResAdd2mcif_rd_req_pkt;

// rd response from MCIF (ConvResAdd)
wire                 mcif2ConvResAdd_rd_resp_vld;
wire                 mcif2ConvResAdd_rd_resp_rdy;
wire [MEM_WT_DW-1:0] mcif2ConvResAdd_rd_resp_pkt;
wire                 ConvResAdd2mcif_rd_fifo_pop;

// (Elementwise / Matrix 数据口信号已全部删除:本单算子顶层只接 Conv 专用 MCIF)

//=== 2. 复位同步 ===========================================================
wire sync_async_rst_n;
common_misc_sync_async_reset u_sync_async_reset
(
    .clk              (clk),
    .rst_n            (rst_n),
    .sync_async_rst_n (sync_async_rst_n)
);

// Conv 写完成 / 读响应别名(接 conv_top 实例)
// ⚠ Conv_dat_rd_resp_pkt 声明成 MEM_WT_DW 位,两头(MCIF 的 rd_resp_pkt0、核的 mcif2dma_dat_rd_resp_pkt)
//   都是 M_AXI_DATA_WIDTH 位:INT8 档高半截被赋值时补 0、接进核时截掉(文件头 ⚠)。
wire                 Conv_AXI_wr_done = Conv2mcif_wr_rsp_complete;
wire [MEM_WT_DW-1:0] Conv_dat_rd_resp_pkt;
wire                 Conv_dat_rd_req_rdy = Conv2mcif_dat_rd_req_rdy;
wire                 Conv_dat_rd_resp_vld = mcif2Conv_dat_rd_resp_vld;
assign Conv_dat_rd_resp_pkt = mcif2Conv_dat_rd_resp_pkt;

//=== 3. conv_top =====================================================
wire final_Conv_done_o;
// final_Conv_done_o 接着核的同名输出,本壳里没有读者(tb 按层次路径看它)。

conv_top #(
    .PREC               (PREC),
    .TOUT               (TOUT),
    .TIN                (TIN),
    .DAT_BRAM_NUM       (DAT_BRAM_NUM),
    .DAT_BUF_LOG2BITS   (DAT_BUF_LOG2BITS),
    .WT_BUF_LOG2BITS    (WT_BUF_LOG2BITS),
    .WT_SCALE_SET       (WT_SCALE_SET),
    .WT_FMT_SET         (WT_FMT_SET),
    .WT_RD_DW           (WT_RD_DW),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN)
) u_top
(
    // 融合分叉口:独立算子壳恒 tie-off(输出恒走 DRAM);融合走 ops/convdw/convdw_shell。
    //   ⚠ 必须显式连,悬空在仿真里是 z(总账 §9.7)。
    .fuse_en                         (1'b0),
    .fo_vld                          (),
    .fo_dat                          (),
    .fo_rdy                          (1'b0),
    .clk                             (clk),
    .rst_n                           (sync_async_rst_n),

    // CSR(AXI4-Lite,直通 u_top 里的 u_csr)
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

    .model_sw                        (model_sw),

    // 私有 SRAM 口:核与壳同名直通
    .mem0_wen                        (mem0_wen),
    .mem0_waddr                      (mem0_waddr),
    .mem0_wdata                      (mem0_wdata),
    .mem0_ren                        (mem0_ren),
    .mem0_raddr                      (mem0_raddr),
    .mem0_rdata                      (mem0_rdata),
    // ⚠ INT8 档壳上的 mem1_wdata / mem1_rdata 比核那一侧宽一倍:写数据高半截被截掉,读数据高半截没有驱动。
    .mem1_wen                        (mem1_wen),
    .mem1_waddr                      (mem1_waddr),
    .mem1_wdata                      (mem1_wdata),
    .mem1_ren                        (mem1_ren),
    .mem1_raddr                      (mem1_raddr),
    .mem1_rdata                      (mem1_rdata)
);


//=== 4. conv_mcif(4 读 1 写 → M_AXI)==============================
// Conv 专用 MCIF(4 读 + 1 写,无复用、无 tie-0):rd0=dat rd1=wt rd2=ResAdd rd3=BN,wr0=Conv写。
//   INT8 档 pc_mode=1 时 rd3 上跑的是 per-channel 参数表的装载(切换在 conv_top 里,本壳看不出区别)。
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

    // rd1 = wt(权重走单独读口时这个槽空着,见第 5 节)
    .rd_req_vld1      (mcif_rd1_req_vld),
    .rd_req_rdy1      (mcif_rd1_req_rdy),
    .rd_req_pkt1      (Conv2mcif_wt_rd_req_pkt),
    .rd_resp_vld1     (mcif_rd1_resp_vld),
    .rd_resp_rdy1     (mcif_rd1_resp_rdy),
    .rd_resp_pkt1     (mcif_rd1_resp_pkt),
    .rd_fifo_pop1     (mcif_rd1_fifo_pop),

    // rd2 = ResAdd
    .rd_req_vld2      (ConvResAdd2mcif_rd_req_vld),
    .rd_req_rdy2      (ConvResAdd2mcif_rd_req_rdy),
    .rd_req_pkt2      (ConvResAdd2mcif_rd_req_pkt),
    .rd_resp_vld2     (mcif2ConvResAdd_rd_resp_vld),
    .rd_resp_rdy2     (mcif2ConvResAdd_rd_resp_rdy),
    .rd_resp_pkt2     (mcif2ConvResAdd_rd_resp_pkt),
    .rd_fifo_pop2     (ConvResAdd2mcif_rd_fifo_pop),

    // rd3 = BN(pc_mode=1 时 = per-channel 参数表)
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
    .M_AXI_AWID       (M_AXI_AWID),
    .M_AXI_AWADDR     (M_AXI_AWADDR),
    .M_AXI_AWLEN      (M_AXI_AWLEN[log2_AXI_BURST_LEN-1 : 0]),
    .M_AXI_AWSIZE     (M_AXI_AWSIZE),   //=clogb2((`HBM_AXI_DATA_WIDTH/8)-1);
    .M_AXI_AWBURST    (M_AXI_AWBURST),  //=2'b01;
    .M_AXI_AWLOCK     (M_AXI_AWLOCK),   // 1'b0;
    .M_AXI_AWCACHE    (M_AXI_AWCACHE),  //=4'b10
    .M_AXI_AWPROT     (M_AXI_AWPROT),   //=3'h0;
    .M_AXI_AWQOS      (M_AXI_AWQOS),    //=4'h0;
    .M_AXI_AWVALID    (M_AXI_AWVALID),
    .M_AXI_AWREADY    (M_AXI_AWREADY),

    // Wr channel
    .M_AXI_WDATA      (M_AXI_WDATA),
    .M_AXI_WSTRB      (M_AXI_WSTRB),
    .M_AXI_WLAST      (M_AXI_WLAST),
    .M_AXI_WVALID     (M_AXI_WVALID),
    .M_AXI_WREADY     (M_AXI_WREADY),
    .M_AXI_BID        (M_AXI_BID),      // ignore
    .M_AXI_BRESP      (M_AXI_BRESP),    // ignore
    .M_AXI_BVALID     (M_AXI_BVALID),   // Bvalid and Bread means a a write response.
    .M_AXI_BREADY     (M_AXI_BREADY),   // Bvalid and Bread means a a write response.

    // AR channel
    .M_AXI_ARID       (M_AXI_ARID),
    .M_AXI_ARADDR     (M_AXI_ARADDR),
    .M_AXI_ARLEN      (M_AXI_ARLEN[log2_AXI_BURST_LEN-1 : 0]),
    .M_AXI_ARSIZE     (M_AXI_ARSIZE),   //=clogb2((`HBM_AXI_DATA_WIDTH/8)-1);
    .M_AXI_ARBURST    (M_AXI_ARBURST),  //=2'b01;
    .M_AXI_ARLOCK     (M_AXI_ARLOCK),   //=1'b0;
    .M_AXI_ARCACHE    (M_AXI_ARCACHE),  //=4'b10;
    .M_AXI_ARPROT     (M_AXI_ARPROT),   //=3'h0;
    .M_AXI_ARQOS      (M_AXI_ARQOS),    //=4'h0;
    .M_AXI_ARVALID    (M_AXI_ARVALID),
    .M_AXI_ARREADY    (M_AXI_ARREADY),

    // Rd channel
    .M_AXI_RID        (M_AXI_RID),
    .M_AXI_RDATA      (M_AXI_RDATA),
    .M_AXI_RRESP      (M_AXI_RRESP),    // ignore
    .M_AXI_RLAST      (M_AXI_RLAST),
    .M_AXI_RVALID     (M_AXI_RVALID),
    .M_AXI_RREADY     (M_AXI_RREADY)
);

assign M_AXI_AWLEN[7:log2_AXI_BURST_LEN] = {(8-log2_AXI_BURST_LEN){1'b0}};
assign M_AXI_ARLEN[7:log2_AXI_BURST_LEN] = {(8-log2_AXI_BURST_LEN){1'b0}};

//=== 5. 权重读口:走 conv_mcif 的读槽 1,或单独的 WT_RD_DW 位只读口 =====================
generate
if (WT_RD_DW == M_AXI_DATA_WIDTH) begin : g_wt_shared
    // 缺省:权重和激活、残差、BN 一起排 conv_mcif(和加这个参数之前逐根相同)
    assign mcif_rd1_req_vld          = Conv2mcif_wt_rd_req_vld;
    assign Conv2mcif_wt_rd_req_rdy   = mcif_rd1_req_rdy;
    assign mcif2Conv_wt_rd_resp_vld  = mcif_rd1_resp_vld;
    assign mcif_rd1_resp_rdy         = mcif2Conv_wt_rd_resp_rdy;
    assign mcif2Conv_wt_rd_resp_pkt  = mcif_rd1_resp_pkt;
    assign mcif_rd1_fifo_pop         = Conv2mcif_wt_rd_fifo_pop;
    assign M_AXI_WT_ARADDR  = 32'd0;
    assign M_AXI_WT_ARLEN   = 8'd0;
    assign M_AXI_WT_ARVALID = 1'b0;
    assign M_AXI_WT_RREADY  = 1'b1;
    assign wt_bus_err       = 1'b0;
end else begin : g_wt_wide
    // 权重读口的读响应出错(SLVERR / DECERR)进 STATUS.berr,和主口一样
    assign wt_bus_err = M_AXI_WT_RVALID & M_AXI_WT_RREADY & M_AXI_WT_RRESP[1];
    // 读槽 1 空着:不发请求、读回来也没有(读槽只认自己 ID 的响应)
    assign mcif_rd1_req_vld  = 1'b0;
    assign mcif_rd1_resp_rdy = 1'b1;
    assign mcif_rd1_fifo_pop = 1'b0;
    // 权重自己一个 1 读口 MCIF,出口一拍 WT_RD_DW 位。信用给两条最长命令(2 × AXI_BURST_LEN 拍):上一条 8 KB 还没收完就能发下一条,
    //   拆分器手里一直有块可发,平台 axi_rd_2path 的两条 256 位链都不空转(一倍信用时每 8 KB 等一次往返 + 第一条链独自送完的那段)。
    //   读数据不进本模块的 FIFO(R 直通 conv_dma_wt2buf,收不下时靠 AXI 的 RREADY 顶回),多给信用不会丢数。
    wire [M_AXI_ID_WIDTH-1:0] w_arid;
    wire [31:0]               w_araddr;
    wire [log2_AXI_BURST_LEN-1:0] w_arlen;
    wire                      w_arvalid, w_arready;
    wire [WT_RD_DW-1:0]       w_rdata;
    wire [1:0]                w_rresp;
    wire                      w_rlast, w_rvalid, w_rready;
    mcif_rd_1r #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(WT_RD_DW), .LOG2_BURST_LEN(log2_AXI_BURST_LEN),
                 .CREDIT_NUM(2 * `AXI_BURST_LEN), .CREDIT_W(log2_AXI_BURST_LEN + 2)) u_wt_rd (
        .clk(clk), .rst_n(sync_async_rst_n),
        .rd_req_vld0(Conv2mcif_wt_rd_req_vld), .rd_req_rdy0(Conv2mcif_wt_rd_req_rdy), .rd_req_pkt0(Conv2mcif_wt_rd_req_pkt),
        .rd_resp_vld0(mcif2Conv_wt_rd_resp_vld), .rd_resp_rdy0(mcif2Conv_wt_rd_resp_rdy), .rd_resp_pkt0(mcif2Conv_wt_rd_resp_pkt),
        .rd_fifo_pop0(Conv2mcif_wt_rd_fifo_pop),
        .M_AXI_ARID(w_arid), .M_AXI_ARADDR(w_araddr), .M_AXI_ARLEN(w_arlen), .M_AXI_ARSIZE(), .M_AXI_ARBURST(), .M_AXI_ARLOCK(),
        .M_AXI_ARCACHE(), .M_AXI_ARPROT(), .M_AXI_ARQOS(), .M_AXI_ARVALID(w_arvalid), .M_AXI_ARREADY(w_arready),
        .M_AXI_RID({M_AXI_ID_WIDTH{1'b0}}), .M_AXI_RDATA(w_rdata), .M_AXI_RRESP(w_rresp), .M_AXI_RLAST(w_rlast),
        .M_AXI_RVALID(w_rvalid), .M_AXI_RREADY(w_rready)
    );
    // 一条权重读命令最长 128 拍 × 64 字节 = 8 KB:按 4 KB 页拆,下游每笔不跨页、拍数 ≤ 64,满足平台两路读分发(axi_rd_2path)的前提。
    //   用多笔在途的拆分器(axi_rd_4kb_split 的 LLM 那一支,单独成模块):拆出来的两个 4 KB 块同时在途,
    //   axi_rd_2path 把它们分到两条 256 位链上一起走;单笔在途时一次只有一条链在干活,512 位口只有 256 位的速度。
    axi_rd_4kb_split_mo #(.DW(WT_RD_DW), .IDW(M_AXI_ID_WIDTH)) u_wt_split (
        .clk_i(clk), .rst_i(~sync_async_rst_n),
        .s_arid_i(w_arid), .s_araddr_i(w_araddr), .s_arlen_i({{(8-log2_AXI_BURST_LEN){1'b0}}, w_arlen}), .s_arburst_i(2'b01),
        .s_arvalid_i(w_arvalid), .s_arready_o(w_arready),
        .s_rid_o(), .s_rdata_o(w_rdata), .s_rresp_o(w_rresp), .s_rlast_o(w_rlast), .s_rvalid_o(w_rvalid), .s_rready_i(w_rready),
        .m_arid_o(), .m_araddr_o(M_AXI_WT_ARADDR), .m_arlen_o(M_AXI_WT_ARLEN), .m_arburst_o(), .m_arvalid_o(M_AXI_WT_ARVALID),
        .m_arready_i(M_AXI_WT_ARREADY),
        .m_rid_i({M_AXI_ID_WIDTH{1'b0}}), .m_rdata_i(M_AXI_WT_RDATA), .m_rresp_i(M_AXI_WT_RRESP), .m_rlast_i(M_AXI_WT_RLAST),
        .m_rvalid_i(M_AXI_WT_RVALID), .m_rready_o(M_AXI_WT_RREADY)
    );
end
endgenerate

endmodule
