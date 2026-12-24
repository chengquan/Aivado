`include "MATRIX_defines.vh"
//=================================================================
// gemm_shell —— gemm 算子的外壳:寄存器 gemm_csr + 引擎 gemm_ctrl_top。
//   矩阵乘(FP16,可选 INT4 权重 / bias / GELU)。子功能 0 = F2W,1 = TRP。
//
// 谁例化它:matrix_group(transformer 组 u_gemm,共用 matrix_mcif)。它例化:gemm_csr(u_csr,生成的寄存器文件)、gemm_ctrl_top(u_ctrl_top)。
//
// 接口:
//   S_AXI_*      控制窗口(布局见 docs/csr/gemm_csr.md)。
//   start_o      CSR 的 start(一拍),交给组里的 common_mcif_share 排队;launch_i 是放行之后的那一拍,接引擎。
//   working_o    引擎在跑(launch 置、做完清);common_mcif_share 拿它决定总线归属。
//   done_o       STATUS.done 的电平,给顶层的中断边沿检测。
//   rd_* / wt_* / wr_*  MCIF 通道(包格式见 common_mcif_share.v 头注),经 common_mcif_share 接到组里的 MCIF。
//   子功能号 = CTRL.subfunc:0 起 F2W(aw_start),1 起 TRP(abt_start);gemm_csr 只放行这两个号。
//   权重格式 = FMT.wt_fmt,只能是 WT_FMT_SET 里的(gemm_csr 起跑检查):FP16,或 INT4(每 128 个输入通道一个 FP16 系数,
//   acc_fmt.vh 的 WT_SCALE_GRP;在权重读响应路上展开成 FP16)。WT_FMT_SET 默认取宏 GEMM_WT_FMT_SET(MATRIX_defines.vh),
//   超出 WT_FMT_SUPPORTED(或是空的)时展开就报错:例化一个不存在的模块 fmt_set_not_supported_by_gemm。
//=================================================================
module gemm_shell #(
    parameter TOUT               = 16,                     // 一拍的通道数(阵列输入并行度)
    parameter S_DAT_BUF_LOG2BITS = 20,                        // DAT BUF 总容量 = 2^本值 bit
    parameter S_WT_BUF_LOG2BITS  = `s_WT_BUF_LOG2BITS,        // WT BUF 总容量 = 2^本值 bit(交付配置 17)
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 包里 len 字段的位宽
    parameter [15:0] WT_FMT_SET  = `GEMM_WT_FMT_SET,          // 编进来的权重格式(acc_fmt.vh 位号)
    parameter GEMM_WT_PREFETCH   = `GEMM_WT_PREFETCH,         // 多 head 的 op:下一个 head 预取的读命令条数(0 = 不预取,交付;见 gemm_dma_wt_f2w)
    parameter GEMM_WT_RD_DW      = `GEMM_WT_RD_DW             // 权重装载收数宽度:两行(2 × Tout × 16)= F2W + FP16 走读口 2(一拍两行)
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
    // ---- MCIF:权重读 ----
    output                                      wt_req_vld,       // 读请求有效
    input                                       wt_req_rdy,       // 读请求就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       wt_req_pkt,       // {len, 基址, 偏移}
    input                                       wt_resp_vld,      // 读响应有效
    output                                      wt_resp_rdy,      // 读响应就绪
    input  [AXI_DW-1:0]                         wt_resp_pkt,      // 读数据
    output                                      wt_fifo_pop,      // 收下一拍回一拍
    // ---- MCIF 读口 2:GEMM_WT_RD_DW = 两行 时 F2W 的 FP16 权重(一拍两行);= 一行时输出恒 0 ----
    output                                      wt2_req_vld,      // 读请求有效
    input                                       wt2_req_rdy,      // 读请求就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       wt2_req_pkt,      // {len = 宽拍拍数-1, 基址, 偏移}
    input                                       wt2_resp_vld,     // 读响应有效
    output                                      wt2_resp_rdy,     // 读响应就绪
    input  [2*AXI_DW-1:0]                       wt2_resp_pkt,     // 读数据(两行)
    output                                      wt2_fifo_pop,     // 收下一拍回一拍
    // ---- MCIF:写 ----
    output                                      wr_req_vld,       // 写请求有效
    input                                       wr_req_rdy,       // 写请求就绪
    output [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] wr_req_pkt,       // 命令 / 数据拍
    input                                       wr_rsp_complete,  // 一段写完
    // ---- 片上缓存的旁路 ----
    input                                       model_sw,         // 1 = mem4 / mem5 接管 gemm 的片上缓存
    input                                       mem4_wen,         // 写使能
    input  [12:0]                               mem4_waddr,       // 写地址
    input  [127:0]                              mem4_wdata,       // 写数据
    input                                       mem4_ren,         // 读使能
    input  [12:0]                               mem4_raddr,       // 读地址
    output [127:0]                              mem4_rdata,       // 读数据,ren 的下一拍
    input                                       mem5_wen,         // 写使能
    input  [8:0]                                mem5_waddr,       // 写地址
    input  [127:0]                              mem5_wdata,       // 写数据
    input                                       mem5_ren,         // 读使能
    input  [8:0]                                mem5_raddr,       // 读地址
    output [127:0]                              mem5_rdata        // 读数据,ren 的下一拍
);
`include "fmt/acc_fmt.vh"   // 经 +incdir+operator/common 找到

    // 这个算子能编进去的权重格式;WT_FMT_SET 超出它(或是空的)时在展开时报错停下,综合和仿真都一样
    localparam [15:0] WT_FMT_SUPPORTED = (16'd1 << ACC_FMT_INT4) | (16'd1 << ACC_FMT_FP16);
    generate
        if ((WT_FMT_SET == 16'd0) || ((WT_FMT_SET & ~WT_FMT_SUPPORTED) != 16'd0)) begin: g_fmt_set_check
            fmt_set_not_supported_by_gemm u_fmt_set_check ();
        end
    endgenerate

    wire        wdma_done;
    wire [3:0]  subfunc;  // 0 = aw(C = A·W),1 = abt(C = A·Bᵀ);CTRL 写进来之后到下一次写 CTRL 之前不变
    wire        abt_working, aw_working, abt_done, aw_done;
    wire [31:0] act_base, act_gstride, act_hstride, wt_base, wt_gstride, wt_hstride, out_base, out_gstride, out_hstride, bias_base;
    wire [19:0] out_scale;
    wire [15:0] m, k, n;
    wire [7:0]  heads, act_per_wt_minus1;
    wire [3:0]  wt_fmt;  // INT4(0)或 FP16(2);复位 FP16
    wire        gelu_en, bias_en;
    wire        int4_en = fmt_is(WT_FMT_SET, ACC_FMT_INT4, wt_fmt);  // 权重是 INT4;只编一种时是常数
    // 一批的 B 整个装进 WT BUF:aw 是 ⌈n/TOUT⌉ 个输出组 × k_pad 行,abt 是 ⌈n/TOUT⌉ 个 key token 组 × k_pad 行(k_pad = k 取整到 TOUT)。
    //   WT BUF 不是环,写行号超出深度就截掉高位、绕回去盖掉前面的权重(改进清单 §23:aw 32 组以后错、abt k = 1024 全 0),
    //   所以装不下的形状不起跑,由固件按 RED_MAX / 每批一个输出组 / TRP_TILE 切。
    //   乘法打一拍:N / K 和 CTRL 是两次 AXI-Lite 写,写 CTRL 时这一拍早已是新值。
    localparam integer WT_BUF_ROWS = (1 << S_WT_BUF_LOG2BITS) / (`s_MAX_WT_DW * TOUT) / `s_WT_BRAM_NUM;  // 同 gemm_top 的 S_WT_BRAM_DEPTH
    localparam integer LOG2_TOUT   = $clog2(TOUT);
    wire [16:0] k_pad_s    = ({1'b0, k} + (TOUT - 1)) >> LOG2_TOUT << LOG2_TOUT;  // 17 位:k 近 65535 时加 TOUT-1 不溢出
    wire [12:0] n_groups_s = ({1'b0, n} + (TOUT - 1)) >> LOG2_TOUT;
    reg  [29:0] wt_rows_need;                                                    // 一批要的 WT BUF 行数
    always @(posedge clk)
        wt_rows_need <= n_groups_s * k_pad_s;
    // 一批的 A 也要整个装进 DAT BUF:⌈k/TOUT⌉ 个 k 组 × (act_per_wt × m) 行(gemm_dat2buf 的写行号 = chin·act_per_wt·m + hin·m + w),
    //   同样不是环,装不下就绕回去盖掉前面的激活。两级乘法各打一拍(N / K / M / HEADS 和 CTRL 是分开的 AXI-Lite 写)。
    localparam integer DAT_BUF_ROWS = (1 << S_DAT_BUF_LOG2BITS) / (`MAX_DAT_DW * TOUT) / `s_DAT_BRAM_NUM;  // 同 gemm_top 的 S_DAT_BRAM_DEPTH
    wire [12:0] k_groups_s = ({1'b0, k} + (TOUT - 1)) >> LOG2_TOUT;
    reg  [24:0] m_rows_s;                                                        // 一批 A 的行数 = act_per_wt × m
    reg  [37:0] dat_rows_need;                                                   // 一批要的 DAT BUF 行数
    always @(posedge clk) begin
        m_rows_s      <= ({1'b0, act_per_wt_minus1} + 9'd1) * m;
        dat_rows_need <= k_groups_s * m_rows_s;
    end
    // 起跑检查:批数、m 不为 0(m 进 common_dma_nest 的激活读循环,0 会让那一层走 2^CW 次、地址越过缓冲区);k、n 在 1 … 65520(组数放得进 12 位);开偏置时一批只能有一个输出组(一批只读一拍偏置);
    //   一批的 B 装得进 WT BUF、一批的 A 装得进 DAT BUF
    wire        start_ok = (heads != 8'd0) & (m != 16'd0) & (k != 16'd0) & (k <= 16'd65520) & (n != 16'd0) & (n <= 16'd65520)
                         & (~bias_en | (n <= TOUT)) & (wt_rows_need <= WT_BUF_ROWS)
                         & (dat_rows_need <= DAT_BUF_ROWS);

    gemm_csr #(
        .FMT_SET_WT         (WT_FMT_SET)
    ) u_csr (
        .clk                (clk),
        .rst_n              (rst_n),
        .S_AXI_AWVALID      (S_AXI_AWVALID),
        .S_AXI_AWREADY      (S_AXI_AWREADY),
        .S_AXI_AWADDR       (S_AXI_AWADDR),
        .S_AXI_WDATA        (S_AXI_WDATA),
        .S_AXI_WVALID       (S_AXI_WVALID),
        .S_AXI_WREADY       (S_AXI_WREADY),
        .S_AXI_WSTRB        (S_AXI_WSTRB),
        .S_AXI_BRESP        (S_AXI_BRESP),
        .S_AXI_BVALID       (S_AXI_BVALID),
        .S_AXI_BREADY       (S_AXI_BREADY),
        .S_AXI_ARVALID      (S_AXI_ARVALID),
        .S_AXI_ARREADY      (S_AXI_ARREADY),
        .S_AXI_ARADDR       (S_AXI_ARADDR),
        .S_AXI_RDATA        (S_AXI_RDATA),
        .S_AXI_RRESP        (S_AXI_RRESP),
        .S_AXI_RVALID       (S_AXI_RVALID),
        .S_AXI_RREADY       (S_AXI_RREADY),
        .start              (start_o),
        .subfunc            (subfunc),              // 0 = F2W,1 = TRP
        .act_fmt            (),                     // 只有 FP16
        .wt_fmt             (wt_fmt),               // INT4 / FP16
        .out_fmt            (),
        .done_i             (wdma_done),
        .err_i              (1'b0),
        .berr_i             (bus_err_i),
        .done_o             (done_o),
        .start_ok_i         (start_ok),             // 见上面 start_ok
        .act_base           (act_base),
        .act_gstride        (act_gstride),
        .act_hstride        (act_hstride),
        .wt_base            (wt_base),
        .wt_gstride         (wt_gstride),
        .wt_hstride         (wt_hstride),
        .out_base           (out_base),
        .out_gstride        (out_gstride),
        .out_hstride        (out_hstride),
        .bias_base          (bias_base),
        .m                  (m),
        .k                  (k),
        .n                  (n),
        .heads              (heads),
        .act_per_wt_minus1  (act_per_wt_minus1),
        .out_scale          (out_scale),
        .gelu_en            (gelu_en),
        .bias_en            (bias_en)
    );

    assign working_o = abt_working | aw_working;
    assign wdma_done = abt_done | aw_done;

    gemm_ctrl_top #(.TOUT(TOUT), .S_DAT_BUF_LOG2BITS(S_DAT_BUF_LOG2BITS), .S_WT_BUF_LOG2BITS(S_WT_BUF_LOG2BITS), .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN), .GEMM_WT_RD_DW(GEMM_WT_RD_DW), .GEMM_WT_PREFETCH(GEMM_WT_PREFETCH)) u_ctrl_top (
        .clk                        (clk),
        .rst_n                      (rst_n),
        .abt_start                  (launch_i & (subfunc == 4'd1)),  // 子功能 1 abt
        .abt_working                (abt_working),
        .abt_wdma_done              (abt_done),
        .aw_start                   (launch_i & (subfunc == 4'd0)),  // 子功能 0 aw
        .aw_working                 (aw_working),
        .aw_wdma_done               (aw_done),
        .act_base                   (act_base),
        .act_gstride                (act_gstride),
        .act_hstride                (act_hstride),
        .wt_base                    (wt_base),
        .wt_gstride                 (wt_gstride),
        .wt_hstride                 (wt_hstride),
        .out_base                   (out_base),
        .out_gstride                (out_gstride),
        .out_hstride                (out_hstride),
        .bias_base                  (bias_base),
        .m                          (m),
        .k                          (k),
        .n                          (n),
        .heads                      (heads),
        .act_per_wt_minus1          (act_per_wt_minus1),
        .out_scale                  (out_scale),
        .gelu_en                    (gelu_en),
        .bias_en                    (bias_en),
        .int4_en                    (int4_en),
        .gemm2mcif_dat_rd_req_vld  (rd_req_vld),
        .gemm2mcif_dat_rd_req_rdy  (rd_req_rdy),
        .gemm2mcif_dat_rd_req_pkt  (rd_req_pkt),
        .mcif2gemm_dat_rd_resp_vld (rd_resp_vld),
        .mcif2gemm_dat_rd_resp_rdy (rd_resp_rdy),
        .mcif2gemm_dat_rd_resp_pkt (rd_resp_pkt),
        .gemm_dat_rd_fifo_pop      (rd_fifo_pop),
        .gemm2mcif_wt_rd_req_vld   (wt_req_vld),
        .gemm2mcif_wt_rd_req_rdy   (wt_req_rdy),
        .gemm2mcif_wt_rd_req_pkt   (wt_req_pkt),
        .mcif2gemm_wt_rd_resp_vld  (wt_resp_vld),
        .mcif2gemm_wt_rd_resp_rdy  (wt_resp_rdy),
        .mcif2gemm_wt_rd_resp_pkt  (wt_resp_pkt),
        .gemm_wt_rd_fifo_pop       (wt_fifo_pop),
        .gemm2mcif_wt2_rd_req_vld  (wt2_req_vld),
        .gemm2mcif_wt2_rd_req_rdy  (wt2_req_rdy),
        .gemm2mcif_wt2_rd_req_pkt  (wt2_req_pkt),
        .mcif2gemm_wt2_rd_resp_vld (wt2_resp_vld),
        .mcif2gemm_wt2_rd_resp_rdy (wt2_resp_rdy),
        .mcif2gemm_wt2_rd_resp_pkt (wt2_resp_pkt),
        .gemm_wt2_rd_fifo_pop      (wt2_fifo_pop),
        .gemm2mcif_wr_req_vld      (wr_req_vld),
        .gemm2mcif_wr_req_rdy      (wr_req_rdy),
        .gemm2mcif_wr_req_pkt      (wr_req_pkt),
        .gemm2mcif_wr_rsp_complete (wr_rsp_complete),
        .model_sw                   (model_sw),
        .mem4_wen                   (mem4_wen),
        .mem4_waddr                 (mem4_waddr),
        .mem4_wdata                 (mem4_wdata),
        .mem4_ren                   (mem4_ren),
        .mem4_raddr                 (mem4_raddr),
        .mem4_rdata                 (mem4_rdata),
        .mem5_wen                   (mem5_wen),
        .mem5_waddr                 (mem5_waddr),
        .mem5_wdata                 (mem5_wdata),
        .mem5_ren                   (mem5_ren),
        .mem5_raddr                 (mem5_raddr),
        .mem5_rdata                 (mem5_rdata)
    );
endmodule
