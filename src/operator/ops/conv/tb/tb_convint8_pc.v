`timescale 1ns/1ps
`include "TOP_defines.vh"
`include "CONV_defines.vh"
`ifdef TB_FLAT_TOP
`include "acc_rd512.vh"     // ACC_CONV_WT_RD512 → ACC_RD512:tb 里接不接 dmax_* 看它(tb 排在生成顶层前面编译,要自己先读)
`endif
//=================================================================
// tb_convint8_pc —— INT8 卷积算子(per-channel 版外壳 conv_shell)的端到端自检 tb。
//   ops/convdw/tb/tb_convdw_fuse.v 里有同一套 golden / 布局 / 探针代码的另一份拷贝,改这里时对照那边。
//
//   例化 conv_shell(u_dut)+ dram128(行为级 DRAM,数据宽 `I8_AXI_DAT_WIDTH)。
//   tb 自己:
//     1) 软件算 golden:INT8×INT8 累加 → requant(PC_MODE=1 用逐通道 mult/bias/shift,=0 用整层 REQ_SHIFT)
//        →(RES_MODE=1 且 PC_MODE=0 时)加残差再饱和
//     2) backdoor 把激活 / 权重 /(PC_MODE)参数表 /(RES_MODE)残差写进 dram128
//     3) 当 CSR 主,通过 S_AXI 写 convi8 的寄存器(B4:docs/csr/convi8_csr.md)配置,写 CTRL 启动
//     4) 轮询 STATUS.done,backdoor 读回输出,与 golden 逐字节比对
//     5) 第 3~4 步连跑 MULTI_RUN 次
//   ⚠ 结尾的 PASS / FAIL 只看【最后一次】run 的 errors(每次 run 开头清零,前几次出错只多一行 run i: errors=…);
//     等 done 超时后也照常往下比对。
//
//   DRAM 布局(像素槽 = TOUT 字节,一个字节一个通道):
//     激活: DAT_IN_BASE + mem*TOUT + (chin%TOUT),mem = (chin/TOUT)*HSTRIDE*WIN + hin*WIN + win
//     权重: 顺序 [cog][cig][ky][kx][tout][tio],每步 TOUT 字节(每 lane 1 字节 INT8)
//     参数: PARAM_BASE + g*PC_ROW_PAD_BYTES + i 这个字节 = 第 g 组那一行的 [8*i +: 8](行内布局见 load_params)
//     输出: DAT_OUT_BASE + mem*TOUT + (chout%TOUT),mem = (chout/TOUT)*HOSTRIDE*WOUT + hout*WOUT + wout
//
//   命令行宏:TB_CHIN / TB_CHOUT / TB_WIN / TB_HIN / TB_KX / TB_KY / TB_HSTRIDE / TB_HOSTRIDE 覆盖尺寸;
//             TB_CHIN_REG_RAW:CSR 里的 CHin 写真实值(默认写补齐到 TIN 的值);
//             TB_REG25=<值>:REUSE 寄存器(reuse 位)写这个值(默认 0);每次 op 之后台会读 CFG_ERR(配置错误寄存器)并打一行;
//             TB_PC_MODE(默认 1)/ TB_RELU(默认 0)选逐通道重量化和 ReLU;
//             TB_NO_PC_PATH:被测的 bit 只编进了 TENSOR(CONV_WT_SCALE_SET = 8'h02),不去偷看逐通道参数缓冲 g_pc(它不存在);
//             TB_DATA_DIR="<目录>":不用随机数,换成真实一层的切片(models/w4_layer_cosim.py 写;形状宏在它的 shape.txt),
//             判据是 RTL == Python 整数 golden(INT4 权重的部署流程拿它对台);
//             TB_WT_INT4:被测的 bit 是 INT4 权重档(CONV_WT_FMT_SET = 16'h0001),权重按 4 位打包(随机权重本来就在 -8..7);
//             TB_WOUT_REG / TB_CHOUT_REG / TB_EFFECT_PIXEL_REG=<值>:这几个寄存器写这个值(反向对照用);
//             TB_WT_COMPACT_TAIL:CHout 不是 TOUT 的倍数时尾组权重紧排(配 TB_CHOUT_REG=原值;RTL 的约定见 fsm/conv_fsm_wt.v);
//             TB_WT_BASE_REG / TB_WT_SIZE_REG=<值>:权重基址 / 位数寄存器写这个值(反向对照:单独权重读口时不对齐要被起跑检查拒绝,配 TB_EXPECT_REFUSE);
//             TB_WT_RD512 / TB_WT_RD_SEP=<位宽>:权重走 conv_shell 单独的只读口 M_AXI_WT_*(WT_RD_DW = 512 / 给的位宽,不能等于激活口位宽),
//                       tb 里接一个行为级从机(+wt_lat=<拍> 首拍延迟,缺省 20);[WTRATE] / [OPCYC] 两种口都打;
//             TB_FLAT_TOP:被测的不是单独的 conv_shell,而是 CNN bit 用的生成顶层 aivado_acc_flat_pc.v(模块 aivado_acc_flat,
//                       u_convint8 = 窗口 1;CSR 经 csr_* 写、数据经 dma_* 进 dram128)。再配 TB_WT_RD512 + 编译宏 ACC_CONV_WT_RD512 时
//                       权重走 dmax_* → axi_rd_2path(板级顶层同一个模块)→ 两条 256 位读路,各接一个行为级从机(读 dram128 同一块存储)。
//                       层次路径都写成 `DUT(= u_dut 或 u_flat.u_convint8)。脚本 run_e2e_flat.sh;
//             TB_EXPECT_REFUSE:这一次 op 应当被起跑检查拒绝(STATUS.err、不 busy、没有 done),而且算子一笔都没写,才判 PASS;
//             TB_EXPECT_SCALE_ERR:反向对照 —— 这颗 bit 没编进 CHANNEL 而台写 pc_mode = 1,配置错误寄存器的 [5] 和 STATUS.err
//             必须报出来(卷积的配置错误只记录、不挡起跑,所以不比输出);报了判 PASS,没报判 FAIL。
//   运行参数:+lean_dump=<文件> 把输入和 RTL 输出写成文本,给 formal/ 的 Lean 参考模型对拍(formal/cosim/run_conv.sh)。
//             +lean_stall=<1..127> [+lean_seed=<n>] 给 DRAM 的 W / R 通道加随机停顿(默认不加,见 DRAM 例化前那一段)。
//             编译宏 LEAN_FLOW_MON:例化握手监视器 formal/cosim/lean_flow_monitor.v(formal/cosim/run_flow.sh 用)。
//             +zero_field=<1..7> [+refuse_mask=<十六进制>]:refuse_mask 里置位的那几次 run(按 run 号,缺省 2 = 第 1 次)
//             把一个尺寸寄存器写成 0 —— 1 CHin、2 Win、3 Hin、4 Sx、5 Sy、6 Kx、7 Ky(和浮点卷积 run_refuse 的次序相同)。
//             判据:恰好这几次被起跑检查拒绝(STATUS.err、不 busy、没有 done)、这几次一笔都没写,其余 run 照常全对
//             (最后一次 run 不能在 mask 里)。2026-12-10:INT8 档 Kx = 0 等会挂住,起跑检查补上(docs/rtl-cleanup/2026-12-10-dw-burst.md §11)。
//             TB_DUMP_OUT / TB_TRACE_OUT 打开打印。文件后半的探针按层次路径读 DUT 内部信号。
//=================================================================
module tb_convint8_pc;
`ifdef TB_FLAT_TOP
  `define DUT u_flat.u_convint8   // 生成顶层里的 INT8 卷积
`else
  `define DUT u_dut
`endif
    // ---- 卷积尺寸(小规模,便于验证)----
    localparam TOUT = `Tout;      // 8
    localparam TIN  = `base_Tin;  // 16
    // 极简隔离测试:CHIN=8(单输入组,不攒2笔), CHOUT=16(2个Tout块给pack), 1x1卷积单像素
    // localparam CHIN = 16, CHOUT = 16, WIN = 4, HIN = 4, KX = 2, KY = 2;
    // pack 验证:2 输出组 + 单像素 + 单 reduction(隔离 chout 顺序/pack)
    // localparam CHIN = 16, CHOUT = 16, WIN = 1, HIN = 1, KX = 1, KY = 1;
    // 多像素 + 2 组 + 单 reduction(验证 chout 内层 reorder)
    // localparam CHIN = 16, CHOUT = 16, WIN = 2, HIN = 1, KX = 1, KY = 1;
    // 完整配置。CHIN/CHOUT 随阵列档自适应:CHIN=2*base_Tin(≥base_Tin 且整除),
    //   CHOUT=4*TOUT(=2 个 2*Tout 紧密组,覆盖 conv_post_pack 多对)。
    //   默认 Tin16/Tout8: CHIN=32/CHOUT=32; 32×32: CHIN=64/CHOUT=128。
    // Overridable from the command line so one tb can reproduce a board configuration.
    // Defaults are the historical values -- an unparameterised run is bit-identical to before.
`ifndef TB_CHIN
  `define TB_CHIN (2*`base_Tin)
`endif
`ifndef TB_CHOUT
  `define TB_CHOUT (4*TOUT)
`endif
`ifndef TB_WIN
  `define TB_WIN 4
`endif
`ifndef TB_HIN
  `define TB_HIN 4
`endif
`ifndef TB_KX
  `define TB_KX 2
`endif
`ifndef TB_KY
  `define TB_KY 2
`endif
    localparam CHIN = `TB_CHIN, CHOUT = `TB_CHOUT, WIN = `TB_WIN, HIN = `TB_HIN, KX = `TB_KX, KY = `TB_KY;
    localparam SX = 1, SY = 1, PX = 0, PY = 0;
    // surface stride may exceed the tile: the firmware runs row STRIPS inside a taller
    //   padded image, so reg29/reg31 carry the FULL image height, not the strip's.
`ifndef TB_HSTRIDE
  `define TB_HSTRIDE HIN
`endif
`ifndef TB_HOSTRIDE
  `define TB_HOSTRIDE HOUT
`endif
    localparam WOUT            = (WIN - KX) / SX + 1;        // 3
    localparam HOUT            = (HIN - KY) / SY + 1;        // 3
    localparam HSTRIDE = `TB_HSTRIDE, HOSTRIDE = `TB_HOSTRIDE;
    localparam CHIN_DIV_TOUT   = (CHIN + TOUT - 1) / TOUT;   // 2
    localparam CHOUT_DIV_TOUT  = (CHOUT + TOUT - 1) / TOUT;  // 2
    localparam WT_CHIN_DIV_TIN = (CHIN + TIN - 1) / TIN;     // 1
    localparam CHOUT_PAD       = CHOUT_DIV_TOUT * TOUT;      // 16
    localparam CHIN_PAD_TIN    = WT_CHIN_DIV_TIN * TIN;      // 16
    localparam TIN_DIV_TOUT    = TIN / TOUT;                 // 2
    localparam REQ_SHIFT       = 8;                          // = I8_REQ_SHIFT
`ifndef TB_RELU
  `define TB_RELU 0
`endif
    localparam RELU = `TB_RELU;
    // ResAdd 测试:RES_MODE=1 时 conv 输出再加 INT8 残差(饱和回 INT8)。RES_RELU 控制残差后 relu。
    localparam RES_MODE = 0;
    localparam RES_RELU = 0;
    // per-channel requant test. PC_MODE=1 => per-channel mult/bias/shift (opt-in RTL path).
`ifndef TB_PC_MODE
  `define TB_PC_MODE 1
`endif
    localparam PC_MODE    = `TB_PC_MODE;
`ifndef TB_MULTI_RUN
  `define TB_MULTI_RUN 4
`endif
    localparam MULTI_RUN  = `TB_MULTI_RUN;  // run the conv 4x to catch pc_mode MCIF-credit drift across runs (fifo_pop accounting);形状扫描时可给 1
    localparam PARAM_BASE = 32'h80600000;
    localparam PC_MULT_DW = 18, PC_BIAS_DW = 16, PC_SHFT_DW = 5;
    // 参数化 param-row 布局(随 TOUT,与 pack_pc_params/conv_dma_param/parambuf 一致):
    //   Tout8:40B/组、offset shift[5l]/bias[40+16l]/mult[168+18l];Tout16:80B/组、shift[5l]/bias[80+16l]/mult[336+18l]。
    localparam PC_ROW_DW        = TOUT * (PC_MULT_DW + PC_BIAS_DW + PC_SHFT_DW);
    localparam PC_AXI_DW        = 8 * TOUT;
    localparam PC_BEATS         = (PC_ROW_DW + PC_AXI_DW - 1) / PC_AXI_DW;
    localparam PC_ROW_PAD_BYTES = PC_BEATS * PC_AXI_DW / 8;

    localparam DAT_IN_BASE  = 32'h80100000;
    localparam WT_BASE      = 32'h80300000;
    localparam RES_BASE     = 32'h80400000;  // 残差输入(与原 FP16 convres 同段)
    localparam DAT_OUT_BASE = 32'h80500000;
    // 激活像素槽字节数 = TOUT(对外 AXI 改窄到 DAT_DW*TOUT=8*Tout 后,一拍=Tout 个 INT8=Tout 字节)。
    //   原 2*TOUT 是借用 16*Tout FP16 总线时的半载布局(高半传0,浪费一半读带宽)。
    //   现紧密:每像素槽 Tout 字节全有效。Tout8→8, Tout16→16, Tout32→32。
    localparam PIXEL_IN        = TOUT;
    localparam PIXEL_OUT       = TOUT;  // 输出也紧密:conv_post_pack 直通后每槽 Tout 个 INT8(照 FP16,无配对)
    localparam DAT_IN_SURFACE  = PIXEL_IN * WIN * HSTRIDE;
    localparam DAT_IN_LINE     = PIXEL_IN * WIN;
    localparam DAT_OUT_SURFACE = PIXEL_OUT * WOUT * HOSTRIDE;
    localparam DAT_OUT_LINE    = PIXEL_OUT * WOUT;
`ifdef TB_WT_INT4
    localparam WT_DW           = 4;   // INT4 权重档(CONV_WT_FMT_SET = 16'h0001):DRAM 里两个权重一个字节,低半字节在前
`else
    localparam WT_DW           = 8;
`endif
    // 权重读口一拍几位:TB_WT_RD512 时 512、TB_WT_RD_SEP=<位宽> 时那个位宽(conv_shell 的 WT_RD_DW,权重走单独的只读口 M_AXI_WT_*,接下面的从机),
    //   否则和激活同宽(走 conv_mcif → dram128)
`ifdef TB_WT_RD512
  `ifndef TB_WT_RD_SEP
    `define TB_WT_RD_SEP 512
  `endif
`endif
`ifdef TB_WT_RD_SEP
    localparam TB_WT_RD_DW     = `TB_WT_RD_SEP;
`else
    localparam TB_WT_RD_DW     = `I8_AXI_DAT_WIDTH;
`endif
`ifdef TB_WT_COMPACT_TAIL
    // 未补齐的尾组(CHout 不是 Tout 的倍数、CSR CHout 填原值):conv_fsm_wt 在尾组每个 tap 只读 CHOUT-(组首) 行,
    //   所以 DRAM 里尾组每个 tap 只放有效行(紧排);总位数向上取到 256 位的整数倍,多出来的尾巴不读。
    localparam WT_TAIL_ROWS    = CHOUT - (CHOUT_DIV_TOUT - 1) * TOUT;
    localparam WT_SIZE_RAW     = KX * KY * CHOUT * CHIN_PAD_TIN * WT_DW;
    localparam WT_SIZE_BITS    = (WT_SIZE_RAW + TB_WT_RD_DW - 1) / TB_WT_RD_DW * TB_WT_RD_DW;
`else
    localparam WT_SIZE_BITS    = KX * KY * CHOUT_PAD * CHIN_PAD_TIN * WT_DW;
`endif

    // ---- 时钟复位 ----
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    // ---- S_AXI(tb 当主)----
    reg         S_AWVALID; wire S_AWREADY; reg [31:0] S_AWADDR;
    reg [31:0]  S_WDATA;   reg  S_WVALID;  wire S_WREADY; reg [3:0] S_WSTRB;
    wire [1:0]  S_BRESP;   wire S_BVALID;  reg  S_BREADY;
    reg         S_ARVALID; wire S_ARREADY; reg [31:0] S_ARADDR;
    wire [31:0] S_RDATA;   wire [1:0] S_RRESP; wire S_RVALID; reg S_RREADY;

    // ---- M_AXI(算子主口,接 dram128)----
    wire [3:0]  M_AWID;  wire [31:0] M_AWADDR; wire [7:0] M_AWLEN; wire [2:0] M_AWSIZE;
    wire [1:0]  M_AWBURST; wire M_AWLOCK; wire [3:0] M_AWCACHE; wire [2:0] M_AWPROT; wire [3:0] M_AWQOS;
    wire M_AWVALID; wire M_AWREADY;
    // M_AXI 数据宽 = AXI_DAT_WIDTH(=16*Tout):Tout8→128,Tout16→256,Tout32→512。原写死128(Tout8)。
    wire [`AXI_DAT_WIDTH-1:0] M_WDATA; wire [`AXI_DAT_WIDTH/8-1:0] M_WSTRB; wire M_WLAST, M_WVALID; wire M_WREADY;
    wire [3:0]  M_BID; wire [1:0] M_BRESP; wire M_BVALID; wire M_BREADY;
    wire [3:0]  M_ARID; wire [31:0] M_ARADDR; wire [7:0] M_ARLEN; wire [2:0] M_ARSIZE;
    wire [1:0]  M_ARBURST; wire M_ARLOCK; wire [3:0] M_ARCACHE; wire [2:0] M_ARPROT; wire [3:0] M_ARQOS;
    wire M_ARVALID; wire M_ARREADY;
    wire [3:0]  M_RID; wire [`AXI_DAT_WIDTH-1:0] M_RDATA; wire [1:0] M_RRESP; wire M_RLAST, M_RVALID; wire M_RREADY;

    // ---- mem0/1(私有 SRAM,正常通路不用,model_sw=0)----
    // mem 口宽度随 base_Tin/Tout(model_sw=0 不用,但端口位宽要匹配 DUT 的 mem0 / mem1):
    //   mem0(激活)= base_Tin*8;mem1(权重)= AXI_DAT_WIDTH(= 16*Tout)。
    reg mem0_wen = 0; reg [11:0] mem0_waddr = 0; reg [`base_Tin*`I8_DAT_DW-1:0] mem0_wdata = 0;
    reg mem0_ren = 0; reg [11:0] mem0_raddr = 0; wire [`base_Tin*`I8_DAT_DW-1:0] mem0_rdata;
    reg mem1_wen = 0; reg [12:0] mem1_waddr = 0; reg [`AXI_DAT_WIDTH-1:0] mem1_wdata = 0;
    reg mem1_ren = 0; reg [12:0] mem1_raddr = 0; wire [`AXI_DAT_WIDTH-1:0] mem1_rdata;

    // ================= DUT =================
    // ---- 权重单独只读口(TB_WT_RD512 / TB_WT_RD_SEP 才用)----
    wire [31:0] W_ARADDR; wire [7:0] W_ARLEN; wire W_ARVALID; wire W_ARREADY;
    wire [TB_WT_RD_DW-1:0] W_RDATA; wire [1:0] W_RRESP; wire W_RLAST, W_RVALID; wire W_RREADY;

`ifdef TB_FLAT_TOP
    // ---- 生成的平铺顶层(CNN bit 那一份):CSR 进 csr_*(窗口 1 = 0x40000 起),数据经 dma_* 进 dram128 ----
    //   M_AXI_DATA_WIDTH / DMA_DW 和 SoC 在 CI8_NARROW_ACC + TS_WIDE 下给的一样(`AXI_DAT_WIDTH/2 = 8·Tout,DRAM 256 位)
    localparam [31:0] CSR_WIN = 32'h0004_0000;      // 控制窗口 1(convint8),aivado_acc_flat 的 u_ctrl_xbar 按 addr[21:18] 选
`ifdef ACC_RD512
    wire [3:0] X_ARID;
`endif
    aivado_acc_flat #(.M_AXI_DATA_WIDTH(`AXI_DAT_WIDTH/2), .DMA_DW(`I8_AXI_DAT_WIDTH)) u_flat (
        .clk_i(clk), .rst_i(~rst_n),
        .csr_awvalid_i(S_AWVALID), .csr_awaddr_i(S_AWADDR + CSR_WIN), .csr_wvalid_i(S_WVALID), .csr_wdata_i(S_WDATA),
        .csr_wstrb_i(S_WSTRB), .csr_bready_i(S_BREADY), .csr_arvalid_i(S_ARVALID), .csr_araddr_i(S_ARADDR + CSR_WIN),
        .csr_rready_i(S_RREADY), .csr_awready_o(S_AWREADY), .csr_wready_o(S_WREADY), .csr_bvalid_o(S_BVALID),
        .csr_bresp_o(S_BRESP), .csr_arready_o(S_ARREADY), .csr_rvalid_o(S_RVALID), .csr_rdata_o(S_RDATA), .csr_rresp_o(S_RRESP),
        .mem_awvalid_i(1'b0), .mem_awaddr_i(32'd0), .mem_wvalid_i(1'b0), .mem_wdata_i(32'd0), .mem_wstrb_i(4'd0),
        .mem_bready_i(1'b1), .mem_arvalid_i(1'b0), .mem_araddr_i(32'd0), .mem_rready_i(1'b1),
        .mem_awready_o(), .mem_wready_o(), .mem_bvalid_o(), .mem_bresp_o(), .mem_arready_o(), .mem_rvalid_o(), .mem_rdata_o(), .mem_rresp_o(),
        .dma_awid_o(M_AWID), .dma_awaddr_o(M_AWADDR), .dma_awlen_o(M_AWLEN), .dma_awburst_o(M_AWBURST), .dma_awvalid_o(M_AWVALID),
        .dma_awready_i(M_AWREADY), .dma_wdata_o(M_WDATA), .dma_wstrb_o(M_WSTRB), .dma_wlast_o(M_WLAST), .dma_wvalid_o(M_WVALID),
        .dma_wready_i(M_WREADY), .dma_bid_i(M_BID), .dma_bresp_i(M_BRESP), .dma_bvalid_i(M_BVALID), .dma_bready_o(M_BREADY),
        .dma_arid_o(M_ARID), .dma_araddr_o(M_ARADDR), .dma_arlen_o(M_ARLEN), .dma_arburst_o(M_ARBURST), .dma_arvalid_o(M_ARVALID),
        .dma_arready_i(M_ARREADY), .dma_rid_i(M_RID), .dma_rdata_i(M_RDATA), .dma_rresp_i(M_RRESP), .dma_rlast_i(M_RLAST),
        .dma_rvalid_i(M_RVALID), .dma_rready_o(M_RREADY),
`ifdef ACC_RD512
        // 平台的 512 位读口:接下面的 axi_rd_2path(和板级顶层 zcu102_top_psonly.v 里的 u_mx_2path 同一个模块)
        .dmax_arid_o(X_ARID), .dmax_araddr_o(W_ARADDR), .dmax_arlen_o(W_ARLEN), .dmax_arvalid_o(W_ARVALID), .dmax_arready_i(W_ARREADY),
        .dmax_rdata_i(W_RDATA), .dmax_rresp_i(W_RRESP), .dmax_rlast_i(W_RLAST), .dmax_rvalid_i(W_RVALID), .dmax_rready_o(W_RREADY),
`endif
        .intr_o()
    );
`else
    conv_shell #(.WT_RD_DW(TB_WT_RD_DW)) u_dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .S_AXI_AWVALID (S_AWVALID),
        .S_AXI_AWREADY (S_AWREADY),
        .S_AXI_AWADDR  (S_AWADDR),
        .S_AXI_WDATA   (S_WDATA),
        .S_AXI_WVALID  (S_WVALID),
        .S_AXI_WREADY  (S_WREADY),
        .S_AXI_WSTRB   (S_WSTRB),
        .S_AXI_BRESP   (S_BRESP),
        .S_AXI_BVALID  (S_BVALID),
        .S_AXI_BREADY  (S_BREADY),
        .S_AXI_ARVALID (S_ARVALID),
        .S_AXI_ARREADY (S_ARREADY),
        .S_AXI_ARADDR  (S_ARADDR),
        .S_AXI_RDATA   (S_RDATA),
        .S_AXI_RRESP   (S_RRESP),
        .S_AXI_RVALID  (S_RVALID),
        .S_AXI_RREADY  (S_RREADY),
        .model_sw      (1'b0),
        .mem0_wen      (mem0_wen),
        .mem0_waddr    (mem0_waddr),
        .mem0_wdata    (mem0_wdata),
        .mem0_ren      (mem0_ren),
        .mem0_raddr    (mem0_raddr),
        .mem0_rdata    (mem0_rdata),
        .mem1_wen      (mem1_wen),
        .mem1_waddr    (mem1_waddr),
        .mem1_wdata    (mem1_wdata),
        .mem1_ren      (mem1_ren),
        .mem1_raddr    (mem1_raddr),
        .mem1_rdata    (mem1_rdata),
        .M_AXI_AWID    (M_AWID),
        .M_AXI_AWADDR  (M_AWADDR),
        .M_AXI_AWLEN   (M_AWLEN),
        .M_AXI_AWSIZE  (M_AWSIZE),
        .M_AXI_AWBURST (M_AWBURST),
        .M_AXI_AWLOCK  (M_AWLOCK),
        .M_AXI_AWCACHE (M_AWCACHE),
        .M_AXI_AWPROT  (M_AWPROT),
        .M_AXI_AWQOS   (M_AWQOS),
        .M_AXI_AWVALID (M_AWVALID),
        .M_AXI_AWREADY (M_AWREADY),
        .M_AXI_WDATA   (M_WDATA),
        .M_AXI_WSTRB   (M_WSTRB),
        .M_AXI_WLAST   (M_WLAST),
        .M_AXI_WVALID  (M_WVALID),
        .M_AXI_WREADY  (M_WREADY),
        .M_AXI_BID     (M_BID),
        .M_AXI_BRESP   (M_BRESP),
        .M_AXI_BVALID  (M_BVALID),
        .M_AXI_BREADY  (M_BREADY),
        .M_AXI_ARID    (M_ARID),
        .M_AXI_ARADDR  (M_ARADDR),
        .M_AXI_ARLEN   (M_ARLEN),
        .M_AXI_ARSIZE  (M_ARSIZE),
        .M_AXI_ARBURST (M_ARBURST),
        .M_AXI_ARLOCK  (M_ARLOCK),
        .M_AXI_ARCACHE (M_ARCACHE),
        .M_AXI_ARPROT  (M_ARPROT),
        .M_AXI_ARQOS   (M_ARQOS),
        .M_AXI_ARVALID (M_ARVALID),
        .M_AXI_ARREADY (M_ARREADY),
        .M_AXI_RID     (M_RID),
        .M_AXI_RDATA   (M_RDATA),
        .M_AXI_RRESP   (M_RRESP),
        .M_AXI_RLAST   (M_RLAST),
        .M_AXI_RVALID  (M_RVALID),
        .M_AXI_RREADY  (M_RREADY),
        .M_AXI_WT_ARADDR  (W_ARADDR),
        .M_AXI_WT_ARLEN   (W_ARLEN),
        .M_AXI_WT_ARVALID (W_ARVALID),
        .M_AXI_WT_ARREADY (W_ARREADY),
        .M_AXI_WT_RDATA   (W_RDATA),
        .M_AXI_WT_RRESP   (W_RRESP),
        .M_AXI_WT_RLAST   (W_RLAST),
        .M_AXI_WT_RVALID  (W_RVALID),
        .M_AXI_WT_RREADY  (W_RREADY)
    );
`endif

    // ================= 可选:W / R 通道随机停顿 =================
    //   给 formal/ 的握手对拍用(formal/cosim/run_flow.sh)。运行时带 +lean_stall=<1..127> 才起作用:
    //   每拍停顿的概率 ≈ 数值/128;+lean_seed=<n> 换一组停顿。不带时 stall_thr = 0,下面四根线就是直连,
    //   算子看到的 DRAM 时序与无停顿时逐拍相同。随机数用自己的移位寄存器,不动 $random 的序列(激活 / 权重不变)。
    //   W:停顿 = 这一拍 DRAM 不给 WREADY。R:停顿 = 把还没给出去的 RVALID 往后压;已经给出去的在握手前不收回。
    wire        D_WVALID, D_WREADY, D_RVALID, D_RREADY;  // DRAM 一侧的四根握手线
    reg  [31:0] stall_lfsr = 32'h1234_5678;
    reg  [31:0] stall_nxt;
    integer    stall_thr  = 0;
    integer    stall_seed = 0;
    reg r_shown = 1'b0;
    initial begin
        if (!$value$plusargs("lean_stall=%d", stall_thr)) stall_thr = 0;
        if ($value$plusargs("lean_seed=%d", stall_seed)) stall_lfsr = 32'h1234_5678 ^ (stall_seed * 32'h9E37_79B9);
    end
    always @(posedge clk) begin
        stall_nxt = stall_lfsr;
        stall_nxt = stall_nxt ^ (stall_nxt << 13);
        stall_nxt = stall_nxt ^ (stall_nxt >> 17);
        stall_nxt = stall_nxt ^ (stall_nxt << 5);
        stall_lfsr <= stall_nxt;
        r_shown    <= M_RVALID & ~M_RREADY;
    end
    wire stall_w = (stall_thr != 0) && ({25'd0, stall_lfsr[6:0]}   < stall_thr);
    wire stall_r = (stall_thr != 0) && ({25'd0, stall_lfsr[22:16]} < stall_thr);
    wire r_open = r_shown | ~stall_r;
    assign D_WVALID = M_WVALID & ~stall_w;
    assign M_WREADY = D_WREADY & ~stall_w;
    assign M_RVALID = D_RVALID & r_open;
    assign D_RREADY = M_RREADY & r_open;

    // ================= DRAM =================
    dram128 #(.MEM_BASE(32'h80000000), .MEM_BYTES(32'h00800000), .DW(`I8_AXI_DAT_WIDTH)) u_dram (
        .clk     (clk),
        .rst_n   (rst_n),
        .awid    (M_AWID),
        .awaddr  (M_AWADDR),
        .awlen   (M_AWLEN),
        .awvalid (M_AWVALID),
        .awready (M_AWREADY),
        .wdata   (M_WDATA),
        .wstrb   (M_WSTRB),
        .wlast   (M_WLAST),
        .wvalid  (D_WVALID),
        .wready  (D_WREADY),
        .bid     (M_BID),
        .bresp   (M_BRESP),
        .bvalid  (M_BVALID),
        .bready  (M_BREADY),
        .arid    (M_ARID),
        .araddr  (M_ARADDR),
        .arlen   (M_ARLEN),
        .arvalid (M_ARVALID),
        .arready (M_ARREADY),
        .rid     (M_RID),
        .rdata   (M_RDATA),
        .rresp   (M_RRESP),
        .rlast   (M_RLAST),
        .rvalid  (D_RVALID),
        .rready  (D_RREADY)
    );

// ================= 权重单独只读口的行为级从机(TB_WT_RD512 / TB_WT_RD_SEP)=================
    //   读的是 u_dram 同一块存储(rd_byte):权重在 DRAM 里的字节次序和 256 位时一样。时序:收 AR 进一个 8 深队列,
    //   队头等 +wt_lat 拍(缺省 20,约等于纯 PS 链上一笔读的往返)后每拍给一拍,+lean_stall 时和主口一样随机停顿 R。
    //   同时检查平台两路读分发(axi_rd_2path)对上游的要求:首拍地址按一拍对齐(512 位 = 64 字节)、一笔不跨 4 KB 页、
    //   拍数 ≤ 4096 / 一拍字节数(512 位 = 64);违反就报 [WTRD-ERR]。
`ifdef TB_WT_RD_SEP
    integer      wt_lat = 20;
    integer      wtrd_err = 0;
    initial if (!$value$plusargs("wt_lat=%d", wt_lat)) wt_lat = 20;
    reg [31:0]   wq_addr [0:7];
    reg [7:0]    wq_len  [0:7];
    reg [3:0]    wq_wp = 0, wq_rp = 0;
    wire [3:0]   wq_cnt = wq_wp - wq_rp;
    reg  [7:0]   wr_beat = 0;
    integer      wr_wait = 0;
    reg          w_rvalid_q = 1'b0;
    localparam   WB = TB_WT_RD_DW / 8;   // 一拍几字节
    reg [TB_WT_RD_DW-1:0] w_rdata_q;
    reg          w_rlast_q;
`ifndef TB_FLAT_TOP
    assign W_ARREADY = (wq_cnt < 4'd8);
    assign W_RVALID  = w_rvalid_q;
    assign W_RDATA   = w_rdata_q;
    assign W_RLAST   = w_rlast_q;
`endif
    // +wt_rerr_beat=N:权重口第 N 次读数据握手(从 1 数)那一拍 RRESP = SLVERR(STATUS.berr 的对拍,配 +expect_berr=1)
    integer      wt_rerr_beat = 0, wt_r_n = 0;
    initial if (!$value$plusargs("wt_rerr_beat=%d", wt_rerr_beat)) wt_rerr_beat = 0;
    always @(posedge clk) if (W_RVALID && W_RREADY) wt_r_n = wt_r_n + 1;
`ifndef TB_FLAT_TOP
    assign W_RRESP   = (wt_rerr_beat != 0 && wt_r_n + 1 == wt_rerr_beat) ? 2'b10 : 2'b00;
`endif
    function [TB_WT_RD_DW-1:0] beat_wide; input [31:0] a; integer bi;
        begin for (bi = 0; bi < WB; bi = bi + 1) beat_wide[8*bi +: 8] = u_dram.rd_byte(a + bi); end
    endfunction
    always @(posedge clk) begin
        if (W_ARVALID && W_ARREADY) begin
            if (W_ARADDR % WB != 0) begin wtrd_err = wtrd_err + 1; $display("[WTRD-ERR] AR addr %h not %0dB aligned", W_ARADDR, WB); end
            if ({20'd0, W_ARADDR[11:0]} + ({24'd0, W_ARLEN} + 32'd1) * WB > 32'd4096) begin
                wtrd_err = wtrd_err + 1; $display("[WTRD-ERR] AR %h len %0d crosses 4 KB", W_ARADDR, W_ARLEN + 1); end
            if ({24'd0, W_ARLEN} + 32'd1 > 4096 / WB) begin wtrd_err = wtrd_err + 1; $display("[WTRD-ERR] AR len %0d > %0d beats", W_ARLEN + 1, 4096 / WB); end
            wq_addr[wq_wp[2:0]] <= W_ARADDR;
            wq_len[wq_wp[2:0]]  <= W_ARLEN;
            wq_wp <= wq_wp + 1;
        end
`ifndef TB_FLAT_TOP
        if (w_rvalid_q && W_RREADY) w_rvalid_q <= 1'b0;
        if ((!w_rvalid_q || W_RREADY) && wq_cnt != 0) begin
            if (wr_beat == 0 && wr_wait < wt_lat) wr_wait = wr_wait + 1;
            else if (r_open) begin
                w_rdata_q  <= beat_wide(wq_addr[wq_rp[2:0]] + {24'd0, wr_beat} * WB);
                w_rlast_q  <= (wr_beat == wq_len[wq_rp[2:0]]);
                w_rvalid_q <= 1'b1;
                if (wr_beat == wq_len[wq_rp[2:0]]) begin wr_beat <= 0; wr_wait = 0; wq_rp <= wq_rp + 1; end
                else wr_beat <= wr_beat + 1;
            end
        end
`endif
    end
`ifdef TB_FLAT_TOP
  `ifndef ACC_RD512
    TB_FLAT_TOP_with_TB_WT_RD_SEP_needs_ACC_CONV_WT_RD512 u_tb_cfg_check ();   // 故意不存在的模块:生成顶层没开宽口
  `endif
    // ---- 平台两路读分发(板级顶层的 axi_rd_2path):上游 512 位 = W_*,下游两条 256 位读路,各接一个行为级从机 ----
    //   从机和上面 512 位那一个同一套时序:AR 进 8 深队列,队头等 +wt_lat 拍后每拍一拍(+lean_stall 时随机停顿);
    //   +wt_rerr_beat=N:第 0 条路第 N 拍(从 1 数)RRESP = SLVERR(axi_rd_2path 把它并进上游那一拍)。
    wire [31:0]  P_ARADDR [0:1];  wire [7:0] P_ARLEN [0:1];  wire P_ARVALID [0:1];  wire P_ARREADY [0:1];
    wire [255:0] P_RDATA  [0:1];  wire [1:0] P_RRESP [0:1];  wire P_RVALID  [0:1];  wire P_RREADY  [0:1];
    wire [3:0]   W_RID_unused;
    axi_rd_2path u_rd2p (
        .clk_i(clk), .rst_i(~rst_n),
        .s_arid_i(4'd0), .s_araddr_i(W_ARADDR), .s_arlen_i(W_ARLEN), .s_arvalid_i(W_ARVALID), .s_arready_o(W_ARREADY),
        .s_rid_o(W_RID_unused), .s_rdata_o(W_RDATA), .s_rresp_o(W_RRESP), .s_rlast_o(W_RLAST), .s_rvalid_o(W_RVALID), .s_rready_i(W_RREADY),
        .m0_araddr_o(P_ARADDR[0]), .m0_arlen_o(P_ARLEN[0]), .m0_arvalid_o(P_ARVALID[0]), .m0_arready_i(P_ARREADY[0]),
        .m0_rdata_i(P_RDATA[0]), .m0_rresp_i(P_RRESP[0]), .m0_rvalid_i(P_RVALID[0]), .m0_rready_o(P_RREADY[0]),
        .m1_araddr_o(P_ARADDR[1]), .m1_arlen_o(P_ARLEN[1]), .m1_arvalid_o(P_ARVALID[1]), .m1_arready_i(P_ARREADY[1]),
        .m1_rdata_i(P_RDATA[1]), .m1_rresp_i(P_RRESP[1]), .m1_rvalid_i(P_RVALID[1]), .m1_rready_o(P_RREADY[1])
    );
    function [255:0] beat256; input [31:0] a; integer bi;
        begin for (bi = 0; bi < 32; bi = bi + 1) beat256[8*bi +: 8] = u_dram.rd_byte(a + bi); end
    endfunction
    integer path_beats0 = 0, path_beats1 = 0, path_ars0 = 0, path_ars1 = 0;   // 两条路各收了几笔 AR、给了几拍(结尾打一行)
    genvar gp;
    for (gp = 0; gp < 2; gp = gp + 1) begin : g_path
        reg [31:0]  q_addr [0:7];
        reg [7:0]   q_len  [0:7];
        reg [3:0]   q_wp = 0, q_rp = 0;
        wire [3:0]  q_cnt = q_wp - q_rp;
        reg [7:0]   beat = 0;
        integer     wait_n = 0, nbeat = 0;
        reg         rv = 1'b0;
        reg [255:0] rd;
        reg [1:0]   rr = 2'b00;
        assign P_ARREADY[gp] = (q_cnt < 4'd8);
        assign P_RVALID[gp]  = rv;
        assign P_RDATA[gp]   = rd;
        assign P_RRESP[gp]   = rr;
        always @(posedge clk) begin
            if (P_ARVALID[gp] && P_ARREADY[gp]) begin
                q_addr[q_wp[2:0]] <= P_ARADDR[gp];  q_len[q_wp[2:0]] <= P_ARLEN[gp];  q_wp <= q_wp + 1;
                if (gp == 0) path_ars0 = path_ars0 + 1; else path_ars1 = path_ars1 + 1;
            end
            if (rv && P_RREADY[gp]) begin
                rv <= 1'b0;
                if (gp == 0) path_beats0 = path_beats0 + 1; else path_beats1 = path_beats1 + 1;
            end
            if ((!rv || P_RREADY[gp]) && q_cnt != 0) begin
                if (beat == 0 && wait_n < wt_lat) wait_n = wait_n + 1;
                else if (r_open) begin
                    nbeat = nbeat + 1;
                    rd <= beat256(q_addr[q_rp[2:0]] + {24'd0, beat} * 32);
                    rr <= (gp == 0 && wt_rerr_beat != 0 && nbeat == wt_rerr_beat) ? 2'b10 : 2'b00;
                    rv <= 1'b1;
                    if (beat == q_len[q_rp[2:0]]) begin beat <= 0; wait_n = 0; q_rp <= q_rp + 1; end
                    else beat <= beat + 1;
                end
            end
        end
    end
`endif
`else
    assign W_ARREADY = 1'b0; assign W_RDATA = {TB_WT_RD_DW{1'b0}}; assign W_RRESP = 2'b00;
    assign W_RLAST = 1'b0;  assign W_RVALID = 1'b0;
`endif

    // ================= 整个 op 的拍数(两种读口宽度都打)=================
    //   从 dma_DAT_start / dma_WT_start 里先到的那一拍,到 done_o 升起。[OPCYC] 一次 op 一行,附形状,给 DSE 的读口宽度那一维当标定。
    integer op_t0 = 0; reg op_busy = 1'b0; reg done_q = 1'b0;
    always @(posedge clk) begin
        done_q <= `DUT.done_o;
        if (!op_busy && (`DUT.u_top.dma_DAT_start || `DUT.u_top.dma_WT_start)) begin op_busy <= 1'b1; op_t0 = wt_cyc_now; end
        if (op_busy && `DUT.done_o && !done_q) begin
            op_busy <= 1'b0;
            $display("[OPCYC] tout=%0d tin=%0d wt_rd_dw=%0d chin=%0d chout=%0d hin=%0d win=%0d k=%0dx%0d wt_bytes=%0d cycles=%0d",
                     TOUT, TIN, TB_WT_RD_DW, CHIN, CHOUT, HIN, WIN, KY, KX, WT_SIZE_BITS / 8, wt_cyc_now - op_t0);
        end
    end

    // ================= 权重搬运的吞吐(两种读口宽度都打)=================
    //   每次权重 DMA:从 dma_WT_start 到 dma_wt_done 的拍数、收下的拍数、字节数 → 每拍几字节。[WTRATE] 一次 op 一行。
    integer wt_t0 = 0, wt_cyc_now = 0, wt_beats = 0; reg wt_busy = 1'b0;
    always @(posedge clk) begin
        wt_cyc_now = wt_cyc_now + 1;
        if (`DUT.u_top.dma_WT_start) begin wt_busy <= 1'b1; wt_t0 = wt_cyc_now; wt_beats = 0; end
        if (wt_busy && `DUT.u_top.mcif2dma_wt_rd_resp_vld && `DUT.u_top.mcif2dma_wt_rd_resp_rdy) wt_beats = wt_beats + 1;
        if (wt_busy && `DUT.u_top.dma_wt_done) begin
            wt_busy <= 1'b0;
            $display("[WTRATE] wt_rd_dw=%0d beats=%0d cycles=%0d bytes/cycle=%0d.%02d", TB_WT_RD_DW, wt_beats, wt_cyc_now - wt_t0,
                     (wt_beats * TB_WT_RD_DW / 8) / (wt_cyc_now - wt_t0), ((wt_beats * TB_WT_RD_DW / 8) * 100 / (wt_cyc_now - wt_t0)) % 100);
`ifdef TB_WT_RD_SEP
            // 拍数要正好是 权重位数 / 一拍位数:多读了数值照样对(多出来的行没人用),但大层会写出权重 SRAM 的范围
            if (wt_beats != WT_SIZE_BITS / TB_WT_RD_DW) begin
                wtrd_err = wtrd_err + 1;
                $display("[WTRD-ERR] 这次收了 %0d 拍权重,应当 %0d 拍", wt_beats, WT_SIZE_BITS / TB_WT_RD_DW);
            end
`endif
        end
    end

`ifdef LEAN_FLOW_MON
    // ================= 可选:握手监视器(formal/cosim/lean_flow_monitor.v)=================
    //   编译时带 -DLEAN_FLOW_MON 并把那个文件加进来才有。只读 DUT 内部信号,逐拍核对 formal/ 里证明的那几条不变式。
    `define LM_BSC  `DUT.u_top.u_buf.u_buf_stripe_control
    `define LM_FIFO `DUT.u_top.u_hs_fifo_cacc_out
    `define LM_FD   `DUT.u_top.u_fsm.u_fsm_dat
    `define LM_FW   `DUT.u_top.u_fsm.u_fsm_wt
    `define LM_SC   `DUT.u_top.u_systolic_top.split[0].u_systolic_control
    lean_flow_monitor #(.TOUT(TOUT)) u_lean_mon (
        .clk         (clk),
        .rst_n       (rst_n),
        .fifo_depth  (`LM_FIFO.FIFO_DEPTH),
        .credit_cnt  (`LM_BSC.credit_cnt),
        .grant       (`LM_BSC.credit_cnt_decrease),
        .want_out    (`LM_FD.rd_feature_data_vld & `LM_FD.CHinKyKx_max_now_comb),
        .fifo_push   (`LM_FIFO.data_in_vld),
        .fifo_in_rdy (`LM_FIFO.data_in_rdy),
        .fifo_pop    (`LM_BSC.credit_vld),
        .ahead_cnt   (`LM_BSC.wt_group_ahead_cnt),
        .wt_hs       (`LM_FW.tout_will_update_now),
        .wt_last     (`LM_FW.rd_wt_last_comb),
        .wt_row      (`LM_FW.tout),
        .dat_hs      (`LM_FD.stripe_pix_cnt_will_update_now),
        .dat_first   (`LM_FD.stripe_pix_loop_start_comb),
        .dat_last    (`LM_FD.rd_stripe_pix_loop_end_comb),
        .mac_wt_vld  (`LM_SC.wt_vld),
        .mac_wt_cnt  (`LM_SC.wt_cnt),
        .mac_dat_vld (`LM_SC.dat_vld),
        .mac_start   (`LM_SC.stripe_pix_loop_start),
        .mac_copy    (`LM_SC.wt_load_reg2),
        .wt_load_cnt (`LM_SC.wt_load_cnt),
        .pc_mode     (`DUT.u_top.pc_mode),
        .op_start    (`DUT.u_top.dma_WT_start),
        .dat_grp     (`LM_FD.chout),
        .dat_max     (`LM_FD.CHinKyKx_max_now_comb),
        .rd_base     (`DUT.u_top.pc_rd_chout_base),
        .rd_row      (`DUT.u_top.g_pc.u_pc_parambuf.rd_row),
        .acc_dat_vld (`DUT.u_top.u_systolic_top.mac2acc_dat_vld),
        .acc_row     (`DUT.u_top.u_systolic_top.g_param_delay.params_dly),
        .pw_vld      (`DUT.u_top.pc_wr_vld),
        .pw_group    (`DUT.u_top.pc_wr_group)
    );

    // 第二个监视器(formal/cosim/lean_buf_monitor.v):放行的读请求读到的是不是这次搬进 SRAM 的那个字。
    `define LB_BUF `DUT.u_top.u_buf
    `define LB_D2B `DUT.u_top.u_dma.u_dma_dat_top.u_dat2buf
    `define LB_W2B `DUT.u_top.u_dma.u_dma_wt_top.u_wt2buf
    lean_buf_monitor u_lean_buf (
        .clk             (clk),
        .rst_n           (rst_n),
        .Win             (`LB_D2B.Win),
        .Hin             (`LB_D2B.Hin),
        .Hin_x_Win       (`LB_D2B.Hin_x_Win),
        .CHin_div_Tin    (`LB_D2B.CHin_div_Tin),
        .dat_aw          (`LB_BUF.LOG2_DAT_BRAM_DEPTH),
        .h_bits          (`LB_BUF.log2_H),
        .w_bits          (`LB_BUF.log2_W),
        .burst_len       (`LB_D2B.AXI_BURST_LEN),
        .buf_init        (`LB_BUF.buf_init),
        .dat_start       (`LB_D2B.start),
        .dat_beat_wr     (`LB_D2B.mem_rd_en),
        .d_chin          (`LB_D2B.chin),
        .d_hin           (`LB_D2B.hin),
        .d_wburst        (`LB_D2B.w_burst_cnt),
        .d_len           (`LB_D2B.len_cnt),
        .dat_done        (`LB_D2B.dma_dat_done),
        .dat_wr_en       (`LB_BUF.dma2buf_DAT_wr_en),
        .dat_wr_addr     (`LB_BUF.dma2buf_DAT_wr_addr),
        .row_updt        (`LB_BUF.wr_dat_hin_num_updt),
        .row_num         (`LB_BUF.wr_dat_hin_num),
        .dat_hs          (`LB_BUF.rd_feature_data_vld & `LB_BUF.rd_feature_data_rdy),
        .rd_hin          (`LB_BUF.rd_feature_hin),
        .rd_win          (`LB_BUF.rd_feature_win),
        .rd_chin         (`LB_BUF.rd_feature_chin),
        .dat_blk         (`LB_BUF.rd_feature_data_vld & ~`LB_BUF.rd_feature_data_rdy & `LB_BUF.dat_ch_go),
        .sram_rd_en      (`LB_BUF.DAT_buf_rd_en),
        .sram_rd_addr    (`LB_BUF.DAT_buf_rd_addr),
        .wt_start        (`LB_W2B.start),
        .wt_done         (`LB_W2B.done),
        .wt_wr_en        (`LB_BUF.dma2buf_WT_wr_en),
        .wt_wr_addr      (`LB_BUF.dma2buf_WT_wr_addr),
        .wt_num          (`LB_BUF.WT_BRAM_NUM),
        .wt_addr_dma     (`LB_BUF.wr_wt_addr_dma),
        .wt_hs           (`LB_BUF.rd_wt_addr_vld & `LB_BUF.rd_wt_addr_rdy),
        .rd_wt_addr      (`LB_BUF.rd_wt_addr),
        .wt_blk          (`LB_BUF.rd_wt_addr_vld & ~`LB_BUF.rd_wt_addr_rdy & `LB_BUF.wt_ch_go),
        .wt_sram_rd_en   (`LB_BUF.WT_buf_rd_en),
        .wt_sram_rd_addr (`LB_BUF.WT_buf_rd_addr)
    );
`endif

    // ---- 软件数据 ----
    integer act[0:CHIN-1][0:HIN-1][0:WIN-1];   // INT8 激活
    integer wt [0:CHOUT-1][0:CHIN-1][0:KY-1][0:KX-1];  // INT8 权重
    integer res[0:CHOUT-1][0:HOUT-1][0:WOUT-1];        // INT8 残差(RES_MODE)
    integer gold[0:CHOUT-1][0:HOUT-1][0:WOUT-1];       // golden INT8 输出
    // per-channel requant params (PC_MODE)
    integer pcmult[0:CHOUT-1];
    integer pcbias[0:CHOUT-1];
    integer pcshift[0:CHOUT-1];
`ifdef TB_DATA_DIR
    reg [31:0] f_act [0:CHIN*HIN*WIN-1];        // TB_DATA_DIR 的六个文件(见初始化那一段)
    reg [31:0] f_wt  [0:CHOUT*CHIN*KY*KX-1];
    reg [31:0] f_mult[0:CHOUT-1], f_shift[0:CHOUT-1], f_bias[0:CHOUT-1];
    reg [31:0] f_gold[0:CHOUT*HOUT*WOUT-1];
    integer    pyg_tb_diff;
`endif

    // ---- INT8 饱和(ResAdd 后)----
    function integer sat8; input integer v;
        begin
            if (RES_RELU && v < 0) sat8 = 0;
            else if (v > 127)  sat8 = 127;
            else if (v < -128) sat8 = -128;
            else sat8 = v;
        end
    endfunction

    // ---- requantize golden(和 common_core_requant.v 位级一致)----
    function integer requant; input integer acc;
        integer bias, sh, relued, qmax, qmin;
        begin
            qmax = 127; qmin = -128;
            bias = (REQ_SHIFT == 0) ? 0 : (1 << (REQ_SHIFT - 1));
            sh = (acc + bias) >>> REQ_SHIFT;  // 算术右移(整数)
            relued = (RELU && sh < 0) ? 0 : sh;
            if (relued > qmax) requant = qmax;
            else if (relued < qmin) requant = qmin;
            else requant = relued;
        end
    endfunction

    // ---- per-channel requantize golden(和 common_core_requant.v mode1 位级一致)----
    function integer requant_pc; input integer acc; input integer co_;
        integer m, b, s, rb, prod, sh, relued;
        begin
            m = pcmult[co_]; b = pcbias[co_]; s = pcshift[co_];
            prod = acc * m;
            rb   = (s == 0) ? 0 : (1 << (s - 1));
            sh   = (prod + rb) >>> s;
            sh   = sh + b;
            relued = (RELU && sh <  0) ? 0 : sh;
            if (relued > 127)       requant_pc = 127;
            else if (relued < -128) requant_pc = -128;
            else                    requant_pc = relued;
        end
    endfunction

    // ---- 8bit 有符号截断(模拟 INT8 wrap)----
    function integer s8; input integer v; integer t;
        begin t = v & 8'hFF; if (t >= 128) t = t - 256; s8 = t; end
    endfunction

    integer ci, co, hh, ww, ky, kx, hi, wi, acc_sum;
    // ============ 主流程 ============
    integer errors, total, timeout_cnt, runi;
    reg     scale_err_seen = 1'b0;   // TB_EXPECT_SCALE_ERR:cfg_err[5] 和 STATUS.err 都看到了
    integer berr_runs = 0;           // STATUS.berr(总线出错)为 1 的次数;+expect_berr=1 时要恰好 1 次,否则要 0 次
    integer expect_berr = 0;
    initial if (!$value$plusargs("expect_berr=%d", expect_berr)) expect_berr = 0;
    integer refused_runs = 0;        // 被起跑检查拒绝的次数(STATUS:err、不 busy、没有 done)
    integer aw_fires = 0;            // 算子主口上的写地址握手数(TB_EXPECT_REFUSE:必须是 0)
    always @(posedge clk) if (M_AWVALID && M_AWREADY) aw_fires = aw_fires + 1;
    reg lean_no_init = 1'b0;
    // +zero_field / +refuse_mask(见文件头):哪几次 run 写 0、应当被拒
    integer zero_field = 0;
    reg [31:0] refuse_mask = 32'h2;
    reg [31:0] refused_set = 32'h0;  // 实际被拒的 run
    integer aw_in_ref = 0;           // 被拒的那几次 run 里的写地址握手数(必须是 0)
    integer aw_at_start = 0;
    reg     zrun = 1'b0;
    initial begin
        if ($test$plusargs("lean_no_init")) lean_no_init = 1'b1;
        if (!$value$plusargs("zero_field=%d", zero_field)) zero_field = 0;
        if (!$value$plusargs("refuse_mask=%h", refuse_mask)) refuse_mask = 32'h2;
        // 1) 随机生成 INT8 激活/权重
        for (ci = 0; ci < CHIN; ci = ci + 1) for (hh = 0; hh < HIN; hh = hh + 1) for (ww = 0; ww < WIN; ww = ww + 1)
            act[ci][hh][ww] = s8($random);
        for (co = 0; co < CHOUT; co = co + 1) for (ci = 0; ci < CHIN; ci = ci + 1) for (ky = 0; ky < KY; ky = ky + 1) for (kx = 0; kx < KX; kx = kx + 1)
            wt[co][ci][ky][kx] = s8($random) >>> 4;  // 权重小一点(-8..7),避免累加爆 + 移位后非零
        // 残差 INT8(RES_MODE 用)
        for (co = 0; co < CHOUT; co = co + 1) for (hh = 0; hh < HOUT; hh = hh + 1) for (ww = 0; ww < WOUT; ww = ww + 1)
            res[co][hh][ww] = s8($random);
        // per-channel params(distinct per output channel; chosen so outputs span INT8 range)
        for (co = 0; co < CHOUT; co = co + 1) begin
            pcmult[co] = 180 + 5 * (co % 16);  // ~2^8, distinct
            pcshift[co] = 16 + (co % 3);     // 16..18
            pcbias[co] = (co % 7) - 3;       // -3..3
        end
`ifdef TB_DATA_DIR
        // TB_DATA_DIR="<目录>":换成真实一层的切片(models/w4_layer_cosim.py 写的 act / wt / mult / shift / bias / gold.hex,
        //   每行一个有符号 32 位数),形状由同一个脚本写的 shape.txt 给的宏定;gold 是 Python 整数 golden 的输出
        $readmemh({`TB_DATA_DIR, "/act.hex"},   f_act);
        $readmemh({`TB_DATA_DIR, "/wt.hex"},    f_wt);
        $readmemh({`TB_DATA_DIR, "/mult.hex"},  f_mult);
        $readmemh({`TB_DATA_DIR, "/shift.hex"}, f_shift);
        $readmemh({`TB_DATA_DIR, "/bias.hex"},  f_bias);
        $readmemh({`TB_DATA_DIR, "/gold.hex"},  f_gold);
        for (ci = 0; ci < CHIN; ci = ci + 1) for (hh = 0; hh < HIN; hh = hh + 1) for (ww = 0; ww < WIN; ww = ww + 1)
            act[ci][hh][ww] = $signed(f_act[(ci * HIN + hh) * WIN + ww]);
        for (co = 0; co < CHOUT; co = co + 1) for (ci = 0; ci < CHIN; ci = ci + 1) for (ky = 0; ky < KY; ky = ky + 1) for (kx = 0; kx < KX; kx = kx + 1)
            wt[co][ci][ky][kx] = $signed(f_wt[((co * CHIN + ci) * KY + ky) * KX + kx]);
        for (co = 0; co < CHOUT; co = co + 1) begin
            pcmult[co] = $signed(f_mult[co]); pcshift[co] = $signed(f_shift[co]); pcbias[co] = $signed(f_bias[co]);
        end
`endif

        // 2) 软件 golden:INT8 卷积 → requantize →(RES_MODE 时)+ 残差 → 饱和回 INT8
        for (co = 0; co < CHOUT; co = co + 1) for (hh = 0; hh < HOUT; hh = hh + 1) for (ww = 0; ww < WOUT; ww = ww + 1) begin
            acc_sum = 0;
            for (ky = 0; ky < KY; ky = ky + 1) for (kx = 0; kx < KX; kx = kx + 1) for (ci = 0; ci < CHIN; ci = ci + 1) begin
                hi = SY * hh + ky - PY; wi = SX * ww + kx - PX;
                if (hi >= 0 && hi < HIN && wi >= 0 && wi < WIN)
                    acc_sum = acc_sum + act[ci][hi][wi] * wt[co][ci][ky][kx];
            end
            if (PC_MODE)
                gold[co][hh][ww] = requant_pc(acc_sum, co);
            else if (RES_MODE)
                gold[co][hh][ww] = sat8( requant(acc_sum) + res[co][hh][ww] );
            else
                gold[co][hh][ww] = requant(acc_sum);
        end
`ifdef TB_DATA_DIR
        // 判据换成 Python 整数 golden(台自己的 requant_pc 用 32 位整数乘 acc × mult,真实层会溢出,只作参考计数)
        pyg_tb_diff = 0;
        for (co = 0; co < CHOUT; co = co + 1) for (hh = 0; hh < HOUT; hh = hh + 1) for (ww = 0; ww < WOUT; ww = ww + 1) begin
            if (gold[co][hh][ww] != $signed(f_gold[(co * HOUT + hh) * WOUT + ww])) pyg_tb_diff = pyg_tb_diff + 1;
            gold[co][hh][ww] = $signed(f_gold[(co * HOUT + hh) * WOUT + ww]);
        end
        $display("[tb] TB_DATA_DIR: %0d outputs, testbench's own 32-bit golden differs from the Python golden in %0d (informational)",
                 CHOUT * HOUT * WOUT, pyg_tb_diff);
`endif

        // 3) backdoor 预载激活/权重(+残差)到 dram128
        load_act();
        load_wt();
        if (RES_MODE) load_res();
        if (PC_MODE)  load_params();

        // 4) 复位 + 初始化 S_AXI
        rst_n = 0; S_AWVALID = 0; S_WVALID = 0; S_BREADY = 0; S_ARVALID = 0; S_RREADY = 0;
        S_AWADDR = 0; S_WDATA = 0; S_WSTRB = 4'hF; S_ARADDR = 0;
        repeat (5) @(posedge clk); rst_n = 1; repeat (5) @(posedge clk);

        // 5) 配 CSR + 启动 + 比对,连跑 MULTI_RUN 次(抓 pc_mode 的 MCIF 信用累积漂移:
        //    fifo_pop 若没 mux,几个 conv 后 param DMA 崩)。全部 run 都必须位精确。
        for (runi = 0; runi < MULTI_RUN; runi = runi + 1) begin
`ifdef TB_CHIN_REG_RAW
        csr_w(R_CHIN, CHIN);      // 寄存器里写真实的通道数(不补齐到 TIN 的整数倍),用来验证最后一个 TIN 组的切片数。
                                  //   固件和默认的台写的都是补齐后的值;DRAM 里补齐的那些 lane 照样写了 0,权重也是 0,所以期望值不变。
`else
        csr_w(R_CHIN, CHIN_PAD_TIN);
`endif
        csr_w(R_WIN,  WIN);
        csr_w(R_HIN,  HIN);
`ifdef TB_WOUT_REG
        csr_w(R_WOUT, `TB_WOUT_REG);          // 反向对照:把 Wout 写成这个值(TB_EXPECT_REFUSE)
`else
        csr_w(R_WOUT, WOUT);
`endif
        csr_w(R_HOUT, HOUT);
`ifdef TB_CHOUT_REG
        csr_w(R_CHOUT, `TB_CHOUT_REG);        // 反向对照:⌈CHout/TOUT⌉ 回绕成 0 的值(65535)
`else
        csr_w(R_CHOUT, CHOUT_PAD);
`endif
`ifdef TB_EFFECT_PIXEL_REG
        csr_w(R_EFFECT_PIXEL, `TB_EFFECT_PIXEL_REG);
`else
        csr_w(R_EFFECT_PIXEL, WOUT * HOUT);
`endif
        csr_w(R_IN_BASE, DAT_IN_BASE);
`ifdef TB_WT_BASE_REG
        csr_w(R_WT_BASE, `TB_WT_BASE_REG);    // 反向对照:权重基址写成这个值(512 位读口要 64 字节对齐)
`else
        csr_w(R_WT_BASE, WT_BASE);
`endif
`ifdef TB_WT_SIZE_REG
        csr_w(R_WT_SIZE_BITS, `TB_WT_SIZE_REG);  // 反向对照:权重位数写成这个值(512 位读口要 512 的整数倍)
`else
        csr_w(R_WT_SIZE_BITS, WT_SIZE_BITS);
`endif
        csr_w(R_OUT_BASE, DAT_OUT_BASE);
        csr_w(R_CHOUT_SPLIT_MINUS1, 0);
        csr_w(R_ACT, (PC_MODE << 7) | (0 << 1) | RELU);  // [0]=relu [1]=ew_mode [7]=pc_mode(per-channel requant)
        csr_w(R_PAD,    (PY << 8) | PX);
        csr_w(R_STRIDE, (SY << 8) | SX);
        csr_w(R_KERNEL, (KY << 8) | KX);
`ifdef TB_REG25
        csr_w(R_REUSE, `TB_REG25);   // 故意写 reuse 位(比如第一次就沿用:TB_REG25=2),看配置错误寄存器 CFG_ERR 报不报
`else
        csr_w(R_REUSE, 0);           // {dat_reuse=0, wt_reuse=0}
`endif
        csr_w(R_BN_BASE, PC_MODE ? PARAM_BASE : 0);     // BN_base / reused as per-channel PARAM table base
        csr_w(R_RESADD_BASE, RES_MODE ? RES_BASE : 0);  // ResAdd_base(plain conv=0)
        csr_w(R_POST_RELU, RES_RELU);    // [0] = ResAdd_relu
        csr_w(R_IN_SURFACE_STRIDE, DAT_IN_SURFACE);
        csr_w(R_IN_LINE_STRIDE, DAT_IN_LINE);
        csr_w(R_OUT_SURFACE_STRIDE, DAT_OUT_SURFACE);
        csr_w(R_OUT_LINE_STRIDE, DAT_OUT_LINE);
        zrun = (zero_field != 0) && refuse_mask[runi];
        if (zrun) begin                       // +zero_field:这一次 run 把一个尺寸写成 0(其余寄存器照常)
            case (zero_field)
                1: csr_w(R_CHIN, 0);
                2: csr_w(R_WIN, 0);
                3: csr_w(R_HIN, 0);
                4: csr_w(R_STRIDE, (SY << 8));
                5: csr_w(R_STRIDE, SX);
                6: csr_w(R_KERNEL, (KY << 8));
                7: csr_w(R_KERNEL, KX);
                default: ;
            endcase
            $display("[tb] run %0d: zero_field=%0d (这一次应当被起跑检查拒绝)", runi, zero_field);
        end
        aw_at_start = aw_fires;
        // 启动哪些部件(conv_res:0x51F 带 ResAdd[10] / plain:0x11F)。运行时带 +lean_no_init 时,第 2 趟起不给
        // buf_init(bit2)—— formal/ 的反向对照用,看「进度没清就开始下一次搬运」会怎样;不带时每趟都给。
        csr_w(R_LAUNCH, (RES_MODE ? 32'h51F : 32'h11F) & ~((lean_no_init && runi > 0) ? 32'h4 : 32'h0));
        csr_w(R_CTRL, 32'h1);        // CTRL.start,子功能 0 = conv

        // 6) 等 STATUS.done(配置错误时 STATUS.err 也会置位,但运算照常做完)
        timeout_cnt = 0;
        begin : wait_done
            integer rd;
            rd = 0;
            while (rd[0] != 1'b1 && timeout_cnt < 200000 && !(rd[1] && !rd[2])) begin
                csr_r(R_STATUS, rd);
                timeout_cnt = timeout_cnt + 1;
            end
            if (rd[1] && !rd[2] && !rd[0]) begin
                refused_runs = refused_runs + 1;
                refused_set[runi] = 1'b1;
                $display("[tb] REFUSED (STATUS=%h: err, not busy, no done)", rd);
            end
            else if (rd[0]) $display("[tb] CONV_INT8 done @cnt=%0d", timeout_cnt);
            else            $display("[tb] ##### TIMEOUT, conv 未完成 #####");
            // 每次 op 之后读一次配置错误寄存器(CFG_ERR,只读)。正常的配置下应当是 0。
            csr_r(R_CFG_ERR, rd);
            $display("[tb] cfg_err=%02x%s", rd[7:0], (rd[7:0] != 0) ? "  <-- 配置错误寄存器非 0" : "");
`ifdef TB_EXPECT_SCALE_ERR
            scale_err_seen = rd[5];
            csr_r(R_STATUS, rd);
            scale_err_seen = scale_err_seen & rd[1];
`endif
        end

        repeat (50) @(posedge clk);
        if (zrun) aw_in_ref = aw_in_ref + (aw_fires - aw_at_start);
        begin : chk_berr                  // done 之后再读一次 STATUS:写响应可能晚几拍才回来
            integer rdb;
            csr_r(R_STATUS, rdb);
            if (rdb[3]) begin berr_runs = berr_runs + 1; $display("[tb] STATUS.berr = 1 (STATUS=%h)", rdb); end
        end

        // 7) 读回输出比对
        errors = 0; total = 0;
        for (co = 0; co < CHOUT; co = co + 1) for (hh = 0; hh < HOUT; hh = hh + 1) for (ww = 0; ww < WOUT; ww = ww + 1) begin
            check_out(co, hh, ww);
        end
        $display("[tb] run %0d: errors=%0d/%0d", runi, errors, total);
        end  // runi
`ifdef TB_WT_RD_SEP
        // 权重读口违例(对齐 / 跨 4 KB / 拍数)也算错:数值对了也不行
        if (wtrd_err != 0) begin $display("[WTRD] %0d 条读口违例", wtrd_err); errors = errors + wtrd_err; end
`ifdef TB_FLAT_TOP
        $display("[RD2P] path0 AR=%0d beats=%0d | path1 AR=%0d beats=%0d (256 位拍)", path_ars0, path_beats0, path_ars1, path_beats1);
`endif
`endif

`ifdef TB_EXPECT_REFUSE
        if (refused_runs == MULTI_RUN && aw_fires == 0)
            $display("\n===== INT8 CONV 端到端 PASS (起跑检查拒绝了 %0d / %0d 次:STATUS.err、没有起跑、写了 0 笔) =====\n", refused_runs, MULTI_RUN);
        else
            $display("\n##### INT8 CONV FAIL: 应当每次都拒绝,实际拒绝 %0d / %0d 次,写地址握手 %0d 笔 #####\n", refused_runs, MULTI_RUN, aw_fires);
`elsif TB_EXPECT_SCALE_ERR
        if(scale_err_seen) $display("\n===== INT8 CONV 端到端 PASS (cfg_err[5] 和 STATUS.err 都报了:pc_mode 选了没编进来的 CHANNEL) =====\n");
        else               $display("\n##### INT8 CONV FAIL: 没编进 CHANNEL 却没报 cfg_err[5] / STATUS.err #####\n");
`else
        $display("[tb] berr runs = %0d (expected %0d)", berr_runs, expect_berr != 0 ? 1 : 0);
        if (zero_field != 0) begin
            if (refused_set == (refuse_mask & ((32'h1 << MULTI_RUN) - 1)) && aw_in_ref == 0 && !refuse_mask[MULTI_RUN-1]
                && errors == 0 && berr_runs == 0)
                $display("\n===== INT8 CONV 端到端 PASS (zero_field=%0d:run 掩码 %h 被拒、写了 0 笔;其余 run 全对,最后一次 %0d/%0d) =====\n",
                         zero_field, refused_set, total, total);
            else
                $display("\n##### INT8 CONV FAIL: zero_field=%0d 应当拒绝 run 掩码 %h,实际 %h;被拒的 run 里写了 %0d 笔;最后一次 %0d/%0d 错 #####\n",
                         zero_field, refuse_mask & ((32'h1 << MULTI_RUN) - 1), refused_set, aw_in_ref, errors, total);
        end
        else if(errors==0 && berr_runs == (expect_berr != 0 ? 1 : 0)) $display("\n===== INT8 CONV 端到端 PASS (%0d/%0d 全对) =====\n", total, total);
        else          $display("\n##### INT8 CONV FAIL: %0d/%0d 错 #####\n", errors, total);
`endif

        // ---- 给 formal/ 里的 Lean 参考模型对拍用 ----
        //   运行时带 +lean_dump=<文件> 才写:把这次仿真的输入(激活 / 权重 / 逐通道参数)和 RTL 实际写回
        //   DRAM 的输出原样写成文本。不带这个参数时什么都不做,判据不受影响。格式见 formal/README.md。
        begin : lean_dump
            integer fd, hwv, memi, addri;
            reg [8*512-1:0] fname;
            if ($value$plusargs("lean_dump=%s", fname)) begin
                fd = $fopen(fname, "w");
                $fwrite(fd, "cfg %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d\n",
                        CHIN, CHOUT, HIN, WIN, KY, KX, SY, SX, PY, PX, TIN, TOUT, PC_MODE, RELU, REQ_SHIFT, RES_MODE);
                $fwrite(fd, "act");
                for (ci = 0; ci < CHIN; ci = ci + 1) for (hh = 0; hh < HIN; hh = hh + 1) for (ww = 0; ww < WIN; ww = ww + 1)
                    $fwrite(fd, " %0d", act[ci][hh][ww]);
                $fwrite(fd, "\nwt");
                for (co = 0; co < CHOUT; co = co + 1) for (ci = 0; ci < CHIN; ci = ci + 1) for (ky = 0; ky < KY; ky = ky + 1) for (kx = 0; kx < KX; kx = kx + 1)
                    $fwrite(fd, " %0d", wt[co][ci][ky][kx]);
                $fwrite(fd, "\npc");
                for (co = 0; co < CHOUT; co = co + 1)
                    $fwrite(fd, " %0d %0d %0d", pcmult[co], pcbias[co], pcshift[co]);
                $fwrite(fd, "\nout");
                for (co = 0; co < CHOUT; co = co + 1) for (hh = 0; hh < HOUT; hh = hh + 1) for (ww = 0; ww < WOUT; ww = ww + 1) begin
                    memi  = (co / PIXEL_OUT) * HOSTRIDE * WOUT + hh * WOUT + ww;   // 与 check_out 同一个地址算法
                    addri = DAT_OUT_BASE + memi * PIXEL_OUT + (co % PIXEL_OUT);
                    hwv   = u_dram.rd_byte(addri);
                    if (hwv >= 128) hwv = hwv - 256;
                    $fwrite(fd, " %0d", hwv);
                end
                $fwrite(fd, "\n");
                $fclose(fd);
                $display("[tb] lean dump written");
            end
        end

        // ---- 调试:dump 输出 DRAM 第一个像素槽的原始 16 字节 ----
        $display("\n[dump] 输出像素(h=0,w=0)的 DRAM 槽原始字节(应是 16 个通道的 INT8):");
        begin : dump_blk
            integer bb, av; reg [7:0] byt;
            for (bb = 0; bb < 16; bb = bb + 1) begin
                byt = u_dram.rd_byte(DAT_OUT_BASE + 0 * 16 + bb);
                av = byt; if (av >= 128) av = av - 256;
                $write(" ch%0d=%0d", bb, av);
            end
            $write("\n");
            $display("[dump] golden 对应 16 通道(h=0,w=0):");
            for(bb=0; bb<16; bb=bb+1) $write(" ch%0d=%0d", bb, gold[bb][0][0]);
            $write("\n");
        end
        $finish;
    end

    // ---- 预载激活:DAT_IN_BASE+mem*PIXEL_IN+(chin%Tout)*1 ----
    task load_act;
        integer c, h, w, mem, addr;
        begin
            // loop over the PADDED channel count: when CHIN is not a multiple of TIN the array
            // still reads the pad lanes, and leaving them unwritten makes the DRAM model return X
            // that poisons the whole output. The board writes a full padded plane, so match it.
            for (c = 0; c < CHIN_PAD_TIN; c = c + 1) for (h = 0; h < HIN; h = h + 1) for (w = 0; w < WIN; w = w + 1) begin
                mem = (c / TOUT) * HSTRIDE * WIN + h * WIN + w;
                addr = DAT_IN_BASE + mem * PIXEL_IN + (c % TOUT) * 1;  // 像素槽 = PIXEL_IN(=Tout)
                u_dram.wr_byte(addr, (c < CHIN) ? act[c][h][w][7:0] : 8'd0);
            end
        end
    endtask

    // ---- 预载残差:RES 复用输出 stride,半载(每通道组 8 个 INT8 在低字节)----
    //   addr = RES_BASE + (chout/Tout)*DAT_OUT_SURFACE + h*DAT_OUT_LINE + w*16 + (chout%Tout)*1
    //   (与残差读命令 u_resadd_rdma 的读法对齐:ch 组用 surface_stride 隔开,每像素槽 16B、低 8B 放 Tout 个 INT8)
    task load_res;
        integer c, h, w, addr;
        begin
            for (c = 0; c < CHOUT; c = c + 1) for (h = 0; h < HOUT; h = h + 1) for (w = 0; w < WOUT; w = w + 1) begin
                addr = RES_BASE + (c / TOUT) * DAT_OUT_SURFACE + h * DAT_OUT_LINE + w * PIXEL_OUT + (c % TOUT) * 1;
                u_dram.wr_byte(addr, res[c][h][w][7:0]);
            end
        end
    endtask

    // ---- 预载 per-channel 参数表:每输出组 1 行(320b=40B),lane 顺序与 parambuf/Systolic_TOP_pc 一致 ----
    //   co=g*TOUT+lane; row[168+18*lane+:18]=mult, row[40+16*lane+:16]=bias, row[5*lane+:5]=shift.
    //   DRAM: byte(PARAM_BASE + g*40 + bi) = row[8*bi +: 8]  (little-endian, 5 AXI(64b) beats/group).
    task load_params;
        integer g, lane, co2, bi;
        reg [2047:0] prow;  // Tout32 需 1248-bit,原 1024 截断高 lane mult=X
        begin
            for (g = 0; g < CHOUT_DIV_TOUT; g = g + 1) begin
                prow = 2048'b0;
                for (lane = 0; lane < TOUT; lane = lane + 1) begin
                    co2 = g * TOUT + lane;
                    if (co2 < CHOUT) begin
                        // 参数化 offset:shift@[5l]、bias@[TOUT*5+16l]、mult@[TOUT*21+18l]
                        prow[TOUT*(PC_SHFT_DW+PC_BIAS_DW) + PC_MULT_DW*lane +: PC_MULT_DW] = pcmult[co2];
                        prow[TOUT*PC_SHFT_DW              + PC_BIAS_DW*lane +: PC_BIAS_DW] = pcbias[co2];
                        prow[                               PC_SHFT_DW*lane +: PC_SHFT_DW] = pcshift[co2];
                    end
                end
                for (bi = 0; bi < PC_ROW_PAD_BYTES; bi = bi + 1)
                    u_dram.wr_byte(PARAM_BASE + g * PC_ROW_PAD_BYTES + bi, prow[8*bi +: 8]);
            end
        end
    endtask

    // ---- 预载权重:6维打包,每 lane 1 字节 INT8(TB_WT_INT4:每 lane 半个字节)----
    // 顺序: [cog][cig][ky][kx][tout][tio], 每个 addr 存 Tout 个 lane(各1字节)
    task load_wt;
        integer cog, cig, ky2, kx2, tout, tio, lane, tin2, chout2, chin2, wval, addr;
        reg [3:0] nib_lo;
        begin
            addr = WT_BASE;
            for (cog = 0; cog < CHOUT_DIV_TOUT; cog = cog + 1)
             for (cig = 0; cig < WT_CHIN_DIV_TIN; cig = cig + 1)
              for (ky2 = 0; ky2 < KY; ky2 = ky2 + 1)
               for (kx2 = 0; kx2 < KX; kx2 = kx2 + 1)
                for (tout = 0; tout < TOUT; tout = tout + 1)
`ifdef TB_WT_COMPACT_TAIL
                 if (cog < CHOUT_DIV_TOUT - 1 || tout < WT_TAIL_ROWS)
`endif
                 for (tio = 0; tio < TIN_DIV_TOUT; tio = tio + 1) begin
                    for (lane = 0; lane < TOUT; lane = lane + 1) begin
                        tin2 = tio * TOUT + lane;
                        chout2 = cog * TOUT + tout;
                        chin2  = cig * TIN  + tin2;
                        wval = (chout2 < CHOUT && chin2 < CHIN) ? wt[chout2][chin2][ky2][kx2] : 0;
`ifdef TB_WT_INT4
                        // INT4:同一个次序,每个权重 4 位;第 2k 个在字节的低半字节、第 2k+1 个在高半字节(装载器按低位在前切拍)
                        if (lane[0] == 1'b0) nib_lo = wval[3:0];
                        else                 u_dram.wr_byte(addr + lane / 2, {wval[3:0], nib_lo});
`else
                        u_dram.wr_byte(addr + lane, wval[7:0]);
`endif
                    end
`ifdef TB_WT_INT4
                    addr = addr + TOUT / 2;   // 每组 Tout 个权重 = Tout/2 字节
`else
                    addr = addr + TOUT;   // 每组 Tout 字节
`endif
                 end
        end
    endtask

    // ---- 读回 + 比对一个输出(紧密:每像素槽 PIXEL_OUT=Tout 个 INT8,通道组 co/Tout 隔开)----
    task check_out; input integer co_, hh_, ww_;
        integer mem, addr, hw, g;
        begin
            mem = (co_ / PIXEL_OUT) * HOSTRIDE * WOUT + hh_ * WOUT + ww_;
            addr = DAT_OUT_BASE + mem * PIXEL_OUT + (co_ % PIXEL_OUT) * 1;
            hw = u_dram.rd_byte(addr);
            if (hw >= 128) hw = hw - 256;  // 解释成 INT8
            g = gold[co_][hh_][ww_];
            total = total + 1;
`ifdef TB_DUMP_OUT
            if(runi==0) $display("[OUT] %0d %0d %0d %0d %0d", co_,hh_,ww_,hw,g);
`endif
            if (hw !== g) begin
                if(errors<20) $display("[ERR] out[co=%0d h=%0d w=%0d] hw=%0d gold=%0d", co_,hh_,ww_,hw,g);
                errors = errors + 1;
            end
        end
    endtask

    // ---- CSR 写(S_AXI 单拍 AW+W)----
    // 寄存器偏移(B4:生成的 convi8_csr.v,布局见 docs/csr/convi8_csr.md)
    localparam [31:0] R_CTRL = 32'h00, R_STATUS = 32'h04, R_CFG_ERR = 32'h24,
                      R_IN_BASE = 32'h40, R_WT_BASE = 32'h44, R_OUT_BASE = 32'h48, R_BN_BASE = 32'h4C, R_RESADD_BASE = 32'h50,
                      R_IN_SURFACE_STRIDE = 32'h54, R_IN_LINE_STRIDE = 32'h58, R_OUT_SURFACE_STRIDE = 32'h5C, R_OUT_LINE_STRIDE = 32'h60,
                      R_CHIN = 32'h80, R_WIN = 32'h84, R_HIN = 32'h88, R_WOUT = 32'h8C, R_HOUT = 32'h90, R_CHOUT = 32'h94,
                      R_EFFECT_PIXEL = 32'h98, R_WT_SIZE_BITS = 32'h9C, R_CHOUT_SPLIT_MINUS1 = 32'hA0,
                      R_KERNEL = 32'hA4, R_STRIDE = 32'hA8, R_PAD = 32'hAC,
                      R_LAUNCH = 32'hC0, R_ACT = 32'hC4, R_REUSE = 32'hC8, R_POST_RELU = 32'hCC;
    task csr_w; input [31:0] off; input [31:0] val;
        begin
            @(posedge clk); #1;
            S_AWADDR = off; S_WDATA = val; S_WSTRB = 4'hF;
            S_AWVALID = 1; S_WVALID = 1; S_BREADY = 1;
            // 等 AWREADY&WREADY
            @(posedge clk);
            while (!(S_AWREADY && S_WREADY)) @(posedge clk);
            #1 S_AWVALID = 0; S_WVALID = 0;
            // 等 BVALID
            @(posedge clk);
            while (!S_BVALID) @(posedge clk);
            #1 S_BREADY = 0;
            @(posedge clk);
        end
    endtask

    // ---- CSR 读 ----
    task csr_r; input [31:0] off; output integer val;
        begin
            @(posedge clk); #1;
            S_ARADDR = off; S_ARVALID = 1; S_RREADY = 1;
            @(posedge clk);
            while (!S_ARREADY) @(posedge clk);
            #1 S_ARVALID = 0;
            @(posedge clk);
            while (!S_RVALID) @(posedge clk);
            val = S_RDATA;
            #1 S_RREADY = 1;
            @(posedge clk); #1 S_RREADY = 0;
        end
    endtask

    // conv_core_acc_fp requant probe (lane0..2 params + acc at each output-valid)
    `define ACC `DUT.u_top.u_systolic_top.split[0].g_acc_i8.u_accumulation_delay2clk
    integer accdump = 0;
    always @(posedge clk) if (rst_n && `ACC.Conv_out_dat_vld && accdump < 6) begin
        $display("[accprobe #%0d] pc_mode=%b | L0: acc=%0d mult=%0d shift=%0d bias=%0d out=%0d | L1: mult=%0d shift=%0d bias=%0d",
            accdump, `ACC.pc_mode,
            $signed(`ACC.adder_out[0]), $signed(`ACC.mult_i[17:0]), `ACC.shift_i[4:0], $signed(`ACC.bias_i[15:0]), $signed(`ACC.Conv_out_dat[7:0]),
            $signed(`ACC.mult_i[18 +:18]), `ACC.shift_i[5 +:5], $signed(`ACC.bias_i[16 +:16]));
        accdump = accdump + 1;
    end


`ifdef TB_TRACE_OUT
    // ---- multi-output-group warm-up trace (opt-in; no effect unless TB_TRACE_OUT) ------------
    `define FD `DUT.u_top.u_fsm.u_fsm_dat
    `define FW `DUT.u_top.u_fsm.u_fsm_wt
    integer ovc = 0, awc = 0, wbc = 0;
    always @(posedge clk) if (rst_n) begin
        if (`ACC.Conv_out_dat_vld) begin
            $display("[OV %0d] @%0t dat.p=%0d dat.chout=%0d dat.pp=%0d | wt.p=%0d wt.chout=%0d wt.tout=%0d | lane0=%0d",
                ovc, $time, `FD.stripe_cnt, `FD.chout, `FD.stripe_pix_cnt, `FW.stripe_cnt, `FW.chout, `FW.tout,
                $signed(`ACC.Conv_out_dat[7:0]));
            ovc = ovc + 1;
        end
        if (`ACC.dat_vld_i) begin
            $display("[DV] @%0t lnd=%b addr=%0d WoutEnd=%b CKKWoutEnd=%b CKKmax=%b in1_0=%0d in0_0=%0d",
                $time, `ACC.load_new_data, `ACC.addr, `ACC.stripe_pix_loop_end_i,
                `ACC.CHinKyKx_loop_end_i, `ACC.CHinKyKx_max_now_i,
                $signed(`ACC.adder_in_1[0]), $signed(`ACC.adder_in_0[0]));
            $display("      params: mult0=%0d shift0=%0d bias0=%0d | wt.chout=%0d wt.chout_bias=%0d dat.chout=%0d",
                $signed(`ACC.mult_i[17:0]), `ACC.shift_i[4:0], $signed(`ACC.bias_i[15:0]),
                `FW.chout, `FW.chout_bias, `FD.chout);
            $display("      pcsel: live=%0d cur=%0d prev=%0d al=%0d",
                `DUT.u_top.pc_wt_chout_base, `DUT.u_top.pc_chb_cur,
                `DUT.u_top.pc_chb_prev,  `DUT.u_top.pc_rd_chout_base);
        end
        if (M_AWVALID && M_AWREADY) begin
            $display("[AW %0d] @%0t addr=0x%08x len=%0d", awc, $time, M_AWADDR, M_AWLEN); awc=awc+1; end
        if (M_WVALID && M_WREADY) begin
            $display("[WB %0d] @%0t last=%b strb=%0d b0=%0d b1=%0d", wbc, $time, M_WLAST,
                $countones(M_WSTRB), $signed(M_WDATA[7:0]), $signed(M_WDATA[15:8])); wbc = wbc + 1; end
    end
`endif

    // per-channel param-DMA probes
    integer pc_req_fires = 0, pc_resp_fires = 0, pc_wr_fires = 0;
    reg pc_started = 0, pc_done_seen = 0;
    always @(posedge clk) if (rst_n) begin
        if (`DUT.u_top.pc_dma_rd_req_vld && `DUT.u_top.Activation_BN2mcif_rd_req_rdy) pc_req_fires = pc_req_fires + 1;
        if (`DUT.u_top.pc_mode && `DUT.u_top.mcif2Activation_BN_rd_resp_vld) pc_resp_fires = pc_resp_fires + 1;
        if (`DUT.u_top.pc_wr_vld) begin
            pc_wr_fires = pc_wr_fires + 1;
`ifdef TB_TRACE_OUT
            $display("[PARAMWR] @%0t group=%0d (第 %0d 次写)", $time,
                     `DUT.u_top.pc_wr_group, pc_wr_fires);
`endif
        end
        if (`DUT.u_top.pc_mode & `DUT.u_top.dma_WT_start && !pc_started) begin
            pc_started=1; $display("[pcprobe @%0t] pc_mode=%b dma_WT_start pulse; param DMA start", $time, `DUT.u_top.pc_mode); end
        if (`DUT.u_top.pc_dma_done && !pc_done_seen) begin
`ifndef TB_NO_PC_PATH
            pc_done_seen=1; $display("[pcprobe @%0t] pc_dma_done; req=%0d resp=%0d wr=%0d mem0=%h", $time, pc_req_fires, pc_resp_fires, pc_wr_fires, `DUT.u_top.g_pc.u_pc_parambuf.mem[0]); end
`else
            pc_done_seen=1; end
`endif
    end
    initial begin
        #4000000;
`ifndef TB_NO_PC_PATH
        $display("[pcprobe FINAL] pc_started=%b done=%b req=%0d resp=%0d wr=%0d mem0=%h mem1=%h",
          pc_started, pc_done_seen, pc_req_fires, pc_resp_fires, pc_wr_fires,
          `DUT.u_top.g_pc.u_pc_parambuf.mem[0], `DUT.u_top.g_pc.u_pc_parambuf.mem[1]);
`else
        // TB_NO_PC_PATH:编进来的权重缩放只有 TENSOR(CONV_WT_SCALE_SET = 8'h02),逐通道参数缓冲 g_pc 不存在
        $display("[pcprobe FINAL] pc_started=%b (no per-channel path in this build)", pc_started);
`endif
    end

    // 全局超时保护
    initial begin
        #50000000;
        $display("\n##### 全局超时,强制结束 #####\n");
        $finish;
    end


    // ============ 调试探针 ============
    integer rd_beats = 0, wr_beats = 0;
    reg dma_dat_started = 0, dma_wt_started = 0, wdma_done_seen = 0;
    reg res_ar_seen = 0, resadd_started = 0;
    always @(posedge clk) if (rst_n) begin
        if (M_ARVALID && M_ARREADY) rd_beats = rd_beats + 1;
        if (M_WVALID  && M_WREADY ) wr_beats = wr_beats + 1;
        // 残差读探针:M_AXI 读地址落在残差段 0x804xxxxx
        if (M_ARVALID && M_ARREADY && (M_ARADDR[31:20] == 12'h804) && !res_ar_seen) begin
            res_ar_seen=1; $display("[probe @%0t] 残差 DMA 读 @0x%08x", $time, M_ARADDR); end
        // ResAdd 内部 start
        if (`DUT.u_top.ResAdd_start && !resadd_started) begin
            resadd_started=1; $display("[probe @%0t] ResAdd_start 拉高", $time); end
        // 内部启动信号(层级探针)
        if (`DUT.u_top.dma_DAT_start && !dma_dat_started) begin
            dma_dat_started=1; $display("[probe @%0t] dma_DAT_start 拉高", $time); end
        if (`DUT.u_top.dma_WT_start && !dma_wt_started) begin
            dma_wt_started=1; $display("[probe @%0t] dma_WT_start 拉高", $time); end
        if (`DUT.u_top.Activation_AXI_wdma_done && !wdma_done_seen) begin
            wdma_done_seen=1; $display("[probe @%0t] wdma_done 拉高(算子完成写回)", $time); end
    end
    // ResAdd 握手探针
    `define RA `DUT.u_top.u_activation_top.u_activation_resadd_top
    wire ra_s0_vld = `RA.u_resadd_calculation.s0_dat_vld;
    wire ra_s0_rdy = `RA.u_resadd_calculation.s0_dat_rdy;
    wire ra_s1_vld = `RA.u_resadd_calculation.s1_dat_vld;
    wire ra_s1_rdy = `RA.u_resadd_calculation.s1_dat_rdy;
    wire ra_out_vld = `RA.u_resadd_calculation.dat_out_vld;
    wire ra_out_rdy = `RA.u_resadd_calculation.dat_out_rdy;
    wire ra_resp_vld = `RA.mcif2ResAdd_rd_resp_vld;
    integer ra_resp_cnt = 0, ra_out_cnt = 0;
    always @(posedge clk) if (rst_n) begin
        if (ra_resp_vld && `RA.mcif2ResAdd_rd_resp_rdy) ra_resp_cnt = ra_resp_cnt + 1;
        if (ra_out_vld && ra_out_rdy) ra_out_cnt = ra_out_cnt + 1;
    end
    // 周期性报告 M_AXI 活动 + pack/wdma 握手
    wire pk_in_vld = `DUT.u_top.u_activation_top.g_pack.u_i8_out_pack.in_vld;
    wire pk_in_rdy = `DUT.u_top.u_activation_top.g_pack.u_i8_out_pack.in_rdy;
    wire pk_out_vld = `DUT.u_top.u_activation_top.g_pack.u_i8_out_pack.out_vld;
    wire pk_out_rdy = `DUT.u_top.u_activation_top.g_pack.u_i8_out_pack.out_rdy;
    wire pk_phase = `DUT.u_top.u_activation_top.g_pack.u_i8_out_pack.phase;
    integer pk_in_fires = 0, pk_out_fires = 0;
    always @(posedge clk) if (rst_n) begin
        if (pk_in_vld && pk_in_rdy)   pk_in_fires = pk_in_fires + 1;
        if (pk_out_vld && pk_out_rdy) pk_out_fires = pk_out_fires + 1;
    end
    // 权重加载 dump:wt_reg1[0..7] 的最低字节(每个通道的权重首字节)
    `define SC `DUT.u_top.u_systolic_top.split[0].u_systolic_control
    wire       wt_vld_p = `SC.wt_vld;
    wire [2:0] wt_cnt_p = `SC.wt_cnt;
    integer wtdump = 0;
    always @(posedge clk) if (rst_n && wt_vld_p && wtdump < 12) begin
        $display("[wt @%0t] wt_cnt=%0d wt[7:0]=%0d", $time, wt_cnt_p, $signed(`SC.wt[7:0]));
        wtdump = wtdump + 1;
    end
    // 在 systolic 算完后 dump wt_reg1 各通道首字节
    integer wr1_dumped = 0;
    always @(posedge clk) if (rst_n && c2a_vld_pre && !wr1_dumped) begin
        wr1_dumped = 1;
        $display("[wt_reg1] ch0=%0d ch1=%0d ch2=%0d ch3=%0d ch4=%0d ch5=%0d ch6=%0d ch7=%0d",
          $signed(`SC.wt_reg1[0][7:0]), $signed(`SC.wt_reg1[1][7:0]), $signed(`SC.wt_reg1[2][7:0]), $signed(`SC.wt_reg1[3][7:0]),
          $signed(`SC.wt_reg1[4][7:0]), $signed(`SC.wt_reg1[5][7:0]), $signed(`SC.wt_reg1[6][7:0]), $signed(`SC.wt_reg1[7][7:0]));
    end
    wire c2a_vld_pre = `DUT.u_top.u_activation_top.Conv2Activation_dat_vld;

    // Conv2Activation_dat dump:systolic 输出的 8 个 16bit 槽(每拍)
    wire         c2a_vld = `DUT.u_top.u_activation_top.Conv2Activation_dat_vld;
    wire [127:0] c2a_dat = `DUT.u_top.u_activation_top.Conv2Activation_dat;
    integer c2a_cnt = 0;
    always @(posedge clk) if (rst_n && c2a_vld && c2a_cnt < 6) begin
        $display("[c2a #%0d] 8槽(低8位): s0=%0d s1=%0d s2=%0d s3=%0d s4=%0d s5=%0d s6=%0d s7=%0d",
            c2a_cnt,
            $signed(c2a_dat[0*16+:8]), $signed(c2a_dat[1*16+:8]), $signed(c2a_dat[2*16+:8]), $signed(c2a_dat[3*16+:8]),
            $signed(c2a_dat[4*16+:8]), $signed(c2a_dat[5*16+:8]), $signed(c2a_dat[6*16+:8]), $signed(c2a_dat[7*16+:8]));
        c2a_cnt = c2a_cnt + 1;
    end
    // wdma 内部 + dram 写响应探针
    wire wd_cmd_en = `DUT.u_top.u_activation_top.u_activation_wdma.u_frame.cmd_en;
    wire wd_dat_en = `DUT.u_top.u_activation_top.u_activation_wdma.u_frame.dat_en;
    wire wd_req_vld = `DUT.u_top.u_activation_top.u_activation_wdma.wr_req_vld;
    wire wd_req_rdy = `DUT.u_top.u_activation_top.u_activation_wdma.wr_req_rdy;
    // 该内部信号 burst_len_cnt_is_max_now 在某次 wdma RTL 重构后已删/改名,tb 探针没跟着更新
    //   → verilator can't-find 编译失败。它只是调试观测 wire(下面 $display 用),接常量即可。
    wire wd_blcnt_max = 1'b0;
    initial begin
        #100;
        forever begin
            #500000;
            $display("[probe @%0t] M_AXI:读%0d写%0d | pack(inV%0b inR%0b outV%0b ph%0b) | ResAdd(s0 v%0b r%0b | s1 v%0b r%0b | out v%0b r%0b | respN=%0d outN=%0d) | wdma req(v%0b r%0b) | wdma_done=%0b",
                     $time, rd_beats, wr_beats,
                     pk_in_vld, pk_in_rdy, pk_out_vld, pk_phase,
                     ra_s0_vld, ra_s0_rdy, ra_s1_vld, ra_s1_rdy, ra_out_vld, ra_out_rdy, ra_resp_cnt, ra_out_cnt,
                     wd_req_vld, wd_req_rdy, wdma_done_seen);
        end
    end

endmodule
