`include "MATRIX_defines.vh"

//=================================================================
// gemm_dat_buf_ctrl —— 激活读口:把 FSM 要的 (k 组, A 的行 m) 换成 DAT BUF 的行地址,读出一行交给阵列。
//   上级:gemm_buf。无下级(存储体在 gemm_buf 里,这里只出 mem_rd_en / mem_rd_addr、收 mem_rd_dat)。
//   主要参数:TOUT(一行 = TOUT 个 FP16)、S_DAT_BUF_LOG2BITS(DAT BUF 容量,决定行地址位宽)、s_BUF_ADDR_LATENCY(须为 3)。
//
//   DAT BUF 的布局(gemm_dat2buf 按它写):k 组在外、行在内,行地址 = k·M + m。
//   延迟:读握手 → BUF2MAC_dat_vld / BUF2MAC_dat 共 4 拍:乘积寄存 → 求和寄存 → 存储体同步读 1 拍 → 输出寄存。
//     没有反压,握手成功就一定出数。
//   ⚠ 读使能的移位链长度取 s_BUF_ADDR_LATENCY,地址固定走两级寄存:只有 s_BUF_ADDR_LATENCY = 3 时两者对齐。
//=================================================================
module gemm_dat_buf_ctrl
#(
    parameter TOUT                  = 16,                                           // 一行的元素数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_DAT_BUF_LOG2BITS    = 20,                                              // DAT BUF 总容量 = 2^本值 bit,上层可设(默认 2^20)
    parameter LOG2_TOUT             = $clog2(TOUT),                                    // log2(TOUT)
    parameter S_DAT_BRAM_DEPTH      = ((1 << S_DAT_BUF_LOG2BITS) / TOUT / `MAX_DAT_DW / `s_DAT_BRAM_NUM),  // DAT BUF 行数(Tout16 时 4096)
    parameter S_LOG2_DAT_BRAM_DEPTH = $clog2(S_DAT_BRAM_DEPTH),                        // DAT BUF 块内行地址位宽
    parameter S_LOG2_DAT_BUF_DEPTH  = (S_LOG2_DAT_BRAM_DEPTH + `s_log2_DAT_BRAM_NUM),  // DAT BUF 行地址位宽(块数恒 1)
    parameter MAX_DAT_DW            = `MAX_DAT_DW,                                     // 一个数据元素的位宽(FP16 = 16)
    parameter Tb                    = `Tb,                                             // 数据宽的倍数,宏 Tb 恒为 1
    parameter log2_Matrix_ch        = `log2_Matrix_ch,                                 // K 字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel     = `log2_Matrix_pixel,                              // token 数 / head 数字段的位宽(16);行号两倍宽
    parameter s_BUF_ADDR_LATENCY    = `s_BUF_ADDR_LATENCY                              // 读握手到存储体读出有效的拍数(宏,3)
)
(
    input                                     clk,              // 时钟
    input                                     rst_n,            // 复位,低有效
    input      [2*log2_Matrix_pixel-1:0]      M_rows,           // M = A 的行数,一个 k 组在 DAT BUF 里占 M 行
    input                                     rd_dat_vld,       // 激活读请求握手,与 rdy 同为 1 才读
    input                                     rd_dat_rdy,       // 激活读请求握手,与 vld 同为 1 才读
    input      [2*log2_Matrix_pixel-1:0]      rd_dat_m,         // 读 A 的第几行
    input      [log2_Matrix_ch-LOG2_TOUT-1:0] rd_dat_k,         // 读第几个 k 组
    output reg                                mem_rd_en,        // DAT BUF 读使能,握手后第 2 拍
    output reg [S_LOG2_DAT_BUF_DEPTH-1:0]     mem_rd_addr,      // DAT BUF 读行号 = k·M + m
    input                                     mem_rd_dat_vld,   // 存储体读出有效,读使能后一拍;model_sw = 1 时恒 0
    input      [TOUT*MAX_DAT_DW-1:0]          mem_rd_dat,       // 读出的一行:TOUT 个 FP16
    output reg                                BUF2MAC_dat_vld,  // 读请求握手后第 4 拍为 1
    output reg [TOUT*MAX_DAT_DW*Tb-1:0]       BUF2MAC_dat       // A 的一行的一个 k 组:TOUT 个 FP16
);

wire rd_en = rd_dat_vld & rd_dat_rdy;

// 地址两级:k·M 与 m 各寄存一拍,再求和寄存一拍
reg [S_LOG2_DAT_BUF_DEPTH-1:0] rd_addr_k;
reg [S_LOG2_DAT_BUF_DEPTH-1:0] rd_addr_m;
reg [S_LOG2_DAT_BUF_DEPTH-1:0] rd_addr;
always @(posedge clk)
begin
    rd_addr_k <= M_rows * rd_dat_k;
    rd_addr_m <= rd_dat_m;
    rd_addr   <= rd_addr_k + rd_addr_m;
end

// 读使能跟着地址走 s_BUF_ADDR_LATENCY-1 拍(与上面的两级地址寄存对齐)
reg [s_BUF_ADDR_LATENCY-2:0] rd_en_d;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rd_en_d <= 'd0;
    else
        rd_en_d <= {rd_en_d[s_BUF_ADDR_LATENCY-3:0], rd_en};

always @(*)
begin
    mem_rd_en   = rd_en_d[s_BUF_ADDR_LATENCY-2];
    mem_rd_addr = rd_addr;
end

always @(posedge clk)
    BUF2MAC_dat <= mem_rd_dat_vld ? mem_rd_dat : 'd0;

(* MAX_FANOUT = 64 *) reg dat_vld_q;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dat_vld_q <= 1'b0;
    else
        dat_vld_q <= mem_rd_dat_vld;
always @(*) BUF2MAC_dat_vld = dat_vld_q;

endmodule
