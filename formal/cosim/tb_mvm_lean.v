`timescale 1ns/1ps
//=================================================================
// tb_mvm_lean —— 矩阵乘算子(ops/gemm)的整算子对拍:加速器顶层 aivado_acc_flat + 行为级 DRAM,
//   寄存器值、DRAM 里的激活和权重、期望的输出都来自 Lean(i8ref mvm-vectors 写的 mvm_ops.txt)。
//
//   期望值是 formal/AivadoFormal/Mvm.lean 的 mvmOut:每个输入通道组一次 16 路乘加(common_fp_fp16fp16_mac_top 的模型),
//   FP20 加法器按输入通道组的次序累加,乘 FP20_rsqrt,转回 FP16。所以这个台核对的是「整个算子按硬件的读循环、
//   信用流控、权重暂存跑下来,写回 DRAM 的每一个数」与这个函数逐位相同。
//
//   +ops 给的文件(十六进制,空白分隔;Lean 写的是旧寄存器号,run_*.sh 先用 csr_legacy.py 翻成下面的格式):
//       <op 个数>
//       每个 op:  <模式> <窗口> <诊断值> <写的个数>  然后每项 <窗口内字节偏移> <值>  然后 <CTRL 字>
//                 <写 DRAM 的项数>  然后每项 <16 位字的序号> <值>      (序号 = (地址 − 0x80000000) / 2)
//                 <期望输出的项数>  然后每项 <16 位字的序号> <值>
//       CSR 地址 = 窗口 << 18 | 偏移(B4:每个算子一个窗口,布局见 docs/CSR-寄存器表.md);配完写 CTRL 起跑、轮询 STATUS.done。
//       诊断值只用在不一致的打印里(矩阵乘的 Feature_Win = 每个输出通道组的 token 数)。
//   op 一个接一个跑(不复位),所以也走到了「F2W 接在 TRP 后面」这类换模式的情形。
//   搭法照 tb/tb_acc_csrdrop(CSR 走 AXI-Lite);配置是交付的 transformer 那一档:Tout = 16、DRAM 256 位。
//   跑法:formal/cosim/run_mvm.sh。运行参数 +ops=<文件>;+stall=<0..127> +seed=<n> 给 DRAM 的读写数据通道加随机停顿;
//   +wsl / +wsp / +rsl / +rsp 加周期性的长停顿;编译宏 LEAN_QRAM 把 DRAM 换成会排队的模型(lean_axi_qram.v);
//   编译宏 LEAN_MVM_MON 例化握手监视器 lean_mvm_monitor.v。
//=================================================================
module tb_mvm_lean;
`ifdef DRAM_DW
    localparam integer DMA_DW = `DRAM_DW;   // run_mvm.sh 传(默认 256 = 交付;DRAM_DW=512 看平台位宽本身)
`else
    localparam integer DMA_DW = 256;
`endif

    reg clk = 0, rst = 1;
    always #5 clk = ~clk;

    // ---- CSR AXI-Lite ----
    reg         csr_awvalid = 0; reg [31:0] csr_awaddr = 0;
    reg         csr_wvalid = 0;  reg [31:0] csr_wdata = 0; reg [3:0] csr_wstrb = 4'hF;
    reg         csr_bready = 1;
    reg         csr_arvalid = 0; reg [31:0] csr_araddr = 0;
    reg         csr_rready = 1;
    wire        csr_awready, csr_wready, csr_bvalid, csr_arready, csr_rvalid;
    wire [1:0]  csr_bresp, csr_rresp;
    wire [31:0] csr_rdata;

    // ---- DMA master <-> 行为级 DRAM ----
    wire [3:0]        dma_awid;  wire [31:0] dma_awaddr; wire [7:0] dma_awlen; wire [1:0] dma_awburst;
    wire              dma_awvalid, dma_awready;
    wire [DMA_DW-1:0] dma_wdata; wire [DMA_DW/8-1:0] dma_wstrb; wire dma_wlast, dma_wvalid, dma_wready;
    wire [3:0]        dma_bid;   wire [1:0] dma_bresp; wire dma_bvalid, dma_bready;
    wire [3:0]        dma_arid;  wire [31:0] dma_araddr; wire [7:0] dma_arlen; wire [1:0] dma_arburst;
    wire              dma_arvalid, dma_arready;
    wire [3:0]        dma_rid;   wire [DMA_DW-1:0] dma_rdata; wire [1:0] dma_rresp; wire dma_rlast, dma_rvalid;
    wire              dma_rready;

`ifdef ACC_WT_HP3
    // 第二个只读口(权重,multi-hp 研究)的线,接法见 dut 下面的 u_wt_shadow
    wire [3:0] dw_arid, dw_rid;  wire [31:0] dw_araddr;  wire [7:0] dw_arlen;  wire [1:0] dw_rresp;
    wire       dw_arvalid, dw_arready, dw_rvalid, dw_rready, dw_rlast;
    wire [DMA_DW-1:0] dw_rdata;
`endif
`ifdef ACC_GEMM_WT_RD512
    // 平台的 512 位读口(dmax_*;GEMM 宽装载)的线,接法见 dut 下面的 u_rd2p
    wire [3:0] dx_arid;  wire [31:0] dx_araddr;  wire [7:0] dx_arlen;  wire [1:0] dx_rresp;
    wire       dx_arvalid, dx_arready, dx_rvalid, dx_rready, dx_rlast;
    wire [511:0] dx_rdata;
`endif
    aivado_acc_flat #(.M_AXI_ID_WIDTH(4), .M_AXI_DATA_WIDTH(DMA_DW), .DMA_DW(DMA_DW)) dut (
        .clk_i(clk), .rst_i(rst),
        .csr_awvalid_i(csr_awvalid), .csr_awaddr_i(csr_awaddr),
        .csr_wvalid_i(csr_wvalid), .csr_wdata_i(csr_wdata), .csr_wstrb_i(csr_wstrb),
        .csr_bready_i(csr_bready),
        .csr_arvalid_i(csr_arvalid), .csr_araddr_i(csr_araddr), .csr_rready_i(csr_rready),
        .csr_awready_o(csr_awready), .csr_wready_o(csr_wready), .csr_bvalid_o(csr_bvalid),
        .csr_bresp_o(csr_bresp), .csr_arready_o(csr_arready), .csr_rvalid_o(csr_rvalid),
        .csr_rdata_o(csr_rdata), .csr_rresp_o(csr_rresp),
        .mem_awvalid_i(1'b0), .mem_awaddr_i(32'b0), .mem_wvalid_i(1'b0), .mem_wdata_i(32'b0),
        .mem_wstrb_i(4'b0), .mem_bready_i(1'b1), .mem_arvalid_i(1'b0), .mem_araddr_i(32'b0),
        .mem_rready_i(1'b1),
        .mem_awready_o(), .mem_wready_o(), .mem_bvalid_o(), .mem_bresp_o(),
        .mem_arready_o(), .mem_rvalid_o(), .mem_rdata_o(), .mem_rresp_o(),
        .dma_awid_o(dma_awid), .dma_awaddr_o(dma_awaddr), .dma_awlen_o(dma_awlen), .dma_awburst_o(dma_awburst),
        .dma_awvalid_o(dma_awvalid), .dma_awready_i(dma_awready),
        .dma_wdata_o(dma_wdata), .dma_wstrb_o(dma_wstrb), .dma_wlast_o(dma_wlast),
        .dma_wvalid_o(dma_wvalid), .dma_wready_i(dma_wready),
        .dma_bid_i(dma_bid), .dma_bresp_i(dma_bresp), .dma_bvalid_i(dma_bvalid), .dma_bready_o(dma_bready),
        .dma_arid_o(dma_arid), .dma_araddr_o(dma_araddr), .dma_arlen_o(dma_arlen), .dma_arburst_o(dma_arburst),
        .dma_arvalid_o(dma_arvalid), .dma_arready_i(dma_arready),
        .dma_rid_i(dma_rid), .dma_rdata_i(dma_rdata), .dma_rresp_i(dma_rresp), .dma_rlast_i(dma_rlast),
        .dma_rvalid_i(dma_rvalid), .dma_rready_o(dma_rready),
`ifdef ACC_WT_HP3
        .dmaw_arid_o(dw_arid), .dmaw_araddr_o(dw_araddr), .dmaw_arlen_o(dw_arlen), .dmaw_arvalid_o(dw_arvalid), .dmaw_arready_i(dw_arready),
        .dmaw_rdata_i(dw_rdata), .dmaw_rresp_i(dw_rresp), .dmaw_rvalid_i(dw_rvalid), .dmaw_rready_o(dw_rready),
`endif
`ifdef ACC_GEMM_WT_RD512
        .dmax_arid_o(dx_arid), .dmax_araddr_o(dx_araddr), .dmax_arlen_o(dx_arlen), .dmax_arvalid_o(dx_arvalid), .dmax_arready_i(dx_arready),
        .dmax_rdata_i(dx_rdata), .dmax_rresp_i(dx_rresp), .dmax_rlast_i(dx_rlast), .dmax_rvalid_i(dx_rvalid), .dmax_rready_o(dx_rready),
`endif
        .intr_o()
    );
`ifdef ACC_GEMM_WT_RD512
    // GEMM 宽装载:平台的 512 位读口照板上接 —— axi_rd_2path 把每个 512 位突发轮流交给两条 256 位读路(板上 HP2 / HP3),
    //   每条路接一个只读模型(从主内存 u_ram.mem 后门读,和主口看到同一份内存;读延迟 +rlat2,默认 32)。
    //   axi_rd_2path 要求首地址 64 字节对齐、不跨 4 KB:4 KB 由 matrix_mcif 的 u_w2_split 保证,64 字节由 gemm_ctrl_top 的 wt_rd2_ok 保证
    //   (不对齐的 op 不走这里),下面的 always 块再查一遍。
    wire [3:0] x0_rid, x1_rid;  wire [31:0] x0_araddr, x1_araddr;  wire [7:0] x0_arlen, x1_arlen;
    wire [1:0] x0_rresp, x1_rresp;  wire x0_arvalid, x1_arvalid, x0_arready, x1_arready, x0_rvalid, x1_rvalid, x0_rready, x1_rready, x0_rlast, x1_rlast;
    wire [255:0] x0_rdata, x1_rdata;
    axi_rd_2path u_rd2p (
        .clk_i(clk), .rst_i(rst),
        .s_arid_i(dx_arid), .s_araddr_i(dx_araddr), .s_arlen_i(dx_arlen), .s_arvalid_i(dx_arvalid), .s_arready_o(dx_arready),
        .s_rid_o(), .s_rdata_o(dx_rdata), .s_rresp_o(dx_rresp), .s_rlast_o(dx_rlast), .s_rvalid_o(dx_rvalid), .s_rready_i(dx_rready),
        .m0_araddr_o(x0_araddr), .m0_arlen_o(x0_arlen), .m0_arvalid_o(x0_arvalid), .m0_arready_i(x0_arready),
        .m0_rdata_i(x0_rdata), .m0_rresp_i(x0_rresp), .m0_rvalid_i(x0_rvalid), .m0_rready_o(x0_rready),
        .m1_araddr_o(x1_araddr), .m1_arlen_o(x1_arlen), .m1_arvalid_o(x1_arvalid), .m1_arready_i(x1_arready),
        .m1_rdata_i(x1_rdata), .m1_rresp_i(x1_rresp), .m1_rvalid_i(x1_rvalid), .m1_rready_o(x1_rready)
    );
    lean_axi_rd_shadow #(.DATA_WIDTH(256), .MEM_BASE(32'h80000000)) u_x0_shadow (
        .clk(clk), .rst(rst),
        .arid_i(4'd0), .araddr_i(x0_araddr), .arlen_i(x0_arlen), .arvalid_i(x0_arvalid), .arready_o(x0_arready),
        .rid_o(x0_rid), .rdata_o(x0_rdata), .rresp_o(x0_rresp), .rlast_o(x0_rlast), .rvalid_o(x0_rvalid), .rready_i(x0_rready)
    );
    lean_axi_rd_shadow #(.DATA_WIDTH(256), .MEM_BASE(32'h80000000)) u_x1_shadow (
        .clk(clk), .rst(rst),
        .arid_i(4'd0), .araddr_i(x1_araddr), .arlen_i(x1_arlen), .arvalid_i(x1_arvalid), .arready_o(x1_arready),
        .rid_o(x1_rid), .rdata_o(x1_rdata), .rresp_o(x1_rresp), .rlast_o(x1_rlast), .rvalid_o(x1_rvalid), .rready_i(x1_rready)
    );
    integer dx_bad = 0, dx_bursts = 0;
    always @(posedge clk) if (!rst && dx_arvalid && dx_arready) begin
        dx_bursts = dx_bursts + 1;
        if (dx_araddr[5:0] != 6'd0 || ((dx_araddr & 32'hfff) + ((dx_arlen + 1) << 6)) > 32'h1000) begin
            dx_bad = dx_bad + 1;
            if (dx_bad <= 4) $display("LEAN-AXI rd512: bad burst addr=%h len=%0d (要 64 字节对齐、不跨 4 KB)", dx_araddr, dx_arlen);
        end
    end
    final $display("LEAN-AXI rd512: %0d bursts on the 512-bit read port, %0d break 64 B alignment / 4 KB: %0s", dx_bursts, dx_bad, dx_bad == 0 ? "PASS" : "FAIL");
`endif
`ifdef ACC_WT_HP3
    // multi-hp 研究:矩阵组的权重读走第二个只读口(板上是 HP3)。这里接一个只读模型,数据从主内存 u_ram.mem 后门读,
    //   所以和主口看到同一份内存;读延迟 +rlat2(默认 32)。板上那条路的 4 KB 拆分器不在台里(这个模型不在乎跨页)。
    lean_axi_rd_shadow #(.DATA_WIDTH(DMA_DW), .MEM_BASE(32'h80000000)) u_wt_shadow (
        .clk(clk), .rst(rst),
        .arid_i(dw_arid), .araddr_i(dw_araddr), .arlen_i(dw_arlen), .arvalid_i(dw_arvalid), .arready_o(dw_arready),
        .rid_o(dw_rid), .rdata_o(dw_rdata), .rresp_o(dw_rresp), .rlast_o(dw_rlast), .rvalid_o(dw_rvalid), .rready_i(dw_rready)
    );
`endif

    // ---- DRAM 一侧的总线(mem_*)。不夹东西时与加速器的 dma_* 直连;随机停顿加在 DRAM 这一头 ----
    wire [3:0]        mem_awid, mem_arid, mem_bid, mem_rid;  wire [31:0] mem_awaddr, mem_araddr;  wire [7:0] mem_awlen, mem_arlen;
    wire [1:0]        mem_awburst, mem_arburst, mem_bresp, mem_rresp;
    wire              mem_awvalid, mem_awready, mem_wvalid, mem_wready, mem_wlast, mem_bvalid, mem_bready;
    wire              mem_arvalid, mem_arready, mem_rvalid, mem_rready, mem_rlast;
    wire [DMA_DW-1:0] mem_wdata, mem_rdata;  wire [DMA_DW/8-1:0] mem_wstrb;
    wire              mem_wready_g = mem_wready & ~stall_w;      // 停顿时两头的 valid / ready 一起压住
    wire              mem_rvalid_g = mem_rvalid & ~stall_r;

`ifdef LEAN_SOC_FABRIC
    // 编译宏 LEAN_SOC_FABRIC:夹上 SoC 里加速器出口到 DRAM 之间的两个模块,接法照 src/soc/biriscv_soc.v ——
    //   读口先过 4 KB 边界拆分器 axi_rd_4kb_split(u_acc_rd_split),再和「CPU 一侧」在宽位仲裁器 axi_arb_wide(u_dram_arb)合流;写口直接进仲裁器。
    //   CPU 一侧由 lean_cpu_traffic.v 扮演(+cpu=<0..127>,默认不发)。两个模块的档位由编译宏选:
    //   SPLIT_MULTI_OUTSTANDING / ARB_MULTI_OUTSTANDING(交付的 LLM bit 都带;CNN 的 bit 都不带)。
    wire [3:0]        acw_arid, acw_rid;  wire [31:0] acw_araddr;  wire [7:0] acw_arlen;  wire [1:0] acw_arburst, acw_rresp;
    wire              acw_arvalid, acw_arready, acw_rvalid, acw_rready, acw_rlast;
    wire [DMA_DW-1:0] acw_rdata;
    axi_rd_4kb_split #(.DW(DMA_DW), .IDW(4)) u_acc_rd_split (
        .clk_i(clk), .rst_i(rst),
        .s_arid_i(dma_arid), .s_araddr_i(dma_araddr), .s_arlen_i(dma_arlen), .s_arburst_i(dma_arburst), .s_arvalid_i(dma_arvalid), .s_arready_o(dma_arready),
        .s_rid_o(dma_rid), .s_rdata_o(dma_rdata), .s_rresp_o(dma_rresp), .s_rlast_o(dma_rlast), .s_rvalid_o(dma_rvalid), .s_rready_i(dma_rready),
        .m_arid_o(acw_arid), .m_araddr_o(acw_araddr), .m_arlen_o(acw_arlen), .m_arburst_o(acw_arburst), .m_arvalid_o(acw_arvalid), .m_arready_i(acw_arready),
        .m_rid_i(acw_rid), .m_rdata_i(acw_rdata), .m_rresp_i(acw_rresp), .m_rlast_i(acw_rlast), .m_rvalid_i(acw_rvalid), .m_rready_o(acw_rready)
    );
    wire              cpu_awvalid, cpu_awready, cpu_wvalid, cpu_wready, cpu_wlast, cpu_bvalid, cpu_bready, cpu_arvalid, cpu_arready, cpu_rvalid, cpu_rready, cpu_rlast;
    wire [31:0]       cpu_awaddr, cpu_araddr;  wire [3:0] cpu_awid, cpu_arid;  wire [7:0] cpu_awlen, cpu_arlen;
    wire [DMA_DW-1:0] cpu_wdata, cpu_rdata;
    lean_cpu_traffic #(.DW(DMA_DW)) u_cpu (
        .clk(clk), .rst_n(~rst),
        .awvalid(cpu_awvalid), .awaddr(cpu_awaddr), .awid(cpu_awid), .awlen(cpu_awlen), .awready(cpu_awready),
        .wvalid(cpu_wvalid), .wdata(cpu_wdata), .wlast(cpu_wlast), .wready(cpu_wready), .bvalid(cpu_bvalid), .bready(cpu_bready),
        .arvalid(cpu_arvalid), .araddr(cpu_araddr), .arid(cpu_arid), .arlen(cpu_arlen), .arready(cpu_arready),
        .rvalid(cpu_rvalid), .rdata(cpu_rdata), .rlast(cpu_rlast), .rready(cpu_rready)
    );
    axi_arb_wide #(.ID_WIDTH(4), .DATA_WIDTH(DMA_DW)) u_dram_arb (
        .clk_i(clk), .rst_i(rst),
        .in0_awvalid_i(cpu_awvalid), .in0_awaddr_i(cpu_awaddr), .in0_awid_i(cpu_awid), .in0_awlen_i(cpu_awlen), .in0_awburst_i(2'b01), .in0_awready_o(cpu_awready),
        .in0_wvalid_i(cpu_wvalid), .in0_wdata_i(cpu_wdata), .in0_wstrb_i({(DMA_DW/8){1'b1}}), .in0_wlast_i(cpu_wlast), .in0_wready_o(cpu_wready),
        .in0_bvalid_o(cpu_bvalid), .in0_bresp_o(), .in0_bid_o(), .in0_bready_i(cpu_bready),
        .in0_arvalid_i(cpu_arvalid), .in0_araddr_i(cpu_araddr), .in0_arid_i(cpu_arid), .in0_arlen_i(cpu_arlen), .in0_arburst_i(2'b01), .in0_arready_o(cpu_arready),
        .in0_rvalid_o(cpu_rvalid), .in0_rdata_o(cpu_rdata), .in0_rresp_o(), .in0_rid_o(), .in0_rlast_o(cpu_rlast), .in0_rready_i(cpu_rready),
        .in1_awvalid_i(dma_awvalid), .in1_awaddr_i(dma_awaddr), .in1_awid_i(dma_awid), .in1_awlen_i(dma_awlen), .in1_awburst_i(dma_awburst), .in1_awready_o(dma_awready),
        .in1_wvalid_i(dma_wvalid), .in1_wdata_i(dma_wdata), .in1_wstrb_i(dma_wstrb), .in1_wlast_i(dma_wlast), .in1_wready_o(dma_wready),
        .in1_bvalid_o(dma_bvalid), .in1_bresp_o(dma_bresp), .in1_bid_o(dma_bid), .in1_bready_i(dma_bready),
        .in1_arvalid_i(acw_arvalid), .in1_araddr_i(acw_araddr), .in1_arid_i(acw_arid), .in1_arlen_i(acw_arlen), .in1_arburst_i(acw_arburst), .in1_arready_o(acw_arready),
        .in1_rvalid_o(acw_rvalid), .in1_rdata_o(acw_rdata), .in1_rresp_o(acw_rresp), .in1_rid_o(acw_rid), .in1_rlast_o(acw_rlast), .in1_rready_i(acw_rready),
        .out_awvalid_o(mem_awvalid), .out_awaddr_o(mem_awaddr), .out_awid_o(mem_awid), .out_awlen_o(mem_awlen), .out_awburst_o(mem_awburst), .out_awready_i(mem_awready),
        .out_wvalid_o(mem_wvalid), .out_wdata_o(mem_wdata), .out_wstrb_o(mem_wstrb), .out_wlast_o(mem_wlast), .out_wready_i(mem_wready_g),
        .out_bvalid_i(mem_bvalid), .out_bresp_i(mem_bresp), .out_bid_i(mem_bid), .out_bready_o(mem_bready),
        .out_arvalid_o(mem_arvalid), .out_araddr_o(mem_araddr), .out_arid_o(mem_arid), .out_arlen_o(mem_arlen), .out_arburst_o(mem_arburst), .out_arready_i(mem_arready),
        .out_rvalid_i(mem_rvalid_g), .out_rdata_i(mem_rdata), .out_rresp_i(mem_rresp), .out_rid_i(mem_rid), .out_rlast_i(mem_rlast), .out_rready_o(mem_rready)
    );
    // 拆分器的监视器:上游每收下一笔读(地址、拍数),下游发出去的各块应当正好是 formal/AivadoFormal/Split4k.lean 的 spSplit ——
    //   每块的起始地址 = 上一块的末尾,拍数 = min(剩下的拍数, 到 4 KB 页边界的拍数)(spChunk);剩下的拍数到 0 之前不该收下一笔。
    reg [31:0] sp_addr = 0;      // 无符号:地址在 0x8000_0000 以上,放进 integer 会变成负数,取余就错了(这个监视器的第一版就错在这里)
    integer sp_left = 0, sp_exp = 0, n_sp_up = 0, n_sp_chunk = 0, n_sp_bad = 0, n_sp_early = 0, sp_maxchunks = 0, sp_chunks = 0;
    always @(posedge clk) if (!rst) begin
        if (dma_arvalid && dma_arready) begin
            if (sp_left != 0) n_sp_early = n_sp_early + 1;
            n_sp_up = n_sp_up + 1; sp_addr = dma_araddr; sp_left = dma_arlen + 1; sp_chunks = 0;
        end
        if (acw_arvalid && acw_arready) begin
            n_sp_chunk = n_sp_chunk + 1; sp_chunks = sp_chunks + 1;
            if (sp_chunks > sp_maxchunks) sp_maxchunks = sp_chunks;
            sp_exp = (4096 - {20'd0, sp_addr[11:0]}) / (DMA_DW / 8);
            if (sp_left < sp_exp) sp_exp = sp_left;
            if (acw_araddr !== sp_addr[31:0] || (acw_arlen + 1) != sp_exp || sp_left == 0) n_sp_bad = n_sp_bad + 1;
            sp_addr = sp_addr + sp_exp * (DMA_DW / 8); sp_left = sp_left - sp_exp;
        end
    end
    final $display("LEAN-MON split: upstream reads=%0d chunks sent=%0d (most chunks for one read: %0d) | chunk != spChunk: %0d | next read accepted before the previous one was fully sent: %0d | left over at end: %0d%0s",
                   n_sp_up, n_sp_chunk, sp_maxchunks, n_sp_bad, n_sp_early, sp_left, (n_sp_bad == 0 && n_sp_early == 0 && sp_left == 0) ? "  -> PASS" : "  -> FAIL");

    // 加速器出口再放一份协议检查(DRAM 那一头的在 DRAM 模型里),看拆分器前后各是什么样
    lean_axi_check #(.BB(DMA_DW/8), .DW(DMA_DW), .NAME("acc")) u_chk_acc (
        .clk(clk), .rst_n(~rst),
        .arvalid(dma_arvalid), .arready(dma_arready), .araddr(dma_araddr), .arlen(dma_arlen), .rvalid(dma_rvalid), .rready(dma_rready), .rlast(dma_rlast),
        .awvalid(dma_awvalid), .awready(dma_awready), .awaddr(dma_awaddr), .awlen(dma_awlen),
        .wvalid(dma_wvalid), .wready(dma_wready), .wlast(dma_wlast), .wdata(dma_wdata), .bvalid(dma_bvalid), .bready(dma_bready));
`else
    assign mem_awid = dma_awid; assign mem_awaddr = dma_awaddr; assign mem_awlen = dma_awlen; assign mem_awburst = dma_awburst;
    assign mem_awvalid = dma_awvalid; assign dma_awready = mem_awready;
    assign mem_wdata = dma_wdata; assign mem_wstrb = dma_wstrb; assign mem_wlast = dma_wlast; assign mem_wvalid = dma_wvalid; assign dma_wready = mem_wready_g;
    assign dma_bid = mem_bid; assign dma_bresp = mem_bresp; assign dma_bvalid = mem_bvalid; assign mem_bready = dma_bready;
    assign mem_arid = dma_arid; assign mem_araddr = dma_araddr; assign mem_arlen = dma_arlen; assign mem_arburst = dma_arburst;
    assign mem_arvalid = dma_arvalid; assign dma_arready = mem_arready;
    assign dma_rid = mem_rid; assign dma_rdata = mem_rdata; assign dma_rresp = mem_rresp; assign dma_rlast = mem_rlast; assign dma_rvalid = mem_rvalid_g; assign mem_rready = dma_rready;
`endif

    // 编译宏 LEAN_QRAM:DRAM 换成会排队的模型 lean_axi_qram.v(AR / AW 可以排队,读 burst 可以一拍不空地接上:+rgap / +rlat / +wlat)。
    //   端口、存储的排法和实例名都与 axi4_ram_wide 相同,下面的后门读写不用改。
`ifdef LEAN_QRAM
    lean_axi_qram #(.DATA_WIDTH(DMA_DW), .MEM_BASE(32'h80000000), .MEM_SIZE(32'h04800000)) u_ram (
`else
    axi4_ram_wide #(.DATA_WIDTH(DMA_DW), .MEM_BASE(32'h80000000), .MEM_SIZE(32'h04800000)) u_ram (
`endif
        .clk_i(clk), .rst_i(rst),
        .awvalid_i(mem_awvalid), .awaddr_i(mem_awaddr), .awid_i(mem_awid), .awlen_i(mem_awlen), .awburst_i(mem_awburst),
        .wvalid_i(mem_wvalid & ~stall_w), .wdata_i(mem_wdata), .wstrb_i(mem_wstrb), .wlast_i(mem_wlast), .bready_i(mem_bready),
        .arvalid_i(mem_arvalid), .araddr_i(mem_araddr), .arid_i(mem_arid), .arlen_i(mem_arlen), .arburst_i(mem_arburst),
        .rready_i(mem_rready & ~stall_r),
        .awready_o(mem_awready), .wready_o(mem_wready), .bvalid_o(mem_bvalid), .bresp_o(mem_bresp), .bid_o(mem_bid),
        .arready_o(mem_arready), .rvalid_o(mem_rvalid), .rdata_o(mem_rdata), .rresp_o(mem_rresp), .rid_o(mem_rid),
        .rlast_o(mem_rlast)
    );

    // ---- 2026-12-04(multi-hp 分支):读通路吞吐探针。加速器 DMA 口上数读数据拍、读突发、在途读突发数 ----
    integer thr_cyc = 0, thr_rbeats = 0, thr_rar = 0, thr_inf = 0, thr_maxinf = 0, thr_c0 = 0, thr_r0 = 0, thr_a0 = 0;
    integer thr_xbeats = 0, thr_x0 = 0;   // 平台 512 位读口(dmax_*,GEMM 宽装载)的读数据拍,一拍 64 字节
    always @(posedge clk) begin
        thr_cyc <= thr_cyc + 1;
`ifdef ACC_WT_HP3
        // 两个读口的读数据拍都算(每拍最多 2 拍:主口 + 权重口)
        thr_rbeats <= thr_rbeats + ((dma_rvalid && dma_rready) ? 1 : 0) + ((dw_rvalid && dw_rready) ? 1 : 0);
`else
        if (dma_rvalid && dma_rready) thr_rbeats <= thr_rbeats + 1;
`endif
`ifdef ACC_GEMM_WT_RD512
        if (dx_rvalid && dx_rready) thr_xbeats <= thr_xbeats + 1;
`endif
        if (dma_arvalid && dma_arready) thr_rar <= thr_rar + 1;
        thr_inf <= thr_inf + ((dma_arvalid && dma_arready) ? 1 : 0) - ((dma_rvalid && dma_rready && dma_rlast) ? 1 : 0);
        if (thr_inf > thr_maxinf) thr_maxinf <= thr_inf;
    end

    // ---- 可选的随机停顿:DRAM 的读数据(R)和写数据(W)两个通道各自随机停几拍 ----
    //   +stall=<0..127>:每拍停顿的概率 = stall/128(默认 0,直连);+seed=<n> 换随机序列。
    //   停顿时两头的 valid / ready 一起压住,所以一拍数据不丢不重。
    //   +wsl=<len> +wsp=<period>:写数据通道每 period 拍里连着停 len 拍;+rsl / +rsp:读数据通道同样(默认都不停)。
    reg        stall_r = 0, stall_w = 0;
    integer    stall_lvl, stall_seed, wsl, wsp, rsl, rsp, stall_cyc = 0;
    reg [31:0] lfsr;
    initial begin
        if (!$value$plusargs("stall=%d", stall_lvl)) stall_lvl = 0;
        if (!$value$plusargs("seed=%d", stall_seed)) stall_seed = 1;
        if (!$value$plusargs("wsl=%d", wsl)) wsl = 0;
        if (!$value$plusargs("wsp=%d", wsp)) wsp = 0;
        if (!$value$plusargs("rsl=%d", rsl)) rsl = 0;
        if (!$value$plusargs("rsp=%d", rsp)) rsp = 0;
        lfsr = 32'h1234_5678 ^ (stall_seed * 32'h9E37_79B9);
        if (lfsr == 0) lfsr = 32'h1;
    end
    always @(negedge clk) begin
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        stall_cyc = stall_cyc + 1;
        stall_r = (lfsr[6:0]  < stall_lvl[6:0]) || (rsp > 0 && (stall_cyc % rsp) < rsl);
        stall_w = (lfsr[13:7] < stall_lvl[6:0]) || (wsp > 0 && (stall_cyc % wsp) < wsl);
    end

    // +axitrace=<文件>(B5c 加):加速器 DMA 口每一次握手按周期写一行(AR / R / AW / W / B,带周期号、地址、拍数、数据),
    //   重构前后各跑一遍、逐字节比文件,就是「对 DRAM 的行为逐拍相同」。只记握手,不记 valid 先于 ready 的那几拍。
    integer axitrace_fd = 0, axitrace_cyc = 0;
    reg [1023:0] axitrace_name;
    initial if ($value$plusargs("axitrace=%s", axitrace_name)) axitrace_fd = $fopen(axitrace_name, "w");
    always @(posedge clk) if (axitrace_fd != 0) begin
        axitrace_cyc <= axitrace_cyc + 1;
        if (dma_arvalid && dma_arready) $fwrite(axitrace_fd, "%0d AR %h %0d\n", axitrace_cyc, dma_araddr, dma_arlen);
        if (dma_rvalid  && dma_rready)  $fwrite(axitrace_fd, "%0d R %0d %h\n",  axitrace_cyc, dma_rlast, dma_rdata);
        if (dma_awvalid && dma_awready) $fwrite(axitrace_fd, "%0d AW %h %0d\n", axitrace_cyc, dma_awaddr, dma_awlen);
        if (dma_wvalid  && dma_wready)  $fwrite(axitrace_fd, "%0d W %0d %h %h\n", axitrace_cyc, dma_wlast, dma_wstrb, dma_wdata);
        if (dma_bvalid  && dma_bready)  $fwrite(axitrace_fd, "%0d B\n", axitrace_cyc);
    end

    // +showaw=1:每条写命令(AW 握手)打一行地址和拍数,查「写回发了几拍」用
    integer showaw;
    initial if (!$value$plusargs("showaw=%d", showaw)) showaw = 0;
    always @(posedge clk) if (showaw != 0 && dma_awvalid && dma_awready)
        $display("lean_mvm AW: addr=%h beats=%0d", dma_awaddr, dma_awlen + 1);

    // 写到「期望输出区」之外的写命令:主流程在每次 op 之前把 [wlo, whi) 设成这次 op 期望输出所在的那些拍(字节地址),
    //   加速器发的每一笔 AW 都应当落在里面。只比期望地址上的数看不出「多写了一段」(反向对照 HN6:多算一个 head,数值全对)。
    //   +guard=1 时算作不通过;不给时只在有的时候打印(同一个台也跑 Softmax / LayerNorm / Filter 等,那几种 op 的期望值不一定盖满它写的拍)。
    reg [31:0] wlo = 32'h0, whi = 32'hffffffff;
    integer stray = 0, guard = 0;
    initial if (!$value$plusargs("guard=%d", guard)) guard = 0;
    always @(posedge clk) if (!rst && dma_awvalid && dma_awready &&
                              (dma_awaddr < wlo || dma_awaddr + ({24'd0, dma_awlen} + 32'd1) * (DMA_DW / 8) > whi)) begin
        stray <= stray + 1;
        if (stray < 3) $display("lean_mvm STRAY WRITE: addr=%h beats=%0d, outside [%h, %h)", dma_awaddr, dma_awlen + 1, wlo, whi);
    end

`ifdef LEAN_MVM_MON
    lean_mvm_monitor u_mon (.clk(clk), .rst_n(~rst));
    lean_softmax_monitor u_smon (.clk(clk), .rst_n(~rst));
    lean_ln_monitor u_lmon (.clk(clk), .rst_n(~rst));
    lean_filter_monitor u_fmon (.clk(clk), .rst_n(~rst));
    lean_elem_monitor u_emon (.clk(clk), .rst_n(~rst));
    lean_chpool_monitor u_cmon (.clk(clk), .rst_n(~rst));
`endif

    // ---- CSR:地址 = 窗口 << 18 | 窗口内字节偏移(每个 op 自己带窗口号)----
    localparam [31:0] CSR_CTRL = 32'h00, CSR_STATUS = 32'h04;
    function [31:0] csr_addr; input integer win; input [31:0] off; begin csr_addr = (win << 18) | off; end endfunction

    // CSR 的驱动和采样都放在时钟的下降沿,不和被测设计在上升沿上抢先后。
    //   从机(common_csr_csb_lite)的 AWREADY / WREADY 是组合的:空闲那一拍看到 valid 就为 1,上升沿收下之后马上变 0。
    //   不能在上升沿上驱动、同一个沿上看 ready(tb/tb_acc_csrdrop 的写法):Verilator 下测试台和设计谁先求值不确定,
    //   起跑的那次写会被收两遍、op 被启动两次(相隔 3 拍),第二次启动打在已经开始收权重之后,结果全错。
    task csr_wr; input [31:0] addr; input [31:0] data; begin
        @(negedge clk);
        csr_awaddr = addr; csr_wdata = data; csr_awvalid = 1; csr_wvalid = 1;
        #1;
        while (!(csr_awready && csr_wready)) begin @(negedge clk); #1; end
        @(negedge clk);                       // 中间那个上升沿完成握手
        csr_awvalid = 0; csr_wvalid = 0;
        while (!csr_bvalid) @(negedge clk);
        @(negedge clk);
    end endtask

    task csr_rd; input [31:0] addr; output [31:0] data; begin
        @(negedge clk);
        csr_araddr = addr; csr_arvalid = 1;
        #1;
        while (!csr_arready) begin @(negedge clk); #1; end
        @(negedge clk);
        csr_arvalid = 0;
        while (!csr_rvalid) @(negedge clk);
        data = csr_rdata;
        @(negedge clk);
    end endtask

    // ---- 主流程 ----
    localparam integer MAXEXP = 262144;
    reg [31:0] exp_idx [0:MAXEXP-1];
    reg [15:0] exp_val [0:MAXEXP-1];
    integer    win, diag, nw;      // 这个 op 的窗口号、诊断值、要写的寄存器个数
    reg [31:0] woff [0:63];        // 要写的寄存器:窗口内偏移
    reg [31:0] wval [0:63];        //               值
    reg [31:0] ctrl;               // CTRL 起跑字(start | 子功能 << 4)
    integer inplace;             // +inplace=1:不预先把期望输出所在的地方清掉(DeiT 固件的硬件 GELU 是原地运算,输出 = 输入的地址)
    integer cfgoff;              // +cfgerr=<偏移>:op 之后读本窗口这个偏移的配置错误寄存器(卷积是 0x24 = 36);默认 0 = 不读
    integer expect_berr, nberr;  // +expect_berr=1:DRAM 模型注入了一次响应出错(+rerr_beat / +berr_resp),必须恰好一个 op 的 STATUS.berr 为 1;缺省 0:不许有任何 op 报 berr
    integer refuse;              // +refuse=1:每个 op 都应该被起跑检查拒绝(STATUS 置 err、不 busy),期望输出所在的地方一个字都不许被写
                                 //           (集合 42 = Weight_Head 写成 0;gemm_csr 拦下,不拦的话 op 一直往后写)
    integer refuse_mask;         // +refuse_mask=<十六进制>:只有这些 op(第 k 位 = op k)应当被拒绝,其余照常对输出(浮点卷积集合 11:op 1 的 Kx = 0)
    integer nref, nexpref, refk;
    integer amxoff;              // +amxoff=<偏移>:+amx 时读本窗口这个偏移的 argmax 状态(softmax 是 0x14 = 20,默认)
    reg [8*600-1:0] opsfile;
    reg [8*16-1:0]  label;       // 判据行里的名字:+name=<名字>,默认 mvm(同一个台也用来跑 Softmax 的 op)
    integer fd, r, nops, k, i, n, mode, polls, done, bad, total, totbad, hung, gap, zeros, maxpolls, maxshow, stray0, totstray;
    reg [31:0] ilo, ihi;
    reg [8*600-1:0] amxfile;      // +amx=<文件>:每次 op 一行,op 结束后 softmax 的 ARGMAX 状态寄存器该读到的字(argmax 旁路;formal/README.md §4 第三十一轮)
    integer fda, amxbad, amxn;
    reg [31:0] amxexp;
    reg [31:0] w, idx, rb;
    reg [15:0] got;

    initial begin
        if (!$value$plusargs("ops=%s", opsfile)) begin $display("usage: +ops=<mvm_ops.txt>"); $finish; end
        fd = $fopen(opsfile, "r");
        if (fd == 0) begin $display("cannot open %0s", opsfile); $finish; end
        if (!$value$plusargs("name=%s", label)) label = "mvm";
        if (!$value$plusargs("gap=%d", gap)) gap = 20;   // done 之后隔多少拍再开始配下一个 op
        if (!$value$plusargs("maxpolls=%d", maxpolls)) maxpolls = 200000;
        if (!$value$plusargs("maxshow=%d", maxshow)) maxshow = 6;       // 每个 op 最多打印几条不一致
        if (!$value$plusargs("cfgerr=%d", cfgoff)) cfgoff = 0;
        if (!$value$plusargs("amxoff=%d", amxoff)) amxoff = 20;
        if (!$value$plusargs("inplace=%d", inplace)) inplace = 0;
        if (!$value$plusargs("refuse=%d", refuse)) refuse = 0;
        if (!$value$plusargs("refuse_mask=%h", refuse_mask)) refuse_mask = 0;
        nexpref = 0;
        if (!$value$plusargs("expect_berr=%d", expect_berr)) expect_berr = 0;
        nberr = 0;
        nref = 0;
        repeat (20) @(posedge clk); rst = 0; repeat (10) @(posedge clk);
        total = 0; totbad = 0; hung = 0; totstray = 0; amxbad = 0; amxn = 0;
        fda = 0;
        if ($value$plusargs("amx=%s", amxfile)) begin fda = $fopen(amxfile, "r"); if (fda == 0) begin $display("cannot open %0s", amxfile); $finish; end end
        r = $fscanf(fd, "%h", nops);
        for (k = 0; k < nops; k = k + 1) begin
            r = $fscanf(fd, "%h", mode); r = $fscanf(fd, "%h", win); r = $fscanf(fd, "%h", diag); r = $fscanf(fd, "%h", nw);
            refk = (refuse != 0) || (k < 32 && refuse_mask[k] == 1'b1);   // 这个 op 应当被拒绝
            if (refk) nexpref = nexpref + 1;
            if (nw > 64) begin $display("too many register writes in op %0d", k); $finish; end
            for (i = 0; i < nw; i = i + 1) begin r = $fscanf(fd, "%h", w); woff[i] = w; r = $fscanf(fd, "%h", w); wval[i] = w; end
            r = $fscanf(fd, "%h", ctrl);
            // 写 DRAM(背门)
            r = $fscanf(fd, "%h", n);
            for (i = 0; i < n; i = i + 1) begin
                r = $fscanf(fd, "%h", idx); r = $fscanf(fd, "%h", w);
                u_ram.mem[idx >> 1][(idx & 1) * 16 +: 16] = w[15:0];
            end
            // 期望输出;先把输出区清成一个不会碰巧相等的值
            r = $fscanf(fd, "%h", n);
            if (n > MAXEXP) begin $display("too many expected values"); $finish; end
            ilo = 32'hffffffff; ihi = 32'h0;
            for (i = 0; i < n; i = i + 1) begin
                r = $fscanf(fd, "%h", idx); r = $fscanf(fd, "%h", w);
                exp_idx[i] = idx; exp_val[i] = w[15:0];
                if (inplace == 0) u_ram.mem[idx >> 1][(idx & 1) * 16 +: 16] = 16'hdead;   // +inplace=1:输出就写在输入上(固件的原地运算),不能预先清
                if (idx < ilo) ilo = idx;
                if (idx > ihi) ihi = idx;
            end
            // 期望输出所在的拍(一拍 DMA_DW / 8 字节;idx 是 16 位字的序号,DRAM 从 0x80000000 起)
            wlo = 32'h80000000 + ((ilo * 2) / (DMA_DW / 8)) * (DMA_DW / 8);
            whi = 32'h80000000 + ((ihi * 2) / (DMA_DW / 8) + 1) * (DMA_DW / 8);
            stray0 = stray;
            // 配寄存器、写 CTRL 起跑、等 STATUS.done(起跑检查不过时只置 err、busy = 0,不会有 done:当场算超时)
            for (i = 0; i < nw; i = i + 1) csr_wr(csr_addr(win, woff[i]), wval[i]);
            thr_c0 = thr_cyc; thr_r0 = thr_rbeats; thr_a0 = thr_rar; thr_x0 = thr_xbeats;
            csr_wr(csr_addr(win, CSR_CTRL), ctrl);
            polls = 0; done = 0; rb = 0;
            while (!done && polls < maxpolls && !(rb[1] && !rb[2])) begin csr_rd(csr_addr(win, CSR_STATUS), rb); done = rb[0]; polls = polls + 1; end
            // 读通路吞吐探针(multi-hp):这次 op 从起跑到 done 的拍数、读数据拍数、读突发数
            $display("LEAN-THR op %0d: cycles %0d  read_beats %0d  read_bursts %0d  beats_per_cycle %0d.%03d  max_inflight %0d",
                     k, thr_cyc - thr_c0, thr_rbeats - thr_r0, thr_rar - thr_a0,
                     ((thr_rbeats - thr_r0) * 1000 / (thr_cyc - thr_c0 + 1)) / 1000, ((thr_rbeats - thr_r0) * 1000 / (thr_cyc - thr_c0 + 1)) % 1000, thr_maxinf);
            // 收到的读数据字节 / 拍(所有读口合计;主口一拍 DMA_DW / 8 字节,平台 512 位读口一拍 64 字节)
            $display("LEAN-THR op %0d: bytes_per_cycle %0d.%02d  wide_beats %0d",
                     k, (((thr_rbeats - thr_r0) * (DMA_DW / 8) + (thr_xbeats - thr_x0) * 64) * 100 / (thr_cyc - thr_c0 + 1)) / 100,
                     (((thr_rbeats - thr_r0) * (DMA_DW / 8) + (thr_xbeats - thr_x0) * 64) * 100 / (thr_cyc - thr_c0 + 1)) % 100, thr_xbeats - thr_x0);
            if (refk) begin
                // 拒绝模式:被拒绝才算对;done 了反而不对(起跑检查没拦住)
                if (!done && rb[1] && !rb[2]) begin nref = nref + 1; $display("lean_mvm: op %0d (mode %0d): REFUSED as expected (STATUS=%h)", k, mode, rb); end
                else begin hung = hung + 1; $display("lean_mvm: op %0d (mode %0d): NOT refused (STATUS=%h, done=%0d)", k, mode, rb, done); end
            end else if (!done) begin
                hung = hung + 1;
                if (rb[1] && !rb[2]) $display("lean_mvm: op %0d (mode %0d): REFUSED (STATUS=%h: err, not busy)", k, mode, rb);
                else                 $display("lean_mvm: op %0d (mode %0d): TIMEOUT waiting for done", k, mode);
            end
            // +cfgerr=<偏移>:每个 op 之后读一次算子的配置错误寄存器(卷积是 0x24),不为 0 就打一行
            if (cfgoff != 0) begin
                csr_rd(csr_addr(win, cfgoff), rb);
                if (rb != 0) $display("lean_mvm: op %0d cfg_err=%02x", k, rb[7:0]);
            end
            repeat (20) @(posedge clk);
            csr_rd(csr_addr(win, CSR_STATUS), rb);   // done 之后再读一次 STATUS:写响应可能晚几拍才回来
            if (rb[3]) begin nberr = nberr + 1; $display("lean_mvm: op %0d STATUS.berr = 1 (STATUS=%h)", k, rb); end
            bad = 0; zeros = 0;
            for (i = 0; i < n; i = i + 1) begin
                got = u_ram.mem[exp_idx[i] >> 1][(exp_idx[i] & 1) * 16 +: 16];
                if (refk ? (got !== 16'hdead) : (got !== exp_val[i])) begin   // 拒绝模式:应该原封不动(预先填的 dead)
                    bad = bad + 1;
                    if (got[14:0] == 15'd0) zeros = zeros + 1;
                    if (bad <= maxshow)
                        $display("MVM MISMATCH op %0d item %0d (group %0d token %0d ch %0d): rtl=%04h lean=%04h",
                                 k, i, (diag != 0) ? i / (16 * diag) : 0, (diag != 0) ? (i / 16) % diag : i / 16, i % 16, got, exp_val[i]);
                end
            end
            $display("lean_mvm: op %0d (mode %0d, window %0d, ctrl %h, diag %0d): %0d outputs, %0d mismatches (%0d of them read back as zero), %0d polls",
                     k, mode, win, ctrl, diag, n, bad, zeros, polls);
            total = total + n; totbad = totbad + bad;
            if (fda != 0) begin
                r = $fscanf(fda, "%h", amxexp);
                csr_rd(csr_addr(win, amxoff), rb);
                amxn = amxn + 1;
                if (rb !== amxexp) begin
                    amxbad = amxbad + 1;
                    if (amxbad <= maxshow) $display("AMX MISMATCH op %0d: ARGMAX rtl=%08h lean=%08h", k, rb, amxexp);
                end
            end
            if (stray != stray0) $display("lean_mvm: op %0d: %0d write bursts outside the expected output area", k, stray - stray0);
            totstray = totstray + (stray - stray0);
            wlo = 32'h0; whi = 32'hffffffff;
            repeat (gap) @(posedge clk);
        end
        $display("lean_mvm: %0d ops, %0d outputs, %0d mismatches, %0d timeouts", nops, total, totbad, hung);
        if (totstray != 0) $display("lean_mvm: %0d write bursts outside the expected output area%0s", totstray, guard != 0 ? " (counted as a failure: +guard=1)" : "");
        if (fda != 0) $display("lean_mvm: ARGMAX read after %0d ops, %0d mismatches", amxn, amxbad);
        if (nexpref != 0) $display("lean_mvm: refuse mode: %0d of %0d ops refused (%0d expected), %0d output words written", nref, nops, nexpref, totbad);
        $display("lean_mvm: berr ops = %0d (expected %0s)", nberr, expect_berr != 0 ? "1" : "0");
        if (totbad == 0 && hung == 0 && total > 0 && nref == nexpref && (guard == 0 || totstray == 0) && amxbad == 0 && (expect_berr != 0 ? nberr == 1 : nberr == 0)) $display("LEAN-COSIM %0s: PASS", label);
        else                                       $display("LEAN-COSIM %0s: FAIL", label);
        $finish;
    end

    initial begin #2000000000; $display("lean_mvm: TB TIMEOUT"); $display("LEAN-COSIM mvm: FAIL"); $finish; end
endmodule
