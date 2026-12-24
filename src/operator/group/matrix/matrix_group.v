`include "MATRIX_defines.vh"
//=================================================================
// matrix_group —— transformer 组:ln / gemm / softmax / chpool 四个独立算子共用一个 MCIF(2 读 1 写)。
//
// 四个都是独立算子:
//   自己的控制窗口(ln / gemm / softmax / chpool 四组 S_AXI)、自己的 start、自己的 done。
//
// 组里有什么:
//   <op>_shell × 4   各自的 <op>_csr + <op>_ctrl_top;DISABLE_LN / DISABLE_GEMM / DISABLE_SOFTMAX / DISABLE_CHPOOL
//                    裁掉的换成 common_axi_lite_stub(窗口读 0,ID 的算子编号 0 = 没有算子)。
//   common_mcif_share 放行与总线归属(规则见它的文件头);客户号 = 优先级:0 ln > 1 gemm > 2 softmax > 3 chpool,
//   matrix_mcif      2 读 1 写:读口 0 = 数据,读口 1 = 权重(ln 的 γ / β、gemm 的权重),写口 0。
//
// 两个只从构建命令行传的宏(仓库里没有构建脚本定义它们,所以交付构建里两个都是 0):
//   TRP_MODEHOLD        权重读通道没人占时「收下并 pop」,吃掉 TRP 多读、在 gemm 结束之后才到的权重拍
//                       (否则那一拍停在共享的 R 总线上,后面所有读都被挡住,挂死)。
//   TRP_DAT_IDLE_DRAIN  数据读通道做同样的事;只用于诊断 —— 它会吃掉 AV 结尾那一拍 A_SMAX,AV 的乘加停住。
//
// MATRIX_TOUT_T* 仍是组的宏:四个算子共用一个 MCIF,数据宽必须一样,所以每拍通道数是组的属性,不是单个算子的。
//=================================================================
module matrix_group #(
    parameter M_AXI_ID_WIDTH            = 4,                  // DMA 主口的 ID 宽
    parameter M_AXI_DATA_WIDTH          = 256,     // DMA 数据宽,必须等于 16 × MATRIX_TOUT(平铺顶层用 MATRIX_AXI_DAT_WIDTH 覆盖)
    parameter MATRIX_TOUT               = `Tout,              // 四个算子共用的每拍通道数(共用一个 MCIF,所以必须相同)
    parameter MATRIX_S_DAT_BUF_LOG2BITS = 20,                 // gemm 的 DAT BUF 总容量 = 2^本值 bit
    parameter MATRIX_S_WT_BUF_LOG2BITS  = `s_WT_BUF_LOG2BITS,  // gemm 的 WT BUF 总容量 = 2^本值 bit(交付配置 17)
    parameter log2_AXI_BURST_LEN        = `log2_AXI_BURST_LEN, // 命令包里 len 字段的位宽
    parameter [15:0] GEMM_WT_FMT_SET    = `GEMM_WT_FMT_SET     // gemm 编进来的权重格式(acc_fmt.vh 位号)
) (
    input                           clk,                    // 时钟
    input                           rst_n,                  // 复位,低有效(组内同步释放)
    // ---- ln 的控制窗口(AXI-Lite 从口;布局见 docs/csr/ln_csr.md) ----
    input                           ln_S_AXI_AWVALID,
    output                          ln_S_AXI_AWREADY,
    input  [31:0]                   ln_S_AXI_AWADDR,
    input  [31:0]                   ln_S_AXI_WDATA,
    input                           ln_S_AXI_WVALID,
    output                          ln_S_AXI_WREADY,
    input  [3:0]                    ln_S_AXI_WSTRB,
    output [1:0]                    ln_S_AXI_BRESP,
    output                          ln_S_AXI_BVALID,
    input                           ln_S_AXI_BREADY,
    input                           ln_S_AXI_ARVALID,
    output                          ln_S_AXI_ARREADY,
    input  [31:0]                   ln_S_AXI_ARADDR,
    output [31:0]                   ln_S_AXI_RDATA,
    output [1:0]                    ln_S_AXI_RRESP,
    output                          ln_S_AXI_RVALID,
    input                           ln_S_AXI_RREADY,
    // ---- gemm 的控制窗口(AXI-Lite 从口;布局见 docs/csr/gemm_csr.md) ----
    input                           gemm_S_AXI_AWVALID,
    output                          gemm_S_AXI_AWREADY,
    input  [31:0]                   gemm_S_AXI_AWADDR,
    input  [31:0]                   gemm_S_AXI_WDATA,
    input                           gemm_S_AXI_WVALID,
    output                          gemm_S_AXI_WREADY,
    input  [3:0]                    gemm_S_AXI_WSTRB,
    output [1:0]                    gemm_S_AXI_BRESP,
    output                          gemm_S_AXI_BVALID,
    input                           gemm_S_AXI_BREADY,
    input                           gemm_S_AXI_ARVALID,
    output                          gemm_S_AXI_ARREADY,
    input  [31:0]                   gemm_S_AXI_ARADDR,
    output [31:0]                   gemm_S_AXI_RDATA,
    output [1:0]                    gemm_S_AXI_RRESP,
    output                          gemm_S_AXI_RVALID,
    input                           gemm_S_AXI_RREADY,
    // ---- softmax 的控制窗口(AXI-Lite 从口;布局见 docs/csr/softmax_csr.md) ----
    input                           softmax_S_AXI_AWVALID,
    output                          softmax_S_AXI_AWREADY,
    input  [31:0]                   softmax_S_AXI_AWADDR,
    input  [31:0]                   softmax_S_AXI_WDATA,
    input                           softmax_S_AXI_WVALID,
    output                          softmax_S_AXI_WREADY,
    input  [3:0]                    softmax_S_AXI_WSTRB,
    output [1:0]                    softmax_S_AXI_BRESP,
    output                          softmax_S_AXI_BVALID,
    input                           softmax_S_AXI_BREADY,
    input                           softmax_S_AXI_ARVALID,
    output                          softmax_S_AXI_ARREADY,
    input  [31:0]                   softmax_S_AXI_ARADDR,
    output [31:0]                   softmax_S_AXI_RDATA,
    output [1:0]                    softmax_S_AXI_RRESP,
    output                          softmax_S_AXI_RVALID,
    input                           softmax_S_AXI_RREADY,
    // ---- chpool 的控制窗口(AXI-Lite 从口;布局见 docs/csr/chpool_csr.md) ----
    input                           chpool_S_AXI_AWVALID,
    output                          chpool_S_AXI_AWREADY,
    input  [31:0]                   chpool_S_AXI_AWADDR,
    input  [31:0]                   chpool_S_AXI_WDATA,
    input                           chpool_S_AXI_WVALID,
    output                          chpool_S_AXI_WREADY,
    input  [3:0]                    chpool_S_AXI_WSTRB,
    output [1:0]                    chpool_S_AXI_BRESP,
    output                          chpool_S_AXI_BVALID,
    input                           chpool_S_AXI_BREADY,
    input                           chpool_S_AXI_ARVALID,
    output                          chpool_S_AXI_ARREADY,
    input  [31:0]                   chpool_S_AXI_ARADDR,
    output [31:0]                   chpool_S_AXI_RDATA,
    output [1:0]                    chpool_S_AXI_RRESP,
    output                          chpool_S_AXI_RVALID,
    input                           chpool_S_AXI_RREADY,
    // ---- 各算子 STATUS.done 的电平(给顶层的中断边沿检测) ----
    output                          ln_done_o,
    output                          gemm_done_o,
    output                          softmax_done_o,
    output                          chpool_done_o,
    // ---- γ / β(mem2 / mem3,给 ln)与 gemm 缓存(mem4 / mem5)的旁路 ----
    input                           model_sw,               // 1 = 片上缓存交给下面的 mem 口
    input                           mem2_wen,
    input  [12:0]                   mem2_waddr,
    input  [127:0]                  mem2_wdata,
    input                           mem2_ren,
    input  [12:0]                   mem2_raddr,
    output [127:0]                  mem2_rdata,             // ren 的下一拍;算子被裁掉时恒 0
    input                           mem3_wen,
    input  [12:0]                   mem3_waddr,
    input  [127:0]                  mem3_wdata,
    input                           mem3_ren,
    input  [12:0]                   mem3_raddr,
    output [127:0]                  mem3_rdata,             // ren 的下一拍;算子被裁掉时恒 0
    input                           mem4_wen,
    input  [12:0]                   mem4_waddr,
    input  [127:0]                  mem4_wdata,
    input                           mem4_ren,
    input  [12:0]                   mem4_raddr,
    output [127:0]                  mem4_rdata,             // ren 的下一拍;算子被裁掉时恒 0
    input                           mem5_wen,
    input  [8:0]                    mem5_waddr,
    input  [127:0]                  mem5_wdata,
    input                           mem5_ren,
    input  [8:0]                    mem5_raddr,
    output [127:0]                  mem5_rdata,             // ren 的下一拍;算子被裁掉时恒 0
    // ---- AXI4 主口(DMA),经 matrix_mcif ----
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_AWID,             // 恒 0
    output [31:0]                   M_AXI_AWADDR,
    output [7:0]                    M_AXI_AWLEN,            // 只驱动低 log2_AXI_BURST_LEN 位,高位补 0
    output [2:0]                    M_AXI_AWSIZE,
    output [1:0]                    M_AXI_AWBURST,
    output                          M_AXI_AWLOCK,
    output [3:0]                    M_AXI_AWCACHE,
    output [2:0]                    M_AXI_AWPROT,
    output [3:0]                    M_AXI_AWQOS,
    output                          M_AXI_AWVALID,
    input                           M_AXI_AWREADY,
    output [M_AXI_DATA_WIDTH-1:0]   M_AXI_WDATA,
    output [M_AXI_DATA_WIDTH/8-1:0] M_AXI_WSTRB,            // 恒全 1
    output                          M_AXI_WLAST,
    output                          M_AXI_WVALID,
    input                           M_AXI_WREADY,
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_BID,              // 不看
    input  [1:0]                    M_AXI_BRESP,            // [1] 为 1 进 grp_bus_err
    input                           M_AXI_BVALID,
    output                          M_AXI_BREADY,
    output [M_AXI_ID_WIDTH-1:0]     M_AXI_ARID,
    output [31:0]                   M_AXI_ARADDR,
    output [7:0]                    M_AXI_ARLEN,            // 只驱动低 log2_AXI_BURST_LEN 位,高位补 0
    output [2:0]                    M_AXI_ARSIZE,
    output [1:0]                    M_AXI_ARBURST,
    output                          M_AXI_ARLOCK,
    output [3:0]                    M_AXI_ARCACHE,
    output [2:0]                    M_AXI_ARPROT,
    output [3:0]                    M_AXI_ARQOS,
    output                          M_AXI_ARVALID,
    input                           M_AXI_ARREADY,
    input  [M_AXI_ID_WIDTH-1:0]     M_AXI_RID,
    input  [M_AXI_DATA_WIDTH-1:0]   M_AXI_RDATA,
    input  [1:0]                    M_AXI_RRESP,            // [1] 为 1 进 grp_bus_err
    input                           M_AXI_RLAST,
    input                           M_AXI_RVALID,
    output                          M_AXI_RREADY
`ifdef ACC_GEMM_WT_RD512
    // GEMM 宽装载的只读主口(512 位;F2W + FP16 权重,一拍两行),见 matrix_mcif.v 文件头
   ,output [M_AXI_ID_WIDTH-1:0]     G_AXI_ARID,
    output [31:0]                   G_AXI_ARADDR,
    output [7:0]                    G_AXI_ARLEN,
    output                          G_AXI_ARVALID,
    input                           G_AXI_ARREADY,
    input  [2*M_AXI_DATA_WIDTH-1:0] G_AXI_RDATA,
    input  [1:0]                    G_AXI_RRESP,
    input                           G_AXI_RLAST,
    input                           G_AXI_RVALID,
    output                          G_AXI_RREADY
`endif
`ifdef ACC_WT_HP3
    // 第二个只读主口(multi-hp 研究):读口 1(GEMM 的权重、LN 的 γ / β)单独出去,见 matrix_mcif.v 文件头
   ,output [M_AXI_ID_WIDTH-1:0]     W_AXI_ARID,
    output [31:0]                   W_AXI_ARADDR,
    output [7:0]                    W_AXI_ARLEN,
    output                          W_AXI_ARVALID,
    input                           W_AXI_ARREADY,
    input  [M_AXI_DATA_WIDTH-1:0]   W_AXI_RDATA,
    input  [1:0]                    W_AXI_RRESP,            // [1] 为 1 进 grp_bus_err(权重口的读错误)
    input                           W_AXI_RVALID,
    output                          W_AXI_RREADY
`endif
);

// 访存口的读 / 写响应出错:R 或 B 握手那一拍 RESP[1] = 1(SLVERR / DECERR)。组里的算子共用这个口,一次只跑一个,
//   所以出错算到「最近一次起跑的那个」头上(berr_owner,独热;写响应可能在 done 之后几拍才回来,那时它已不 busy,
//   但还没有别的算子起跑,照样归它)。
// GEMM 宽装载的 512 位读口(G_AXI_*,ACC_GEMM_WT_RD512)的读错误也算进来:只有 gemm 用,berr_owner 起跑时就是 gemm
`ifdef ACC_GEMM_WT_RD512
wire grp_g_err = G_AXI_RVALID & G_AXI_RREADY & G_AXI_RRESP[1];
`else
wire grp_g_err = 1'b0;
`endif
`ifdef ACC_WT_HP3
//   权重口(第二个只读主口)的读错误也算进来:它只服务读口 1,同样归 berr_owner
wire grp_bus_err = (M_AXI_RVALID & M_AXI_RREADY & M_AXI_RRESP[1]) | (M_AXI_BVALID & M_AXI_BREADY & M_AXI_BRESP[1])
                 | (W_AXI_RVALID & W_AXI_RREADY & W_AXI_RRESP[1]) | grp_g_err;
`else
wire grp_bus_err = (M_AXI_RVALID & M_AXI_RREADY & M_AXI_RRESP[1]) | (M_AXI_BVALID & M_AXI_BREADY & M_AXI_BRESP[1]) | grp_g_err;
`endif
//=== 1. 复位同步 ======================================================
wire sync_rst_n;
common_misc_sync_async_reset u_sync_async_reset (
    .clk              (clk),
    .rst_n            (rst_n),
    .sync_async_rst_n (sync_rst_n)
);

//=== 2. 客户线(客户号 = 优先级,0 最高:0 ln, 1 gemm, 2 softmax, 3 chpool) ======
localparam N = 4;
localparam RQ_W = log2_AXI_BURST_LEN+64;            // 读请求包位宽
localparam WR_W = 2+log2_AXI_BURST_LEN+32+M_AXI_DATA_WIDTH;  // 写请求包位宽
wire [N-1:0]                c_start, c_launch, c_working;
reg  [3:0] berr_owner;
always @(posedge clk or negedge sync_rst_n)
    if (~sync_rst_n)  berr_owner <= 4'd0;
    else if (|c_start) berr_owner <= c_start;   // 一拍只会有一个起跑
wire [N-1:0]                c_rd_req_vld, c_rd_req_rdy, c_rd_resp_vld, c_rd_resp_rdy, c_rd_fifo_pop;
wire [N*RQ_W-1:0]           c_rd_req_pkt;
wire [M_AXI_DATA_WIDTH-1:0] c_rd_resp_pkt;
wire [N-1:0]                c_wt_req_vld, c_wt_req_rdy, c_wt_resp_vld, c_wt_resp_rdy, c_wt_fifo_pop;
wire [N*RQ_W-1:0]           c_wt_req_pkt;
wire [M_AXI_DATA_WIDTH-1:0] c_wt_resp_pkt;
wire [N-1:0]                c_wr_req_vld, c_wr_req_rdy, c_wr_rsp_complete;
wire [N*WR_W-1:0]           c_wr_req_pkt;

// 不用权重读通道的客户:请求恒 0(common_mcif_share 按 HAS_WT 也不看它们)
assign c_wt_req_vld[2] = 1'b0; assign c_wt_req_pkt[2*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_wt_resp_rdy[2] = 1'b0; assign c_wt_fifo_pop[2] = 1'b0;
assign c_wt_req_vld[3] = 1'b0; assign c_wt_req_pkt[3*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_wt_resp_rdy[3] = 1'b0; assign c_wt_fifo_pop[3] = 1'b0;

//=== 3. 各算子(DISABLE_* 裁掉的换成 common_axi_lite_stub,客户线接 0) ==========
// ---- 客户 0:ln ----
`ifndef DISABLE_LN
ln_shell #(.TOUT(MATRIX_TOUT), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_ln (
    .clk             (clk),
    .rst_n           (sync_rst_n),
    .S_AXI_AWVALID   (ln_S_AXI_AWVALID),
    .S_AXI_AWREADY   (ln_S_AXI_AWREADY),
    .S_AXI_AWADDR    (ln_S_AXI_AWADDR),
    .S_AXI_WDATA     (ln_S_AXI_WDATA),
    .S_AXI_WVALID    (ln_S_AXI_WVALID),
    .S_AXI_WREADY    (ln_S_AXI_WREADY),
    .S_AXI_WSTRB     (ln_S_AXI_WSTRB),
    .S_AXI_BRESP     (ln_S_AXI_BRESP),
    .S_AXI_BVALID    (ln_S_AXI_BVALID),
    .S_AXI_BREADY    (ln_S_AXI_BREADY),
    .S_AXI_ARVALID   (ln_S_AXI_ARVALID),
    .S_AXI_ARREADY   (ln_S_AXI_ARREADY),
    .S_AXI_ARADDR    (ln_S_AXI_ARADDR),
    .S_AXI_RDATA     (ln_S_AXI_RDATA),
    .S_AXI_RRESP     (ln_S_AXI_RRESP),
    .S_AXI_RVALID    (ln_S_AXI_RVALID),
    .S_AXI_RREADY    (ln_S_AXI_RREADY),
    .start_o         (c_start[0]),
    .launch_i        (c_launch[0]),
    .working_o       (c_working[0]),
    .done_o          (ln_done_o),
    .bus_err_i       (grp_bus_err & berr_owner[0]),
    .rd_req_vld      (c_rd_req_vld[0]),
    .rd_req_rdy      (c_rd_req_rdy[0]),
    .rd_req_pkt      (c_rd_req_pkt[0*RQ_W +: RQ_W]),
    .rd_resp_vld     (c_rd_resp_vld[0]),
    .rd_resp_rdy     (c_rd_resp_rdy[0]),
    .rd_resp_pkt     (c_rd_resp_pkt),
    .rd_fifo_pop     (c_rd_fifo_pop[0]),
    .wt_req_vld      (c_wt_req_vld[0]),
    .wt_req_rdy      (c_wt_req_rdy[0]),
    .wt_req_pkt      (c_wt_req_pkt[0*RQ_W +: RQ_W]),
    .wt_resp_vld     (c_wt_resp_vld[0]),
    .wt_resp_rdy     (c_wt_resp_rdy[0]),
    .wt_resp_pkt     (c_wt_resp_pkt),
    .wt_fifo_pop     (c_wt_fifo_pop[0]),
    .wr_req_vld      (c_wr_req_vld[0]),
    .wr_req_rdy      (c_wr_req_rdy[0]),
    .wr_req_pkt      (c_wr_req_pkt[0*WR_W +: WR_W]),
    .wr_rsp_complete (c_wr_rsp_complete[0]),
    .model_sw        (model_sw),
    .mem2_wen        (mem2_wen),
    .mem2_waddr      (mem2_waddr),
    .mem2_wdata      (mem2_wdata),
    .mem2_ren        (mem2_ren),
    .mem2_raddr      (mem2_raddr),
    .mem2_rdata      (mem2_rdata),
    .mem3_wen        (mem3_wen),
    .mem3_waddr      (mem3_waddr),
    .mem3_wdata      (mem3_wdata),
    .mem3_ren        (mem3_ren),
    .mem3_raddr      (mem3_raddr),
    .mem3_rdata      (mem3_rdata)
);
`else
common_axi_lite_stub u_ln_stub (
    .clk           (clk),
    .rst_n         (sync_rst_n),
    .S_AXI_AWVALID (ln_S_AXI_AWVALID),
    .S_AXI_AWREADY (ln_S_AXI_AWREADY),
    .S_AXI_AWADDR  (ln_S_AXI_AWADDR),
    .S_AXI_WDATA   (ln_S_AXI_WDATA),
    .S_AXI_WVALID  (ln_S_AXI_WVALID),
    .S_AXI_WREADY  (ln_S_AXI_WREADY),
    .S_AXI_WSTRB   (ln_S_AXI_WSTRB),
    .S_AXI_BRESP   (ln_S_AXI_BRESP),
    .S_AXI_BVALID  (ln_S_AXI_BVALID),
    .S_AXI_BREADY  (ln_S_AXI_BREADY),
    .S_AXI_ARVALID (ln_S_AXI_ARVALID),
    .S_AXI_ARREADY (ln_S_AXI_ARREADY),
    .S_AXI_ARADDR  (ln_S_AXI_ARADDR),
    .S_AXI_RDATA   (ln_S_AXI_RDATA),
    .S_AXI_RRESP   (ln_S_AXI_RRESP),
    .S_AXI_RVALID  (ln_S_AXI_RVALID),
    .S_AXI_RREADY  (ln_S_AXI_RREADY)
);
assign c_start[0] = 1'b0; assign c_working[0] = 1'b0; assign ln_done_o = 1'b0;
assign c_rd_req_vld[0] = 1'b0; assign c_rd_req_pkt[0*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_rd_resp_rdy[0] = 1'b0; assign c_rd_fifo_pop[0] = 1'b0;
assign c_wt_req_vld[0] = 1'b0; assign c_wt_req_pkt[0*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_wt_resp_rdy[0] = 1'b0; assign c_wt_fifo_pop[0] = 1'b0;
assign c_wr_req_vld[0] = 1'b0; assign c_wr_req_pkt[0*WR_W +: WR_W] = {WR_W{1'b0}};
assign mem2_rdata = 128'd0; assign mem3_rdata = 128'd0;
`endif // DISABLE_LN

// ---- 客户 1:gemm ----
// gemm 权重装载的收数宽度:`GEMM_WT_RD_DW 是按全局档(MATRIX_TOUT_VAL)算的「一行 / 两行」,这里按本组自己的档
//   (参数 MATRIX_TOUT)换算。平铺顶层给本组 per-op 显式档、和全局档不同时(改进清单第 33 项),直接用宏会把
//   全局 32 档的一行(512)当成本组 16 档的两行,误触发下面「设了 512 却没开读口 2」那条故意编不过的检查。
//   两个档相同时(所有交付配置)换算前后是同一个数。
localparam integer GEMM_WT_ROWS  = `GEMM_WT_RD_DW / (`s_MAX_WT_DW*`MATRIX_TOUT_VAL);   // 1 = 一行,2 = 两行(宽装载)
localparam integer GEMM_WT_RD_DW = GEMM_WT_ROWS * `s_MAX_WT_DW * MATRIX_TOUT;
// gemm 的读口 2(宽装载,GEMM_WT_RD_DW = 两行):只有 gemm 用,直接接 matrix_mcif 的读口 2,不进客户仲裁
wire              g_wt2_req_vld, g_wt2_req_rdy, g_wt2_resp_vld, g_wt2_resp_rdy, g_wt2_fifo_pop;
wire [RQ_W-1:0]   g_wt2_req_pkt;
wire [2*M_AXI_DATA_WIDTH-1:0] g_wt2_resp_pkt;
`ifndef DISABLE_GEMM
gemm_shell #(.TOUT(MATRIX_TOUT), .S_DAT_BUF_LOG2BITS(MATRIX_S_DAT_BUF_LOG2BITS), .S_WT_BUF_LOG2BITS(MATRIX_S_WT_BUF_LOG2BITS), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN), .WT_FMT_SET(GEMM_WT_FMT_SET), .GEMM_WT_RD_DW(GEMM_WT_RD_DW)) u_gemm (
    .clk             (clk),
    .rst_n           (sync_rst_n),
    .S_AXI_AWVALID   (gemm_S_AXI_AWVALID),
    .S_AXI_AWREADY   (gemm_S_AXI_AWREADY),
    .S_AXI_AWADDR    (gemm_S_AXI_AWADDR),
    .S_AXI_WDATA     (gemm_S_AXI_WDATA),
    .S_AXI_WVALID    (gemm_S_AXI_WVALID),
    .S_AXI_WREADY    (gemm_S_AXI_WREADY),
    .S_AXI_WSTRB     (gemm_S_AXI_WSTRB),
    .S_AXI_BRESP     (gemm_S_AXI_BRESP),
    .S_AXI_BVALID    (gemm_S_AXI_BVALID),
    .S_AXI_BREADY    (gemm_S_AXI_BREADY),
    .S_AXI_ARVALID   (gemm_S_AXI_ARVALID),
    .S_AXI_ARREADY   (gemm_S_AXI_ARREADY),
    .S_AXI_ARADDR    (gemm_S_AXI_ARADDR),
    .S_AXI_RDATA     (gemm_S_AXI_RDATA),
    .S_AXI_RRESP     (gemm_S_AXI_RRESP),
    .S_AXI_RVALID    (gemm_S_AXI_RVALID),
    .S_AXI_RREADY    (gemm_S_AXI_RREADY),
    .start_o         (c_start[1]),
    .launch_i        (c_launch[1]),
    .working_o       (c_working[1]),
    .done_o          (gemm_done_o),
    .bus_err_i       (grp_bus_err & berr_owner[1]),
    .rd_req_vld      (c_rd_req_vld[1]),
    .rd_req_rdy      (c_rd_req_rdy[1]),
    .rd_req_pkt      (c_rd_req_pkt[1*RQ_W +: RQ_W]),
    .rd_resp_vld     (c_rd_resp_vld[1]),
    .rd_resp_rdy     (c_rd_resp_rdy[1]),
    .rd_resp_pkt     (c_rd_resp_pkt),
    .rd_fifo_pop     (c_rd_fifo_pop[1]),
    .wt_req_vld      (c_wt_req_vld[1]),
    .wt_req_rdy      (c_wt_req_rdy[1]),
    .wt_req_pkt      (c_wt_req_pkt[1*RQ_W +: RQ_W]),
    .wt_resp_vld     (c_wt_resp_vld[1]),
    .wt_resp_rdy     (c_wt_resp_rdy[1]),
    .wt_resp_pkt     (c_wt_resp_pkt),
    .wt_fifo_pop     (c_wt_fifo_pop[1]),
    .wt2_req_vld     (g_wt2_req_vld),
    .wt2_req_rdy     (g_wt2_req_rdy),
    .wt2_req_pkt     (g_wt2_req_pkt),
    .wt2_resp_vld    (g_wt2_resp_vld),
    .wt2_resp_rdy    (g_wt2_resp_rdy),
    .wt2_resp_pkt    (g_wt2_resp_pkt),
    .wt2_fifo_pop    (g_wt2_fifo_pop),
    .wr_req_vld      (c_wr_req_vld[1]),
    .wr_req_rdy      (c_wr_req_rdy[1]),
    .wr_req_pkt      (c_wr_req_pkt[1*WR_W +: WR_W]),
    .wr_rsp_complete (c_wr_rsp_complete[1]),
    .model_sw        (model_sw),
    .mem4_wen        (mem4_wen),
    .mem4_waddr      (mem4_waddr),
    .mem4_wdata      (mem4_wdata),
    .mem4_ren        (mem4_ren),
    .mem4_raddr      (mem4_raddr),
    .mem4_rdata      (mem4_rdata),
    .mem5_wen        (mem5_wen),
    .mem5_waddr      (mem5_waddr),
    .mem5_wdata      (mem5_wdata),
    .mem5_ren        (mem5_ren),
    .mem5_raddr      (mem5_raddr),
    .mem5_rdata      (mem5_rdata)
);
`else
common_axi_lite_stub u_gemm_stub (
    .clk           (clk),
    .rst_n         (sync_rst_n),
    .S_AXI_AWVALID (gemm_S_AXI_AWVALID),
    .S_AXI_AWREADY (gemm_S_AXI_AWREADY),
    .S_AXI_AWADDR  (gemm_S_AXI_AWADDR),
    .S_AXI_WDATA   (gemm_S_AXI_WDATA),
    .S_AXI_WVALID  (gemm_S_AXI_WVALID),
    .S_AXI_WREADY  (gemm_S_AXI_WREADY),
    .S_AXI_WSTRB   (gemm_S_AXI_WSTRB),
    .S_AXI_BRESP   (gemm_S_AXI_BRESP),
    .S_AXI_BVALID  (gemm_S_AXI_BVALID),
    .S_AXI_BREADY  (gemm_S_AXI_BREADY),
    .S_AXI_ARVALID (gemm_S_AXI_ARVALID),
    .S_AXI_ARREADY (gemm_S_AXI_ARREADY),
    .S_AXI_ARADDR  (gemm_S_AXI_ARADDR),
    .S_AXI_RDATA   (gemm_S_AXI_RDATA),
    .S_AXI_RRESP   (gemm_S_AXI_RRESP),
    .S_AXI_RVALID  (gemm_S_AXI_RVALID),
    .S_AXI_RREADY  (gemm_S_AXI_RREADY)
);
assign c_start[1] = 1'b0; assign c_working[1] = 1'b0; assign gemm_done_o = 1'b0;
assign c_rd_req_vld[1] = 1'b0; assign c_rd_req_pkt[1*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_rd_resp_rdy[1] = 1'b0; assign c_rd_fifo_pop[1] = 1'b0;
assign c_wt_req_vld[1] = 1'b0; assign c_wt_req_pkt[1*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_wt_resp_rdy[1] = 1'b0; assign c_wt_fifo_pop[1] = 1'b0;
assign c_wr_req_vld[1] = 1'b0; assign c_wr_req_pkt[1*WR_W +: WR_W] = {WR_W{1'b0}};
assign mem4_rdata = 128'd0; assign mem5_rdata = 128'd0;
`endif // DISABLE_GEMM

// ---- 客户 2:softmax ----
`ifndef DISABLE_SOFTMAX
softmax_shell #(.TOUT(MATRIX_TOUT), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_softmax (
    .clk             (clk),
    .rst_n           (sync_rst_n),
    .S_AXI_AWVALID   (softmax_S_AXI_AWVALID),
    .S_AXI_AWREADY   (softmax_S_AXI_AWREADY),
    .S_AXI_AWADDR    (softmax_S_AXI_AWADDR),
    .S_AXI_WDATA     (softmax_S_AXI_WDATA),
    .S_AXI_WVALID    (softmax_S_AXI_WVALID),
    .S_AXI_WREADY    (softmax_S_AXI_WREADY),
    .S_AXI_WSTRB     (softmax_S_AXI_WSTRB),
    .S_AXI_BRESP     (softmax_S_AXI_BRESP),
    .S_AXI_BVALID    (softmax_S_AXI_BVALID),
    .S_AXI_BREADY    (softmax_S_AXI_BREADY),
    .S_AXI_ARVALID   (softmax_S_AXI_ARVALID),
    .S_AXI_ARREADY   (softmax_S_AXI_ARREADY),
    .S_AXI_ARADDR    (softmax_S_AXI_ARADDR),
    .S_AXI_RDATA     (softmax_S_AXI_RDATA),
    .S_AXI_RRESP     (softmax_S_AXI_RRESP),
    .S_AXI_RVALID    (softmax_S_AXI_RVALID),
    .S_AXI_RREADY    (softmax_S_AXI_RREADY),
    .start_o         (c_start[2]),
    .launch_i        (c_launch[2]),
    .working_o       (c_working[2]),
    .done_o          (softmax_done_o),
    .bus_err_i       (grp_bus_err & berr_owner[2]),
    .rd_req_vld      (c_rd_req_vld[2]),
    .rd_req_rdy      (c_rd_req_rdy[2]),
    .rd_req_pkt      (c_rd_req_pkt[2*RQ_W +: RQ_W]),
    .rd_resp_vld     (c_rd_resp_vld[2]),
    .rd_resp_rdy     (c_rd_resp_rdy[2]),
    .rd_resp_pkt     (c_rd_resp_pkt),
    .rd_fifo_pop     (c_rd_fifo_pop[2]),
    .wr_req_vld      (c_wr_req_vld[2]),
    .wr_req_rdy      (c_wr_req_rdy[2]),
    .wr_req_pkt      (c_wr_req_pkt[2*WR_W +: WR_W]),
    .wr_rsp_complete (c_wr_rsp_complete[2])
);
`else
common_axi_lite_stub u_softmax_stub (
    .clk           (clk),
    .rst_n         (sync_rst_n),
    .S_AXI_AWVALID (softmax_S_AXI_AWVALID),
    .S_AXI_AWREADY (softmax_S_AXI_AWREADY),
    .S_AXI_AWADDR  (softmax_S_AXI_AWADDR),
    .S_AXI_WDATA   (softmax_S_AXI_WDATA),
    .S_AXI_WVALID  (softmax_S_AXI_WVALID),
    .S_AXI_WREADY  (softmax_S_AXI_WREADY),
    .S_AXI_WSTRB   (softmax_S_AXI_WSTRB),
    .S_AXI_BRESP   (softmax_S_AXI_BRESP),
    .S_AXI_BVALID  (softmax_S_AXI_BVALID),
    .S_AXI_BREADY  (softmax_S_AXI_BREADY),
    .S_AXI_ARVALID (softmax_S_AXI_ARVALID),
    .S_AXI_ARREADY (softmax_S_AXI_ARREADY),
    .S_AXI_ARADDR  (softmax_S_AXI_ARADDR),
    .S_AXI_RDATA   (softmax_S_AXI_RDATA),
    .S_AXI_RRESP   (softmax_S_AXI_RRESP),
    .S_AXI_RVALID  (softmax_S_AXI_RVALID),
    .S_AXI_RREADY  (softmax_S_AXI_RREADY)
);
assign c_start[2] = 1'b0; assign c_working[2] = 1'b0; assign softmax_done_o = 1'b0;
assign c_rd_req_vld[2] = 1'b0; assign c_rd_req_pkt[2*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_rd_resp_rdy[2] = 1'b0; assign c_rd_fifo_pop[2] = 1'b0;
assign c_wr_req_vld[2] = 1'b0; assign c_wr_req_pkt[2*WR_W +: WR_W] = {WR_W{1'b0}};
`endif // DISABLE_SOFTMAX

// ---- 客户 3:chpool ----
`ifndef DISABLE_CHPOOL
chpool_shell #(.TOUT(MATRIX_TOUT), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_chpool (
    .clk             (clk),
    .rst_n           (sync_rst_n),
    .S_AXI_AWVALID   (chpool_S_AXI_AWVALID),
    .S_AXI_AWREADY   (chpool_S_AXI_AWREADY),
    .S_AXI_AWADDR    (chpool_S_AXI_AWADDR),
    .S_AXI_WDATA     (chpool_S_AXI_WDATA),
    .S_AXI_WVALID    (chpool_S_AXI_WVALID),
    .S_AXI_WREADY    (chpool_S_AXI_WREADY),
    .S_AXI_WSTRB     (chpool_S_AXI_WSTRB),
    .S_AXI_BRESP     (chpool_S_AXI_BRESP),
    .S_AXI_BVALID    (chpool_S_AXI_BVALID),
    .S_AXI_BREADY    (chpool_S_AXI_BREADY),
    .S_AXI_ARVALID   (chpool_S_AXI_ARVALID),
    .S_AXI_ARREADY   (chpool_S_AXI_ARREADY),
    .S_AXI_ARADDR    (chpool_S_AXI_ARADDR),
    .S_AXI_RDATA     (chpool_S_AXI_RDATA),
    .S_AXI_RRESP     (chpool_S_AXI_RRESP),
    .S_AXI_RVALID    (chpool_S_AXI_RVALID),
    .S_AXI_RREADY    (chpool_S_AXI_RREADY),
    .start_o         (c_start[3]),
    .launch_i        (c_launch[3]),
    .working_o       (c_working[3]),
    .done_o          (chpool_done_o),
    .bus_err_i       (grp_bus_err & berr_owner[3]),
    .rd_req_vld      (c_rd_req_vld[3]),
    .rd_req_rdy      (c_rd_req_rdy[3]),
    .rd_req_pkt      (c_rd_req_pkt[3*RQ_W +: RQ_W]),
    .rd_resp_vld     (c_rd_resp_vld[3]),
    .rd_resp_rdy     (c_rd_resp_rdy[3]),
    .rd_resp_pkt     (c_rd_resp_pkt),
    .rd_fifo_pop     (c_rd_fifo_pop[3]),
    .wr_req_vld      (c_wr_req_vld[3]),
    .wr_req_rdy      (c_wr_req_rdy[3]),
    .wr_req_pkt      (c_wr_req_pkt[3*WR_W +: WR_W]),
    .wr_rsp_complete (c_wr_rsp_complete[3])
);
`else
common_axi_lite_stub u_chpool_stub (
    .clk           (clk),
    .rst_n         (sync_rst_n),
    .S_AXI_AWVALID (chpool_S_AXI_AWVALID),
    .S_AXI_AWREADY (chpool_S_AXI_AWREADY),
    .S_AXI_AWADDR  (chpool_S_AXI_AWADDR),
    .S_AXI_WDATA   (chpool_S_AXI_WDATA),
    .S_AXI_WVALID  (chpool_S_AXI_WVALID),
    .S_AXI_WREADY  (chpool_S_AXI_WREADY),
    .S_AXI_WSTRB   (chpool_S_AXI_WSTRB),
    .S_AXI_BRESP   (chpool_S_AXI_BRESP),
    .S_AXI_BVALID  (chpool_S_AXI_BVALID),
    .S_AXI_BREADY  (chpool_S_AXI_BREADY),
    .S_AXI_ARVALID (chpool_S_AXI_ARVALID),
    .S_AXI_ARREADY (chpool_S_AXI_ARREADY),
    .S_AXI_ARADDR  (chpool_S_AXI_ARADDR),
    .S_AXI_RDATA   (chpool_S_AXI_RDATA),
    .S_AXI_RRESP   (chpool_S_AXI_RRESP),
    .S_AXI_RVALID  (chpool_S_AXI_RVALID),
    .S_AXI_RREADY  (chpool_S_AXI_RREADY)
);
assign c_start[3] = 1'b0; assign c_working[3] = 1'b0; assign chpool_done_o = 1'b0;
assign c_rd_req_vld[3] = 1'b0; assign c_rd_req_pkt[3*RQ_W +: RQ_W] = {RQ_W{1'b0}};
assign c_rd_resp_rdy[3] = 1'b0; assign c_rd_fifo_pop[3] = 1'b0;
assign c_wr_req_vld[3] = 1'b0; assign c_wr_req_pkt[3*WR_W +: WR_W] = {WR_W{1'b0}};
`endif // DISABLE_CHPOOL

//=== 4. 仲裁(common_mcif_share)=======================================
`ifdef TRP_DAT_IDLE_DRAIN
localparam IDLE_DRAIN_DAT = 1;
`else
localparam IDLE_DRAIN_DAT = 0;
`endif
`ifdef TRP_MODEHOLD
localparam IDLE_DRAIN_WT = 1;
`else
localparam IDLE_DRAIN_WT = 0;
`endif
wire                        m_rd_req_vld, m_rd_req_rdy, m_rd_resp_vld, m_rd_resp_rdy, m_rd_fifo_pop;
wire [RQ_W-1:0]             m_rd_req_pkt;
wire [M_AXI_DATA_WIDTH-1:0] m_rd_resp_pkt;
wire                        m_wt_req_vld, m_wt_req_rdy, m_wt_resp_vld, m_wt_resp_rdy, m_wt_fifo_pop;
wire [RQ_W-1:0]             m_wt_req_pkt;
wire [M_AXI_DATA_WIDTH-1:0] m_wt_resp_pkt;
wire                        m_wr_req_vld, m_wr_req_rdy, m_wr_rsp_complete;
wire [WR_W-1:0]             m_wr_req_pkt;
common_mcif_share #(
    .N              (N),
    .AXI_DW         (M_AXI_DATA_WIDTH),
    .LEN_W          (log2_AXI_BURST_LEN),
    .HAS_WT         (4'b0011),
    .IDLE_DRAIN_DAT (IDLE_DRAIN_DAT),
    .IDLE_DRAIN_WT  (IDLE_DRAIN_WT)
) u_share (
    .clk               (clk),
    .rst_n             (sync_rst_n),
    .start_i           (c_start),
    .launch_o          (c_launch),
    .working_i         (c_working),
    .sel_o             (),
    .c_rd_req_vld      (c_rd_req_vld),
    .c_rd_req_rdy      (c_rd_req_rdy),
    .c_rd_req_pkt      (c_rd_req_pkt),
    .c_rd_resp_vld     (c_rd_resp_vld),
    .c_rd_resp_rdy     (c_rd_resp_rdy),
    .c_rd_resp_pkt     (c_rd_resp_pkt),
    .c_rd_fifo_pop     (c_rd_fifo_pop),
    .c_wt_req_vld      (c_wt_req_vld),
    .c_wt_req_rdy      (c_wt_req_rdy),
    .c_wt_req_pkt      (c_wt_req_pkt),
    .c_wt_resp_vld     (c_wt_resp_vld),
    .c_wt_resp_rdy     (c_wt_resp_rdy),
    .c_wt_resp_pkt     (c_wt_resp_pkt),
    .c_wt_fifo_pop     (c_wt_fifo_pop),
    .c_wr_req_vld      (c_wr_req_vld),
    .c_wr_req_rdy      (c_wr_req_rdy),
    .c_wr_req_pkt      (c_wr_req_pkt),
    .c_wr_rsp_complete (c_wr_rsp_complete),
    .m_rd_req_vld      (m_rd_req_vld),
    .m_rd_req_rdy      (m_rd_req_rdy),
    .m_rd_req_pkt      (m_rd_req_pkt),
    .m_rd_resp_vld     (m_rd_resp_vld),
    .m_rd_resp_rdy     (m_rd_resp_rdy),
    .m_rd_resp_pkt     (m_rd_resp_pkt),
    .m_rd_fifo_pop     (m_rd_fifo_pop),
    .m_wt_req_vld      (m_wt_req_vld),
    .m_wt_req_rdy      (m_wt_req_rdy),
    .m_wt_req_pkt      (m_wt_req_pkt),
    .m_wt_resp_vld     (m_wt_resp_vld),
    .m_wt_resp_rdy     (m_wt_resp_rdy),
    .m_wt_resp_pkt     (m_wt_resp_pkt),
    .m_wt_fifo_pop     (m_wt_fifo_pop),
    .m_wr_req_vld      (m_wr_req_vld),
    .m_wr_req_rdy      (m_wr_req_rdy),
    .m_wr_req_pkt      (m_wr_req_pkt),
    .m_wr_rsp_complete (m_wr_rsp_complete)
);

//=== 5. matrix_mcif ====================================================
matrix_mcif #(.M_AXI_ID_WIDTH(M_AXI_ID_WIDTH), .M_AXI_DATA_WIDTH(M_AXI_DATA_WIDTH), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_mcif (
    .clk              (clk),
    .rst_n            (sync_rst_n),
    .rd_req_vld0      (m_rd_req_vld),
    .rd_req_rdy0      (m_rd_req_rdy),
    .rd_req_pkt0      (m_rd_req_pkt),
    .rd_resp_vld0     (m_rd_resp_vld),
    .rd_resp_rdy0     (m_rd_resp_rdy),
    .rd_resp_pkt0     (m_rd_resp_pkt),
    .rd_fifo_pop0     (m_rd_fifo_pop),
    .rd_req_vld1      (m_wt_req_vld),
    .rd_req_rdy1      (m_wt_req_rdy),
    .rd_req_pkt1      (m_wt_req_pkt),
    .rd_resp_vld1     (m_wt_resp_vld),
    .rd_resp_rdy1     (m_wt_resp_rdy),
    .rd_resp_pkt1     (m_wt_resp_pkt),
    .rd_fifo_pop1     (m_wt_fifo_pop),
    .wr_req_vld0      (m_wr_req_vld),
    .wr_req_rdy0      (m_wr_req_rdy),
    .wr_req_pkt0      (m_wr_req_pkt),
    .wr_rsp_complete0 (m_wr_rsp_complete),
    .M_AXI_AWID       (M_AXI_AWID),
    .M_AXI_AWADDR     (M_AXI_AWADDR),
    .M_AXI_AWLEN      (M_AXI_AWLEN[log2_AXI_BURST_LEN-1:0]),
    .M_AXI_AWSIZE     (M_AXI_AWSIZE),
    .M_AXI_AWBURST    (M_AXI_AWBURST),
    .M_AXI_AWLOCK     (M_AXI_AWLOCK),
    .M_AXI_AWCACHE    (M_AXI_AWCACHE),
    .M_AXI_AWPROT     (M_AXI_AWPROT),
    .M_AXI_AWQOS      (M_AXI_AWQOS),
    .M_AXI_AWVALID    (M_AXI_AWVALID),
    .M_AXI_AWREADY    (M_AXI_AWREADY),
    .M_AXI_WDATA      (M_AXI_WDATA),
    .M_AXI_WSTRB      (M_AXI_WSTRB),
    .M_AXI_WLAST      (M_AXI_WLAST),
    .M_AXI_WVALID     (M_AXI_WVALID),
    .M_AXI_WREADY     (M_AXI_WREADY),
    .M_AXI_BID        (M_AXI_BID),
    .M_AXI_BRESP      (M_AXI_BRESP),
    .M_AXI_BVALID     (M_AXI_BVALID),
    .M_AXI_BREADY     (M_AXI_BREADY),
    .M_AXI_ARID       (M_AXI_ARID),
    .M_AXI_ARADDR     (M_AXI_ARADDR),
    .M_AXI_ARLEN      (M_AXI_ARLEN[log2_AXI_BURST_LEN-1:0]),
    .M_AXI_ARSIZE     (M_AXI_ARSIZE),
    .M_AXI_ARBURST    (M_AXI_ARBURST),
    .M_AXI_ARLOCK     (M_AXI_ARLOCK),
    .M_AXI_ARCACHE    (M_AXI_ARCACHE),
    .M_AXI_ARPROT     (M_AXI_ARPROT),
    .M_AXI_ARQOS      (M_AXI_ARQOS),
    .M_AXI_ARVALID    (M_AXI_ARVALID),
    .M_AXI_ARREADY    (M_AXI_ARREADY),
    .M_AXI_RID        (M_AXI_RID),
    .M_AXI_RDATA      (M_AXI_RDATA),
    .M_AXI_RRESP      (M_AXI_RRESP),
    .M_AXI_RLAST      (M_AXI_RLAST),
    .M_AXI_RVALID     (M_AXI_RVALID),
    .M_AXI_RREADY     (M_AXI_RREADY)
`ifdef ACC_GEMM_WT_RD512
   ,.rd_req_vld2      (g_wt2_req_vld),
    .rd_req_rdy2      (g_wt2_req_rdy),
    .rd_req_pkt2      (g_wt2_req_pkt),
    .rd_resp_vld2     (g_wt2_resp_vld),
    .rd_resp_rdy2     (g_wt2_resp_rdy),
    .rd_resp_pkt2     (g_wt2_resp_pkt),
    .rd_fifo_pop2     (g_wt2_fifo_pop),
    .G_AXI_ARID       (G_AXI_ARID),
    .G_AXI_ARADDR     (G_AXI_ARADDR),
    .G_AXI_ARLEN      (G_AXI_ARLEN),
    .G_AXI_ARVALID    (G_AXI_ARVALID),
    .G_AXI_ARREADY    (G_AXI_ARREADY),
    .G_AXI_RDATA      (G_AXI_RDATA),
    .G_AXI_RRESP      (G_AXI_RRESP),
    .G_AXI_RLAST      (G_AXI_RLAST),
    .G_AXI_RVALID     (G_AXI_RVALID),
    .G_AXI_RREADY     (G_AXI_RREADY)
`endif
`ifdef ACC_WT_HP3
   ,.W_AXI_ARID       (W_AXI_ARID),
    .W_AXI_ARADDR     (W_AXI_ARADDR[31:0]),
    .W_AXI_ARLEN      (W_AXI_ARLEN[log2_AXI_BURST_LEN-1:0]),
    .W_AXI_ARVALID    (W_AXI_ARVALID),
    .W_AXI_ARREADY    (W_AXI_ARREADY),
    .W_AXI_RDATA      (W_AXI_RDATA),
    .W_AXI_RVALID     (W_AXI_RVALID),
    .W_AXI_RREADY     (W_AXI_RREADY)
`endif
);
`ifndef ACC_GEMM_WT_RD512
// 没有读口 2:gemm 的宽装载输出不会动(GEMM_WT_RD_DW = 一行时恒 0),这里把就绪 / 响应接死
assign g_wt2_req_rdy = 1'b0;  assign g_wt2_resp_vld = 1'b0;  assign g_wt2_resp_pkt = {(2*M_AXI_DATA_WIDTH){1'b0}};
generate if (GEMM_WT_RD_DW == 2*M_AXI_DATA_WIDTH) begin : g_wt2_port_missing
    GEMM_WT_RD_DW_512_needs_ACC_GEMM_WT_RD512 u_err ();  // 设了 512 却没开平台的读口 2:故意编不过
end endgenerate
`endif
assign M_AXI_AWLEN[7:log2_AXI_BURST_LEN] = {(8-log2_AXI_BURST_LEN){1'b0}};
assign M_AXI_ARLEN[7:log2_AXI_BURST_LEN] = {(8-log2_AXI_BURST_LEN){1'b0}};
`ifdef ACC_WT_HP3
assign W_AXI_ARLEN[7:log2_AXI_BURST_LEN] = {(8-log2_AXI_BURST_LEN){1'b0}};
`endif

endmodule
