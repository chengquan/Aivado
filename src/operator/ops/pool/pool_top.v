`include "POOL_defines.vh"

//=================================================================
// pool_top —— POOL 算子核的顶层,纯连线(本文件没有任何逻辑)。
//
//   谁例化它:pool_shell(pool_shell.v,实例 u_pool)。
//   它例化谁:
//     pool_rdma    读命令发生器:只发 {len, addr},不碰读数据
//     pool_1d_top  沿宽度做一维池化(窗口 Kx):mcif 读数据 → pool_1D_out_*
//     pool_2d_top  沿高度做一维池化(窗口 = 每个高度 tile 的行数)+ avg 缩放 + 截位:pool_1D_out_* → pool_2D_out_*
//     pool_wdma    写命令 + 写数据打包;done 的来源
//
//   数据流:DRAM →(mcif 读口)→ pool_1d_top → pool_2d_top → pool_wdma →(mcif 写口)→ DRAM
//     没有集中的状态机:pool_start 一拍脉冲同时启动 rdma、1D、2D、wdma,各级之间只靠 vld/rdy,
//     各自按 CSR 的切分参数数完「通道组 ⊃ 高度 tile ⊃ 宽度 tile ⊃ 行 / 列」后自己停。
//
//   寄存器文件 pool_csr 在 pool_shell 里,本模块只收它给的启动脉冲和配置字段;与寄存器文件同一个时钟,没有跨域
//     (平铺顶层的 csb_clk 和 acc_clk 是同一个时钟)。
//
//   接口:
//     pool_start / pooling_method / 各配置字段   来自 pool_csr,字段含义见 docs/csr/pool_csr.md。
//     pool2mcif_rd_req_*              读命令 {len[`POOL_log2AXI_BURST_LEN], addr[32]},len = 拍数−1。
//     mcif2pool_rd_resp_*             读数据:一拍 = 一个像素 = TOUT 个 INT8。
//     pool_rd_fifo_pop                每收下一拍读数据给一个脉冲(mcif 读口据此归还一个 credit)。
//     pool2mcif_wr_req_*              写包:命令包与数据包共用一路,格式见 pool_wdma.v。
//     pool2mcif_wr_rsp_complete       整幅图最后一个写 burst 结束的脉冲(来自 pool_shell 里的 mcif_wr_1w,见那里的 ⚠)。
//     pool_wdma_done                  一拍:整幅图写完,接 pool_csr 的 done_i。
//
//   参数:TOUT = 每拍并行通道数(= 一个像素的字节数),LOG2_TOUT = log2(TOUT);传给各子模块。
//
//   目录:1. 级间连线  2. pool_rdma  3. pool_1d_top  4. pool_2d_top  5. pool_wdma
//=================================================================
module pool_top
#(
    parameter TOUT      = `POOL_Tout,     // 每拍并行通道数(= 一个像素的字节数),pool_shell 传 POOL_TOUT
    parameter LOG2_TOUT = `POOL_log2Tout  // log2(TOUT),pool_shell 用 $clog2 算好传下
)
(
    input                                 acc_clk,                                    // 时钟
    input                                 rst_n,                                      // 复位,低有效

    // ---- 来自 pool_csr(pool_shell 里)的启动与配置,字段含义见 docs/csr/pool_csr.md ----
    input                                 pool_start,                                 // 一拍脉冲,同时启动 rdma / 1D / 2D / wdma
    input  [1:0]                          pooling_method,                             // CTRL.subfunc:0 min / 1 max / 2 avg
    input  [31:0]                         feature_in_base_addr,                       // addr.in_base
    input  [31:0]                         feature_in_surface_stride_in,               // addr.in_surface_stride
    input  [31:0]                         feature_in_line_stride_in,                  // addr.in_line_stride
    input  [31:0]                         feature_out_base_addr,                      // addr.out_base
    input  [31:0]                         feature_out_surface_stride_in,              // addr.out_surface_stride
    input  [31:0]                         feature_out_line_stride_in,                 // addr.out_line_stride
    input  [`POOL_log2_CH-LOG2_TOUT-1:0]    CH_in_div_Tout,                             // shape.ch_div_tout = ceil(ch_in / TOUT)
    input  [`POOL_log2_H-1:0]               h_out,                                      // shape.h_out
    input  [`POOL_log2_W-1:0]               split_w_num,                                // shape.split:宽度方向切几块
    input  [`POOL_log2_H-1:0]               split_h_num,                                // shape.split:高度方向切几块
    input  [`POOL_log2_W-1:0]               first_width_in,                             // shape.width_in / last_width_in:首 / 中 / 末块的输入宽
    input  [`POOL_log2_W-1:0]               middle_width_in,
    input  [`POOL_log2_W-1:0]               last_width_in,
    input  [`POOL_log2_W-1:0]               first_width_out,                            // shape.width_out / last_width_out:首 / 中 / 末块的输出宽
    input  [`POOL_log2_W-1:0]               middle_width_out,
    input  [`POOL_log2_W-1:0]               last_width_out,
    input  [`POOL_log2_H-1:0]               first_height_in,                            // shape.height_in / last_height_in:首 / 中 / 末块的输入高
    input  [`POOL_log2_H-1:0]               middle_height_in,
    input  [`POOL_log2_H-1:0]               last_height_in,
    input  [`POOL_log2_1D_DAT_IN_DEP:0] first_1D_rd_addr_max,                      // shape.rd1d:一行输入从 1D 缓冲读几次(名字里的 addr_max 是历史叫法)
    input  [`POOL_log2_1D_DAT_IN_DEP:0] middle_1D_rd_addr_max,
    input  [`POOL_log2_1D_DAT_IN_DEP:0] last_1D_rd_addr_max,
    input  [`POOL_log2_K-1:0]               Kx,                                         // shape.kernel
    input  [`POOL_log2_S-1:0]               Sx,
    input  [`POOL_log2_P-1:0]               P_left,                                     // shape.pad
    input  [`POOL_log2_P-1:0]               P_right,
    input  [`POOL_log2_P-1:0]               P_up,
    input  [`POOL_log2_P-1:0]               P_down,
    input  [`POOL_log2_K-1:0]               overlap_x,                                  // shape.overlap
    input  [`POOL_log2_K-1:0]               overlap_y,
    input  [`POOL_MAX_DAT_DW:0]             One_div_KxKy,                               // mode.avg_recip
    input  [4:0]                          Tin_factor,                                 // mode.out_bits:1 = 8 bit,2 = 4 bit,4 = 2 bit,其它 = 1 bit

    // rd CMD to MCIF
    output                                pool2mcif_rd_req_vld,                       // = pool_rdma_working,start 下一拍起到最后一个命令握手
    input                                 pool2mcif_rd_req_rdy,                       // MCIF 读请求:就绪
    output [`POOL_log2AXI_BURST_LEN+64-1:0] pool2mcif_rd_req_pd,                        // 读命令 {len = 拍数−1, 基址[31:0], 偏移[31:0]}

    // rd response from MCIF
    input                                 mcif2pool_rd_resp_vld,                      // MCIF 读响应(数据):有效
    output                                mcif2pool_rd_resp_rdy,                      // = 两个 1D 缓冲 wr_rdy 的「或」
    input  [`POOL_MAX_DAT_DW*TOUT-1:0]      mcif2pool_rd_resp_pd,                       // 读数据,一拍一个像素(TOUT 个 INT8)
    output                                pool_rd_fifo_pop,                           // 每收下一拍读数据给一个脉冲,还 mcif 读口一个 credit

    // write path to MCIF
    output                                pool2mcif_wr_req_vld,                       // cmd 态:= working;dat 态:= pool_2D_out_vld
    input                                 pool2mcif_wr_req_rdy,                       // MCIF 写请求(命令 / 数据):就绪
    output [2+`POOL_log2AXI_BURST_LEN+32+`POOL_MAX_DAT_DW*TOUT-1:0] pool2mcif_wr_req_pd,  // 命令包 {1, 0…, 基址[31:0], nonposted, len[3:0], 偏移[31:0]};数据包 {0…, 像素}
    input                                 pool2mcif_wr_rsp_complete,                  // 脉冲:整幅图最后一个写 burst 的 WLAST 握手

    output                                pool_wdma_done                              // 一拍:整幅图写完,接 pool_csr 的 done_i
);

//=== 1. 级间连线 ===================================================
// pool_1d_top → pool_2d_top(每通道 `POOL_MAX_DAT_DW+`POOL_log2_K 位)
wire                                        pool_1D_out_vld;
wire                                        pool_1D_out_rdy;
wire [TOUT*(`POOL_MAX_DAT_DW+`POOL_log2_K)-1:0] pool_1D_out_pd;

// dat to wdma
wire                           pool_2D_out_vld;
wire                           pool_2D_out_rdy;
wire [`POOL_MAX_DAT_DW*TOUT-1:0] pool_2D_out_pd;

//=== 2. pool_rdma:读命令 ===================================
pool_rdma #(.TOUT(TOUT), .LOG2_TOUT(LOG2_TOUT)) u_rdma
(
    .clk                          (acc_clk),
    .rst_n                        (rst_n),

    // from CSR
    .start                        (pool_start),
    .feature_in_base_addr         (feature_in_base_addr),
    .feature_in_surface_stride_in (feature_in_surface_stride_in),
    .feature_in_line_stride_in    (feature_in_line_stride_in),
    .CH_in_div_Tout               (CH_in_div_Tout),  // ceil(ch_in/Tout)
    .split_w_num                  (split_w_num),
    .first_width_in               (first_width_in),
    .middle_width_in              (middle_width_in),
    .last_width_in                (last_width_in),

    .split_h_num                  (split_h_num),
    .first_height_in              (first_height_in),
    .middle_height_in             (middle_height_in),
    .last_height_in               (last_height_in),

    .overlap_x                    (overlap_x),
    .overlap_y                    (overlap_y),

    // rd CMD to MCIF
    .pool2mcif_rd_req_vld         (pool2mcif_rd_req_vld),
    .pool2mcif_rd_req_pd          (pool2mcif_rd_req_pd),
    .pool2mcif_rd_req_rdy         (pool2mcif_rd_req_rdy)

);

//=== 3. pool_1d_top:宽度方向 ===============================
pool_1d_top #(.TOUT(TOUT), .LOG2_TOUT(LOG2_TOUT)) u_1d_top
(
    .clk                   (acc_clk),
    .rst_n                 (rst_n),
    .start                 (pool_start),

    .pooling_method        (pooling_method),
    .Kx                    (Kx),
    .Sx                    (Sx),
    .P_left                (P_left),
    .P_right               (P_right),
    .split_w_num           (split_w_num),
    .first_width_in        (first_width_in),
    .middle_width_in       (middle_width_in),
    .last_width_in         (last_width_in),
    .CH_in_div_Tout        (CH_in_div_Tout),

    .first_width_out       (first_width_out),
    .middle_width_out      (middle_width_out),
    .last_width_out        (last_width_out),
    .split_h_num           (split_h_num),
    .first_height_in       (first_height_in),
    .middle_height_in      (middle_height_in),
    .last_height_in        (last_height_in),
    .first_1D_rd_addr_max  (first_1D_rd_addr_max),
    .middle_1D_rd_addr_max (middle_1D_rd_addr_max),
    .last_1D_rd_addr_max   (last_1D_rd_addr_max),

    // 读数据(来自 mcif 读口)
    .mcif2pool_rd_resp_vld (mcif2pool_rd_resp_vld),
    .mcif2pool_rd_resp_pd  (mcif2pool_rd_resp_pd),
    .mcif2pool_rd_resp_rdy (mcif2pool_rd_resp_rdy),
    .pool_rd_fifo_pop      (pool_rd_fifo_pop),

    // dat to core_2D
    .pool_1D_out_vld       (pool_1D_out_vld),
    .pool_1D_out_rdy       (pool_1D_out_rdy),
    .pool_1D_out_pd        (pool_1D_out_pd)
);

//=== 4. pool_2d_top:高度方向 + 缩放 + 截位 =================
pool_2d_top #(.TOUT(TOUT), .LOG2_TOUT(LOG2_TOUT)) u_2d_top
(
    .clk              (acc_clk),
    .rst_n            (rst_n),
    .start            (pool_start),
    .Tin_factor       (Tin_factor),

    // from CSR
    .P_up             (P_up),
    .P_down           (P_down),
    .split_w_num      (split_w_num),
    .CH_in_div_Tout   (CH_in_div_Tout),  // ceil(ch_in/Tout)
    .pooling_method   (pooling_method),
    .first_width_out  (first_width_out),
    .middle_width_out (middle_width_out),
    .last_width_out   (last_width_out),

    .One_div_KxKy     (One_div_KxKy),
    .split_h_num      (split_h_num),
    .first_height_in  (first_height_in),
    .middle_height_in (middle_height_in),
    .last_height_in   (last_height_in),

    // dat from core_1D
    .pool_1D_out_vld  (pool_1D_out_vld),
    .pool_1D_out_rdy  (pool_1D_out_rdy),
    .pool_1D_out_pd   (pool_1D_out_pd),

    // dat to wdma
    .pool_2D_out_vld  (pool_2D_out_vld),
    .pool_2D_out_rdy  (pool_2D_out_rdy),
    .pool_2D_out_pd   (pool_2D_out_pd)
);


//=== 5. pool_wdma:写命令 + 写数据 ==========================
pool_wdma #(.TOUT(TOUT), .LOG2_TOUT(LOG2_TOUT)) u_wdma
(
    .clk                           (acc_clk),
    .rst_n                         (rst_n),

    // from CSR
    .start                         (pool_start),
    .feature_out_base_addr         (feature_out_base_addr),
    .feature_out_surface_stride_in (feature_out_surface_stride_in),
    .feature_out_line_stride_in    (feature_out_line_stride_in),
    .CH_in_div_Tout                (CH_in_div_Tout),  // ceil(ch_in/Tout)
    .Hout                          (h_out),
    .split_w_num                   (split_w_num),
    .first_width_out               (first_width_out),
    .middle_width_out              (middle_width_out),
    .last_width_out                (last_width_out),

    // to CSR
    .done                          (pool_wdma_done),

    // dat from core_2D
    .pool_2D_out_vld               (pool_2D_out_vld),
    .pool_2D_out_rdy               (pool_2D_out_rdy),
    .pool_2D_out_pd                (pool_2D_out_pd),

    // write path to MCIF
    .pool2mcif_wr_req_vld          (pool2mcif_wr_req_vld),
    .pool2mcif_wr_req_rdy          (pool2mcif_wr_req_rdy),
    .pool2mcif_wr_req_pd           (pool2mcif_wr_req_pd),
    .pool2mcif_wr_rsp_complete     (pool2mcif_wr_rsp_complete)
);

endmodule
