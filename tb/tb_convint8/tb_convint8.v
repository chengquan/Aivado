`timescale 1ns/1ps
`include "TOP_defines.vh"
`include "CONV_defines.vh"
//=================================================================
// tb_convint8.v —— INT8×INT8 卷积算子端到端自检 tb(零污染,自包含)。
//
//   直接例化 conv_shell + dram128(128bit 行为级 DRAM)。pc 寄存器不写 → pc_mode = 0,走整层右移支路。
//   (pc_mode = 0 与非逐通道版 convi8_shell 逐位相同,见 docs/rtl-cleanup/2026-12-05-B2.md。)
//   tb 自己:
//     1) 软件算 INT8 卷积 golden(INT8×INT8→INT32→requantize 算术右移+饱和+ReLU)
//     2) 按确证的 DRAM 布局预载激活/权重(backdoor 写 dram128.mem)
//     3) 当 CSR 主,通过 S_AXI 配 convi8 的寄存器(B4:docs/csr/convi8_csr.md)+ 写 CTRL 启动
//     4) 等 STATUS.done,backdoor 读回输出,与 golden 位级比对
//
//   布局(已核实):
//     激活: DAT_IN_BASE + mem*16 + (chin%Tout)*1, mem=(chin/Tout)*Hin*Win+hin*Win+win
//           每像素槽 16 字节,Tout=8 个 INT8 放 byte0..7(低64bit),高8字节不用
//     权重: 6维打包,每 lane 1 字节 INT8(原 FP16 是 4bit/lane)
//           INT4 权重档(被测的 conv_shell 编成 CONV_WT_FMT_SET = 16'h0001,例 DSE 给 VGG-16 选的那一档):每 lane 半个字节,
//           两个权重一个字节、低半字节在前(同 ops/conv/tb/tb_convint8_pc.v 的 TB_WT_INT4)。台按 `CONV_WT_FMT_SET 自己跟,
//           不另设开关:编译时给 +define+CONV_WT_FMT_SET=16'h0001,硬件和台就都是 INT4;随机权重本来就在 -8..7,golden 不变。
//     输出: DAT_OUT_BASE + mem*16 + (chout%16)*1, mem=(chout/16)*Hout*Wout+hout*Wout+wout
//           pack 后紧密 16 个 INT8/槽(满载)
//=================================================================
module tb_convint8;
    // ---- 卷积尺寸(小规模,便于验证)----
    localparam TOUT = `Tout;      // 8
    localparam TIN  = `base_Tin;  // 16
    // 极简隔离测试:CHIN=8(单输入组,不攒2笔), CHOUT=16(2个Tout块给pack), 1x1卷积单像素
    //localparam CHIN = 16, CHOUT = 16, WIN = 4, HIN = 4, KX = 2, KY = 2;
    // pack 验证:2 输出组 + 单像素 + 单 reduction(隔离 chout 顺序/pack)
    //localparam CHIN = 16, CHOUT = 16, WIN = 1, HIN = 1, KX = 1, KY = 1;
    // 多像素 + 2 组 + 单 reduction(验证 chout 内层 reorder)
    //localparam CHIN = 16, CHOUT = 16, WIN = 2, HIN = 1, KX = 1, KY = 1;
    // 完整配置。CHIN/CHOUT 随阵列档自适应:CHIN=2*base_Tin(≥base_Tin 且整除),
    //   CHOUT=4*TOUT(=2 个 2*Tout 紧密组,覆盖 conv_post_pack 多对)。
    //   默认 Tin16/Tout8: CHIN=32/CHOUT=32; 32×32: CHIN=64/CHOUT=128。
    localparam CHIN = 2*`base_Tin, CHOUT = 4*TOUT, WIN = 4, HIN = 4, KX = 2, KY = 2;
    localparam SX = 1, SY = 1, PX = 0, PY = 0;
    localparam WOUT = (WIN-KX)/SX+1;   // 3
    localparam HOUT = (HIN-KY)/SY+1;   // 3
    localparam CHIN_DIV_TOUT  = (CHIN+TOUT-1)/TOUT;    // 2
    localparam CHOUT_DIV_TOUT = (CHOUT+TOUT-1)/TOUT;   // 2
    localparam WT_CHIN_DIV_TIN= (CHIN+TIN-1)/TIN;      // 1
    localparam CHOUT_PAD = CHOUT_DIV_TOUT*TOUT;        // 16
    localparam CHIN_PAD_TIN = WT_CHIN_DIV_TIN*TIN;     // 16
    localparam TIN_DIV_TOUT = TIN/TOUT;                // 2
    localparam REQ_SHIFT = 8;     // = I8_REQ_SHIFT
    localparam RELU = 0;
    // ResAdd 测试:RES_MODE=1 时 conv 输出再加 INT8 残差(饱和回 INT8)。RES_RELU 控制残差后 relu。
    localparam RES_MODE = 0;
    localparam RES_RELU = 0;

    localparam DAT_IN_BASE  = 32'h80100000;
    localparam WT_BASE      = 32'h80300000;
    localparam RES_BASE     = 32'h80400000;   // 残差输入(与原 FP16 convres 同段)
    localparam DAT_OUT_BASE = 32'h80500000;
    // 激活像素槽字节数 = TOUT(对外 AXI 改窄到 I8_DAT_DW*TOUT=8*Tout 后,一拍=Tout 个 INT8=Tout 字节)。
    //   原 2*TOUT 是借用 16*Tout FP16 总线时的半载布局(高半传0,浪费一半读带宽)。
    //   现紧密:每像素槽 Tout 字节全有效。Tout8→8, Tout16→16, Tout32→32。
    localparam PIXEL_IN  = TOUT;
    localparam PIXEL_OUT = TOUT;   // 输出也紧密:conv_post_pack 直通后每槽 Tout 个 INT8(照 FP16,无配对)
    localparam DAT_IN_SURFACE  = PIXEL_IN*WIN*HIN;
    localparam DAT_IN_LINE     = PIXEL_IN*WIN;
    localparam DAT_OUT_SURFACE = PIXEL_OUT*WOUT*HOUT;
    localparam DAT_OUT_LINE    = PIXEL_OUT*WOUT;
    // 权重格式跟被测的 conv_shell 走(它的 WT_FMT_SET 缺省就是 `CONV_WT_FMT_SET):16'h0001 = INT4 档,权重 4 位;否则 INT8,8 位
    localparam WT_INT4 = (`CONV_WT_FMT_SET == 16'h0001);
    localparam WT_DW = WT_INT4 ? 4 : 8;
    localparam WT_SIZE_BITS = KX*KY*CHOUT_PAD*CHIN_PAD_TIN*WT_DW;

    // ---- 时钟复位 ----
    reg clk=0, rst_n=0;
    always #5 clk=~clk;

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
    reg mem0_wen=0; reg [11:0] mem0_waddr=0; reg [`base_Tin*`I8_DAT_DW-1:0] mem0_wdata=0;
    reg mem0_ren=0; reg [11:0] mem0_raddr=0; wire [`base_Tin*`I8_DAT_DW-1:0] mem0_rdata;
    reg mem1_wen=0; reg [12:0] mem1_waddr=0; reg [`AXI_DAT_WIDTH-1:0] mem1_wdata=0;
    reg mem1_ren=0; reg [12:0] mem1_raddr=0; wire [`AXI_DAT_WIDTH-1:0] mem1_rdata;

    // ================= DUT =================
    conv_shell u_dut (
        .clk(clk), .rst_n(rst_n),
        .S_AXI_AWVALID(S_AWVALID), .S_AXI_AWREADY(S_AWREADY), .S_AXI_AWADDR(S_AWADDR),
        .S_AXI_WDATA(S_WDATA), .S_AXI_WVALID(S_WVALID), .S_AXI_WREADY(S_WREADY), .S_AXI_WSTRB(S_WSTRB),
        .S_AXI_BRESP(S_BRESP), .S_AXI_BVALID(S_BVALID), .S_AXI_BREADY(S_BREADY),
        .S_AXI_ARVALID(S_ARVALID), .S_AXI_ARREADY(S_ARREADY), .S_AXI_ARADDR(S_ARADDR),
        .S_AXI_RDATA(S_RDATA), .S_AXI_RRESP(S_RRESP), .S_AXI_RVALID(S_RVALID), .S_AXI_RREADY(S_RREADY),
        .model_sw(1'b0),
        .mem0_wen(mem0_wen), .mem0_waddr(mem0_waddr), .mem0_wdata(mem0_wdata),
        .mem0_ren(mem0_ren), .mem0_raddr(mem0_raddr), .mem0_rdata(mem0_rdata),
        .mem1_wen(mem1_wen), .mem1_waddr(mem1_waddr), .mem1_wdata(mem1_wdata),
        .mem1_ren(mem1_ren), .mem1_raddr(mem1_raddr), .mem1_rdata(mem1_rdata),
        .M_AXI_AWID(M_AWID), .M_AXI_AWADDR(M_AWADDR), .M_AXI_AWLEN(M_AWLEN), .M_AXI_AWSIZE(M_AWSIZE),
        .M_AXI_AWBURST(M_AWBURST), .M_AXI_AWLOCK(M_AWLOCK), .M_AXI_AWCACHE(M_AWCACHE), .M_AXI_AWPROT(M_AWPROT), .M_AXI_AWQOS(M_AWQOS),
        .M_AXI_AWVALID(M_AWVALID), .M_AXI_AWREADY(M_AWREADY),
        .M_AXI_WDATA(M_WDATA), .M_AXI_WSTRB(M_WSTRB), .M_AXI_WLAST(M_WLAST), .M_AXI_WVALID(M_WVALID), .M_AXI_WREADY(M_WREADY),
        .M_AXI_BID(M_BID), .M_AXI_BRESP(M_BRESP), .M_AXI_BVALID(M_BVALID), .M_AXI_BREADY(M_BREADY),
        .M_AXI_ARID(M_ARID), .M_AXI_ARADDR(M_ARADDR), .M_AXI_ARLEN(M_ARLEN), .M_AXI_ARSIZE(M_ARSIZE),
        .M_AXI_ARBURST(M_ARBURST), .M_AXI_ARLOCK(M_ARLOCK), .M_AXI_ARCACHE(M_ARCACHE), .M_AXI_ARPROT(M_ARPROT), .M_AXI_ARQOS(M_ARQOS),
        .M_AXI_ARVALID(M_ARVALID), .M_AXI_ARREADY(M_ARREADY),
        .M_AXI_RID(M_RID), .M_AXI_RDATA(M_RDATA), .M_AXI_RRESP(M_RRESP), .M_AXI_RLAST(M_RLAST), .M_AXI_RVALID(M_RVALID), .M_AXI_RREADY(M_RREADY)
    );

    // ================= DRAM =================
    dram128 #(.MEM_BASE(32'h80000000), .MEM_BYTES(32'h00800000), .DW(`I8_AXI_DAT_WIDTH)) u_dram (
        .clk(clk), .rst_n(rst_n),
        .awid(M_AWID), .awaddr(M_AWADDR), .awlen(M_AWLEN), .awvalid(M_AWVALID), .awready(M_AWREADY),
        .wdata(M_WDATA), .wstrb(M_WSTRB), .wlast(M_WLAST), .wvalid(M_WVALID), .wready(M_WREADY),
        .bid(M_BID), .bresp(M_BRESP), .bvalid(M_BVALID), .bready(M_BREADY),
        .arid(M_ARID), .araddr(M_ARADDR), .arlen(M_ARLEN), .arvalid(M_ARVALID), .arready(M_ARREADY),
        .rid(M_RID), .rdata(M_RDATA), .rresp(M_RRESP), .rlast(M_RLAST), .rvalid(M_RVALID), .rready(M_RREADY)
    );

    // ---- 软件数据 ----
    integer act[0:CHIN-1][0:HIN-1][0:WIN-1];   // INT8 激活
    integer wt [0:CHOUT-1][0:CHIN-1][0:KY-1][0:KX-1];  // INT8 权重
    integer res[0:CHOUT-1][0:HOUT-1][0:WOUT-1];        // INT8 残差(RES_MODE)
    integer gold[0:CHOUT-1][0:HOUT-1][0:WOUT-1];       // golden INT8 输出

    // ---- INT8 饱和(ResAdd 后)----
    function integer sat8; input integer v;
        begin
            if(RES_RELU && v<0) sat8=0;
            else if(v>127)  sat8=127;
            else if(v<-128) sat8=-128;
            else sat8=v;
        end
    endfunction

    // ---- requantize golden(和 common_core_requant.v 的 pc_mode = 0 支路位级一致)----
    function integer requant; input integer acc;
        integer bias, sh, relued, qmax, qmin;
        begin
            qmax=127; qmin=-128;
            bias = (REQ_SHIFT==0)?0:(1<<(REQ_SHIFT-1));
            sh = (acc+bias) >>> REQ_SHIFT;   // 算术右移(整数)
            relued = (RELU && sh<0)?0:sh;
            if(relued>qmax) requant=qmax;
            else if(relued<qmin) requant=qmin;
            else requant=relued;
        end
    endfunction

    // ---- 8bit 有符号截断(模拟 INT8 wrap)----
    function integer s8; input integer v; integer t;
        begin t=v&8'hFF; if(t>=128) t=t-256; s8=t; end
    endfunction

    integer ci,co,hh,ww,ky,kx,hi,wi,acc_sum;
    // ============ 主流程 ============
    integer errors, total, timeout_cnt;
    initial begin
        // 被测的是哪一档:导出工程的 run_convint8.sh 按 DSE / 画布选的档位编这个台,这一行让日志里看得见实际编进来的是什么
        $display("[tb] 被测档位:Tin x Tout = %0d x %0d,权重格式 %0s(CONV_WT_FMT_SET = 16'h%04h),CHIN = %0d,CHOUT = %0d",
                 TIN, TOUT, WT_INT4 ? "INT4" : "INT8", `CONV_WT_FMT_SET, CHIN, CHOUT);
        // 1) 随机生成 INT8 激活/权重
        for(ci=0;ci<CHIN;ci=ci+1) for(hh=0;hh<HIN;hh=hh+1) for(ww=0;ww<WIN;ww=ww+1)
            act[ci][hh][ww]=s8($random);
        for(co=0;co<CHOUT;co=co+1) for(ci=0;ci<CHIN;ci=ci+1) for(ky=0;ky<KY;ky=ky+1) for(kx=0;kx<KX;kx=kx+1)
            wt[co][ci][ky][kx]=s8($random)>>>4;   // 权重小一点(-8..7),避免累加爆 + 移位后非零
        // 残差 INT8(RES_MODE 用)
        for(co=0;co<CHOUT;co=co+1) for(hh=0;hh<HOUT;hh=hh+1) for(ww=0;ww<WOUT;ww=ww+1)
            res[co][hh][ww]=s8($random);

        // 2) 软件 golden:INT8 卷积 → requantize →(RES_MODE 时)+ 残差 → 饱和回 INT8
        for(co=0;co<CHOUT;co=co+1) for(hh=0;hh<HOUT;hh=hh+1) for(ww=0;ww<WOUT;ww=ww+1) begin
            acc_sum=0;
            for(ky=0;ky<KY;ky=ky+1) for(kx=0;kx<KX;kx=kx+1) for(ci=0;ci<CHIN;ci=ci+1) begin
                hi=SY*hh+ky-PY; wi=SX*ww+kx-PX;
                if(hi>=0 && hi<HIN && wi>=0 && wi<WIN)
                    acc_sum = acc_sum + act[ci][hi][wi]*wt[co][ci][ky][kx];
            end
            if(RES_MODE)
                gold[co][hh][ww]=sat8( requant(acc_sum) + res[co][hh][ww] );
            else
                gold[co][hh][ww]=requant(acc_sum);
        end

        // 3) backdoor 预载激活/权重(+残差)到 dram128
        load_act();
        load_wt();
        if(RES_MODE) load_res();

        // 4) 复位 + 初始化 S_AXI
        rst_n=0; S_AWVALID=0; S_WVALID=0; S_BREADY=0; S_ARVALID=0; S_RREADY=0;
        S_AWADDR=0; S_WDATA=0; S_WSTRB=4'hF; S_ARADDR=0;
        repeat(5) @(posedge clk); rst_n=1; repeat(5) @(posedge clk);

        // 5) 配 CSR 寄存器(convfp_reg 序列,plain conv,无 ResAdd/BN)
        csr_w(R_CHIN, CHIN_PAD_TIN);
        csr_w(R_WIN,  WIN);
        csr_w(R_HIN,  HIN);
        csr_w(R_WOUT, WOUT);
        csr_w(R_HOUT, HOUT);
        csr_w(R_CHOUT, CHOUT_PAD);
        csr_w(R_EFFECT_PIXEL, WOUT*HOUT);
        csr_w(R_IN_BASE, DAT_IN_BASE);
        csr_w(R_WT_BASE, WT_BASE);
        csr_w(R_WT_SIZE_BITS, WT_SIZE_BITS);
        csr_w(R_OUT_BASE, DAT_OUT_BASE);
        csr_w(R_CHOUT_SPLIT_MINUS1, 0);
        csr_w(R_ACT, (0<<1)|RELU);       // [0]=Conv_relu, [1]=ew_mode(0=add);pc_mode = 0(整层右移)
        csr_w(R_PAD,    (PY<<8)|PX);
        csr_w(R_STRIDE, (SY<<8)|SX);
        csr_w(R_KERNEL, (KY<<8)|KX);
        csr_w(R_REUSE, 0);               // {dat_reuse=0, wt_reuse=0}
        csr_w(R_BN_BASE, 0);             // BN_base
        csr_w(R_RESADD_BASE, RES_MODE ? RES_BASE : 0);   // ResAdd_base(plain conv=0)
        csr_w(R_POST_RELU, RES_RELU);    // [0] = ResAdd_relu
        csr_w(R_IN_SURFACE_STRIDE, DAT_IN_SURFACE);
        csr_w(R_IN_LINE_STRIDE, DAT_IN_LINE);
        csr_w(R_OUT_SURFACE_STRIDE, DAT_OUT_SURFACE);
        csr_w(R_OUT_LINE_STRIDE, DAT_OUT_LINE);
        csr_w(R_LAUNCH, RES_MODE ? 32'h51F : 32'h11F);  // 启动哪些部件(conv_res:0x51F 带 ResAdd[10] / plain:0x11F)
        csr_w(R_CTRL, 32'h1);            // CTRL.start,子功能 0 = conv

        // 6) 等 STATUS.done
        timeout_cnt=0;
        begin : wait_done
            integer rd;
            rd=0;
            while(rd[0]!=1'b1 && timeout_cnt<200000) begin
                csr_r(R_STATUS, rd);
                timeout_cnt=timeout_cnt+1;
            end
            if(rd[0]) $display("[tb] CONV_INT8 done @cnt=%0d", timeout_cnt);
            else      $display("[tb] ##### TIMEOUT, conv 未完成 #####");
        end

        repeat(50) @(posedge clk);

        // 7) 读回输出比对
        errors=0; total=0;
        for(co=0;co<CHOUT;co=co+1) for(hh=0;hh<HOUT;hh=hh+1) for(ww=0;ww<WOUT;ww=ww+1) begin
            check_out(co,hh,ww);
        end

        if(errors==0) $display("\n===== INT8 CONV 端到端 PASS (%0d/%0d 全对) =====\n", total, total);
        else          $display("\n##### INT8 CONV FAIL: %0d/%0d 错 #####\n", errors, total);

        // ---- 调试:dump 输出 DRAM 第一个像素槽的原始 16 字节 ----
        $display("\n[dump] 输出像素(h=0,w=0)的 DRAM 槽原始字节(应是 16 个通道的 INT8):");
        begin : dump_blk
            integer bb, av; reg [7:0] byt;
            for(bb=0; bb<16; bb=bb+1) begin
                byt = u_dram.rd_byte(DAT_OUT_BASE + 0*16 + bb);
                av = byt; if(av>=128) av=av-256;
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
        integer c,h,w,mem,addr;
        begin
            for(c=0;c<CHIN;c=c+1) for(h=0;h<HIN;h=h+1) for(w=0;w<WIN;w=w+1) begin
                mem = (c/TOUT)*HIN*WIN + h*WIN + w;
                addr = DAT_IN_BASE + mem*PIXEL_IN + (c%TOUT)*1;   // 像素槽 = PIXEL_IN(=2*Tout)
                u_dram.wr_byte(addr, act[c][h][w][7:0]);
            end
        end
    endtask

    // ---- 预载残差:RES 复用输出 stride,半载(每通道组 8 个 INT8 在低字节)----
    //   addr = RES_BASE + (chout/Tout)*DAT_OUT_SURFACE + h*DAT_OUT_LINE + w*16 + (chout%Tout)*1
    //   (与残差读命令 u_resadd_rdma 的读法对齐:ch 组用 surface_stride 隔开,每像素槽 16B、低 8B 放 Tout 个 INT8)
    task load_res;
        integer c,h,w,addr;
        begin
            for(c=0;c<CHOUT;c=c+1) for(h=0;h<HOUT;h=h+1) for(w=0;w<WOUT;w=w+1) begin
                addr = RES_BASE + (c/TOUT)*DAT_OUT_SURFACE + h*DAT_OUT_LINE + w*PIXEL_OUT + (c%TOUT)*1;
                u_dram.wr_byte(addr, res[c][h][w][7:0]);
            end
        end
    endtask

    // ---- 预载权重:6维打包,每 lane 1 字节 INT8(WT_INT4:每 lane 半个字节)----
    // 顺序: [cog][cig][ky][kx][tout][tio], 每个 addr 存 Tout 个 lane(各1字节)
    task load_wt;
        integer cog,cig,ky2,kx2,tout,tio,lane,tin2,chout2,chin2,wval,addr;
        reg [3:0] nib_lo;
        begin
            addr=WT_BASE;
            for(cog=0;cog<CHOUT_DIV_TOUT;cog=cog+1)
             for(cig=0;cig<WT_CHIN_DIV_TIN;cig=cig+1)
              for(ky2=0;ky2<KY;ky2=ky2+1)
               for(kx2=0;kx2<KX;kx2=kx2+1)
                for(tout=0;tout<TOUT;tout=tout+1)
                 for(tio=0;tio<TIN_DIV_TOUT;tio=tio+1) begin
                    for(lane=0;lane<TOUT;lane=lane+1) begin
                        tin2 = tio*TOUT + lane;
                        chout2 = cog*TOUT + tout;
                        chin2  = cig*TIN  + tin2;
                        wval = (chout2<CHOUT && chin2<CHIN) ? wt[chout2][chin2][ky2][kx2] : 0;
                        if(WT_INT4) begin
                            // INT4:同一个次序,每个权重 4 位;第 2k 个在字节的低半字节、第 2k+1 个在高半字节(装载器按低位在前切拍)
                            if(lane[0]==1'b0) nib_lo = wval[3:0];
                            else              u_dram.wr_byte(addr + lane/2, {wval[3:0], nib_lo});
                        end else
                            u_dram.wr_byte(addr + lane, wval[7:0]);
                    end
                    addr = addr + (WT_INT4 ? TOUT/2 : TOUT);   // 每组 Tout 个权重:INT8 = Tout 字节,INT4 = Tout/2 字节
                 end
        end
    endtask

    // ---- 读回 + 比对一个输出(紧密:每像素槽 PIXEL_OUT=2*Tout 个 INT8,通道组 co/(2Tout) 隔开)----
    task check_out; input integer co_, hh_, ww_;
        integer mem, addr, hw, g;
        begin
            mem = (co_/PIXEL_OUT)*HOUT*WOUT + hh_*WOUT + ww_;
            addr = DAT_OUT_BASE + mem*PIXEL_OUT + (co_%PIXEL_OUT)*1;
            hw = u_dram.rd_byte(addr);
            if(hw>=128) hw=hw-256;    // 解释成 INT8
            g = gold[co_][hh_][ww_];
            total = total+1;
            if(hw!==g) begin
                if(errors<20) $display("[ERR] out[co=%0d h=%0d w=%0d] hw=%0d gold=%0d", co_,hh_,ww_,hw,g);
                errors=errors+1;
            end
        end
    endtask

    // ---- 寄存器偏移(B4:生成的 convi8_csr.v,布局见 docs/csr/convi8_csr.md)----
    localparam [31:0] R_CTRL = 32'h00, R_STATUS = 32'h04,
                      R_IN_BASE = 32'h40, R_WT_BASE = 32'h44, R_OUT_BASE = 32'h48, R_BN_BASE = 32'h4C, R_RESADD_BASE = 32'h50,
                      R_IN_SURFACE_STRIDE = 32'h54, R_IN_LINE_STRIDE = 32'h58, R_OUT_SURFACE_STRIDE = 32'h5C, R_OUT_LINE_STRIDE = 32'h60,
                      R_CHIN = 32'h80, R_WIN = 32'h84, R_HIN = 32'h88, R_WOUT = 32'h8C, R_HOUT = 32'h90, R_CHOUT = 32'h94,
                      R_EFFECT_PIXEL = 32'h98, R_WT_SIZE_BITS = 32'h9C, R_CHOUT_SPLIT_MINUS1 = 32'hA0,
                      R_KERNEL = 32'hA4, R_STRIDE = 32'hA8, R_PAD = 32'hAC,
                      R_LAUNCH = 32'hC0, R_ACT = 32'hC4, R_REUSE = 32'hC8, R_POST_RELU = 32'hCC;

    // ---- CSR 写(S_AXI 单拍 AW+W)----
    task csr_w; input [31:0] off; input [31:0] val;
        begin
            @(posedge clk); #1;
            S_AWADDR = off; S_WDATA = val; S_WSTRB=4'hF;
            S_AWVALID=1; S_WVALID=1; S_BREADY=1;
            // 等 AWREADY&WREADY
            @(posedge clk);
            while(!(S_AWREADY&&S_WREADY)) @(posedge clk);
            #1 S_AWVALID=0; S_WVALID=0;
            // 等 BVALID
            @(posedge clk);
            while(!S_BVALID) @(posedge clk);
            #1 S_BREADY=0;
            @(posedge clk);
        end
    endtask

    // ---- CSR 读 ----
    task csr_r; input [31:0] off; output integer val;
        begin
            @(posedge clk); #1;
            S_ARADDR = off; S_ARVALID=1; S_RREADY=1;
            @(posedge clk);
            while(!S_ARREADY) @(posedge clk);
            #1 S_ARVALID=0;
            @(posedge clk);
            while(!S_RVALID) @(posedge clk);
            val = S_RDATA;
            #1 S_RREADY=1;
            @(posedge clk); #1 S_RREADY=0;
        end
    endtask

    // 全局超时保护
    initial begin
        #50000000;
        $display("\n##### 全局超时,强制结束 #####\n");
        $finish;
    end


    // ============ 调试探针 ============
    integer rd_beats=0, wr_beats=0;
    reg dma_dat_started=0, dma_wt_started=0, wdma_done_seen=0;
    reg res_ar_seen=0, resadd_started=0;
    always @(posedge clk) if(rst_n) begin
        if(M_ARVALID && M_ARREADY) rd_beats=rd_beats+1;
        if(M_WVALID  && M_WREADY ) wr_beats=wr_beats+1;
        // 残差读探针:M_AXI 读地址落在残差段 0x804xxxxx
        if(M_ARVALID && M_ARREADY && (M_ARADDR[31:20]==12'h804) && !res_ar_seen) begin
            res_ar_seen=1; $display("[probe @%0t] 残差 DMA 读 @0x%08x", $time, M_ARADDR); end
        // ResAdd 内部 start
        if(u_dut.u_top.ResAdd_start && !resadd_started) begin
            resadd_started=1; $display("[probe @%0t] ResAdd_start 拉高", $time); end
        // 内部启动信号(层级探针)
        if(u_dut.u_top.dma_DAT_start && !dma_dat_started) begin
            dma_dat_started=1; $display("[probe @%0t] dma_DAT_start 拉高", $time); end
        if(u_dut.u_top.dma_WT_start && !dma_wt_started) begin
            dma_wt_started=1; $display("[probe @%0t] dma_WT_start 拉高", $time); end
        if(u_dut.u_top.Activation_AXI_wdma_done && !wdma_done_seen) begin
            wdma_done_seen=1; $display("[probe @%0t] wdma_done 拉高(算子完成写回)", $time); end
    end
    // ResAdd 握手探针
    `define RA u_dut.u_top.u_activation_top.u_activation_resadd_top
    wire ra_s0_vld = `RA.u_resadd_calculation.s0_dat_vld;
    wire ra_s0_rdy = `RA.u_resadd_calculation.s0_dat_rdy;
    wire ra_s1_vld = `RA.u_resadd_calculation.s1_dat_vld;
    wire ra_s1_rdy = `RA.u_resadd_calculation.s1_dat_rdy;
    wire ra_out_vld= `RA.u_resadd_calculation.dat_out_vld;
    wire ra_out_rdy= `RA.u_resadd_calculation.dat_out_rdy;
    wire ra_resp_vld = `RA.mcif2ResAdd_rd_resp_vld;
    integer ra_resp_cnt=0, ra_out_cnt=0;
    always @(posedge clk) if(rst_n) begin
        if(ra_resp_vld && `RA.mcif2ResAdd_rd_resp_rdy) ra_resp_cnt=ra_resp_cnt+1;
        if(ra_out_vld && ra_out_rdy) ra_out_cnt=ra_out_cnt+1;
    end
    // 周期性报告 M_AXI 活动 + pack/wdma 握手
    wire pk_in_vld  = u_dut.u_top.u_activation_top.g_pack.u_i8_out_pack.in_vld;
    wire pk_in_rdy  = u_dut.u_top.u_activation_top.g_pack.u_i8_out_pack.in_rdy;
    wire pk_out_vld = u_dut.u_top.u_activation_top.g_pack.u_i8_out_pack.out_vld;
    wire pk_out_rdy = u_dut.u_top.u_activation_top.g_pack.u_i8_out_pack.out_rdy;
    wire pk_phase   = u_dut.u_top.u_activation_top.g_pack.u_i8_out_pack.phase;
    integer pk_in_fires=0, pk_out_fires=0;
    always @(posedge clk) if(rst_n) begin
        if(pk_in_vld && pk_in_rdy)   pk_in_fires=pk_in_fires+1;
        if(pk_out_vld && pk_out_rdy) pk_out_fires=pk_out_fires+1;
    end
    // 权重加载 dump:wt_reg1[0..7] 的最低字节(每个通道的权重首字节)
    `define SC u_dut.u_top.u_systolic_top.split[0].u_systolic_control
    wire wt_vld_p = `SC.wt_vld;
    wire [2:0] wt_cnt_p = `SC.wt_cnt;
    integer wtdump=0;
    always @(posedge clk) if(rst_n && wt_vld_p && wtdump<12) begin
        $display("[wt @%0t] wt_cnt=%0d wt[7:0]=%0d", $time, wt_cnt_p, $signed(`SC.wt[7:0]));
        wtdump=wtdump+1;
    end
    // 在 systolic 算完后 dump wt_reg1 各通道首字节
    integer wr1_dumped=0;
    always @(posedge clk) if(rst_n && c2a_vld_pre && !wr1_dumped) begin
        wr1_dumped=1;
        $display("[wt_reg1] ch0=%0d ch1=%0d ch2=%0d ch3=%0d ch4=%0d ch5=%0d ch6=%0d ch7=%0d",
          $signed(`SC.wt_reg1[0][7:0]),$signed(`SC.wt_reg1[1][7:0]),$signed(`SC.wt_reg1[2][7:0]),$signed(`SC.wt_reg1[3][7:0]),
          $signed(`SC.wt_reg1[4][7:0]),$signed(`SC.wt_reg1[5][7:0]),$signed(`SC.wt_reg1[6][7:0]),$signed(`SC.wt_reg1[7][7:0]));
    end
    wire c2a_vld_pre = u_dut.u_top.u_activation_top.Conv2Activation_dat_vld;

    // Conv2Activation_dat dump:systolic 输出的 8 个 16bit 槽(每拍)
    wire c2a_vld = u_dut.u_top.u_activation_top.Conv2Activation_dat_vld;
    wire [127:0] c2a_dat = u_dut.u_top.u_activation_top.Conv2Activation_dat;
    integer c2a_cnt=0;
    always @(posedge clk) if(rst_n && c2a_vld && c2a_cnt<6) begin
        $display("[c2a #%0d] 8槽(低8位): s0=%0d s1=%0d s2=%0d s3=%0d s4=%0d s5=%0d s6=%0d s7=%0d",
            c2a_cnt,
            $signed(c2a_dat[0*16+:8]), $signed(c2a_dat[1*16+:8]), $signed(c2a_dat[2*16+:8]), $signed(c2a_dat[3*16+:8]),
            $signed(c2a_dat[4*16+:8]), $signed(c2a_dat[5*16+:8]), $signed(c2a_dat[6*16+:8]), $signed(c2a_dat[7*16+:8]));
        c2a_cnt=c2a_cnt+1;
    end
    // wdma 内部 + dram 写响应探针
    wire wd_cmd_en  = u_dut.u_top.u_activation_top.u_activation_wdma.u_frame.cmd_en;
    wire wd_dat_en  = u_dut.u_top.u_activation_top.u_activation_wdma.u_frame.dat_en;
    wire wd_req_vld = u_dut.u_top.u_activation_top.u_activation_wdma.wr_req_vld;
    wire wd_req_rdy = u_dut.u_top.u_activation_top.u_activation_wdma.wr_req_rdy;
    // wdma 里没有 burst_len_cnt_is_max_now 这个内部信号(层次引用会让 verilator 编译失败)。
    //   它只是调试观测 wire(下面 $display 用),接常量即可。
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
