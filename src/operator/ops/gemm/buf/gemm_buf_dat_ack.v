`include "MATRIX_defines.vh"
`include "acc_dbg.vh"

//=================================================================
// gemm_buf_dat_ack —— 激活读请求的放行:FSM 要的 A 的那一行是否已经装进 DAT BUF。
//   上级:gemm_buf。无下级。
//
//   rd_dat_rdy(组合)= vld & (rd_dat_m < rows_ready) & dat_go
//     rows_ready  已经装完的 A 行数:数据 DMA 每装完一个 head 报一次 (head 号 + 1)·m(wr_dat_rows_updt / wr_dat_rows)。
//                 DMA 按 head 的次序装,一个 head 的全部 k 组都写完才报,所以「行号 < rows_ready」的行的每个 k 组都在 BUF 里。
//   buf_init 时 rows_ready 清 0;dma_dat_reuse = 1(本次 批 复用上一次装好的激活)时不清。
//=================================================================
module gemm_buf_dat_ack
#(
    parameter log2_Matrix_pixel = `log2_Matrix_pixel  // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16);行号两倍宽
)
(
    input                            clk,               // 时钟
    input                            rst_n,             // 复位,低有效
    input                            buf_init,          // 单拍:一次 批 的 start,清装载进度
    input                            dma_dat_reuse,     // 1 = 本 批 不读激活,沿用 DAT BUF 里上一次的
    input                            wr_dat_rows_updt,  // 一拍:又一个 head 的数据全部写进了 DAT BUF
    input  [2*log2_Matrix_pixel-1:0] wr_dat_rows,       // 至今装完的 A 行数,与 _updt 同拍有效
    input                            dat_go,            // 1 = 节流放行激活读(gemm_buf_pace)
    input                            rd_dat_vld,        // 激活读请求 vld
    input  [2*log2_Matrix_pixel-1:0] rd_dat_m,          // 请求的是 A 的第几行
    output                           rd_dat_rdy         // = vld & 该行已装载 & dat_go,组合
);

reg [2*log2_Matrix_pixel-1:0] rows_ready;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rows_ready <= 'd0;
    else if (buf_init & ~dma_dat_reuse)
        rows_ready <= 'd0;
    else if (wr_dat_rows_updt)
        rows_ready <= wr_dat_rows;

wire row_loaded = (rd_dat_m < rows_ready);
assign rd_dat_rdy = rd_dat_vld & row_loaded & dat_go;

// 调试探针(只在定义 ACC_DBG 时引到 ILA):读请求挂住时看是哪一项为 0 ——
//   row_loaded = 0:数据 DMA 还没装到这一行(rows_ready 停在哪);dat_go = 0:节流没放行。
`ACC_DBG_PROBE wire       dbg_datChGo     = dat_go;
`ACC_DBG_PROBE wire       dbg_datLoaded   = row_loaded;
`ACC_DBG_PROBE wire       dbg_datRowsUpdt = wr_dat_rows_updt;
`ACC_DBG_PROBE wire [7:0] dbg_datRows     = rows_ready[7:0];
`ACC_DBG_PROBE wire [7:0] dbg_datRdM      = rd_dat_m[7:0];
`ACC_DBG_PROBE wire       dbg_datReuse    = dma_dat_reuse;
`ACC_DBG_PROBE wire       dbg_datFsmInit  = buf_init;

endmodule
