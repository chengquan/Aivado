`include "MATRIX_defines.vh"
//=================================================================
// softmax_shell —— softmax 算子的外壳:寄存器 softmax_csr + 引擎 softmax_ctrl_top。
//   按行 softmax(FP16),可选因果掩码,顺带给出最后一行的 argmax。
//
// 谁例化它:matrix_group(transformer 组 u_softmax,共用 matrix_mcif)。它例化:softmax_csr(u_csr,生成的寄存器文件)、softmax_ctrl_top(u_ctrl_top)。
//
// 接口:
//   S_AXI_*      控制窗口(布局见 docs/csr/softmax_csr.md)。
//   start_o      CSR 的 start(一拍),交给组里的 common_mcif_share 排队;launch_i 是放行之后的那一拍,接引擎。
//   working_o    引擎在跑(launch 置、做完清);common_mcif_share 拿它决定总线归属。
//   done_o       STATUS.done 的电平,给顶层的中断边沿检测。
//   rd_* / wr_*  MCIF 通道(包格式见 common_mcif_share.v 头注),经 common_mcif_share 接到组里的 MCIF。
//=================================================================
module softmax_shell #(
    parameter TOUT               = 16,                     // 一拍的通道数
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN        // 包里 len 字段的位宽
) (
    input                                       clk,              // 时钟
    input                                       rst_n,            // 复位,低有效(组里已同步释放)
    // ---- 控制窗口(AXI-Lite 从口) ----
    input                                       S_AXI_AWVALID,    // 写地址有效
    output                                      S_AXI_AWREADY,    // 写地址就绪
    input  [31:0]                               S_AXI_AWADDR,     // 窗口内偏移
    input  [31:0]                               S_AXI_WDATA,      // 写数据
    input                                       S_AXI_WVALID,     // 写数据有效
    output                                      S_AXI_WREADY,     // 写数据就绪
    input  [3:0]                                S_AXI_WSTRB,      // 忽略
    output [1:0]                                S_AXI_BRESP,      // 恒 OKAY
    output                                      S_AXI_BVALID,     // 写响应有效
    input                                       S_AXI_BREADY,     // 写响应就绪
    input                                       S_AXI_ARVALID,    // 读地址有效
    output                                      S_AXI_ARREADY,    // 读地址就绪
    input  [31:0]                               S_AXI_ARADDR,     // 窗口内偏移
    output [31:0]                               S_AXI_RDATA,      // 读数据
    output [1:0]                                S_AXI_RRESP,      // 恒 OKAY
    output                                      S_AXI_RVALID,     // 读数据有效
    input                                       S_AXI_RREADY,     // 读数据就绪
    // ---- 放行与状态 ----
    output                                      start_o,          // CSR 的 start,一拍
    input                                       launch_i,         // common_mcif_share 放行后的启动,一拍
    output                                      working_o,        // 引擎在跑
    output                                      done_o,           // STATUS.done 电平
    input                                       bus_err_i,          // 组访存口这一拍的读 / 写响应出错(组里算好的脉冲),busy 期间进 STATUS.berr
    // ---- MCIF:数据读 ----
    output                                      rd_req_vld,       // 读请求有效
    input                                       rd_req_rdy,       // 读请求就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       rd_req_pkt,       // {len, 基址, 偏移}
    input                                       rd_resp_vld,      // 读响应有效
    output                                      rd_resp_rdy,      // 读响应就绪
    input  [AXI_DW-1:0]                         rd_resp_pkt,      // 读数据
    output                                      rd_fifo_pop,      // 收下一拍回一拍
    // ---- MCIF:写 ----
    output                                      wr_req_vld,       // 写请求有效
    input                                       wr_req_rdy,       // 写请求就绪
    output [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] wr_req_pkt,       // 命令 / 数据拍
    input                                       wr_rsp_complete   // 一段写完
);
    wire wdma_done;
    wire [31:0] in_base, in_gstride, out_base, out_gstride, hstride;
    wire [15:0] m, n, heads, mask_offset, argmax_idx, argmax_val;
    wire mask_en;

    softmax_csr u_csr (
        .clk           (clk),
        .start_ok_i   ((m != 16'd0) & (n != 16'd0) & (heads != 16'd0)),  // 起跑检查,见 softmax_csr.v 头注
        .rst_n         (rst_n),
        .S_AXI_AWVALID (S_AXI_AWVALID),
        .S_AXI_AWREADY (S_AXI_AWREADY),
        .S_AXI_AWADDR  (S_AXI_AWADDR),
        .S_AXI_WDATA   (S_AXI_WDATA),
        .S_AXI_WVALID  (S_AXI_WVALID),
        .S_AXI_WREADY  (S_AXI_WREADY),
        .S_AXI_WSTRB   (S_AXI_WSTRB),
        .S_AXI_BRESP   (S_AXI_BRESP),
        .S_AXI_BVALID  (S_AXI_BVALID),
        .S_AXI_BREADY  (S_AXI_BREADY),
        .S_AXI_ARVALID (S_AXI_ARVALID),
        .S_AXI_ARREADY (S_AXI_ARREADY),
        .S_AXI_ARADDR  (S_AXI_ARADDR),
        .S_AXI_RDATA   (S_AXI_RDATA),
        .S_AXI_RRESP   (S_AXI_RRESP),
        .S_AXI_RVALID  (S_AXI_RVALID),
        .S_AXI_RREADY  (S_AXI_RREADY),
        .start         (start_o),
        .subfunc       (),                                    // 只有一个子功能
        .act_fmt       (),                                    // 只支持 FP16
        .wt_fmt        (),
        .out_fmt       (),
        .done_i        (wdma_done),
        .err_i         (1'b0),
        .berr_i        (bus_err_i),
        .done_o        (done_o),
        .argmax_idx    (argmax_idx),
        .argmax_val    (argmax_val),
        .in_base       (in_base),
        .in_gstride    (in_gstride),
        .out_base      (out_base),
        .out_gstride   (out_gstride),
        .hstride       (hstride),
        .m             (m),
        .n             (n),
        .heads         (heads),
        .mask_offset   (mask_offset),
        .mask_en       (mask_en)
    );

    softmax_ctrl_top #(.TOUT(TOUT), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_ctrl_top (
        .clk                          (clk),
        .rst_n                        (rst_n),
        .start                        (launch_i),
        .working                      (working_o),
        .wdma_done                    (wdma_done),
        .argmax_pack                  ({argmax_val, argmax_idx}),
        .in_base                      (in_base),
        .in_gstride                   (in_gstride),
        .out_base                     (out_base),
        .out_gstride                  (out_gstride),
        .hstride                      (hstride),
        .m                            (m),
        .n                            (n),
        .heads                        (heads),
        .mask_offset                  (mask_offset),
        .mask_en                      (mask_en),
        .softmax2mcif_rd_req_vld      (rd_req_vld),
        .softmax2mcif_rd_req_rdy      (rd_req_rdy),
        .softmax2mcif_rd_req_pkt      (rd_req_pkt),
        .mcif2softmax_rd_resp_vld     (rd_resp_vld),
        .mcif2softmax_rd_resp_rdy     (rd_resp_rdy),
        .mcif2softmax_rd_resp_pkt     (rd_resp_pkt),
        .softmax2mcif_rd_fifo_pop     (rd_fifo_pop),
        .softmax2mcif_wr_req_vld      (wr_req_vld),
        .softmax2mcif_wr_req_rdy      (wr_req_rdy),
        .softmax2mcif_wr_req_pkt      (wr_req_pkt),
        .softmax2mcif_wr_rsp_complete (wr_rsp_complete)
    );
endmodule
