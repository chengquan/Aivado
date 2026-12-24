`include "POOL_defines.vh"
//-----------------------------------------------------------------
// pool_shell.v —— POOL(INT8 空间池化)算子的 AXI 壳,模块名 pool_shell。
//
//   谁例化它:平铺顶层 aivado_acc_flat*.v(实例名 u_pool;只覆盖 M_AXI_ID_WIDTH 和
//             M_AXI_DATA_WIDTH(`POOL_AXI_DAT_WIDTH),不覆盖 POOL_TOUT)。
//   它例化谁:u_csr : pool_csr(生成的寄存器文件)、u_pool : pool_top(算子核)、
//             u_mcif_rd : mcif_rd_1r、u_mcif_wr : mcif_wr_1w(公共的 MCIF→AXI4 master 桥,与其它算子同一种用法)。
//             顶层里本壳的实例和壳里 pool_top 的实例都叫 u_pool,层次路径是 …u_pool.u_pool.…
//
//   对外:
//     S_AXI_*   AXI4-Lite slave,寄存器表见 docs/csr/pool_csr.md。池化方式是 CTRL.subfunc(0 min / 1 max / 2 avg)。
//               子功能号 3 以上不起跑、置 err。
//     M_AXI_*   AXI4 master,数据宽 M_AXI_DATA_WIDTH = 8*POOL_TOUT:一拍 = 一个像素 = POOL_TOUT 个 INT8。
//               INCR;每个 burst 最多 16 拍(mcif 的 LEN 只有 4 位,壳里零扩展成 8 位);
//               ARID / AWID 恒 0(单口),读数据不看 RID(见 mcif_rd_1r.v 文件头)。
//     done_o    STATUS.done 的电平,给顶层的中断边沿检测。
//
//   参数:POOL_TOUT(每拍并行通道数;默认 `POOL_Tout,由 +define+POOL_T8/16/32 选)传给 pool_top;
//         M_AXI_DATA_WIDTH 必须等于 8*POOL_TOUT(pool_top 的数据口与 mcif 的数据口直连)。
//         平铺顶层在本壳的 M_AXI 外面接了 axi_width_resizer,由它适配到公共总线的宽度。
//
//   与 conv/convint8 壳不同:POOL 自带片上 ping-pong buffer,**不需要外部 mem 口**
//     (无 mem8/mem9),故 gen_acc_top/sysmemctrl 无需为 POOL 扩 SRAM 口 —— 集成更简单。
//-----------------------------------------------------------------
module pool_shell #
(
    parameter M_AXI_ID_WIDTH = 4,  // AXI ID 位宽;平铺顶层会覆盖
    // per-op 阵列并行度 Tout(照其它算子,可外部覆盖):默认 = pool 私有宏 `POOL_Tout
    //   (+define+POOL_T8/16/32 选 8/16/32,都不给 = 16)。平铺顶层不覆盖本参数,靠这个宏切档。
    //   POOL 与 convint8 的 Tout 一致时,算子间 DRAM 布局对齐,免 CPU 重排。
    parameter POOL_TOUT        = `POOL_Tout,                   // 每拍并行通道数;CNN bit 传 POOL_T32 → 32
    parameter M_AXI_DATA_WIDTH = `POOL_MAX_DAT_DW * POOL_TOUT  // = 8*POOL_TOUT:Tout=8→64, 16→128, 32→256
)
(
    input                                clk,            // 时钟
    input                                rst_n,          // 复位,低有效

    // -------- AXI4-Lite slave(控制)--------
    input wire                           S_AXI_AWVALID,  // 写地址有效
    output wire                          S_AXI_AWREADY,  // 写地址就绪
    input wire  [31:0]                   S_AXI_AWADDR,   // 窗口内偏移
    input wire  [31:0]                   S_AXI_WDATA,    // 写进寄存器的 32 位值
    input wire                           S_AXI_WVALID,   // 写数据有效
    output wire                          S_AXI_WREADY,   // 写数据就绪
    input wire  [3:0]                    S_AXI_WSTRB,    // 忽略(整 32bit 写)
    output wire [1:0]                    S_AXI_BRESP,    // 恒 OKAY
    output wire                          S_AXI_BVALID,   // 写响应有效
    input wire                           S_AXI_BREADY,   // 写响应通道:就绪
    input wire                           S_AXI_ARVALID,  // 读地址有效
    output wire                          S_AXI_ARREADY,  // 读地址就绪
    input wire  [31:0]                   S_AXI_ARADDR,   // 窗口内偏移
    output wire [31:0]                   S_AXI_RDATA,    // 读数据
    output wire [1:0]                    S_AXI_RRESP,    // 恒 OKAY
    output wire                          S_AXI_RVALID,   // 读数据有效
    input wire                           S_AXI_RREADY,   // 读数据通道:就绪

    // -------- AXI4-full master(数据)--------
    output      [M_AXI_ID_WIDTH-1:0]     M_AXI_AWID,     // 恒 0(单口)
    output      [32-1:0]                 M_AXI_AWADDR,   // 字节地址
    output      [7:0]                    M_AXI_AWLEN,    // 拍数−1;高 4 位恒 0(mcif 只给 4 位)
    output      [2:0]                    M_AXI_AWSIZE,   // = log2(每拍字节数),跟 M_AXI_DATA_WIDTH 走
    output      [1:0]                    M_AXI_AWBURST,  // 恒 2'b01(INCR)
    output                               M_AXI_AWLOCK,   // 恒 0
    output      [3:0]                    M_AXI_AWCACHE,  // 恒 4'b0010
    output      [2:0]                    M_AXI_AWPROT,   // 恒 0
    output      [3:0]                    M_AXI_AWQOS,    // 恒 0
    output                               M_AXI_AWVALID,  // 写地址通道:有效
    input                                M_AXI_AWREADY,  // 写地址通道:就绪
    output      [M_AXI_DATA_WIDTH-1:0]   M_AXI_WDATA,    // 一拍一个像素(POOL_TOUT 个 INT8)
    output      [M_AXI_DATA_WIDTH/8-1:0] M_AXI_WSTRB,    // 全 1
    output                               M_AXI_WLAST,    // 按本 burst 的 len 数拍给出
    output                               M_AXI_WVALID,   // 写数据通道:有效
    input                                M_AXI_WREADY,   // 写数据通道:就绪
    input       [M_AXI_ID_WIDTH-1:0]     M_AXI_BID,      // 不看
    input       [1:0]                    M_AXI_BRESP,    // [1] 为 1 进 bus_err
    input                                M_AXI_BVALID,   // 只用来回 BREADY,不参与 done
    output                               M_AXI_BREADY,   // 看到 BVALID 的下一拍给一拍
    output      [M_AXI_ID_WIDTH-1:0]     M_AXI_ARID,     // 恒 0(单口)
    output      [32-1:0]                 M_AXI_ARADDR,   // 字节地址
    output      [7:0]                    M_AXI_ARLEN,    // 拍数−1;高 4 位恒 0(mcif 只给 4 位)
    output      [2:0]                    M_AXI_ARSIZE,   // = log2(每拍字节数),跟 M_AXI_DATA_WIDTH 走
    output      [1:0]                    M_AXI_ARBURST,  // 恒 2'b01(INCR)
    output                               M_AXI_ARLOCK,   // 恒 0
    output      [3:0]                    M_AXI_ARCACHE,  // 恒 4'b0010
    output      [2:0]                    M_AXI_ARPROT,   // 恒 0
    output      [3:0]                    M_AXI_ARQOS,    // 恒 0
    output                               M_AXI_ARVALID,  // 读地址通道:有效
    input                                M_AXI_ARREADY,  // 读地址通道:就绪
    input       [M_AXI_ID_WIDTH-1:0]     M_AXI_RID,      // 不看
    input       [M_AXI_DATA_WIDTH-1:0]   M_AXI_RDATA,    // 一拍一个像素(POOL_TOUT 个 INT8)
    input       [1:0]                    M_AXI_RRESP,    // [1] 为 1 进 bus_err
    input                                M_AXI_RLAST,    // 不看
    input                                M_AXI_RVALID,   // 读数据通道:有效
    output                               M_AXI_RREADY,   // = 核的读数据 rdy

    output                               done_o          // STATUS.done 的电平
);

// 主口的读 / 写响应出错:R 或 B 握手那一拍 RESP[1] = 1(SLVERR / DECERR);busy 期间由 CSR 锁进 STATUS.berr。
wire bus_err = (M_AXI_RVALID & M_AXI_RREADY & M_AXI_RRESP[1]) | (M_AXI_BVALID & M_AXI_BREADY & M_AXI_BRESP[1]);
    localparam DW   = M_AXI_DATA_WIDTH;     // 8*POOL_TOUT

    // ---- 寄存器文件 ----
    wire        pool_start, pool_wdma_done;
    wire [3:0]  subfunc;
    wire [31:0] in_base, in_surface_stride, in_line_stride, out_base, out_surface_stride, out_line_stride;
    wire [15:0] ch_div_tout;
    wire [11:0] h_out, split_w_num, split_h_num;
    wire [11:0] first_width_in, middle_width_in, last_width_in, first_width_out, middle_width_out, last_width_out;
    wire [11:0] first_height_in, middle_height_in, last_height_in;
    wire [4:0]  first_1d_rd_num, middle_1d_rd_num, last_1d_rd_num, tin_factor;
    wire [3:0]  kx, sx, p_left, p_right, p_up, p_down, overlap_x, overlap_y;
    wire [8:0]  one_div_kxky;

    // 起跑检查(见 pool_csr.v 头注)。维度为 0 时对应的循环收不了尾;另有两块 ping-pong 缓冲的容量:
    //   1D 缓冲存一行输入(POOL_1D_DAT_IN_DEP 个像素),2D 缓冲存一个宽度块的「输入行数 × 输出列数」(POOL_2D_DAT_IN_DEP 个),
    //   写地址截位、多出来的盖掉前面的。只查用得到的块:split_w_num ≥ 2 才有 last、≥ 3 才有 middle,高度同理
    //   (用不到的那几个字段固件可能写 0 或别的,不查)。乘法打一拍(SPLIT / WIDTH / HEIGHT 和 CTRL 是分开的 AXI-Lite 写)。
    wire        use_w_last = (split_w_num >= 12'd2), use_w_mid = (split_w_num >= 12'd3);
    wire        use_h_last = (split_h_num >= 12'd2), use_h_mid = (split_h_num >= 12'd3);
    wire [11:0] w_in_a    = (use_w_last & (last_width_in > first_width_in)) ? last_width_in : first_width_in;
    wire [11:0] w_in_max  = (use_w_mid & (middle_width_in > w_in_a)) ? middle_width_in : w_in_a;
    wire [11:0] w_out_a   = (use_w_last & (last_width_out > first_width_out)) ? last_width_out : first_width_out;
    wire [11:0] w_out_max = (use_w_mid & (middle_width_out > w_out_a)) ? middle_width_out : w_out_a;
    wire [11:0] h_in_a    = (use_h_last & (last_height_in > first_height_in)) ? last_height_in : first_height_in;
    wire [11:0] h_in_max  = (use_h_mid & (middle_height_in > h_in_a)) ? middle_height_in : h_in_a;
    reg  [23:0] buf2d_need;                                                  // 最大的一个 2D 块要的项数
    always @(posedge clk)
        buf2d_need <= h_in_max * w_out_max;
    wire pool_start_ok = (ch_div_tout != 16'd0) & (h_out != 12'd0) & (split_w_num != 12'd0) & (split_h_num != 12'd0)
                       & (kx != 4'd0) & (sx != 4'd0)
                       & (first_width_in != 12'd0) & (first_width_out != 12'd0) & (first_height_in != 12'd0)
                       & (w_in_max <= `POOL_1D_DAT_IN_DEP) & (buf2d_need <= (`POOL_2D_DAT_IN_DEP));

    pool_csr u_csr (
        .clk                (clk),
        .start_ok_i   (pool_start_ok),  // 起跑检查,见 pool_csr.v 头注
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
        .start              (pool_start),
        .subfunc            (subfunc),       // 池化方式;只放行 0 / 1 / 2
        .act_fmt            (),              // 只支持 INT8
        .wt_fmt             (),
        .out_fmt            (),
        .done_i             (pool_wdma_done),
        .err_i              (1'b0),
        .berr_i             (bus_err),
        .done_o             (done_o),
        .in_base            (in_base),
        .in_surface_stride  (in_surface_stride),
        .in_line_stride     (in_line_stride),
        .out_base           (out_base),
        .out_surface_stride (out_surface_stride),
        .out_line_stride    (out_line_stride),
        .ch_div_tout        (ch_div_tout),
        .h_out              (h_out),
        .split_w_num        (split_w_num),
        .split_h_num        (split_h_num),
        .first_width_in     (first_width_in),
        .middle_width_in    (middle_width_in),
        .last_width_in      (last_width_in),
        .first_width_out    (first_width_out),
        .middle_width_out   (middle_width_out),
        .last_width_out     (last_width_out),
        .first_height_in    (first_height_in),
        .middle_height_in   (middle_height_in),
        .last_height_in     (last_height_in),
        .first_1d_rd_num    (first_1d_rd_num),
        .middle_1d_rd_num   (middle_1d_rd_num),
        .last_1d_rd_num     (last_1d_rd_num),
        .kx                 (kx),
        .sx                 (sx),
        .p_left             (p_left),
        .p_right            (p_right),
        .p_up               (p_up),
        .p_down             (p_down),
        .overlap_x          (overlap_x),
        .overlap_y          (overlap_y),
        .one_div_kxky       (one_div_kxky),
        .tin_factor         (tin_factor)
    );

    wire rd_req_vld, rd_req_rdy;  wire [`POOL_log2AXI_BURST_LEN+64-1:0] rd_req_pd;
    wire rd_resp_vld, rd_resp_rdy; wire [DW-1:0] rd_resp_pd; wire rd_fifo_pop;
    wire wr_req_vld, wr_req_rdy;  wire [2+`POOL_log2AXI_BURST_LEN+32+DW-1:0] wr_req_pd;
    wire wr_rsp_complete;

    pool_top #(.TOUT(POOL_TOUT), .LOG2_TOUT($clog2(POOL_TOUT))) u_pool(
        .acc_clk                       (clk),
        .rst_n                         (rst_n),
        .pool_start                    (pool_start),
        .pooling_method                (subfunc[1:0]),
        .feature_in_base_addr          (in_base),
        .feature_in_surface_stride_in  (in_surface_stride),
        .feature_in_line_stride_in     (in_line_stride),
        .feature_out_base_addr         (out_base),
        .feature_out_surface_stride_in (out_surface_stride),
        .feature_out_line_stride_in    (out_line_stride),
        .CH_in_div_Tout                (ch_div_tout[`POOL_log2_CH-$clog2(POOL_TOUT)-1:0]),
        .h_out                         (h_out),
        .split_w_num                   (split_w_num),
        .split_h_num                   (split_h_num),
        .first_width_in                (first_width_in),
        .middle_width_in               (middle_width_in),
        .last_width_in                 (last_width_in),
        .first_width_out               (first_width_out),
        .middle_width_out              (middle_width_out),
        .last_width_out                (last_width_out),
        .first_height_in               (first_height_in),
        .middle_height_in              (middle_height_in),
        .last_height_in                (last_height_in),
        .first_1D_rd_addr_max          (first_1d_rd_num),
        .middle_1D_rd_addr_max         (middle_1d_rd_num),
        .last_1D_rd_addr_max           (last_1d_rd_num),
        .Kx                            (kx),
        .Sx                            (sx),
        .P_left                        (p_left),
        .P_right                       (p_right),
        .P_up                          (p_up),
        .P_down                        (p_down),
        .overlap_x                     (overlap_x),
        .overlap_y                     (overlap_y),
        .One_div_KxKy                  (one_div_kxky),
        .Tin_factor                    (tin_factor),
        .pool2mcif_rd_req_vld (rd_req_vld),
        .pool2mcif_rd_req_rdy (rd_req_rdy),
        .pool2mcif_rd_req_pd (rd_req_pd),
        .mcif2pool_rd_resp_vld     (rd_resp_vld),
        .mcif2pool_rd_resp_rdy     (rd_resp_rdy),
        .mcif2pool_rd_resp_pd      (rd_resp_pd),
        .pool_rd_fifo_pop          (rd_fifo_pop),
        .pool2mcif_wr_req_vld      (wr_req_vld),
        .pool2mcif_wr_req_rdy      (wr_req_rdy),
        .pool2mcif_wr_req_pd       (wr_req_pd),
        .pool2mcif_wr_rsp_complete (wr_rsp_complete),
        .pool_wdma_done            (pool_wdma_done)
    );

    // ============================================================
    // 3) MCIF→AXI master 桥:公共的单读口 / 单写口。池化的突发最多 16 拍(L = `POOL_log2AXI_BURST_LEN = 4)、
    //    读 credit 16、命令 / 数据 FIFO 深 8。读写请求包都是标准格式({len, 基址, 偏移} / 命令包带基址字段),直接接。
    // ============================================================
    wire [`POOL_log2AXI_BURST_LEN-1:0] mcif_awlen, mcif_arlen;

    mcif_rd_1r #
    (
        .M_AXI_ID_WIDTH      (M_AXI_ID_WIDTH),
        .M_AXI_DATA_WIDTH    (DW),
        .LOG2_BURST_LEN      (`POOL_log2AXI_BURST_LEN),
        .CREDIT_NUM          (`POOL_MCIF_RD_CREDIT_NUM),
        .CREDIT_W            (`POOL_log2MCIF_RD_CREDIT_NUM + 1),
        .CMD_FIFO_DEPTH      (8),
        .LOG2_CMD_FIFO_DEPTH (3)
    ) u_mcif_rd
    (
        .clk          (clk),
        .rst_n        (rst_n),
        .rd_req_vld0  (rd_req_vld),
        .rd_req_rdy0  (rd_req_rdy),
        .rd_req_pkt0  (rd_req_pd),
        .rd_resp_vld0 (rd_resp_vld),
        .rd_resp_rdy0 (rd_resp_rdy),
        .rd_resp_pkt0 (rd_resp_pd),
        .rd_fifo_pop0 (rd_fifo_pop),

        .M_AXI_ARID    (M_AXI_ARID),
        .M_AXI_ARADDR  (M_AXI_ARADDR),
        .M_AXI_ARLEN   (mcif_arlen),
        .M_AXI_ARSIZE  (M_AXI_ARSIZE),
        .M_AXI_ARBURST (M_AXI_ARBURST),
        .M_AXI_ARLOCK  (M_AXI_ARLOCK),
        .M_AXI_ARCACHE (M_AXI_ARCACHE),
        .M_AXI_ARPROT  (M_AXI_ARPROT),
        .M_AXI_ARQOS   (M_AXI_ARQOS),
        .M_AXI_ARVALID (M_AXI_ARVALID),
        .M_AXI_ARREADY (M_AXI_ARREADY),
        .M_AXI_RID     (M_AXI_RID),
        .M_AXI_RDATA   (M_AXI_RDATA),
        .M_AXI_RRESP   (M_AXI_RRESP),
        .M_AXI_RLAST   (M_AXI_RLAST),
        .M_AXI_RVALID  (M_AXI_RVALID),
        .M_AXI_RREADY  (M_AXI_RREADY)
    );

    mcif_wr_1w #
    (
        .M_AXI_ID_WIDTH      (M_AXI_ID_WIDTH),
        .M_AXI_DATA_WIDTH    (DW),
        .LOG2_BURST_LEN      (`POOL_log2AXI_BURST_LEN),
        .CMD_FIFO_DEPTH      (8),
        .LOG2_CMD_FIFO_DEPTH (3),
        .DAT_FIFO_DEPTH      (8),
        .LOG2_DAT_FIFO_DEPTH (3)
    ) u_mcif_wr
    (
        .clk              (clk),
        .rst_n            (rst_n),
        .wr_req_vld0      (wr_req_vld),
        .wr_req_rdy0      (wr_req_rdy),
        .wr_req_pkt0      (wr_req_pd),
        .wr_rsp_complete0 (wr_rsp_complete),

        .M_AXI_AWID    (M_AXI_AWID),
        .M_AXI_AWADDR  (M_AXI_AWADDR),
        .M_AXI_AWLEN   (mcif_awlen),
        .M_AXI_AWSIZE  (M_AXI_AWSIZE),
        .M_AXI_AWBURST (M_AXI_AWBURST),
        .M_AXI_AWLOCK  (M_AXI_AWLOCK),
        .M_AXI_AWCACHE (M_AXI_AWCACHE),
        .M_AXI_AWPROT  (M_AXI_AWPROT),
        .M_AXI_AWQOS   (M_AXI_AWQOS),
        .M_AXI_AWVALID (M_AXI_AWVALID),
        .M_AXI_AWREADY (M_AXI_AWREADY),
        .M_AXI_WDATA   (M_AXI_WDATA),
        .M_AXI_WSTRB   (M_AXI_WSTRB),
        .M_AXI_WLAST   (M_AXI_WLAST),
        .M_AXI_WVALID  (M_AXI_WVALID),
        .M_AXI_WREADY  (M_AXI_WREADY),
        .M_AXI_BID     (M_AXI_BID),
        .M_AXI_BRESP   (M_AXI_BRESP),
        .M_AXI_BVALID  (M_AXI_BVALID),
        .M_AXI_BREADY  (M_AXI_BREADY)
    );

    // mcif 的 AWLEN/ARLEN 是 `POOL_log2AXI_BURST_LEN 位(4),本壳对外 AXI 用 8 位 → 零扩展
    assign M_AXI_AWLEN = {{(8-`POOL_log2AXI_BURST_LEN){1'b0}}, mcif_awlen};
    assign M_AXI_ARLEN = {{(8-`POOL_log2AXI_BURST_LEN){1'b0}}, mcif_arlen};

endmodule
