`include "ELEM_defines.vh"
//=================================================================
// filter_shell —— filter 算子的外壳:寄存器 filter_csr + 引擎 filter_ctrl_top。
//   一维滤波 + 平方累加 + 峰值检测,三个阶段是三个子功能。
//
// 谁例化它:elem_group(逐元素组 u_filter,共用 elem_mcif)。它例化:filter_csr(u_csr,生成的寄存器文件)、filter_ctrl_top(u_ctrl_top)。
//
// 接口:
//   S_AXI_*      控制窗口(布局见 docs/csr/filter_csr.md)。
//   start_o      CSR 的 start(一拍),交给组里的 common_mcif_share 排队;launch_i 是放行之后的那一拍,接引擎。
//   working_o    引擎在跑(launch 置、做完清);common_mcif_share 拿它决定总线归属。
//   done_o       STATUS.done 的电平,给顶层的中断边沿检测。
//   rd_* / wr_*  MCIF 通道(包格式见 common_mcif_share.v 头注),经 common_mcif_share 接到组里的 MCIF。
//=================================================================
module filter_shell #(
    parameter TOUT                     = 16,                                                              // 一拍的通道数
    parameter AXI_DW                   = `MAX_DAT_DW * TOUT * `Tb,                                           // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter ELEM_FILTER_WT_MAX_NUM   = `CONV1D_MAX_WT_NUM,                                                 // 片上 1D 卷积权重最多几个(GUI 的缓存旋钮)
    parameter ELEM_FILTER_WT_DEPTH     = (ELEM_FILTER_WT_MAX_NUM + `CONV1D_Tin - 1) >> $clog2(`CONV1D_Tin),  // 权重缓冲深度(字数,一字 = 一组 CONV1D_Tin 个 tap)
    parameter ELEM_FILTER_WT_LOG2DEPTH = $clog2(ELEM_FILTER_WT_DEPTH),                                       // 权重缓冲地址位宽
    parameter log2_AXI_BURST_LEN       = `log2_AXI_BURST_LEN                                                 // 包里 len 字段的位宽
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
    wire [3:0] subfunc;  // 0 / 1 / 2 = S0 / S1 / S2,filter_csr 只放行这三个
    wire [3:0] start_sf; // 这次写 CTRL 的子功能号,只给起跑检查用
    // 起跑检查(见 filter_csr.v 头注)。片上缓冲的容量:抽头缓冲 ELEM_FILTER_WT_DEPTH 组(默认 8 组 = 168 个抽头,
    //   写地址截位、多出来的组盖掉前面的);平方累加缓冲 CONV1D_MAX_OUT_NUM 个输出点(地址截位);
    //   行缓冲 LB_LEN_PAD 个样本(= CONV1D_LINE_BUF_LEN 向上取到 TOUT 的倍数,同 filter_s1_buf)。
    localparam integer FILTER_LB_LEN = (`CONV1D_LINE_BUF_LEN + TOUT - 1) / TOUT * TOUT;
    wire filter_start_ok = (start_sf == 4'd2)                                                             // S2 不查
                         | ((tap_groups != 8'd0) & (tap_groups <= ELEM_FILTER_WT_DEPTH)                   // S0 / S1
                            & ((start_sf != 4'd1)                                                        // S1 再查长度
                               | ((in_len != 32'd0) & (in_len <= FILTER_LB_LEN)
                                  & (out_len != 32'd0) & (out_len <= `CONV1D_MAX_OUT_NUM))));
    wire [31:0] taps_base, in_base, out_base, hits_base, in_len, out_len;
    wire [19:0] threshold;
    wire [7:0]  pad_left, tap_groups;
    wire [1:0]  slice_pos;
    wire [4:0]  valid_start;

    filter_csr u_csr (
        .clk               (clk),
        .start_subfunc(start_sf),
        .start_ok_i   (filter_start_ok),  // 起跑检查,见 filter_csr.v 头注
        .rst_n             (rst_n),
        .S_AXI_AWVALID     (S_AXI_AWVALID),
        .S_AXI_AWREADY     (S_AXI_AWREADY),
        .S_AXI_AWADDR      (S_AXI_AWADDR),
        .S_AXI_WDATA       (S_AXI_WDATA),
        .S_AXI_WVALID      (S_AXI_WVALID),
        .S_AXI_WREADY      (S_AXI_WREADY),
        .S_AXI_WSTRB       (S_AXI_WSTRB),
        .S_AXI_BRESP       (S_AXI_BRESP),
        .S_AXI_BVALID      (S_AXI_BVALID),
        .S_AXI_BREADY      (S_AXI_BREADY),
        .S_AXI_ARVALID     (S_AXI_ARVALID),
        .S_AXI_ARREADY     (S_AXI_ARREADY),
        .S_AXI_ARADDR      (S_AXI_ARADDR),
        .S_AXI_RDATA       (S_AXI_RDATA),
        .S_AXI_RRESP       (S_AXI_RRESP),
        .S_AXI_RVALID      (S_AXI_RVALID),
        .S_AXI_RREADY      (S_AXI_RREADY),
        .start             (start_o),
        .subfunc           (subfunc),                         // 0 / 1 / 2 = S0 / S1 / S2
        .act_fmt           (),                                // 只支持 FP16
        .wt_fmt            (),
        .out_fmt           (),
        .done_i            (wdma_done),
        .err_i             (1'b0),
        .berr_i            (bus_err_i),
        .done_o            (done_o),
        .taps_base         (taps_base),
        .in_base           (in_base),
        .out_base          (out_base),
        .hits_base         (hits_base),
        .in_len            (in_len),
        .out_len           (out_len),
        .pad_left          (pad_left),
        .tap_groups        (tap_groups),
        .threshold         (threshold),
        .slice_pos         (slice_pos),
        .valid_start       (valid_start)
    );

    filter_ctrl_top #(.TOUT(TOUT), .ELEM_FILTER_WT_DEPTH(ELEM_FILTER_WT_DEPTH), .ELEM_FILTER_WT_LOG2DEPTH(ELEM_FILTER_WT_LOG2DEPTH), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_ctrl_top (
        .clk                         (clk),
        .rst_n                       (rst_n),
        .Filter_S0_start             (launch_i & (subfunc == 4'd0)),
        .Filter_S1_start             (launch_i & (subfunc == 4'd1)),
        .Filter_S2_start             (launch_i & (subfunc == 4'd2)),
        .Filter_working              (working_o),
        .Filter_wdma_done            (wdma_done),
        .taps_base                   (taps_base),
        .in_base                     (in_base),
        .out_base                    (out_base),
        .hits_base                   (hits_base),
        .in_len                      (in_len),
        .out_len                     (out_len),
        .pad_left                    (pad_left),
        .tap_groups                  (tap_groups),
        .threshold                   (threshold),
        .slice_pos                   (slice_pos),
        .valid_start                 (valid_start),
        .Filter2mcif_rd_req_vld      (rd_req_vld),
        .Filter2mcif_rd_req_rdy      (rd_req_rdy),
        .Filter2mcif_rd_req_pkt      (rd_req_pkt),
        .mcif2Filter_rd_resp_vld     (rd_resp_vld),
        .mcif2Filter_rd_resp_rdy     (rd_resp_rdy),
        .mcif2Filter_rd_resp_pkt     (rd_resp_pkt),
        .Filter2mcif_rd_fifo_pop     (rd_fifo_pop),
        .Filter2mcif_wr_req_vld      (wr_req_vld),
        .Filter2mcif_wr_req_rdy      (wr_req_rdy),
        .Filter2mcif_wr_req_pkt      (wr_req_pkt),
        .Filter2mcif_wr_rsp_complete (wr_rsp_complete)
    );
endmodule
