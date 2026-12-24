`include "ELEM_defines.vh"
`include "acc_dbg.vh"
//=================================================================
// elem_ctrl_top.v —— 模块 elem_ctrl_top:逐元素子功能的顶层。
//
//   做什么:从 DDR 读两张同形状的 FP16 特征图 A、B,逐元素运算,写回 DDR。
//     一拍 AXI 数据 = 1 个像素 × TOUT 个通道(每通道一个 FP16)。
//     遍历顺序:通道组(0..n_groups-1)→ 行(0..rows-1)→ 行内突发(每行 t 拍,按 AXI_BURST_LEN 切)。
//     读侧每个突发先读 A 再读 B(同一偏移、不同基址),输出形状与输入相同。
//
//   elem_mode = CTRL.subfunc[2:0]:
//     0  a + b        1  a - b        2  a × b
//     3  lut(a) × b   —— A 先过 elem_silu_shim 的 64K 查表(SiLU 表);定义 ELEM_GELU 时表换成 GELU,
//                        且输出只是 lut(a),不乘 b(B 仍然照读)
//     4..7 只有定义 ELEM_VLA 才有意义:4  a×(1+s)+t   5  a + b×s   6  ReLU(a)   7  a×(1+b)
//          s、t 是 mode.bcast 里的两个 FP16 标量,广播到所有通道。没定义 ELEM_VLA 时 4、5 当加法、6、7 当乘法。
//
//   谁例化它:elem_shell(实例名 u_ctrl_top)。
//   它例化:  common_dma_rd u_rdma    发读命令(A、B 交替)
//            elem_dat2buf u_dat2buf  收数、配对、运算
//            common_misc_hs_fifo  u_fifo_cal_in  运算结果 → 写 DMA 的 FIFO,深 Elementwise_credit_cnt(3)
//            common_dma_wr        u_wdma        写回
//
//   接口:
//     elem_start         1 拍脉冲,启动一次运算;同时启动 rdma / elem_dat2buf / wdma 三个模块。
//     elem_working       start 置位、elem_wdma_done 清零。common_mcif_share 用它把 MCIF 切给本模块。
//     elem_wdma_done     = 写口的 wr_rsp_complete(最后一个写突发的最后一拍数据握手)。
//     elem_mode … bc_t       elem_csr 的字段(含义见 docs/csr/elem_csr.md);bc_s / bc_t 只在 ELEM_VLA 时用。
//     elem2mcif_* / mcif2elem_*  MCIF 读命令 / 读响应 / 写口,握手规则与包格式见 common_mcif_share.v 头注。
//
//   反压:u_fifo_cal_in 的 data_in_rdy 没有接。不溢出靠 credit:elem_dat2buf 每收一拍 B 用掉一个 credit,
//         wdma 从 FIFO 取走一拍(credit_vld)还一个,credit 上限 = FIFO 深度。
//
//=================================================================

module elem_ctrl_top
#(
    parameter TOUT                        = 16,                         // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    parameter LOG2_TOUT                   = $clog2(TOUT),                  // log2(TOUT);除以 TOUT 都写成右移它
    parameter AXI_DW                      = `MAX_DAT_DW * TOUT * `Tb,      // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter Elementwise_credit_cnt      = `Elementwise_credit_cnt,       // 结果 FIFO u_fifo_cal_in 的深度 = credit 上限(3)
    parameter MAX_DAT_DW                  = `MAX_DAT_DW,                   // 一个数据元素的位宽(FP16 = 16)
    parameter Tb                          = `Tb,                           // 恒 1(宏 `Tb),只出现在位宽式子里
    parameter log2_AXI_BURST_LEN          = `log2_AXI_BURST_LEN,           // 突发长度的 log2,也是包里「拍数-1」字段的位宽
    parameter log2_Elementwise_credit_cnt = `log2_Elementwise_credit_cnt,  // u_fifo_cal_in 的地址位宽
    parameter log2_Matrix_ch              = `log2_Matrix_ch,               // 借 Matrix 的宏(16);n_groups 取它 - LOG2_TOUT 位
    parameter log2_Matrix_pixel           = `log2_Matrix_pixel             // 借 Matrix 的宏(16);rows / t 取这么多位
)
(
    input                                           clk,                          // 时钟
    input                                           rst_n,                        // 复位,低有效

    // from CSR
    input                                           elem_start,                // 1 拍脉冲(common_mcif_share 放行后),同时启动 rdma / elem_dat2buf / wdma
    output reg                                      elem_working,              // start 置 1、elem_wdma_done 清 0;common_mcif_share 用它分 MCIF
    output                                          elem_wdma_done,            // = 写口 wr_rsp_complete:最后一个写突发的最后一拍 W 握手

    input      [2:0]                                elem_mode,                    // CTRL.subfunc[2:0]:运算选择,见文件头(0..3 原有;ELEM_VLA 时 4 = AdaLN 调制、5 = 门控残差、6 = ReLU、7 = per-channel scale)
    input      [31:0]                               a_base,                       // addr:A 的字节基址
    input      [31:0]                               b_base,                       // addr:B 的字节基址(任何子功能都读)
    input      [31:0]                               out_base,                     // addr:结果的字节基址
    input      [31:0]                               in_gstride,                   // addr:A、B 相邻通道组的字节距离
    input      [31:0]                               in_rstride,                   // addr:A、B 相邻两行的字节距离
    input      [31:0]                               out_gstride,                  // addr:输出相邻通道组的字节距离
    input      [31:0]                               out_rstride,                  // addr:输出相邻两行的字节距离
    input      [19:0]                               n,                            // shape:通道数;组数 ⌈n/TOUT⌉ 由这里算(shell 已拦下放不进 16 位的 n)
    input      [15:0]                               rows,                         // shape:行数
    input      [15:0]                               t,                            // shape:每行的 token 数 = 每行拍数
    input      [15:0]                               bc_s,                         // mode.bcast:标量 s(FP16),只在 ELEM_VLA 时用
    input      [15:0]                               bc_t,                         // mode.bcast:标量 t(FP16),只在 ELEM_VLA 时用

    // rd CMD to MCIF
    output                                          elem2mcif_rd_req_vld,      // = rdma 的 working,start 后一直举着
    input                                           elem2mcif_rd_req_rdy,      // MCIF 读请求:就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0]       elem2mcif_rd_req_pkt,      // {拍数-1, 基址[31:0], 偏移[31:0]},ARADDR = 基址 + 偏移(字节);每个突发先 A 后 B
    // rd response from MCIF
    input                                           mcif2elem_rd_resp_vld,     // MCIF 读响应(数据):有效
    output                                          mcif2elem_rd_resp_rdy,     // A 突发 = working;B 突发还要 credit 不为 0(mode 3 再等查表)
    input      [AXI_DW-1:0]                         mcif2elem_rd_resp_pkt,     // 一拍 = 1 个像素 × TOUT 个通道的 FP16;先整个 A 突发再整个 B 突发
    output                                          elem2mcif_rd_fifo_pop,     // 读响应握手那拍为 1,MCIF 据此归还 1 个读 credit

    // write path to MCIF
    output                                          elem2mcif_wr_req_vld,      // MCIF 写请求(命令 / 数据):有效
    input                                           elem2mcif_wr_req_rdy,      // MCIF 写请求(命令 / 数据):就绪
    output     [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] elem2mcif_wr_req_pkt,      // 最高位 1 = 命令 {1, 0…, 基址, nonposted, 拍数-1, 偏移},0 = 数据 {0…, 一拍数据}
    input                                           elem2mcif_wr_rsp_complete  // nonposted 突发最后一拍 W 握手的单拍脉冲(不是 B 响应)
);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        elem_working <= 1'b0;
    else
        if (elem_start)
            elem_working <= 1'b1;
        else
            if (elem_wdma_done)
                elem_working <= 1'b0;
//////////////////////////////////////////

`ifdef ELEM_VLA
// VLA 广播参数:mode.bcast 给出 scale/shift(或 gate)的 FP16 对(低半字 s、高半字 t),按 lane 复制。
//   现阶段用"全 lane 同值"的标量广播(AdaLN 的 scale/shift 在 per-token 广播语义下
//   对同一通道是常数);若要 per-lane 不同值,后续走 DMA 载入向量。
wire [16-1:0]                 bc_s_scalar = bc_s;  // scale (mode4) / gate (mode5)
wire [16-1:0]                 bc_t_scalar = bc_t;  // shift (mode4)
wire [MAX_DAT_DW*TOUT*Tb-1:0] bc_s_bus = {(TOUT*Tb){bc_s_scalar}};
wire [MAX_DAT_DW*TOUT*Tb-1:0] bc_t_bus = {(TOUT*Tb){bc_t_scalar}};
`endif
// 通道片数 n_groups = ⌈n / TOUT⌉,宽 log2_Matrix_ch 位(16 位),与计数器 chin、elem_dat2buf / _rdma / _wdma 的同名端口同宽。
//   不能按 log2_Matrix_ch − LOG2_TOUT 位截:片数的高位一丢,9496 片会当成 1304 片(后面的片不算不写),
//   4096 片当成 0 片(「chin == n_groups − 1」永远不成立,op 不结束、一直往后读写)。
//   Qwen 词表 151936 个通道 = 9496 片,正需要这个宽度。对拍:formal/cosim/run_elem.sh 2 / 6 / 7(9496 / 4096 / 4097 片);
//   模型:formal/AivadoFormal/Elementwise.lean 的 ewSlices。
//   Softmax、LayerNorm、通道池化的通道组数字段是同一种写法、同样的位宽(各自的 *_CTRL_TOP.v),那三处没有单独仿真。
//   软件写通道数 n(20 位),组数在这里算;放不进 16 位的 n(> 1,048,560)在 elem_shell 起跑时拒绝。
wire [20:0]                  n_plus = {1'b0, n} + (TOUT - 1);
wire [log2_Matrix_ch-1:0]    n_groups = n_plus[log2_Matrix_ch+LOG2_TOUT-1:LOG2_TOUT];


// 读命令:公共读 DMA,四层(内 → 外):A / B 两相(第二相偏移 + (B 基址 - A 基址),即读 B 的同一段)→ 行内突发 → 行 → 通道片。
//   每个突发先 A 后 B,两条命令偏移相同、基址不同(B 的那条基址字段用 A 基址、差值进偏移,ARADDR 不变)。⚠ 没有 mode 输入:任何 mode 都读 B,B 基址必须指向可读的地址。
common_dma_rd #(
    .LEN_W     (log2_AXI_BURST_LEN),
    .PIX_BYTES (MAX_DAT_DW * TOUT * Tb / 8),
    .NLVL      (4),
    .BLVL      (1),
    .CW        (16)
) u_rdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (elem_start),
    .busy       (),
    .base       (a_base),
    .lvl_n      ({n_groups, rows, t, 16'd2}),
    .lvl_stride ({in_gstride, in_rstride, 32'd0, b_base - a_base}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .rd_req_vld (elem2mcif_rd_req_vld),
    .rd_req_rdy (elem2mcif_rd_req_rdy),
    .rd_req_pkt (elem2mcif_rd_req_pkt),
    .done       ()
);

wire                          dat2wdma_vld;
wire [MAX_DAT_DW*TOUT*Tb-1:0] dat2wdma;
wire                          dat2wdma_rdy;
wire                          credit_vld = dat2wdma_vld & dat2wdma_rdy;
// 探针:op_elem 顶层状态(是否卡 wdma 写)
`ACC_DBG_PROBE wire dbg_elemTopWorking = elem_working;
`ACC_DBG_PROBE wire dbg_elemDat2wdmaVld = dat2wdma_vld;
`ACC_DBG_PROBE wire dbg_elemDat2wdmaRdy = dat2wdma_rdy;
`ACC_DBG_PROBE wire dbg_elemRdReqVld    = elem2mcif_rd_req_vld;
`ACC_DBG_PROBE wire dbg_elemRdReqRdy    = elem2mcif_rd_req_rdy;
`ACC_DBG_PROBE wire dbg_elemWrReqVld    = elem2mcif_wr_req_vld;
`ACC_DBG_PROBE wire dbg_elemWrReqRdy    = elem2mcif_wr_req_rdy;

wire                          out_dat_vld;
wire [MAX_DAT_DW*TOUT*Tb-1:0] out_dat;
elem_dat2buf #(
    .TOUT                   (TOUT),
    .Elementwise_credit_cnt (Elementwise_credit_cnt),
    .MAX_DAT_DW             (MAX_DAT_DW),
    .Tb                     (Tb),
    .log2_AXI_BURST_LEN     (log2_AXI_BURST_LEN)
) u_dat2buf
(
    .clk                      (clk),
    .rst_n                    (rst_n),

    // from CSR
    .start                    (elem_start),
    .elem_mode             (elem_mode),
`ifdef ELEM_VLA
    .bc_s                     (bc_s_bus),
    .bc_t                     (bc_t_bus),
`endif
    .t                      (t),
    .rows                      (rows),
    .n_groups            (n_groups),
    .credit_vld               (credit_vld),

    .mcif2elem_rd_resp_vld (mcif2elem_rd_resp_vld),
    .mcif2elem_rd_resp_pkt (mcif2elem_rd_resp_pkt),
    .mcif2elem_rd_resp_rdy (mcif2elem_rd_resp_rdy),
    .elem2mcif_rd_fifo_pop (elem2mcif_rd_fifo_pop),

    .out_dat_vld      (out_dat_vld),
    .out_dat          (out_dat)
);

common_misc_hs_fifo #
(
    .DATA_WIDTH      (AXI_DW),
    .FIFO_DEPTH      (Elementwise_credit_cnt),
    .log2_FIFO_DEPTH (log2_Elementwise_credit_cnt)
)u_fifo_cal_in
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (out_dat_vld),
    .data_in      (out_dat),
    .data_in_rdy  (),

    .data_out_vld (dat2wdma_vld),
    .data_out     (dat2wdma),
    .data_out_rdy (dat2wdma_rdy)
);


// 写回:公共写 DMA,三层(内 → 外):行内突发 → 行 → 通道片,形状与输入相同。
//   elem_wdma_done 取 MCIF 的 wr_rsp_complete(最后一条命令带 nonposted,写响应回来才算完)。
common_dma_wr #(
    .AXI_DW    (MAX_DAT_DW * TOUT * Tb),
    .LEN_W     (log2_AXI_BURST_LEN),
    .NLVL      (3),
    .BLVL      (0),
    .CW        (16)
) u_wdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (elem_start),
    .busy       (),
    .base       (out_base),
    .lvl_n      ({n_groups, rows, t}),
    .lvl_stride ({out_gstride, out_rstride, 32'd0}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .dat_in_vld (dat2wdma_vld),
    .dat_in_rdy (dat2wdma_rdy),
    .dat_in_dat (dat2wdma),
    .wr_req_vld (elem2mcif_wr_req_vld),
    .wr_req_rdy (elem2mcif_wr_req_rdy),
    .wr_req_pkt (elem2mcif_wr_req_pkt),
    .done       ()
);
assign elem_wdma_done = elem2mcif_wr_rsp_complete;

endmodule
