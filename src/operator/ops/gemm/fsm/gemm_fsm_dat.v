`include "MATRIX_defines.vh"
`include "acc_dbg.vh"

//=================================================================
// gemm_fsm_dat —— 激活读循环:按阵列的计算次序,每次读握手向 DAT BUF 要 A 的一行的一个 k 组(TOUT 个 FP16)。
//   上级:gemm_top(实例 u_fsm_dat)。下级:common_misc_vld_shift u_side_delay(旁带延 s_TOTAL_BUF_RD_LATENCY 拍)。
//   主要参数:TOUT(一个 m 块的行数,也是一个 k 组的元素数)、s_TOTAL_BUF_RD_LATENCY(读握手到 BUF2MAC_dat 的拍数,= 4)。
//
//   算的是 C[M,N] = A[M,K]·B[K,N]。K、N 按 TOUT 分组(k 组、n 组),M 按 TOUT 分块(m 块,最后一块可以不满)。
//   循环(内 → 外),每次读握手最内层走一步:
//     row(块内行,0..row_max)→ k_grp(0..K_grps-1)→ m_tile(0..M_tiles-1)→ n_grp(0..N_grps-1)。
//   「一遍」= 一个 (m 块, k 组) 的 row 循环。累加器按块内行号寻址,一个 m 块的 K_grps 遍加完,就是 C 的这几行 × 一个 n 组。
//   n 组在最外层:WT BUF 只需放当前 n 组的权重(gemm_fsm_wt 按同样的次序读),输出也按 n 组连续写回。
//   读的行号 m 是寄存器:块内逐行 +1;一遍读完回到本块首行 m_base 再读下一个 k 组;一块读完 m_base 跟到下一块首行
//     (= m_tile·TOUT,不做乘法);一个 n 组读完回到 0。DAT BUF 行地址 k_grp·M + m 由 gemm_dat_buf_ctrl 算。
//     m 用寄存器而不是 m_base + row 的组合和:rd_dat_m 进 gemm_buf_dat_ack 的比较器、再回到本模块的计数使能,路径上不要加法器。
//
//   握手:rd_dat_vld = working(start 置位,done 清);rdy 由 gemm_buf 给(该行已装载且节流放行)。
//     done = 最后一次读握手那一拍(组合)。start 同拍把全部计数器清零。
//   给 BUF 的组合旁带:
//     k_last_comb        电平:当前这一遍是最后一个 k 组 → 这一遍的每次读都会让累加器产出 C 的一行;
//     rd_pass_last_comb  一遍最后一行的读握手。
//   给阵列的旁带(延 s_TOTAL_BUF_RD_LATENCY 拍,与 BUF2MAC_dat 同拍):k_last、pass_first(一遍的第一行)、
//     pass_last(一遍的最后一行)、tile_last(m 块最后一遍的最后一行;累加器下一行起从 0 加)。
//   这个读次序与地址就是 formal/AivadoFormal/GemmSched.lean 的 datSched(定理 dat_sched_* 证它不重不漏、地址正确)。
//
//   文件结构:1. 四层循环计数器  2. 行号  3. working / done / 读请求  4. 旁带与调试探针
//=================================================================
module gemm_fsm_dat
#(
    parameter TOUT                   = 16,                   // 一个 m 块的行数 = 一个 k 组的元素数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT              = $clog2(TOUT),            // log2(TOUT)
    parameter log2_Matrix_ch         = `log2_Matrix_ch,         // K / N 字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel      = `log2_Matrix_pixel,      // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16);M = head 数 × token 数,两倍宽
    parameter s_TOTAL_BUF_RD_LATENCY = `s_TOTAL_BUF_RD_LATENCY  // 读握手到 BUF2MAC_dat 出来的拍数(宏,4),旁带按它延迟
)
(
    input                                      clk,                // 时钟
    input                                      rst_n,              // 复位,低有效

    input                                      start,              // 启动脉冲,一拍;同拍清零全部计数器
    output                                     done,               // 最后一次读握手那拍,一拍脉冲(组合)

    input  [2*log2_Matrix_pixel-1:0]           M_rows,             // M = A 的行数(head 数 × token 数),gemm_top 算好
    input  [2*log2_Matrix_pixel-LOG2_TOUT-1:0] M_tiles,            // m 块数 = ceil(M / TOUT),gemm_top 算好
    input  [log2_Matrix_ch-LOG2_TOUT-1:0]      K_grps,             // k 组数 = ceil(K / TOUT)
    input  [log2_Matrix_ch-LOG2_TOUT-1:0]      N_grps,             // n 组数 = ceil(N / TOUT)

    // 读请求 → gemm_buf
    output                                     rd_dat_vld,         // 读请求 vld = 工作中
    output [2*log2_Matrix_pixel-1:0]           rd_dat_m,           // 读 A 的第几行
    output [log2_Matrix_ch-LOG2_TOUT-1:0]      rd_dat_k,           // 读第几个 k 组
    input                                      rd_dat_rdy,         // = vld & 该行已装载 & 节流放行,组合
    output                                     k_last_comb,        // 当前这一遍是最后一个 k 组(每次读都出 C 的一行),组合,不含握手
    output                                     rd_pass_last_comb,  // 一遍最后一行的读握手那拍,组合

    // 旁带 → 阵列(已与 BUF2MAC_dat 对齐)
    output                                     k_last,             // 这一拍进阵列的行属于最后一个 k 组
    output                                     pass_first,         // 这一拍进阵列的是一遍的第一行
    output                                     pass_last,          // 这一拍进阵列的是一遍的最后一行
    output                                     tile_last           // 这一拍是 m 块最后一遍的最后一行
);

localparam MW = 2 * log2_Matrix_pixel;              // 行号 m 的位宽
localparam TW = 2 * log2_Matrix_pixel - LOG2_TOUT;  // m 块序号的位宽
localparam GW = log2_Matrix_ch - LOG2_TOUT;         // k / n 组序号的位宽

//=== 1. 四层循环计数器:row → k_grp → m_tile → n_grp =====================
reg [LOG2_TOUT-1:0] row;
reg [GW-1:0]        k_grp;
reg [TW-1:0]        m_tile;
reg [GW-1:0]        n_grp;

wire                 m_tile_is_last = (m_tile == M_tiles - 1'b1);
wire                 k_grp_is_last = (k_grp == K_grps - 1'b1);
wire                 n_grp_is_last = (n_grp == N_grps - 1'b1);
wire [LOG2_TOUT-1:0] row_max = m_tile_is_last ? (M_rows[LOG2_TOUT-1:0] - 1'b1) : (TOUT - 1);  // 最后一块 M mod TOUT 行(整除时满 TOUT 行)

wire step = rd_dat_vld & rd_dat_rdy;       // 本拍读握手
wire pass_wrap = step & (row == row_max);  // 一遍读完
wire k_wrap = pass_wrap & k_grp_is_last;   // 一个 m 块的全部 k 组读完
wire tile_wrap = k_wrap & m_tile_is_last;  // 一个 n 组的全部 m 块读完
wire n_wrap = tile_wrap & n_grp_is_last;   // 全部读完

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        row    <= 'd0;
        k_grp  <= 'd0;
        m_tile <= 'd0;
        n_grp  <= 'd0;
    end
    else if (start)
    begin
        row    <= 'd0;
        k_grp  <= 'd0;
        m_tile <= 'd0;
        n_grp  <= 'd0;
    end
    else if (step)
    begin
        row <= pass_wrap ? 'd0 : row + 1'b1;
        if (pass_wrap)
            k_grp <= k_grp_is_last ? 'd0 : k_grp + 1'b1;
        if (k_wrap)
            m_tile <= m_tile_is_last ? 'd0 : m_tile + 1'b1;
        if (tile_wrap)
            n_grp <= n_grp_is_last ? 'd0 : n_grp + 1'b1;
    end

//=== 2. 行号 m 与本块首行 m_base ============================================
reg [MW-1:0] m;
reg [MW-1:0] m_base;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        m      <= 'd0;
        m_base <= 'd0;
    end
    else if (start)
    begin
        m      <= 'd0;
        m_base <= 'd0;
    end
    else if (step)
    begin
        if (tile_wrap)          // 一个 n 组读完:下一个 n 组从第 0 行读起
        begin
            m      <= 'd0;
            m_base <= 'd0;
        end
        else if (k_wrap)        // 一块读完:下一块紧接着
        begin
            m      <= m + 1'b1;
            m_base <= m + 1'b1;
        end
        else if (pass_wrap)     // 一遍读完:同一块的行再读一遍(下一个 k 组)
            m <= m_base;
        else
            m <= m + 1'b1;
    end

//=== 3. working / done / 读请求 =============================================
reg working;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else if (start)
        working <= 1'b1;
    else if (done)
        working <= 1'b0;

assign done       = n_wrap;
assign rd_dat_vld = working;
assign rd_dat_m   = m;
assign rd_dat_k   = k_grp;

//=== 4. 旁带与调试探针 ======================================================
assign k_last_comb       = k_grp_is_last;
assign rd_pass_last_comb = pass_wrap;
wire pass_first_comb = step & (row == 'd0);

common_misc_vld_shift #
(
    .DATA_WIDTH (4),
    .DEPTH      (s_TOTAL_BUF_RD_LATENCY)
) u_side_delay
(
    .clk      (clk),
    .rst_n    (rst_n),
    .data_in  ({k_last_comb, pass_first_comb, pass_wrap, k_wrap}),
    .data_out ({k_last,      pass_first,      pass_last, tile_last})
);

// 调试探针(只在定义 ACC_DBG 时引到 ILA):读请求是否在流、各层计数走到哪、尺寸是不是这一次的。
`ACC_DBG_PROBE wire       dbg_datFsmWk  = working;
`ACC_DBG_PROBE wire       dbg_datRdRdy  = rd_dat_rdy;
`ACC_DBG_PROBE wire [7:0] dbg_datMTiles = M_tiles[7:0];
`ACC_DBG_PROBE wire [7:0] dbg_datKGrps  = K_grps[7:0];
`ACC_DBG_PROBE wire [7:0] dbg_datKGrp   = k_grp[7:0];
`ACC_DBG_PROBE wire [7:0] dbg_datNGrp   = n_grp[7:0];

endmodule
