`include "MATRIX_defines.vh"
`include "acc_dbg.vh"

//=================================================================
// gemm_fsm_wt —— 权重读循环:逐行向 WT BUF 要 B 的一行(一个 n 组,TOUT 个 FP16)。TOUT 行 = B 的一块 TOUT×TOUT(一个 k 组 × 一个 n 组),
//   读出后在阵列里拼成一块权重。
//   上级:gemm_top(实例 u_fsm_wt)。无下级。
//   主要参数:TOUT(一块的行数)、S_WT_BUF_LOG2BITS(WT BUF 容量,决定读地址位宽)、s_TOTAL_BUF_RD_LATENCY(BUF 读延迟,= 4)。
//
//   循环(内 → 外)与 gemm_fsm_dat 相同,只是最内层是块内的 TOUT 行(每遍用一块):
//     row(0..TOUT-1)→ k_grp(0..K_grps-1)→ m_tile(0..M_tiles-1)→ n_grp(0..N_grps-1)。
//   WT BUF 里一个 n 组的 K_grps 块首尾相接。读地址 addr 逐行 +1;同一个 n 组的每个 m 块都要把这 K_grps 块重读一遍,
//     所以换 m 块时 addr 回到本 n 组的起点 n_base;换 n 组时继续往下走,n_base 跟上。
//   这个读次序与地址就是 formal/AivadoFormal/GemmSched.lean 的 wtSched(定理 wt_sched_* 证每一遍读的正是数据那一遍要的块)。
//   宽装载(wt_wide,GEMM_WT_RD_DW = 两行):一次握手读一对行(偶、奇),row 和 addr 每次 +2,块尾是 row = TOUT-2 那一次;
//     块首、n_base 都是偶数(块 TOUT 行),所以每一对都落在同一块、同一个 BUF 地址对上。把每一对摊开成两行,
//     次序和地址与一次一行时完全相同(GemmSched.lean 的 wtSched2_flat)。
//
//   握手:rd_wt_vld = working(start 置位,done 清);rdy 由 gemm_buf 给。done = 最后一次读握手那一拍(组合)。
//     start 同拍把全部计数器和地址清零。
//   给 BUF 的组合旁带:rd_wt_blk_last_comb = 一块最后一行的读握手。
//   给阵列:wt_row = 块内行号延 s_TOTAL_BUF_RD_LATENCY 拍,与 BUF2MAC_wt 同拍。
//
//   文件结构:1. 四层循环计数器  2. 读地址  3. working / done / 读请求  4. 块内行号延迟链与调试探针
//=================================================================
module gemm_fsm_wt
#(
    parameter TOUT                   = 16,                    // 一块的行数 = 一行的元素数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_WT_BUF_LOG2BITS      = 16,                       // WT BUF 总容量 = 2^本值 bit,上层可设(默认 2^16)
    parameter LOG2_TOUT              = $clog2(TOUT),             // log2(TOUT)
    parameter S_WT_BRAM_WIDTH        = (`s_MAX_WT_DW * TOUT),    // WT BUF 一行的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_DEPTH        = ((1 << S_WT_BUF_LOG2BITS) / S_WT_BRAM_WIDTH / `s_WT_BRAM_NUM),  // WT BUF 总行数
    parameter S_LOG2_WT_BRAM_DEPTH   = $clog2(S_WT_BRAM_DEPTH),  // WT BUF 行地址位宽
    parameter log2_Matrix_ch         = `log2_Matrix_ch,          // K / N 字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel      = `log2_Matrix_pixel,       // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16);M 两倍宽
    parameter s_TOTAL_BUF_RD_LATENCY = `s_TOTAL_BUF_RD_LATENCY,  // 读握手到 BUF2MAC_wt 出来的拍数(宏,4),行号按它延迟
    parameter GEMM_WT_RD_DW          = 0                       // 两行(2 × Tout × 16 位):宽装载时一次读两行(行号、地址每次 +2)
)
(
    input                                      clk,                  // 时钟
    input                                      rst_n,                // 复位,低有效

    input                                      start,                // 启动脉冲,一拍;同拍清零全部计数器和地址
    output                                     done,                 // 最后一次读握手那拍,一拍脉冲(组合)

    input  [2*log2_Matrix_pixel-LOG2_TOUT-1:0] M_tiles,              // m 块数 = ceil(M / TOUT),gemm_top 算好
    input  [log2_Matrix_ch-LOG2_TOUT-1:0]      K_grps,               // k 组数 = ceil(K / TOUT)
    input  [log2_Matrix_ch-LOG2_TOUT-1:0]      N_grps,               // n 组数 = ceil(N / TOUT)

    // 读请求 → gemm_buf
    output                                     rd_wt_vld,            // 读请求 vld = 工作中
    output [S_LOG2_WT_BRAM_DEPTH-1:0]          rd_wt_addr,           // WT BUF 读行号:逐行 +1,换 m 块回到本 n 组的起点
    input                                      rd_wt_rdy,            // = vld & 该行已写到 & 节流放行,组合
    output                                     rd_wt_blk_last_comb,  // 一块最后一行的读握手那拍,组合
    input                                      wt_wide,              // 1 = 宽装载:一次握手读两行(偶、奇),row / addr 每次 +2;一个批里不变

    // → 阵列
    output [LOG2_TOUT-1:0]                     wt_row                // BUF2MAC_wt 这一行是块内第几行(已与 BUF2MAC_wt 对齐)
);

localparam TW = 2 * log2_Matrix_pixel - LOG2_TOUT;  // m 块序号的位宽
localparam GW = log2_Matrix_ch - LOG2_TOUT;         // k / n 组序号的位宽

//=== 1. 四层循环计数器:row → k_grp → m_tile → n_grp =====================
reg [LOG2_TOUT-1:0] row;
reg [GW-1:0]        k_grp;
reg [TW-1:0]        m_tile;
reg [GW-1:0]        n_grp;

wire m_tile_is_last = (m_tile == M_tiles - 1'b1);
wire k_grp_is_last = (k_grp == K_grps - 1'b1);
wire n_grp_is_last = (n_grp == N_grps - 1'b1);

wire                 step = rd_wt_vld & rd_wt_rdy;  // 本拍读握手
localparam           WIDE_EN = (GEMM_WT_RD_DW == 2 * S_WT_BRAM_WIDTH);
wire                 wide_now = WIDE_EN & wt_wide;
wire [LOG2_TOUT-1:0] row_inc = wide_now ? 2 : 1;                       // 一次握手走几行
wire                 blk_wrap = step & (row == TOUT - row_inc);       // 一块读完(宽装载时是 TOUT-2 那一对)
wire k_wrap = blk_wrap & k_grp_is_last;    // 一个 m 块要用的全部块读完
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
        row <= row + row_inc;  // TOUT 是 2 的幂,块尾自然回 0
        if (blk_wrap)
            k_grp <= k_grp_is_last ? 'd0 : k_grp + 1'b1;
        if (k_wrap)
            m_tile <= m_tile_is_last ? 'd0 : m_tile + 1'b1;
        if (tile_wrap)
            n_grp <= n_grp_is_last ? 'd0 : n_grp + 1'b1;
    end

//=== 2. 读地址:逐行 +1;换 m 块回到本 n 组的起点 n_base ===================
reg [S_LOG2_WT_BRAM_DEPTH-1:0] addr;
reg [S_LOG2_WT_BRAM_DEPTH-1:0] n_base;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        addr   <= 'd0;
        n_base <= 'd0;
    end
    else if (start)
    begin
        addr   <= 'd0;
        n_base <= 'd0;
    end
    else if (step)
    begin
        if (tile_wrap)          // 本 n 组读完:下一个 n 组紧接着放
        begin
            addr   <= addr + row_inc;
            n_base <= addr + row_inc;
        end
        else if (k_wrap)        // 换 m 块:本 n 组的块从头再读一遍
            addr <= n_base;
        else
            addr <= addr + row_inc;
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

assign done                = n_wrap;
assign rd_wt_vld           = working;
assign rd_wt_addr          = addr;
assign rd_wt_blk_last_comb = blk_wrap;

//=== 4. 块内行号延迟链与调试探针 =============================================
// 移位链 {第 L-1 级, …, 第 0 级};wt_row 扇出到阵列的每个乘加单元,所以限扇出。s_TOTAL_BUF_RD_LATENCY ≥ 2。
(* MAX_FANOUT = 128 *) reg [s_TOTAL_BUF_RD_LATENCY*LOG2_TOUT-1:0] wt_row_d;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wt_row_d <= 'd0;
    else
        wt_row_d <= {wt_row_d[(s_TOTAL_BUF_RD_LATENCY-1)*LOG2_TOUT-1:0], row};
assign wt_row = wt_row_d[s_TOTAL_BUF_RD_LATENCY*LOG2_TOUT-1 -: LOG2_TOUT];

// 调试探针(只在定义 ACC_DBG 时引到 ILA):读请求是否在流、尺寸是不是这一次的。
`ACC_DBG_PROBE wire       dbg_wtFsmWk  = working;
`ACC_DBG_PROBE wire [7:0] dbg_wtKGrps  = K_grps[7:0];
`ACC_DBG_PROBE wire [7:0] dbg_wtNGrp   = n_grp[7:0];

endmodule
