`timescale 1ns/1ps
`include "TOP_defines.vh"
`include "CONV_defines.vh"
//=================================================================
// tb_convdw_fuse.v —— 融合壳 convdw_shell 的级联自检 tb(由 convint8 的端到端 tb 改来,零污染,自包含)。
//
//   直接例化 convdw_shell(u_dut)+ dram128(行为级 DRAM)。跑法:tb/run_convdw_fuse.sh,全部档位用 tb/run_all.sh。
//   conv 这一半沿用 convint8 tb 的做法(下面 1~4 和布局说明);
//   dw 这一半(寄存器在它自己的窗口 dw_S_AXI、金标准 dwgold = depthwise(conv 的 gold)、TB_SOLO_DW / TB_MIXED 等档位)
//   见文件后半的「融合级联段」。
//   tb 自己:
//     1) 软件算 INT8 卷积 golden(INT8×INT8→INT32→requantize 算术右移+饱和+ReLU)
//     2) 按确证的 DRAM 布局预载激活/权重(backdoor 写 dram128.mem)
//     3) 当 CSR 主,通过 S_AXI(conv 的 convi8_csr)和 dw_S_AXI(dw_csr)配寄存器 + 写 CTRL 启动
//     4) 等 done,backdoor 读回输出,与 golden 位级比对
//
//   布局(已核实):
//     激活: DAT_IN_BASE + mem*16 + (chin%Tout)*1, mem=(chin/Tout)*Hin*Win+hin*Win+win
//           每像素槽 16 字节,Tout=8 个 INT8 放 byte0..7(低64bit),高8字节不用
//     权重: 6维打包,每 lane 1 字节 INT8(原 FP16 是 4bit/lane)
//     输出: DAT_OUT_BASE + mem*16 + (chout%16)*1, mem=(chout/16)*Hout*Wout+hout*Wout+wout
//           pack 后紧密 16 个 INT8/槽(满载)
//=================================================================
module tb_convdw_fuse;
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
    localparam RELU            = 0;
    // ResAdd 测试:RES_MODE=1 时 conv 输出再加 INT8 残差(饱和回 INT8)。RES_RELU 控制残差后 relu。
    // RES_MODE 参数化(-DTB_RES_MODE=1):conv 的【残差加】通路。
    //   为什么要测:融合壳把 conv 的读接进了 axi_xbar_Nto1,而 ResAdd 的读是走 conv 自己 MCIF 的
    //   第 2 个读口、最终也压到同一条 AXI 读通道上;RES_MODE=0 时这条路不经过。
    //   MobileNetV2 第一个带残差的层是 L8。
`ifndef TB_RES_MODE
  `define TB_RES_MODE 0
`endif
    localparam RES_MODE = `TB_RES_MODE;
    localparam RES_RELU = 0;
    // per-channel requant test. PC_MODE=1 => per-channel mult/bias/shift (opt-in RTL path).
    localparam PC_MODE = 1;
`ifndef TB_MULTI_RUN
  `define TB_MULTI_RUN 4
`endif
    localparam MULTI_RUN  = `TB_MULTI_RUN;  // run the conv 4x to catch pc_mode MCIF-credit drift across runs (fifo_pop accounting)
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
    // 激活像素槽字节数 = TOUT(对外 AXI 改窄到 I8_DAT_DW*TOUT=8*Tout 后,一拍=Tout 个 INT8=Tout 字节)。
    //   原 2*TOUT 是借用 16*Tout FP16 总线时的半载布局(高半传0,浪费一半读带宽)。
    //   现紧密:每像素槽 Tout 字节全有效。Tout8→8, Tout16→16, Tout32→32。
    localparam PIXEL_IN        = TOUT;
    localparam PIXEL_OUT       = TOUT;  // 输出也紧密:conv_post_pack 直通后每槽 Tout 个 INT8(照 FP16,无配对)
    localparam DAT_IN_SURFACE  = PIXEL_IN * WIN * HSTRIDE;
    localparam DAT_IN_LINE     = PIXEL_IN * WIN;
    localparam DAT_OUT_SURFACE = PIXEL_OUT * WOUT * HOSTRIDE;
    localparam DAT_OUT_LINE    = PIXEL_OUT * WOUT;
    localparam WT_DW           = 8;
    localparam WT_SIZE_BITS    = KX * KY * CHOUT_PAD * CHIN_PAD_TIN * WT_DW;

    // ---- 时钟复位 ----
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    // ---- S_AXI(tb 当主)----
    reg         S_AWVALID; wire S_AWREADY; reg [31:0] S_AWADDR;
    reg [31:0]  S_WDATA;   reg  S_WVALID;  wire S_WREADY; reg [3:0] S_WSTRB;
    wire [1:0]  S_BRESP;   wire S_BVALID;  reg  S_BREADY;
    reg         S_ARVALID; wire S_ARREADY; reg [31:0] S_ARADDR;
    wire [31:0] S_RDATA;   wire [1:0] S_RRESP; wire S_RVALID; reg S_RREADY;
    // ---- dw_S_AXI(B4:dw 的寄存器是第二个窗口,壳上单独一个 AXI-Lite 口;DL_ 前缀,D_ 是 TB_RLAT 那段的读通道)----
    reg         DL_AWVALID; wire DL_AWREADY; reg [31:0] DL_AWADDR;
    reg [31:0]  DL_WDATA;   reg  DL_WVALID;  wire DL_WREADY;
    wire [1:0]  DL_BRESP;   wire DL_BVALID;  reg  DL_BREADY;
    reg         DL_ARVALID; wire DL_ARREADY; reg [31:0] DL_ARADDR;
    wire [31:0] DL_RDATA;   wire [1:0] DL_RRESP; wire DL_RVALID; reg DL_RREADY;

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
    convdw_shell u_dut (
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
        .dw_S_AXI_AWVALID (DL_AWVALID), .dw_S_AXI_AWREADY (DL_AWREADY), .dw_S_AXI_AWADDR (DL_AWADDR),
        .dw_S_AXI_WDATA   (DL_WDATA),   .dw_S_AXI_WVALID  (DL_WVALID),  .dw_S_AXI_WREADY (DL_WREADY), .dw_S_AXI_WSTRB (4'hF),
        .dw_S_AXI_BRESP   (DL_BRESP),   .dw_S_AXI_BVALID  (DL_BVALID),  .dw_S_AXI_BREADY (DL_BREADY),
        .dw_S_AXI_ARVALID (DL_ARVALID), .dw_S_AXI_ARREADY (DL_ARREADY), .dw_S_AXI_ARADDR (DL_ARADDR),
        .dw_S_AXI_RDATA   (DL_RDATA),   .dw_S_AXI_RRESP   (DL_RRESP),   .dw_S_AXI_RVALID (DL_RVALID), .dw_S_AXI_RREADY (DL_RREADY),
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
        .M_AXI_RREADY  (M_RREADY)
    );

    // ================= DRAM =================
    // -DTB_RLAT=N:在 DUT 和 dram128 之间插入【读地址相位延迟】N 拍。
    //   dram128 本身是零延迟的,而融合模式下 conv 和 dw 两个主口是【同时在读】的
    //   (dw 先取权重+参数,那段时间 cfg_ready=0、stream_rdy=0,conv 也在取自己的参数/权重/激活),
    //   两者要在 u_op_xbar 上被仲裁。零延迟时这个仲裁几乎不交错 = 等于没验;
    //   真实 DDR 有几十拍延迟,交错才会真的发生。dw_engine.v 里记的是同一量级:
    //   「RLAT=0 时 427 拍、RLAT=60 时 1497 拍」。
    //   ⚠ 这一项压的是跨主口仲裁的饿死/死锁;它在板上的表现是挂死或错数据,
    //     一个 bit 要综合几小时,所以在仿真里先压。
`ifdef TB_RLAT
    wire [3:0]  D_ARID;  wire [31:0] D_ARADDR; wire [7:0] D_ARLEN;
    wire D_ARVALID, D_ARREADY;
    wire [3:0]  D_RID;   wire [`I8_AXI_DAT_WIDTH-1:0] D_RDATA;
    wire [1:0]  D_RRESP; wire D_RLAST, D_RVALID, D_RREADY;
    axi_rlat_shim #(.ID_W(4), .DW(`I8_AXI_DAT_WIDTH), .RLAT(`TB_RLAT)) u_rlat (
        .clk       (clk),
        .rst_n     (rst_n),
        .s_arid    (M_ARID),
        .s_araddr  (M_ARADDR),
        .s_arlen   (M_ARLEN),
        .s_arvalid (M_ARVALID),
        .s_arready (M_ARREADY),
        .s_rid     (M_RID),
        .s_rdata   (M_RDATA),
        .s_rresp   (M_RRESP),
        .s_rlast   (M_RLAST),
        .s_rvalid  (M_RVALID),
        .s_rready  (M_RREADY),
        .m_arid    (D_ARID),
        .m_araddr  (D_ARADDR),
        .m_arlen   (D_ARLEN),
        .m_arvalid (D_ARVALID),
        .m_arready (D_ARREADY),
        .m_rid     (D_RID),
        .m_rdata   (D_RDATA),
        .m_rresp   (D_RRESP),
        .m_rlast   (D_RLAST),
        .m_rvalid  (D_RVALID),
        .m_rready  (D_RREADY));
`define DR_AR  .arid(D_ARID), .araddr(D_ARADDR), .arlen(D_ARLEN), .arvalid(D_ARVALID), .arready(D_ARREADY)
`define DR_R   .rid(D_RID), .rdata(D_RDATA), .rresp(D_RRESP), .rlast(D_RLAST), .rvalid(D_RVALID), .rready(D_RREADY)
`else
`define DR_AR  .arid(M_ARID), .araddr(M_ARADDR), .arlen(M_ARLEN), .arvalid(M_ARVALID), .arready(M_ARREADY)
`define DR_R   .rid(M_RID), .rdata(M_RDATA), .rresp(M_RRESP), .rlast(M_RLAST), .rvalid(M_RVALID), .rready(M_RREADY)
`endif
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
        .wvalid  (M_WVALID),
        .wready  (M_WREADY),
        .bid     (M_BID),
        .bresp   (M_BRESP),
        .bvalid  (M_BVALID),
        .bready  (M_BREADY),
        `DR_AR,
        `DR_R
    );

    // ---- 软件数据 ----
    integer act[0:CHIN-1][0:HIN-1][0:WIN-1];   // INT8 激活
    integer wt [0:CHOUT-1][0:CHIN-1][0:KY-1][0:KX-1];  // INT8 权重
    integer res[0:CHOUT-1][0:HOUT-1][0:WOUT-1];        // INT8 残差(RES_MODE)
    integer gold[0:CHOUT-1][0:HOUT-1][0:WOUT-1];       // golden INT8 输出
    // goldr:普通 conv + ResAdd 的金标准(= gold 再加残差并饱和)。
    //   TB_MIXED 下偶数 run 是融合(不带残差,比 gold),奇数 run 是普通 conv 带残差(比 goldr)。
    //   这正是固件里的真实序列:融合的扩张 pw 无残差,紧随的 project pw 有残差。
    integer goldr[0:CHOUT-1][0:HOUT-1][0:WOUT-1];
    // per-channel requant params (PC_MODE)
    integer pcmult[0:CHOUT-1];
    integer pcbias[0:CHOUT-1];
    integer pcshift[0:CHOUT-1];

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
    initial begin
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
            goldr[co][hh][ww] = sat8( gold[co][hh][ww] + res[co][hh][ww] );
        end

        // 3) backdoor 预载激活/权重(+残差)到 dram128
        load_act();
        load_wt();
`ifdef TB_MIXED
        load_res();   // TB_MIXED 的奇数 run 要用残差,必须无条件灌进 DRAM。
        //   若只在 RES_MODE 下灌,TB_MIXED+RES_MODE=0 时硬件读到的是未初始化内存,
        //   而 goldr 里加的是 tb 随机生成的 res[],结果「全错」—— 那是台的问题不是硬件的(同 §9.17)。
`else
        if (RES_MODE) load_res();
`endif
        if (PC_MODE)  load_params();

        // 4) 复位 + 初始化 S_AXI
        rst_n = 0; S_AWVALID = 0; S_WVALID = 0; S_BREADY = 0; S_ARVALID = 0; S_RREADY = 0;
        S_AWADDR = 0; S_WDATA = 0; S_WSTRB = 4'hF; S_ARADDR = 0;
        DL_AWVALID = 0; DL_WVALID = 0; DL_BREADY = 0; DL_ARVALID = 0; DL_RREADY = 0; DL_AWADDR = 0; DL_WDATA = 0; DL_ARADDR = 0;
        repeat (5) @(posedge clk); rst_n = 1; repeat (5) @(posedge clk);

        // 5) 配 CSR + 启动 + 比对,连跑 MULTI_RUN 次(抓 pc_mode 的 MCIF 信用累积漂移:
        //    fifo_pop 若没 mux,几个 conv 后 param DMA 崩)。全部 run 都必须位精确。
        for (runi = 0; runi < MULTI_RUN; runi = runi + 1) begin
        csr_w(R_CHIN, CHIN_PAD_TIN);
        csr_w(R_WIN,  WIN);
        csr_w(R_HIN,  HIN);
        csr_w(R_WOUT, WOUT);
        csr_w(R_HOUT, HOUT);
        csr_w(R_CHOUT, CHOUT_PAD);
        csr_w(R_EFFECT_PIXEL, WOUT * HOUT);
        csr_w(R_IN_BASE, DAT_IN_BASE);
        csr_w(R_WT_BASE, WT_BASE);
        csr_w(R_WT_SIZE_BITS, WT_SIZE_BITS);
        csr_w(R_OUT_BASE, DAT_OUT_BASE);   // 融合时 conv 不写盘,这个值被忽略;混合模式的奇数 run 要用它
        csr_w(R_CHOUT_SPLIT_MINUS1, 0);
        csr_w(R_ACT, (PC_MODE << 7) | (0 << 1) | RELU);  // [0]=relu [1]=ew_mode [7]=pc_mode(per-channel requant)
        csr_w(R_PAD,    (PY << 8) | PX);
        csr_w(R_STRIDE, (SY << 8) | SX);
        csr_w(R_KERNEL, (KY << 8) | KX);
        // -DTB_DAT_REUSE:第 2 次及以后的 run 置 REUSE[1]=dma_dat_reuse —— 跳过激活 DMA,
        //   直接用缓冲里上一次留下的那份。融合固件靠这条把「一层 NG 次调用」的输入只读一遍;
        //   少了它输入会被重复读 NG 遍,把融合省下的流量赔回去一大截。
        //   这个 tb 的 MULTI_RUN 本来就是同一份输入/权重跑多次、每次都必须位精确,
        //   所以「后几次开 dat_reuse 还位精确」正好就是这条硬件特性的判据。
        //   MobileNetV2 固件路径上只用 REUSE[0] 的 wt_reuse,dat_reuse 只有这里在测。
`ifdef TB_DAT_REUSE
        csr_w(R_REUSE, (runi > 0) ? 32'h2 : 32'h0);
`else
        csr_w(R_REUSE, 0);           // {dat_reuse=0, wt_reuse=0}
`endif
        csr_w(R_BN_BASE, PC_MODE ? PARAM_BASE : 0);   // BN_base / reused as per-channel PARAM table base
`ifdef TB_MIXED
        // 奇数 run = 普通 conv + ResAdd;偶数 run = 融合、不带残差
  `ifdef TB_MIXED_NORES
        csr_w(R_RESADD_BASE, 0);               // 奇数 run 也不带残差:判别「是否非要 ResAdd 才坏」
  `else
        csr_w(R_RESADD_BASE, (runi % 2 == 1) ? RES_BASE : 0);
  `endif
`else
        csr_w(R_RESADD_BASE, RES_MODE ? RES_BASE : 0);   // ResAdd_base(plain conv=0)
`endif
        csr_w(R_POST_RELU, RES_RELU);    // [0] = ResAdd_relu
        csr_w(R_IN_SURFACE_STRIDE, DAT_IN_SURFACE);
        csr_w(R_IN_LINE_STRIDE, DAT_IN_LINE);
        csr_w(R_OUT_SURFACE_STRIDE, DAT_OUT_SURFACE);
        csr_w(R_OUT_LINE_STRIDE, DAT_OUT_LINE);
        // 融合:先摆 dw 的权重/参数、配它的 CSR、启动 dw,再启动 conv。
        //   顺序的道理:dw 一启动先经 MCIF 取权重+参数(DEST_WT->DEST_PARAM)才 cfg_ready;
        //   在那之前 stream_rdy=0,conv 的 pack 级被反压住 —— 所以谁先谁后都不会错,
        //   但 dw 先启动能省掉那段反压等待。
        dw_setup();
`ifdef TB_SOLO_DW
        dw_load_in();                              // solo:输入先落 DRAM
`endif
        dw_csr_cfg();
`ifdef TB_EXPECT_REFUSE
        rsum0 = dw_out_sum(0);                     // 起跑前 dw 输出区的校验和(拒绝时不许变)
`endif
`ifdef TB_MIXED
        // 只在【融合】的那几次启动 dw。若普通 conv 那几次也启 dw,那时 dw 的 ROUTE=0
        //   (既没 fuse_en 也没 dw_solo):dw 会去 in_base=0 读数据、又永远拿不到写端口,
        //   于是挂在那儿、把状态带进下一次调用,下一次融合就崩。
        //   固件不会这么做(dw 只在融合或 dw_solo 时启动),台要与固件一致,见 §9.17。
        if (runi % 2 == 0) dw_w(D_CTRL, 32'h1);    // dw start(仅融合)
`else
        dw_w(D_CTRL, 32'h1);                       // dw start
`endif
`ifndef TB_SOLO_DW
`ifdef TB_MIXED
  `ifdef TB_MIXED_NORES
        csr_w(R_LAUNCH, 32'h11F);
  `else
        csr_w(R_LAUNCH, (runi % 2 == 1) ? 32'h51F : 32'h11F);
  `endif
`else
        csr_w(R_LAUNCH, RES_MODE ? 32'h51F : 32'h11F);  // 启动哪些部件(conv_res:0x51F 带 ResAdd[10] / plain:0x11F)
`endif
        csr_w(R_CTRL, 32'h1);                      // conv 的 CTRL.start
`else
        // solo:conv 根本不启动 —— dw 自己从 DRAM 取激活。若这里还启动 conv,它会去写 DRAM,
        //   而写端口此时归 dw(dw_solo=1),conv 会卡在等 AWREADY 上。
`endif

        // 6) 等 STATUS.done(融合:dw 窗口;普通 conv:conv 窗口)
        timeout_cnt = 0;
        begin : wait_done
            integer rd;
            rd = 0;
`ifndef TB_POLL_MAX
  `define TB_POLL_MAX 200000
`endif
            while (rd[0] != 1'b1 && timeout_cnt < `TB_POLL_MAX && !(rd[1] && !rd[2])) begin   // err 且不 busy = 起跑时被拒
`ifdef TB_MIXED
                if (runi % 2 == 0) dw_r(D_STATUS, rd);  // 融合:done 在 dw
                else               csr_r(R_STATUS, rd); // 普通 conv:done 在 conv
`else
                dw_r(D_STATUS, rd);               // 融合:整组 done 在 dw 的 STATUS,不是 conv 的
`endif
                timeout_cnt = timeout_cnt + 1;
            end
            refused = rd[1] && !rd[2] && !rd[0];
            if(refused) $display("[tb] dw STATUS=%b:起跑时被配置检查拒绝", rd[2:0]);
            else if(rd[0]) $display("[tb] CONVDW fused done @cnt=%0d", timeout_cnt);
            else      $display("[tb] ##### TIMEOUT, conv 未完成 #####");
        end

        // -DTB_GAP=N:两次调用之间空转 N 拍。用来区分两种病因 ——
        //   「上一笔还在途、只是需要时间排空」vs「状态被锁住了、等多久都没用」。
        //   一行就能把方向定下来,比继续读 RTL 猜快得多。
`ifndef TB_GAP
  `define TB_GAP 50
`endif
        repeat (`TB_GAP) @(posedge clk);

        // 7) 读回输出比对
        // 融合:conv 的输出【不落 DRAM】(走流给 dw),所以只能比 dw 的输出。
        //   拿 conv 输出区比对必然全错 —— 这是融合的定义,不是错误。
`ifdef TB_MIXED
        if (runi % 2 == 0) dw_check();
        else begin : plain_chk
            // 普通 conv:拿 conv 的 gold 逐字节比 DAT_OUT_BASE
            integer pe, pt, pg;
            pe = 0; pt = 0;
            for (co = 0; co < CHOUT; co = co + 1) for (hh = 0; hh < HOUT; hh = hh + 1) for (ww = 0; ww < WOUT; ww = ww + 1) begin
                pg = u_dram.rd_byte(DAT_OUT_BASE
                       + ((co / PIXEL_OUT) * HOUT * WOUT + hh * WOUT + ww) * PIXEL_OUT + (co % PIXEL_OUT));
                if (pg >= 128) pg = pg - 256;
                pt = pt + 1;
  `ifdef TB_MIXED_NORES
                if (pg !== gold[co][hh][ww]) begin
  `else
                if (pg !== goldr[co][hh][ww]) begin
  `endif
                    if(pe<8) $display("[MIXED ERR] run=%0d co=%0d h=%0d w=%0d hw=%0d gold=%0d",
                                      runi, co, hh, ww, pg, goldr[co][hh][ww]);
                    pe = pe + 1;
                end
            end
            if(pe==0) $display("===== MIXED plain-conv-after-fused PASS (%0d/%0d) run=%0d =====", pt, pt, runi);
            else      $display("##### MIXED plain-conv-after-fused FAIL (errors=%0d/%0d) run=%0d #####", pe, pt, runi);
        end
`elsif TB_EXPECT_REFUSE
        // -DTB_EXPECT_REFUSE:这个形状硬件不支持,判据换成「被拒、dw 输出区一个字节没变」
        if (refused && dw_out_sum(0) == rsum0) $display("===== CONVDW REFUSED PASS (NG=%0d) =====", DW_NG);
        else $display("##### CONVDW REFUSED FAIL (refused=%0d, output region changed=%0d, NG=%0d) #####", refused, dw_out_sum(0) != rsum0, DW_NG);
`else
        dw_check();
`endif
        end  // runi
        if (expect_berr != 0 ? fuse_berr == 0 : fuse_berr != 0)
            $display("##### CONVDW BERR FAIL (STATUS.berr seen %0d times, expected %0s) #####", fuse_berr, expect_berr != 0 ? ">= 1" : "0");

        // 判定由 dw_check() 打印(===== CONVDW FUSE PASS/FAIL =====),这里不再重复。
        // 原 tb 这里的汇总用 conv 输出比对的 errors/total —— 融合时那段已被 dw_check 取代、
        //   计数器没人填,留着会在一堆 FUSE PASS 旁边打出 "INT8 CONV FAIL: x/x" 误导人。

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

    // ---- 预载激活:DAT_IN_BASE+mem*16+(chin%Tout)*1 ----
    task load_act;
        integer c, h, w, mem, addr;
        begin
            // loop over the PADDED channel count: when CHIN is not a multiple of TIN the array
            // still reads the pad lanes, and leaving them unwritten makes the DRAM model return X
            // that poisons the whole output. The board writes a full padded plane, so match it.
            for (c = 0; c < CHIN_PAD_TIN; c = c + 1) for (h = 0; h < HIN; h = h + 1) for (w = 0; w < WIN; w = w + 1) begin
                mem = (c / TOUT) * HSTRIDE * WIN + h * WIN + w;
                addr = DAT_IN_BASE + mem * PIXEL_IN + (c % TOUT) * 1;  // 像素槽 = PIXEL_IN(=2*Tout)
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

    // ---- 预载权重:6维打包,每 lane 1 字节 INT8 ----
    // 顺序: [cog][cig][ky][kx][tout][tio], 每个 addr 存 Tout 个 lane(各1字节)
    task load_wt;
        integer cog, cig, ky2, kx2, tout, tio, lane, tin2, chout2, chin2, wval, addr;
        begin
            addr = WT_BASE;
            for (cog = 0; cog < CHOUT_DIV_TOUT; cog = cog + 1)
             for (cig = 0; cig < WT_CHIN_DIV_TIN; cig = cig + 1)
              for (ky2 = 0; ky2 < KY; ky2 = ky2 + 1)
               for (kx2 = 0; kx2 < KX; kx2 = kx2 + 1)
                for (tout = 0; tout < TOUT; tout = tout + 1)
                 for (tio = 0; tio < TIN_DIV_TOUT; tio = tio + 1) begin
                    for (lane = 0; lane < TOUT; lane = lane + 1) begin
                        tin2 = tio * TOUT + lane;
                        chout2 = cog * TOUT + tout;
                        chin2  = cig * TIN  + tin2;
                        wval = (chout2 < CHOUT && chin2 < CHIN) ? wt[chout2][chin2][ky2][kx2] : 0;
                        u_dram.wr_byte(addr + lane, wval[7:0]);
                    end
                    addr = addr + TOUT;   // 每组 Tout 字节
                 end
        end
    endtask

    // ---- 读回 + 比对一个输出(紧密:每像素槽 PIXEL_OUT=2*Tout 个 INT8,通道组 co/(2Tout) 隔开)----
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
    //=================================================================
    // 融合级联段(这一段恒编译,没有单独的开关宏;每一轮是融合、dw 独立还是普通 conv 由
    //   TB_SOLO_DW / TB_MIXED 决定):conv 1x1 -> depthwise,中间不落 DRAM
    //   金标准直接叠在 conv 的 gold[co][hh][ww] 上:dwgold = depthwise(gold)。
    //   ⚠ 只改计算顺序、算术逐位不变 —— 这一点已由 models/fuse_ref.py 离线证明。
    //=================================================================
    localparam DW_WT_BASE  = 32'h80680000;  // 必须落在 dram128 的 8MB 内(0x80000000..0x807FFFFF)
    localparam DW_PAR_BASE = 32'h806A0000;
    localparam DW_OUT_BASE = 32'h80700000;  // 必须在 MEM_BYTES 内(0x80900000 就超出了,读回恒 0)
    localparam DW_K        = 3;
    // DW_PY 参数化:多条带融合里【中间条带的 Py=0】(上面没有 padding,底下靠 Hin 判定),
    //   而 tb 一直只跑 Py=1。-DTB_DW_PY=0 就是那一档覆盖。
`ifndef TB_DW_PY
  `define TB_DW_PY 1
`endif
    localparam DW_PX = 1, DW_PY = `TB_DW_PY, DW_S = 1;
    localparam DW_WIN         = WOUT;  // dw 的输入宽 = conv 的输出宽
    localparam DW_HIN         = HOUT;
    localparam DW_WOUT        = (DW_WIN + 2 * DW_PX - DW_K) / DW_S + 1;
    localparam DW_HOUT        = (DW_HIN + 2 * DW_PY - DW_K) / DW_S + 1;
    localparam DW_LANES2      = 32;    // 一像素一拍 = 32 通道
    localparam DW_PARAM_BEATS = ((DW_LANES2 * (18 + 16 + 5)) + 256 - 1) / 256;
    // 多通道组(DW_NG>1)= 真实模型的形状:MobileNetV2 的 pointwise 输出最多 1280 通道 = 40 个组,
    //   只测 DW_NG=1 覆盖不到模型里真实存在的配置。
    //   ⚠ 次序(Lean DwFetch.fuse_order_*):conv 的输出是【像素条主序】——外层是像素条
    //   (TOUT 个像素),内层才是输出组(conv_fsm_wt / conv_fsm_dat);dw 的 NG 循环是组主序。一组只有一条像素
    //   (Win × Hin ≤ DW_LANES)时两边次序一致,本 tb 的形状正是这样;一组多于一条时两组的像素在流里交替,结果不对 ——
    //   dw_engine 的配置检查拒绝这种融合调用(stream_mode、NG ≠ 1、Win × Hin > DW_LANES)。
    //   每组结束 dw 回到 DEST_WT 取下一组权重,那期间 stream_rdy=0 把 conv 的 pack 级反压住。
    //   DW_NG 由形状自动推出:TB_CHOUT=32 -> 1(2048/2048 逐字节对),
    //                        TB_CHOUT=64 -> 2。
    localparam DW_NG        = CHOUT_PAD / DW_LANES2;
    localparam DW_CH        = DW_NG * DW_LANES2;              // dw 总通道数 = conv 的 CHOUT_PAD
    localparam DW_WG_STRIDE = DW_K * DW_K * DW_LANES2;        // 每组权重字节数(tap 布局)
    localparam DW_PG_STRIDE = DW_PARAM_BEATS * 32;            // 每组 requant 参数字节数
    localparam DW_OG_STRIDE = DW_WOUT * DW_HOUT * DW_LANES2;  // 每组输出字节数
    // solo 模式(-DTB_SOLO_DW):dw 【独立跑】—— 不融合,输入从 DRAM 读、输出写 DRAM。
    //   这是 MobileNetV2 L1/L4 走的那条路(它们的上游 conv 是多条带,融合不了),在融合壳里
    //   是 conv 独立(fuse_en=0)和融合(fuse_en=1)之外的【第三种配置】。
    //   写通道是静态 mux,若只看 fuse_en,solo 时 dw 的 AWREADY 恒 0 → 第一笔写就挂;
    //   所以有 dw 的 ROUTE.dw_solo,这个 tb 就是它的判据。
    localparam DW_IN_BASE   = 32'h80600000;
    localparam DW_IG_STRIDE = DW_WIN * DW_HIN * DW_LANES2;  // 每组输入字节数(无边界行)

    integer dwt [0:DW_K*DW_K*DW_CH-1];
    integer dwm [0:DW_CH-1], dwb [0:DW_CH-1], dws [0:DW_CH-1];
    integer dwgold [0:DW_CH-1][0:DW_HOUT-1][0:DW_WOUT-1];
    reg [DW_PARAM_BEATS*256-1:0] dwprow;
    integer dk, dc, dh, dw_, dky, dkx, dix, diy, dacc, derr, dtot, dgot, dg, dl;
    reg [31:0] dwseed;  // 本段自己的随机种子(tb 的 seed 是 conv 用的,别共用)

    function integer dw_rq;                       // 与 common_core_requant mode1 逐位一致
        input integer acc; input integer m; input integer b; input integer sh_;  // 累加和 / 乘数 / 偏置 / 右移位数(dw 这一段不做 ReLU)
        integer prod, rbv, x;
        begin
            prod = acc * m; rbv = (sh_ == 0) ? 0 : (1 <<< (sh_ - 1)); x = ((prod + rbv) >>> sh_) + b;
            if (x > 127) dw_rq = 127; else if (x < -128) dw_rq = -128; else dw_rq = x;
        end
    endfunction

    task dw_setup;                                 // 摆 dw 的权重/参数 + 算金标准
        begin
            // 权重:每组 K*K 拍 x 32 字节,组间跨 DW_WG_STRIDE
            for (dg = 0; dg < DW_NG; dg = dg + 1)
              for (dk = 0; dk < DW_K * DW_K; dk = dk + 1) for (dl = 0; dl < DW_LANES2; dl = dl + 1) begin
                dc = dg * DW_LANES2 + dl;
                dwt[dk*DW_CH+dc] = (($random(dwseed)) % 64);
                u_dram.wr_byte(DW_WT_BASE + dg * DW_WG_STRIDE + dk * 32 + dl, dwt[dk*DW_CH+dc]);
              end
            // requant 参数:每组一行,组间跨 DW_PG_STRIDE
            for (dg = 0; dg < DW_NG; dg = dg + 1) begin
                dwprow = 0;
                for (dl = 0; dl < DW_LANES2; dl = dl + 1) begin
                    dc = dg * DW_LANES2 + dl;
                    dwm[dc] = 170 + (dc % 20) * 3;
                    dws[dc] = 15 + (dc % 3);
                    dwb[dc] = (dc % 7) - 3;
                    dwprow[5*dl             +: 5] = dws[dc];
                    dwprow[DW_LANES2*5+16*dl+: 16] = dwb[dc];
                    dwprow[DW_LANES2*21+18*dl+:18] = dwm[dc];
                end
                for (dk = 0; dk < DW_PARAM_BEATS * 32; dk = dk + 1)
                    u_dram.wr_byte(DW_PAR_BASE + dg * DW_PG_STRIDE + dk, dwprow[dk*8 +: 8]);
            end
            // 金标准:对 conv 的 gold 做 3x3 depthwise(横纵都按 Px/Py 补零)
            for (dc = 0; dc < DW_CH; dc = dc + 1)
              for (dh = 0; dh < DW_HOUT; dh = dh + 1)
                for (dw_ = 0; dw_ < DW_WOUT; dw_ = dw_ + 1) begin
                    dacc = 0;
                    for (dky = 0; dky < DW_K; dky = dky + 1) for (dkx = 0; dkx < DW_K; dkx = dkx + 1) begin
                        diy = dh * DW_S + dky - DW_PY;
                        dix = dw_ * DW_S + dkx - DW_PX;
                        if (diy >= 0 && diy < DW_HIN && dix >= 0 && dix < DW_WIN)
                            dacc = dacc + gold[dc][diy][dix] * dwt[(dky*DW_K+dkx)*DW_CH+dc];
                    end
                    dwgold[dc][dh][dw_] = dw_rq(dacc, dwm[dc], dwb[dc], dws[dc]);
                end
        end
    endtask

    task dw_load_in;                               // solo:把 conv 的 gold 当作 dw 的 DRAM 输入灌进去
        begin
            for (dg = 0; dg < DW_NG; dg = dg + 1)
              for (dh = 0; dh < DW_HIN; dh = dh + 1)
                for (dw_ = 0; dw_ < DW_WIN; dw_ = dw_ + 1)
                  for (dl = 0; dl < DW_LANES2; dl = dl + 1) begin
                    dc = dg * DW_LANES2 + dl;
                    u_dram.wr_byte(DW_IN_BASE + dg * DW_IG_STRIDE
                                   + (dh * DW_WIN + dw_) * 32 + dl, gold[dc][dh][dw_]);
                  end
        end
    endtask

    task dw_csr_cfg;                               // dw 的寄存器在它自己的窗口(dw_S_AXI,docs/csr/dw_csr.md)
        begin
`ifdef TB_SOLO_DW
            dw_w(D_IN_BASE,  DW_IN_BASE);          // solo:输入真从 DRAM 读
`else
            dw_w(D_IN_BASE,  32'h0);               // in_base:流模式下不用
`endif
            dw_w(D_OUT_BASE, DW_OUT_BASE);
            dw_w(D_WT_BASE,  DW_WT_BASE);
            dw_w(D_PARAM_BASE, DW_PAR_BASE);
            dw_w(D_WIN,  DW_WIN);
            dw_w(D_WOUT, DW_WOUT);
            dw_w(D_HOUT, DW_HOUT);
            dw_w(D_STRIDE_PAD, (DW_PY << 20) | (DW_PX << 16) | (DW_S << 8) | DW_S);
            dw_w(D_ACT, 32'h0);                    // relu=0(金标准也不做 relu)
            dw_w(D_IN_LINE_STRIDE,  DW_WIN * 32);
            dw_w(D_OUT_LINE_STRIDE, DW_WOUT * 32);
            dw_w(D_NG, DW_NG);
`ifdef TB_SOLO_DW
            dw_w(D_IG_STRIDE, DW_IG_STRIDE);
`else
            dw_w(D_IG_STRIDE, 0);                  // ig_stride:流模式下不用(输入不来自 DRAM)
`endif
            dw_w(D_OG_STRIDE, DW_OG_STRIDE);
            dw_w(D_WG_STRIDE, DW_WG_STRIDE);
            dw_w(D_PG_STRIDE, DW_PG_STRIDE);
            dw_w(D_HIN, DW_HIN);                   // 真实输入高度
`ifdef TB_SOLO_DW
  `ifdef TB_SOLO_NO_OWN
            dw_w(D_ROUTE, 0);                      // 反证:故意不置 dw_solo —— 写端口归 conv,
            //   dw 的第一笔写永远等不到 AWREADY,必须 TIMEOUT。这个 case 证明
            //   上面那个 PASS 不是白拿的:判据能真的抓到写端口归属错误。
  `else
            dw_w(D_ROUTE, 2);                      // dw_solo=1(fuse_en=0):独立跑但要写 DRAM
  `endif
`else
`ifdef TB_MIXED
            // 混合序列:偶数 run 融合、奇数 run 普通 conv。
            //   融合调用是轮询【dw 的 STATUS】就返回的,conv 一侧的状态是否回到终态要靠
            //   「融合之后紧接一次普通 conv」来验(MobileNetV2 的 L6→L7 融合、紧随其后的 L8 普通 conv 就是这个转换;
            //   conv 的 wdma 若被 fuse_en 掐死,L8 全错,见 conv_post_top.v 第 4 段)。
            dw_w(D_ROUTE, (runi % 2 == 0) ? 1 : 0);
`else
            dw_w(D_ROUTE, 1);                      // fuse_en=1
`endif
`endif
        end
    endtask

    reg refused = 1'b0; integer rsum0 = 0;
    integer fuse_berr = 0, expect_berr = 0;   // STATUS.berr 为 1 的次数;+expect_berr=1(注入了一次响应出错)时要 ≥ 1,否则要 0
    initial if (!$value$plusargs("expect_berr=%d", expect_berr)) expect_berr = 0;
    function integer dw_out_sum(input integer dummy);  // dw 输出区所有字节的和(地址同 dw_check)
        integer c, h, w, acc;
        begin
            acc = 0;
            for (c = 0; c < DW_CH; c = c + 1) for (h = 0; h < DW_HOUT; h = h + 1) for (w = 0; w < DW_WOUT; w = w + 1)
                acc = acc + u_dram.rd_byte(DW_OUT_BASE + (c / DW_LANES2) * DW_OG_STRIDE + (h * DW_WOUT + w) * 32 + (c % DW_LANES2)) * (1 + (c + h + w) % 7);
            dw_out_sum = acc;
        end
    endfunction

    task dw_check;                                 // 读回 dw 输出逐字节比对
        integer stb;
        begin
            dw_r(D_STATUS, stb);                   // 融合的 berr 记在 dw 的 STATUS 里(done 之后读:写响应可能晚几拍才回来)
            if (stb[3]) begin fuse_berr = fuse_berr + 1; $display("[tb] STATUS.berr = 1 (dw STATUS=%h)", stb); end
            derr = 0; dtot = 0;
            for (dc = 0; dc < DW_CH; dc = dc + 1)
              for (dh = 0; dh < DW_HOUT; dh = dh + 1)
                for (dw_ = 0; dw_ < DW_WOUT; dw_ = dw_ + 1) begin
                    dgot = u_dram.rd_byte(DW_OUT_BASE + (dc / DW_LANES2) * DW_OG_STRIDE
                                          + (dh * DW_WOUT + dw_) * 32 + (dc % DW_LANES2));
                    if (dgot >= 128) dgot = dgot - 256;
                    dtot = dtot + 1;
                    if (dgot !== dwgold[dc][dh][dw_]) begin
                        if(derr<10) $display("[FUSE ERR] c=%0d h=%0d w=%0d hw=%0d gold=%0d",
                                             dc, dh, dw_, dgot, dwgold[dc][dh][dw_]);
                        derr = derr + 1;
                    end
                end
            // 逐(组,行)错误直方图:只看前 10 条错误会把「哪一段对、哪一段错」的形状藏起来。
            for (dg = 0; dg < DW_NG; dg = dg + 1) for (dh = 0; dh < DW_HOUT; dh = dh + 1) begin
                dacc = 0;
                for (dl = 0; dl < DW_LANES2; dl = dl + 1) for (dw_ = 0; dw_ < DW_WOUT; dw_ = dw_ + 1) begin
                    dc = dg * DW_LANES2 + dl;
                    dgot = u_dram.rd_byte(DW_OUT_BASE + dg * DW_OG_STRIDE
                                          + (dh * DW_WOUT + dw_) * 32 + dl);
                    if (dgot >= 128) dgot = dgot - 256;
                    if (dgot !== dwgold[dc][dh][dw_]) dacc = dacc + 1;
                end
                $display("[hist] group=%0d row=%0d 错 %0d/%0d", dg, dh, dacc, DW_LANES2*DW_WOUT);
            end
            if(derr==0) $display("===== CONVDW FUSE PASS (%0d/%0d byte-exact, NG=%0d) =====", dtot, dtot, DW_NG);
            else        $display("##### CONVDW FUSE FAIL (errors=%0d/%0d, NG=%0d) #####", derr, dtot, DW_NG);
        end
    endtask

    // 寄存器偏移(B4:conv 窗口 = 生成的 convi8_csr,dw 窗口 = 生成的 dw_csr;布局见 docs/csr/)
    localparam [31:0] R_CTRL = 32'h00, R_STATUS = 32'h04,
                      R_IN_BASE = 32'h40, R_WT_BASE = 32'h44, R_OUT_BASE = 32'h48, R_BN_BASE = 32'h4C, R_RESADD_BASE = 32'h50,
                      R_IN_SURFACE_STRIDE = 32'h54, R_IN_LINE_STRIDE = 32'h58, R_OUT_SURFACE_STRIDE = 32'h5C, R_OUT_LINE_STRIDE = 32'h60,
                      R_CHIN = 32'h80, R_WIN = 32'h84, R_HIN = 32'h88, R_WOUT = 32'h8C, R_HOUT = 32'h90, R_CHOUT = 32'h94,
                      R_EFFECT_PIXEL = 32'h98, R_WT_SIZE_BITS = 32'h9C, R_CHOUT_SPLIT_MINUS1 = 32'hA0,
                      R_KERNEL = 32'hA4, R_STRIDE = 32'hA8, R_PAD = 32'hAC,
                      R_LAUNCH = 32'hC0, R_ACT = 32'hC4, R_REUSE = 32'hC8, R_POST_RELU = 32'hCC;
    localparam [31:0] D_CTRL = 32'h00, D_STATUS = 32'h04,
                      D_IN_BASE = 32'h40, D_OUT_BASE = 32'h44, D_WT_BASE = 32'h48, D_PARAM_BASE = 32'h4C,
                      D_IN_LINE_STRIDE = 32'h50, D_OUT_LINE_STRIDE = 32'h54, D_IG_STRIDE = 32'h58, D_OG_STRIDE = 32'h5C,
                      D_WG_STRIDE = 32'h60, D_PG_STRIDE = 32'h64,
                      D_WIN = 32'h80, D_WOUT = 32'h84, D_HOUT = 32'h88, D_HIN = 32'h8C, D_STRIDE_PAD = 32'h90, D_NG = 32'h94,
                      D_ACT = 32'hC0, D_ROUTE = 32'hC4;

    // dw 窗口(dw_S_AXI)的读写,时序同下面的 csr_w / csr_r
    task dw_w; input [31:0] off; input [31:0] val;
        begin
            @(posedge clk); #1;
            DL_AWADDR = off; DL_WDATA = val; DL_AWVALID = 1; DL_WVALID = 1; DL_BREADY = 1;
            @(posedge clk);
            while (!(DL_AWREADY && DL_WREADY)) @(posedge clk);
            #1 DL_AWVALID = 0; DL_WVALID = 0;
            @(posedge clk);
            while (!DL_BVALID) @(posedge clk);
            #1 DL_BREADY = 0;
            @(posedge clk);
        end
    endtask
    task dw_r; input [31:0] off; output integer val;
        begin
            @(posedge clk); #1;
            DL_ARADDR = off; DL_ARVALID = 1; DL_RREADY = 1;
            @(posedge clk);
            while (!DL_ARREADY) @(posedge clk);
            #1 DL_ARVALID = 0;
            @(posedge clk);
            while (!DL_RVALID) @(posedge clk);
            val = DL_RDATA;
            #1 DL_RREADY = 1;
            @(posedge clk); #1 DL_RREADY = 0;
        end
    endtask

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
    `define ACC u_dut.u_top.u_systolic_top.split[0].g_acc_i8.u_accumulation_delay2clk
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
    `define FD u_dut.u_top.u_fsm.u_fsm_dat
    `define FW u_dut.u_top.u_fsm.u_fsm_wt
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
                u_dut.u_top.pc_wt_chout_base, u_dut.u_top.pc_chb_cur,
                u_dut.u_top.pc_chb_prev,  u_dut.u_top.pc_rd_chout_base);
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
        if (u_dut.u_top.pc_dma_rd_req_vld && u_dut.u_top.Activation_BN2mcif_rd_req_rdy) pc_req_fires = pc_req_fires + 1;
        if (u_dut.u_top.pc_mode && u_dut.u_top.mcif2Activation_BN_rd_resp_vld) pc_resp_fires = pc_resp_fires + 1;
        if (u_dut.u_top.pc_wr_vld) begin
            pc_wr_fires = pc_wr_fires + 1;
`ifdef TB_TRACE_OUT
            $display("[PARAMWR] @%0t group=%0d (第 %0d 次写)", $time,
                     u_dut.u_top.pc_wr_group, pc_wr_fires);
`endif
        end
        if (u_dut.u_top.pc_mode & u_dut.u_top.dma_WT_start && !pc_started) begin
            pc_started=1; $display("[pcprobe @%0t] pc_mode=%b dma_WT_start pulse; param DMA start", $time, u_dut.u_top.pc_mode); end
        if (u_dut.u_top.pc_dma_done && !pc_done_seen) begin
            pc_done_seen=1; $display("[pcprobe @%0t] pc_dma_done; req=%0d resp=%0d wr=%0d mem0=%h", $time, pc_req_fires, pc_resp_fires, pc_wr_fires, u_dut.u_top.g_pc.u_pc_parambuf.mem[0]); end
    end
    initial begin
        #4000000;
        $display("[pcprobe FINAL] pc_started=%b done=%b req=%0d resp=%0d wr=%0d mem0=%h mem1=%h",
          pc_started, pc_done_seen, pc_req_fires, pc_resp_fires, pc_wr_fires,
          u_dut.u_top.g_pc.u_pc_parambuf.mem[0], u_dut.u_top.g_pc.u_pc_parambuf.mem[1]);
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
        if (u_dut.u_top.ResAdd_start && !resadd_started) begin
            resadd_started=1; $display("[probe @%0t] ResAdd_start 拉高", $time); end
        // 内部启动信号(层级探针)
        if (u_dut.u_top.dma_DAT_start && !dma_dat_started) begin
            dma_dat_started=1; $display("[probe @%0t] dma_DAT_start 拉高", $time); end
        if (u_dut.u_top.dma_WT_start && !dma_wt_started) begin
            dma_wt_started=1; $display("[probe @%0t] dma_WT_start 拉高", $time); end
        if (u_dut.u_top.Activation_AXI_wdma_done && !wdma_done_seen) begin
            wdma_done_seen=1; $display("[probe @%0t] wdma_done 拉高(算子完成写回)", $time); end
    end
    // ResAdd 握手探针
    `define RA u_dut.u_top.u_activation_top.u_activation_resadd_top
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
    wire pk_in_vld = u_dut.u_top.u_activation_top.g_pack.u_i8_out_pack.in_vld;
    wire pk_in_rdy = u_dut.u_top.u_activation_top.g_pack.u_i8_out_pack.in_rdy;
    wire pk_out_vld = u_dut.u_top.u_activation_top.g_pack.u_i8_out_pack.out_vld;
    wire pk_out_rdy = u_dut.u_top.u_activation_top.g_pack.u_i8_out_pack.out_rdy;
    wire pk_phase = u_dut.u_top.u_activation_top.g_pack.u_i8_out_pack.phase;
    integer pk_in_fires = 0, pk_out_fires = 0;
    always @(posedge clk) if (rst_n) begin
        if (pk_in_vld && pk_in_rdy)   pk_in_fires = pk_in_fires + 1;
        if (pk_out_vld && pk_out_rdy) pk_out_fires = pk_out_fires + 1;
    end
    // 权重加载 dump:wt_reg1[0..7] 的最低字节(每个通道的权重首字节)
    `define SC u_dut.u_top.u_systolic_top.split[0].u_systolic_control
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
    wire c2a_vld_pre = u_dut.u_top.u_activation_top.Conv2Activation_dat_vld;

    // Conv2Activation_dat dump:systolic 输出的 8 个 16bit 槽(每拍)
    wire         c2a_vld = u_dut.u_top.u_activation_top.Conv2Activation_dat_vld;
    wire [127:0] c2a_dat = u_dut.u_top.u_activation_top.Conv2Activation_dat;
    integer c2a_cnt = 0;
    always @(posedge clk) if (rst_n && c2a_vld && c2a_cnt < 6) begin
        $display("[c2a #%0d] 8槽(低8位): s0=%0d s1=%0d s2=%0d s3=%0d s4=%0d s5=%0d s6=%0d s7=%0d",
            c2a_cnt,
            $signed(c2a_dat[0*16+:8]), $signed(c2a_dat[1*16+:8]), $signed(c2a_dat[2*16+:8]), $signed(c2a_dat[3*16+:8]),
            $signed(c2a_dat[4*16+:8]), $signed(c2a_dat[5*16+:8]), $signed(c2a_dat[6*16+:8]), $signed(c2a_dat[7*16+:8]));
        c2a_cnt = c2a_cnt + 1;
    end
    // wdma 内部 + dram 写响应探针
    wire wd_cmd_en = u_dut.u_top.u_activation_top.u_activation_wdma.u_frame.cmd_en;
    wire wd_dat_en = u_dut.u_top.u_activation_top.u_activation_wdma.u_frame.dat_en;
    wire wd_req_vld = u_dut.u_top.u_activation_top.u_activation_wdma.wr_req_vld;
    wire wd_req_rdy = u_dut.u_top.u_activation_top.u_activation_wdma.wr_req_rdy;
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
