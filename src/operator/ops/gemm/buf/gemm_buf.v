`include "MATRIX_defines.vh"

//=================================================================
// gemm_buf —— MVM 核的两块片上缓存(DAT BUF 装激活、WT BUF 装权重)及其读写控制。
//
//   上级:gemm_top(实例 u_buf)。
//   下级:gemm_buf_pace(credit + 权重 / 激活节流)、gemm_buf_dat_ack / gemm_buf_wt_ack(读请求放行)、
//         gemm_dat_buf_ctrl / gemm_wt_buf_ctrl(读地址与输出寄存)、
//         common_misc_center_buf u_dat_buf、common_misc_center_buf u_wt_buf_b0 / u_wt_buf_b1(不定义 T22NM 时;定义时换成 tpsram_* 硬宏)、
//         common_misc_wt_ecc_fp16_dec / common_misc_wt_ecc_ilv(仅 WT_ECC_FP16 / WT_ECC_ILV)。
//
// 两块缓存一行都是 TOUT 个 FP16:
//   DAT BUF  深 S_DAT_BRAM_DEPTH = 2^S_DAT_BUF_LOG2BITS / (TOUT·16) 行。写:数据 DMA(dma2buf_DAT_wr_*)。
//            布局:k 组在外、A 的行在内,行地址 = k·M + m。读:FSM 给的 (k, m) 经 gemm_dat_buf_ctrl 换成行地址。
//   WT  BUF  深 S_WT_BRAM_DEPTH = 2^S_WT_BUF_LOG2BITS / (TOUT·16) 行,拆成偶 / 奇两个 bank(bank = 地址最低位)。
//            写:权重 DMA 的主写口 + 第二写口(INT4 一次写相邻两行;约定两口同拍时地址一偶一奇)。
//            读:两个 bank 同行并读,按打了一拍的地址最低位选一个。
//
// 握手(都在子模块里,这里只连线):
//   FSM 的读请求是 vld/rdy:rdy = 该行已装载(*_ack)& 节流放行(gemm_buf_pace)。
//   握手成功后 4 拍,BUF2MAC_dat / BUF2MAC_wt 带 vld 送给阵列,中途没有反压。
//   DMA 写口没有反压(写使能即写入);装载进度由 wr_dat_rows(_updt) / wr_wt_addr_dma(_updt) 报给 *_ack。
//
// model_sw=1:两块缓存的读写口改接 mem4_*(DAT)/ mem5_*(WT),给 CPU 直接读写;此时回给两个读控制的数据 vld 恒 0。
//   mem4 / mem5 的数据口固定 128 位:写时零扩展到一行的宽度,读时只回低 128 位。
//
// 宏:
//   T22NM        行为级 common_misc_center_buf ↔ 流片 SRAM 硬宏(DAT:tpsram_2048x64m4b ×8;WT:tpsram_512x128m2b ×1)。
//   WT_ECC_FP16  权重读出侧 SECDED 解码(只在一行 256 位时接入);WT_RAD_ON 是它的纠错开关常数。
//   WT_ECC_ILV   双 bank 跨码字交织,要求同时定义 WT_ECC_FP16(单开故意编不过)。
//   SYNTHESIS    不定义时(仿真),WT BUF 深度超过 512 行会打印一条「mem5 地址只有 9 位」的提示。
//   ⚠ T22NM 分支落后于行为级分支:WT 侧是单块 SRAM,没有第二写口、没有偶 / 奇双 bank;DAT 侧数据写死 128 位。
//     仓库里没有任何构建定义 T22NM,这个分支没有被 lint 或仿真覆盖。
//   ⚠ 权重地址在本文件端口上按 S_LOG2_WT_BUF_DEPTH 定宽,gemm_top 的连线和 gemm_buf_wt_ack 按 S_LOG2_WT_BRAM_DEPTH;
//     两者只在 s_WT_BRAM_NUM = 1 时相等。
//
// 主要参数:TOUT(一行 = TOUT 个 FP16)、S_DAT_BUF_LOG2BITS / S_WT_BUF_LOG2BITS(两块缓存的容量,决定深度和地址位宽)。
//
// 文件结构:
//   1. 节流与放行(gemm_buf_pace / gemm_buf_dat_ack / gemm_buf_wt_ack)
//   2. DAT 读控制(gemm_dat_buf_ctrl)        3. DAT 存储:model_sw 复用 + common_misc_center_buf / T22NM SRAM
//   4. WT 读控制(gemm_wt_buf_ctrl)          5. WT 存储:model_sw 复用 + 读出侧 ECC
//   6. WT 存储体:双 bank common_misc_center_buf(+ 交织)/ T22NM SRAM
//=================================================================
module gemm_buf
#(
    parameter TOUT                  = 16,                                           // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_DAT_BUF_LOG2BITS    = 20,                                              // DAT BUF 总容量 = 2^本值 bit,上层可设(默认 2^20)
    parameter S_WT_BUF_LOG2BITS     = 16,                                              // WT BUF 总容量 = 2^本值 bit,上层可设(默认 2^16)
    parameter S_TIN                 = TOUT,                                            // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter S_DAT_BRAM_DEPTH      = ((1 << S_DAT_BUF_LOG2BITS) / S_TIN / `MAX_DAT_DW / `s_DAT_BRAM_NUM),  // DAT BUF 行数 = 总位数 / 一行(S_TIN 个 FP16)(Tout16 时 4096)
    parameter S_LOG2_DAT_BRAM_DEPTH = $clog2(S_DAT_BRAM_DEPTH),                        // DAT BUF 块内行地址位宽
    parameter S_WT_BRAM_WIDTH       = (`s_MAX_WT_DW * TOUT),                           // WT BUF 一行的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_DEPTH       = ((1 << S_WT_BUF_LOG2BITS) / S_WT_BRAM_WIDTH / `s_WT_BRAM_NUM),  // WT BUF 总行数 = 总位数 / 行宽(偶 / 奇两个 bank 各一半)
    parameter S_LOG2_WT_BRAM_DEPTH  = $clog2(S_WT_BRAM_DEPTH),                         // WT BUF 行地址位宽
    parameter S_LOG2_DAT_BUF_DEPTH  = (S_LOG2_DAT_BRAM_DEPTH + `s_log2_DAT_BRAM_NUM),  // DAT BUF 行地址位宽 = 块内地址位宽 + 块号位宽(块数恒 1)
    parameter S_LOG2_WT_BUF_DEPTH   = (S_LOG2_WT_BRAM_DEPTH + `s_log2_WT_BRAM_NUM),    // WT BUF 行地址位宽 = 块内地址位宽 + 块号位宽(块数恒 1)
    parameter MAX_DAT_DW            = `MAX_DAT_DW,                                     // 一个数据元素的位宽(FP16 = 16)
    parameter Tb                    = `Tb,                                             // 数据宽的倍数,宏 Tb 恒为 1
    parameter LOG2_TOUT             = $clog2(TOUT),                                    // log2(TOUT)
    parameter log2_Matrix_ch        = `log2_Matrix_ch,                                 // K / N 字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel     = `log2_Matrix_pixel,                              // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16)
    parameter s_MAX_WT_DW           = `s_MAX_WT_DW,                                    // 一个权重元素的位宽(FP16 = 16)
    parameter s_WT_BRAM_NUM         = `s_WT_BRAM_NUM,                                  // WT BUF 块数,宏 s_WT_BRAM_NUM(1)
    parameter s_log2_WT_BRAM_NUM    = `s_log2_WT_BRAM_NUM,                             // WT BUF 块号位宽(块数 1 时为 0)
    parameter GEMM_WT_RD_DW         = 0                                              // 两行(2 × Tout × 16 位):宽装载时两个 bank 同拍各读出一行,另出 BUF2MAC_wt2
)
(
    input                                 clk,                  // 时钟
    input                                 rst_n,                // 复位,低有效

    input                                 dma_dat_reuse,        // 1 = 本 批 不读激活,沿用 DAT BUF 里上一次的(act_hstride = 0 且不是 op 的第一个 批)

    // 节流与装载
    input                                 k_last_comb,          // 当前这一遍是最后一个 k 组(每次读都出 C 的一行),组合
    input                                 credit_vld,           // 输出 FIFO 出队一拍,还一个 credit
    input                                 buf_init,             // 单拍:一次 批 的 start,清节流计数与装载状态
    input  [2*log2_Matrix_pixel-1:0]      M_rows,               // M = A 的行数,一个 k 组在 DAT BUF 里占 M 行
    // dat from DMA
    input                                 dma2buf_DAT_wr_en,    // DAT BUF 写使能,一拍写一行;在 skid FIFO 出队的下一拍
    input  [S_LOG2_DAT_BUF_DEPTH-1:0]     dma2buf_DAT_wr_addr,  // DAT BUF 写行号 = k·M + m
    input  [S_TIN*MAX_DAT_DW*Tb-1:0]      dma2buf_DAT_wr_data,  // 一个 token 的一个通道组:TOUT 个 FP16,原样来自读响应

    // row information from DMA
    input                                 wr_dat_rows_updt,     // 一拍:又一个 head 的数据全部写进了 DAT BUF
    input  [2*log2_Matrix_pixel-1:0]      wr_dat_rows,          // 至今装完的 A 行数,与 _updt 同拍有效
    // wt from DMA
    input                                 dma2buf_WT_wr_en,     // WT BUF 主写口写使能,一拍写一行
    input  [S_LOG2_WT_BUF_DEPTH-1:0]      dma2buf_WT_wr_addr,   // WT BUF 写行号(最低位选偶 / 奇 bank)
    input  [S_TIN*s_MAX_WT_DW-1:0]        dma2buf_WT_wr_data,   // 一行权重:TOUT 个 FP16(TRP 一行 = 一个 key token,F2W 一行 = 一个输入通道)
    // wt from DMA, second write port(INT4 一次写两行;与主口同拍时地址一偶一奇;FP16 / TRP 时恒 0)
    input                                 dma2buf_WT_wr_en2,    // 第二写口写使能,只在 F2W + INT4 时与主口同拍为 1
    input  [S_LOG2_WT_BUF_DEPTH-1:0]      dma2buf_WT_wr_addr2,  // 第二写口行号 = 主口 + 1(奇)
    input  [S_TIN*s_MAX_WT_DW-1:0]        dma2buf_WT_wr_data2,  // 第二写口那一行的 TOUT 个 FP16

    // wt information from DMA
    input                                 wr_wt_addr_updt,      // 一拍:wr_wt_addr_dma 有新值(TRP 每个 burst 一次,F2W 每写一拍一次)
    input  [S_LOG2_WT_BUF_DEPTH-1:0]      wr_wt_addr_dma,       // 权重 DMA 最近一次上报的已写行号(INT4 报奇的那一行)

    // 激活读请求(gemm_fsm_dat)
    input                                 rd_dat_vld,           // 激活读请求 vld = 工作中
    input  [2*log2_Matrix_pixel-1:0]      rd_dat_m,             // 读 A 的第几行
    input  [log2_Matrix_ch-LOG2_TOUT-1:0] rd_dat_k,             // 读第几个 k 组
    input                                 rd_pass_last_comb,    // 一遍最后一行的读握手那拍,组合
    output                                rd_dat_rdy,           // = vld & 该行已装载 & dat_go,组合

    // 权重读请求(gemm_fsm_wt)
    input                                 rd_wt_vld,            // 权重读请求 vld = 工作中
    output                                rd_wt_rdy,            // = vld & 该行已写到 & wt_go,组合
    input                                 rd_wt_blk_last_comb,  // 一块最后一行的读握手那拍,组合
    input  [S_LOG2_WT_BUF_DEPTH-1:0]      rd_wt_addr,           // WT BUF 读行号

    // → 阵列
    output                                BUF2MAC_dat_vld,      // 读请求握手后第 4 拍为 1
    output [S_TIN*MAX_DAT_DW*Tb-1:0]      BUF2MAC_dat,          // A 的一行的一个 k 组:TOUT 个 FP16
    output                                BUF2MAC_wt_vld,       // 读请求握手后第 4 拍为 1
    output [S_TIN*s_MAX_WT_DW-1:0]        BUF2MAC_wt,           // WT BUF 的一行:TOUT 个 FP16
    input                                 wt_wide,              // 1 = 宽装载(F2W + FP16,GEMM_WT_RD_DW = 两行):读行号是偶数,同拍读出它和下一行
    output [S_TIN*s_MAX_WT_DW-1:0]        BUF2MAC_wt2,          // 宽装载时与 BUF2MAC_wt 同拍的下一行(奇 bank);否则恒 0

    input                                 model_sw,             // 1 = DAT / WT 两块缓存的读写口交给 mem4 / mem5(CPU 直接读写),阵列读不到数
    // ============================================================
    // MEM4: 128(W) x 8192(D) = 128KB
    // ============================================================
    input                                 mem4_wen,             // DAT BUF 写使能(model_sw = 1 时生效)
    input  [12:0]                         mem4_waddr,           // DAT BUF 写行号(一行 = 一个 token 的一个通道组)
    input  [127:0]                        mem4_wdata,           // 写入一行的低 128 位,一行更宽时高位写 0
    input                                 mem4_ren,             // DAT BUF 读使能(model_sw = 1 时生效)
    input  [12:0]                         mem4_raddr,           // DAT BUF 读行号
    output [127:0]                        mem4_rdata,           // 读出行的低 128 位,ren 的下一拍;model_sw = 0 时为 0

    // ============================================================
    // MEM5: 128(W) x 512(D) = 8KB
    // ============================================================
    input                                 mem5_wen,             // WT BUF 写使能(model_sw = 1 时生效)
    input  [8:0]                          mem5_waddr,           // WT BUF 写行号(最低位选 bank);只有 9 位,超过 512 行时寻不到后面的行
    input  [127:0]                        mem5_wdata,           // 写入一行的低 128 位,一行更宽时高位写 0
    input                                 mem5_ren,             // WT BUF 读使能(model_sw = 1 时生效)
    input  [8:0]                          mem5_raddr,           // WT BUF 读行号(最低位选 bank);只有 9 位,超过 512 行时寻不到后面的行
    output [127:0]                        mem5_rdata            // 读出行的低 128 位(未经 ECC),ren 的下一拍;model_sw = 0 时为 0
);

//=== 1. 节流与放行(gemm_buf_pace / gemm_buf_dat_ack / gemm_buf_wt_ack) ==============
wire dat_go;
wire wt_go;

gemm_buf_pace #(
    .TOUT (TOUT)
) u_buf_pace
(
    .clk                 (clk),
    .rst_n               (rst_n),
    .buf_init            (buf_init),  // 每个 批 的 start 把 credit 和领先计数复位
    .rd_dat_vld          (rd_dat_vld),
    .rd_dat_rdy          (rd_dat_rdy),
    .k_last_comb         (k_last_comb),
    .credit_vld          (credit_vld),
    .rd_pass_last_comb   (rd_pass_last_comb),
    .rd_wt_blk_last_comb (rd_wt_blk_last_comb),
    .dat_go              (dat_go),
    .wt_go               (wt_go)
);

gemm_buf_dat_ack #(
    .log2_Matrix_pixel (log2_Matrix_pixel)
) u_buf_dat_ack
(
    .clk              (clk),
    .rst_n            (rst_n),
    .buf_init         (buf_init),
    .dma_dat_reuse    (dma_dat_reuse),
    .wr_dat_rows_updt (wr_dat_rows_updt),
    .wr_dat_rows      (wr_dat_rows),
    .dat_go           (dat_go),
    .rd_dat_vld       (rd_dat_vld),
    .rd_dat_m         (rd_dat_m),
    .rd_dat_rdy       (rd_dat_rdy)
);

gemm_buf_wt_ack #(
    .TOUT              (TOUT),
    .S_WT_BUF_LOG2BITS (S_WT_BUF_LOG2BITS)
) u_buf_wt_ack
(
    .clk             (clk),
    .rst_n           (rst_n),
    .buf_init        (buf_init),
    .wr_wt_addr_updt (wr_wt_addr_updt),
    .wr_wt_addr_dma  (wr_wt_addr_dma),
    .wt_go           (wt_go),
    .rd_wt_vld       (rd_wt_vld),
    .rd_wt_addr      (rd_wt_addr | {{(S_LOG2_WT_BUF_DEPTH-1){1'b0}}, wt_wide}),  // 宽装载一次读两行:要第二行(奇)也已写到
    .rd_wt_rdy       (rd_wt_rdy)
);

//=== 2. DAT 读控制(gemm_dat_buf_ctrl) ==========================================
wire                            DAT_buf_rd_en;
wire [S_LOG2_DAT_BUF_DEPTH-1:0] DAT_buf_rd_addr;
wire                            DAT_buf_out_vld;
wire [S_TIN*MAX_DAT_DW-1:0]     DAT_buf_out;

gemm_dat_buf_ctrl #(
    .TOUT               (TOUT),
    .S_DAT_BUF_LOG2BITS (S_DAT_BUF_LOG2BITS),
    .MAX_DAT_DW         (MAX_DAT_DW),
    .Tb                 (Tb),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel)
) u_dat_buf_ctrl
(
    .clk             (clk),
    .rst_n           (rst_n),
    .M_rows          (M_rows),
    .rd_dat_vld      (rd_dat_vld),
    .rd_dat_rdy      (rd_dat_rdy),
    .rd_dat_m        (rd_dat_m),
    .rd_dat_k        (rd_dat_k),
    .mem_rd_en       (DAT_buf_rd_en),
    .mem_rd_addr     (DAT_buf_rd_addr),
    .mem_rd_dat_vld  (DAT_buf_out_vld),
    .mem_rd_dat      (DAT_buf_out),
    .BUF2MAC_dat_vld (BUF2MAC_dat_vld),
    .BUF2MAC_dat     (BUF2MAC_dat)
);

//=== 3. DAT 存储:model_sw 复用 + common_misc_center_buf / T22NM SRAM ====================
// DAT BUF 的读写口复用:model_sw = 0 时接数据 DMA 和 gemm_dat_buf_ctrl,model_sw = 1 时接 mem4(CPU 直接读写)。
//   数据通路宽度随 TOUT(Tout 8 → 128 位,Tout 16 → 256 位);mem4 口固定 128 位,写时零扩展,读时只回低 128 位。
localparam S_DAT_MUX_DW = S_TIN * MAX_DAT_DW * Tb;  // Tout 8 = 128,Tout 16 = 256

// ⚠ DAT 侧的地址写死 13 位(= mem4 端口的宽度)。S_LOG2_DAT_BUF_DEPTH < 13 时上层来的地址在这里零扩展、
//   进存储体时再截回去,结果正确;S_DAT_BUF_LOG2BITS 调大到深度超过 8192 行时,dma2buf_DAT_wr_addr /
//   DAT_buf_rd_addr 的高位会在这里被静默截掉(WT 侧同类问题已在下面参数化并加了仿真提示,DAT 侧没有)。
//   没有在那种配置下验证过。
wire                    s_dat_wr_en_mux;
wire [12:0]             s_dat_wr_addr_mux;
wire [S_DAT_MUX_DW-1:0] s_dat_wr_data_mux;

wire        s_dat_rd_en_mux;
wire [12:0] s_dat_rd_addr_mux;

wire                    s_dat_rd_vld_mux;
wire [S_DAT_MUX_DW-1:0] s_dat_rd_data_mux;


// ------------------------------------------------------------
// Write mux
// ------------------------------------------------------------
assign s_dat_wr_en_mux = model_sw ? mem4_wen   : dma2buf_DAT_wr_en;
assign s_dat_wr_addr_mux = model_sw ? mem4_waddr : dma2buf_DAT_wr_addr;
// mem4 写数据 128 位,零扩展到一行的宽度;DMA 那一路是全宽。
assign s_dat_wr_data_mux = model_sw ? {{(S_DAT_MUX_DW-128){1'b0}}, mem4_wdata} : dma2buf_DAT_wr_data;


// ------------------------------------------------------------
// Read mux
// ------------------------------------------------------------
assign s_dat_rd_en_mux = model_sw ? mem4_ren   : DAT_buf_rd_en;
assign s_dat_rd_addr_mux = model_sw ? mem4_raddr : DAT_buf_rd_addr;


// ------------------------------------------------------------
// Read data return demux
// ------------------------------------------------------------
assign DAT_buf_out_vld = (!model_sw) ? s_dat_rd_vld_mux  : 1'b0;
assign DAT_buf_out = (!model_sw) ? s_dat_rd_data_mux : {S_DAT_MUX_DW{1'b0}};

assign mem4_rdata = model_sw ? s_dat_rd_data_mux[127:0] : 128'd0;


// ============================================================
// DAT 存储体:一行 S_TIN*MAX_DAT_DW*Tb 位 × S_DAT_BRAM_DEPTH 行(Tout8、默认容量时 = 128 位 × 8192 行)
// ============================================================

`ifndef T22NM

common_misc_center_buf  #
(
   .DATA_WIDTH (S_TIN * MAX_DAT_DW * Tb),
   .DEPTH      (S_DAT_BRAM_DEPTH),
   .log2_DEPTH (S_LOG2_DAT_BRAM_DEPTH)
) u_dat_buf
(
    .clk        (clk),
    .rst_n      (rst_n),

    // Wr Port
    .wr_en      (s_dat_wr_en_mux),
    .wr_addr    (s_dat_wr_addr_mux),
    .wr_dat     (s_dat_wr_data_mux),

    // Rd Port
    .rd_en      (s_dat_rd_en_mux),
    .rd_addr    (s_dat_rd_addr_mux),
    .rd_dat_vld (s_dat_rd_vld_mux),
    .rd_dat     (s_dat_rd_data_mux)
);

`else

// ============================================================
// 128(W) × 8192(D)
// = 2 width slices × 4 depth banks × tpsram_2048x64m4b
// ============================================================

localparam S_DAT_W_SLICE_NUM = 2;
localparam S_DAT_D_BANK_NUM  = 4;
localparam S_DAT_SRAM_AW     = 11;  // 2048 depth
localparam S_DAT_BANK_SEL_W  = 2;   // 4 banks

wire [S_DAT_BANK_SEL_W-1:0] s_dat_wr_bank;
wire [S_DAT_SRAM_AW-1:0]    s_dat_wr_addr_in_bank;

wire [S_DAT_BANK_SEL_W-1:0] s_dat_rd_bank;
wire [S_DAT_SRAM_AW-1:0]    s_dat_rd_addr_in_bank;


// ------------------------------------------------------------
// Use muxed address
// ------------------------------------------------------------
assign s_dat_wr_bank = s_dat_wr_addr_mux[12:11];
assign s_dat_wr_addr_in_bank = s_dat_wr_addr_mux[10:0];

assign s_dat_rd_bank = s_dat_rd_addr_mux[12:11];
assign s_dat_rd_addr_in_bank = s_dat_rd_addr_mux[10:0];


// SRAM output: [depth bank][width slice]
wire [63:0] s_dat_sram_qb [0:S_DAT_D_BANK_NUM-1][0:S_DAT_W_SLICE_NUM-1];

reg [S_DAT_BANK_SEL_W-1:0] s_dat_rd_bank_d;


// ------------------------------------------------------------
// Delay read bank select
// ------------------------------------------------------------
always @(posedge clk or negedge rst_n) begin
    if (~rst_n)
        s_dat_rd_bank_d <= {S_DAT_BANK_SEL_W{1'b0}};
    else if (s_dat_rd_en_mux)
        s_dat_rd_bank_d <= s_dat_rd_bank;
end


// ------------------------------------------------------------
// Read valid
// ------------------------------------------------------------
reg s_dat_rd_vld_mux_r;

always @(posedge clk or negedge rst_n) begin
    if (~rst_n)
        s_dat_rd_vld_mux_r <= 1'b0;
    else
        s_dat_rd_vld_mux_r <= s_dat_rd_en_mux;
end

assign s_dat_rd_vld_mux = s_dat_rd_vld_mux_r;


// ------------------------------------------------------------
// SRAM instances
// ------------------------------------------------------------
genvar s_dat_bank_id;
genvar s_dat_w_id;

generate
    for (s_dat_bank_id = 0; s_dat_bank_id < S_DAT_D_BANK_NUM; s_dat_bank_id = s_dat_bank_id + 1) begin : gen_s_dat_depth_bank
        for (s_dat_w_id = 0; s_dat_w_id < S_DAT_W_SLICE_NUM; s_dat_w_id = s_dat_w_id + 1) begin : gen_s_dat_width_slice

            wire s_dat_bank_wr_en;
            wire s_dat_bank_rd_en;

            assign s_dat_bank_wr_en = s_dat_wr_en_mux &&
                                      (s_dat_wr_bank == s_dat_bank_id[S_DAT_BANK_SEL_W-1:0]);

            assign s_dat_bank_rd_en = s_dat_rd_en_mux &&
                                      (s_dat_rd_bank == s_dat_bank_id[S_DAT_BANK_SEL_W-1:0]);

            tpsram_2048x64m4b u_mem (
                .QB       (s_dat_sram_qb[s_dat_bank_id][s_dat_w_id]),

                // Port A: write
                .ADRA     (s_dat_wr_addr_in_bank),
                .DA       (s_dat_wr_data_mux[64*s_dat_w_id +: 64]),
                .WEA      (s_dat_bank_wr_en),
                .MEA      (s_dat_bank_wr_en),

                .CLK      (clk),

                .RME      (1'b0),
                .RM       (4'b0011),
                .WA       (2'b10),
                .WPULSE   (3'b000),
                .TEST_RNM (1'b0),
                .LS       (1'b0),
                .BC0      (1'b0),
                .BC1      (1'b1),
                .BC2      (1'b0),

                // Port B: read
                .ADRB     (s_dat_rd_addr_in_bank),
                .MEB      (s_dat_bank_rd_en),

                .TEST1    (1'b0),
                .TESTRWM  (1'b0)
            );

        end
    end
endgenerate


// ------------------------------------------------------------
// Read data mux
// ------------------------------------------------------------
reg [127:0] s_dat_rd_dat_mux;

always @(*) begin
    s_dat_rd_dat_mux = 128'd0;

    case (s_dat_rd_bank_d)
        2'd0: begin
            s_dat_rd_dat_mux[ 0 +: 64] = s_dat_sram_qb[0][0];
            s_dat_rd_dat_mux[64 +: 64] = s_dat_sram_qb[0][1];
        end

        2'd1: begin
            s_dat_rd_dat_mux[ 0 +: 64] = s_dat_sram_qb[1][0];
            s_dat_rd_dat_mux[64 +: 64] = s_dat_sram_qb[1][1];
        end

        2'd2: begin
            s_dat_rd_dat_mux[ 0 +: 64] = s_dat_sram_qb[2][0];
            s_dat_rd_dat_mux[64 +: 64] = s_dat_sram_qb[2][1];
        end

        2'd3: begin
            s_dat_rd_dat_mux[ 0 +: 64] = s_dat_sram_qb[3][0];
            s_dat_rd_dat_mux[64 +: 64] = s_dat_sram_qb[3][1];
        end

        default: begin
            s_dat_rd_dat_mux = 128'd0;
        end
    endcase
end

assign s_dat_rd_data_mux = s_dat_rd_dat_mux;

`endif

///////////////////////////////////////////////////////

//=== 4. WT 读控制(gemm_wt_buf_ctrl) ============================================
wire [s_WT_BRAM_NUM-1:0]                   WT_buf_rd_en;
wire [S_LOG2_WT_BUF_DEPTH-1:0]             WT_buf_rd_addr;
wire [s_WT_BRAM_NUM-1:0]                   WT_buf_out_vld;
wire [s_WT_BRAM_NUM*S_TIN*s_MAX_WT_DW-1:0] WT_buf_out;
wire [s_WT_BRAM_NUM*S_TIN*s_MAX_WT_DW-1:0] WT_buf_out_mem;
gemm_wt_buf_ctrl #(
    .TOUT               (TOUT),
    .S_WT_BUF_LOG2BITS  (S_WT_BUF_LOG2BITS),
    .s_MAX_WT_DW        (s_MAX_WT_DW),
    .s_WT_BRAM_NUM      (s_WT_BRAM_NUM),
    .s_log2_WT_BRAM_NUM (s_log2_WT_BRAM_NUM)
) u_wt_buf_ctrl
(
    .clk            (clk),
    .rst_n          (rst_n),

    // from FSM
    .rd_wt_vld      (rd_wt_vld),
    .rd_wt_rdy      (rd_wt_rdy),
    .rd_wt_addr     (rd_wt_addr),

    // signal to/from logic memorys
    .mem_rd_en      (WT_buf_rd_en),
    .mem_rd_addr    (WT_buf_rd_addr),
    .mem_rd_dat_vld (WT_buf_out_vld),
    .mem_rd_dat     (WT_buf_out),

    .BUF2MAC_wt_vld (BUF2MAC_wt_vld),
    .BUF2MAC_wt     (BUF2MAC_wt)
);

//=== 5. WT 存储:model_sw 复用 + 读出侧 ECC ==================================
// WT BUF 的读写口复用:model_sw = 0 时接权重 DMA 和 gemm_wt_buf_ctrl,model_sw = 1 时接 mem5(CPU 直接读写)。
//   数据通路宽度随 TOUT,同 DAT 侧;行地址宽度 S_LOG2_WT_BRAM_DEPTH 随 TOUT 和容量变化
//   (默认容量 2^16 bit:Tout 8 → 512 行 9 位,Tout 16 → 256 行 8 位,Tout 32 → 128 行 7 位)。
localparam S_WT_MUX_DW = S_TIN * s_MAX_WT_DW;  // Tout 8 = 128,Tout 16 = 256

wire                            s_wt_wr_en_mux;
wire [S_LOG2_WT_BRAM_DEPTH-1:0] s_wt_wr_addr_mux;
wire [S_WT_MUX_DW-1:0]          s_wt_wr_data_mux;

wire                            s_wt_rd_en_mux;
wire [S_LOG2_WT_BRAM_DEPTH-1:0] s_wt_rd_addr_mux;

wire                   s_wt_rd_vld_mux;
wire [S_WT_MUX_DW-1:0] s_wt_rd_data_mux;


// ------------------------------------------------------------
// Write mux
// ------------------------------------------------------------
assign s_wt_wr_en_mux = model_sw ? mem5_wen   : dma2buf_WT_wr_en;
// mem5 的行号端口写死 9 位(深度 512),WT BUF 的行地址按 S_LOG2_WT_BRAM_DEPTH 定宽。中间用等宽的 wire
//   隐式零扩展 / 截断,这样 s_WT_BUF_LOG2BITS = 18(深度 1024)也能综合:
//   · 深度 512(s_WT_BUF_LOG2BITS = 17,交付配置):9 位对 9 位,原样;
//   · 深度 1024:CPU 侧(model_sw = 1)只能寻到前 512 行。交付固件 model_sw 恒 0,不走这条路;
//     要让 CPU 寻到全部行,得把 mem5 的 9 位地址一路加宽(5 个 RTL 文件 + gen_acc_top.py)。
wire [S_LOG2_WT_BRAM_DEPTH-1:0] mem5_waddr_fit = mem5_waddr;  // 隐式零扩展/截断
assign s_wt_wr_addr_mux = model_sw ? mem5_waddr_fit : dma2buf_WT_wr_addr[S_LOG2_WT_BRAM_DEPTH-1:0];
assign s_wt_wr_data_mux = model_sw ? {{(S_WT_MUX_DW-128){1'b0}}, mem5_wdata} : dma2buf_WT_wr_data;


// ------------------------------------------------------------
// Read mux
// ------------------------------------------------------------
assign s_wt_rd_en_mux = model_sw ? mem5_ren   : WT_buf_rd_en;
// 读侧同理(mem5_raddr 也是 9 位)。
wire [S_LOG2_WT_BRAM_DEPTH-1:0] mem5_raddr_fit = mem5_raddr;  // 隐式零扩展/截断
// 深度超过 512 行时仿真开头打印一次提示:mem5 只能寻到前 512 行。只有 $display,不产生逻辑;不设 plusarg 开关,总是打印。
`ifndef SYNTHESIS
initial if (S_LOG2_WT_BRAM_DEPTH > 9) begin
    $display("[gemm_buf] ★★ mem5 地址只有 9 位(端口写死)，而权重缓存深度是 %0d 行。", (1<<S_LOG2_WT_BRAM_DEPTH));
    $display("[gemm_buf]    ⇒ model_sw=1 的 CPU 直写路只能寻到前 512 行。要全寻到，得把 mem5_[wr]addr 那 9 位一路加宽(5 个 RTL 文件 + gen_acc_top.py)。见 踩坑总账 §9.47。");
end
`endif
assign s_wt_rd_addr_mux = model_sw ? mem5_raddr_fit : WT_buf_rd_addr[S_LOG2_WT_BRAM_DEPTH-1:0];


// ------------------------------------------------------------
// Read data return demux
// ------------------------------------------------------------
assign WT_buf_out_vld = (!model_sw) ? s_wt_rd_vld_mux  : 1'b0;
`ifdef WT_ECC_FP16
// ---------------------------------------------------------------------------
// FP16 权重内嵌 SECDED:每个 FP16 让出低 2 位尾数当校验位,16 个一组凑 32 位校验 ——
//   存储和 DMA 带宽不增加,代价是权重相对误差 0.128%。rad_on = 0 时原样直通。
//   要求一行 256 位(S_WT_MUX_DW == 256,Tout 16);Tout 8 一行 128 位不满一组,不接。
//   纠错开关目前是编译期宏 WT_RAD_ON,没有接 CSR。
// ---------------------------------------------------------------------------
`ifdef WT_RAD_ON
wire                   wt_rad_on_w = 1'b1;
`else
wire                   wt_rad_on_w = 1'b0;
`endif
wire [S_WT_MUX_DW-1:0] s_wt_ecc_fixed;
// ⚠ 下面三根线(以及交织分支里的 s_ilv_*_det / _cor / _unc)接出来后没有读者:ECC 的检出 / 纠正 / 不可纠状态目前没有上报出口。
wire s_wt_ecc_det, s_wt_ecc_cor, s_wt_ecc_unc;
generate if (S_WT_MUX_DW == 256) begin : g_wt_ecc_fp16
`ifdef WT_ECC_ILV
    // 交织时纠错已在 bank 读出侧(解交织之后)做完,s_wt_rd_data_mux 就是纠正后的数据,这里不再解码。
    assign s_wt_ecc_fixed = s_wt_rd_data_mux;
    assign {s_wt_ecc_det, s_wt_ecc_cor, s_wt_ecc_unc} = 3'b0;
`else
    common_misc_wt_ecc_fp16_dec u_wt_ecc_fp16 (
        .word_i              (s_wt_rd_data_mux),
        .rad_on_i            (wt_rad_on_w),
        .wt_o                (s_wt_ecc_fixed),
        .err_detected_o      (s_wt_ecc_det),
        .err_corrected_o     (s_wt_ecc_cor),
        .err_uncorrectable_o (s_wt_ecc_unc)
    );
`endif
end else begin : g_no_ecc
    assign s_wt_ecc_fixed = s_wt_rd_data_mux;
    assign {s_wt_ecc_det, s_wt_ecc_cor, s_wt_ecc_unc} = 3'b0;
end endgenerate
assign WT_buf_out = (!model_sw) ? s_wt_ecc_fixed : {S_WT_MUX_DW{1'b0}};
`else
assign WT_buf_out = (!model_sw) ? s_wt_rd_data_mux : {S_WT_MUX_DW{1'b0}};
`endif

assign mem5_rdata = model_sw ? s_wt_rd_data_mux[127:0] : 128'd0;



//=== 6. WT 存储体:双 bank common_misc_center_buf(+ 交织)/ T22NM SRAM ====================
// ============================================================
// 双 bank 的 WT BUF:bank = 行号最低位(偶 / 奇),bank 内行号 = 行号[MSB:1]。
//   双写:主口和第二写口同拍各写一个 bank(INT4 pair,上游保证一偶一奇);
//   单写(FP16 / TRP / model_sw):按行号最低位写对应的 bank,等价于一块单 bank 的缓存。
//   读:两个 bank 用同一个 bank 内行号并读,输出按打了一拍的行号最低位选一个。
// ============================================================

`ifndef T22NM

// 第二写口(model_sw 时不用)
wire                            s_wt_wr_en2 = model_sw ? 1'b0 : dma2buf_WT_wr_en2;
wire [S_LOG2_WT_BRAM_DEPTH-1:0] s_wt_wr_addr2 = dma2buf_WT_wr_addr2[S_LOG2_WT_BRAM_DEPTH-1:0];
wire [S_WT_MUX_DW-1:0]          s_wt_wr_data2 = dma2buf_WT_wr_data2;

wire wt_wr0_odd = s_wt_wr_addr_mux[0];
wire wt_wr1_odd = s_wt_wr_addr2[0];
// bank0(偶):主口偶写 或 第二口偶写;bank1(奇)对称
wire                            wtb0_wr_en = (s_wt_wr_en_mux & ~wt_wr0_odd) | (s_wt_wr_en2 & ~wt_wr1_odd);
wire [S_LOG2_WT_BRAM_DEPTH-2:0] wtb0_wr_addr = (s_wt_wr_en_mux & ~wt_wr0_odd) ? s_wt_wr_addr_mux[S_LOG2_WT_BRAM_DEPTH-1:1]
                                                                              : s_wt_wr_addr2  [S_LOG2_WT_BRAM_DEPTH-1:1];
wire [S_WT_MUX_DW-1:0]          wtb0_wr_data = (s_wt_wr_en_mux & ~wt_wr0_odd) ? s_wt_wr_data_mux : s_wt_wr_data2;
wire                            wtb1_wr_en = (s_wt_wr_en_mux &  wt_wr0_odd) | (s_wt_wr_en2 &  wt_wr1_odd);
wire [S_LOG2_WT_BRAM_DEPTH-2:0] wtb1_wr_addr = (s_wt_wr_en_mux &  wt_wr0_odd) ? s_wt_wr_addr_mux[S_LOG2_WT_BRAM_DEPTH-1:1]
                                                                              : s_wt_wr_addr2  [S_LOG2_WT_BRAM_DEPTH-1:1];
wire [S_WT_MUX_DW-1:0] wtb1_wr_data = (s_wt_wr_en_mux &  wt_wr0_odd) ? s_wt_wr_data_mux : s_wt_wr_data2;

wire [S_WT_MUX_DW-1:0] wtb0_rd_dat, wtb1_rd_dat;
wire                   wtb0_rd_vld, wtb1_rd_vld;
reg                    wt_rd_sel_r;  // 读出晚 1 拍,选择位跟着打一拍
always @(posedge clk) if (s_wt_rd_en_mux) wt_rd_sel_r <= s_wt_rd_addr_mux[0];

common_misc_center_buf  #
(
   .DATA_WIDTH (S_TIN * s_MAX_WT_DW),
   .DEPTH      (S_WT_BRAM_DEPTH / 2),
   .log2_DEPTH (S_LOG2_WT_BRAM_DEPTH - 1)
) u_wt_buf_b0
(
    .clk        (clk),
    .rst_n      (rst_n),
    .wr_en      (wtb0_wr_en),
    .wr_addr    (wtb0_wr_addr),
    .wr_dat     (wtb0_wr_data),
    .rd_en      (s_wt_rd_en_mux),
    .rd_addr    (s_wt_rd_addr_mux[S_LOG2_WT_BRAM_DEPTH-1:1]),
    .rd_dat_vld (wtb0_rd_vld),
    .rd_dat     (wtb0_rd_dat)
);

common_misc_center_buf  #
(
   .DATA_WIDTH (S_TIN * s_MAX_WT_DW),
   .DEPTH      (S_WT_BRAM_DEPTH / 2),
   .log2_DEPTH (S_LOG2_WT_BRAM_DEPTH - 1)
) u_wt_buf_b1
(
    .clk        (clk),
    .rst_n      (rst_n),
    .wr_en      (wtb1_wr_en),
    .wr_addr    (wtb1_wr_addr),
    .wr_dat     (wtb1_wr_data),
    .rd_en      (s_wt_rd_en_mux),
    .rd_addr    (s_wt_rd_addr_mux[S_LOG2_WT_BRAM_DEPTH-1:1]),
    .rd_dat_vld (wtb1_rd_vld),
    .rd_dat     (wtb1_rd_dat)
);

assign s_wt_rd_vld_mux = wtb0_rd_vld | wtb1_rd_vld;
`ifdef WT_ECC_ILV
`ifndef WT_ECC_FP16
  // 交织依赖 WT_ECC_FP16 提供的 wt_rad_on_w 与解码器,单开必错,直接报出来。
  ILV_REQUIRES_WT_ECC_FP16 _err();
`endif
// ---------------------------------------------------------------------------
// 跨码字交织抗多位翻转(MBU),只在双 bank 结构下成立。
//   两个 bank 同拍各读出一个码字,正好是行号相邻的一对。顺序必须是 解交织 → 两个都解码 → 再二选一:
//   先二选一的话拿到的是半个交织码字,解码器校验不了。
//   一次 MBU 打中物理相邻的两位 → 分落两个码字 → 各是单错 → 都能纠。不加寄存器、不加延迟,代价是多一个解码器。
//   交织决定权重在存储里怎么摆,所以 ILV_ON 是编译期参数,不能运行时切换。见 docs/权重ECC跨组交织-抗MBU.md。
// ---------------------------------------------------------------------------
wire [2*S_WT_MUX_DW-1:0] s_wt_phys_row = {wtb1_rd_dat, wtb0_rd_dat};
wire [S_WT_MUX_DW-1:0]   s_wt_cw_a, s_wt_cw_b;
common_misc_wt_ecc_ilv #(
    .W      (S_WT_MUX_DW),
    .ILV_ON (1)
) u_wt_ilv
(
    .phys_i (s_wt_phys_row),
    .phys_o (),
    .cw_a_o (s_wt_cw_a),
    .cw_b_o (s_wt_cw_b),
    .cw_a_i ({S_WT_MUX_DW{1'b0}}),
    .cw_b_i ({S_WT_MUX_DW{1'b0}})
);
wire [S_WT_MUX_DW-1:0] s_wt_ilv_fix_a, s_wt_ilv_fix_b;
wire                   s_ilv_a_det, s_ilv_a_cor, s_ilv_a_unc, s_ilv_b_det, s_ilv_b_cor, s_ilv_b_unc;
common_misc_wt_ecc_fp16_dec u_wt_ecc_ilv_a (
    .word_i              (s_wt_cw_a),
    .rad_on_i            (wt_rad_on_w),
    .wt_o                (s_wt_ilv_fix_a),
    .err_detected_o      (s_ilv_a_det),
    .err_corrected_o     (s_ilv_a_cor),
    .err_uncorrectable_o (s_ilv_a_unc)
);
common_misc_wt_ecc_fp16_dec u_wt_ecc_ilv_b (
    .word_i              (s_wt_cw_b),
    .rad_on_i            (wt_rad_on_w),
    .wt_o                (s_wt_ilv_fix_b),
    .err_detected_o      (s_ilv_b_det),
    .err_corrected_o     (s_ilv_b_cor),
    .err_uncorrectable_o (s_ilv_b_unc)
);
// 纠正之后再按行号最低位选出本拍要的那一个
assign s_wt_rd_data_mux = wt_rd_sel_r ? s_wt_ilv_fix_b : s_wt_ilv_fix_a;
`else
assign s_wt_rd_data_mux = wt_rd_sel_r ? wtb1_rd_dat : wtb0_rd_dat;
`endif

`else

// ============================================================
// 128(W) × 512(D) = 8KB
// Directly mapped to one tpsram_512x128m2b
// ============================================================
// WT_buf_out_mem 在第 4 段和 WT_buf_out 一起声明。

reg s_wt_rd_vld_mux_r;

always @(posedge clk or negedge rst_n) begin
    if (~rst_n)
        s_wt_rd_vld_mux_r <= 1'b0;
    else
        s_wt_rd_vld_mux_r <= s_wt_rd_en_mux;
end

assign s_wt_rd_vld_mux = s_wt_rd_vld_mux_r;


// ⚠ 这个分支没有接 dma2buf_WT_wr_en2 / _wr_addr2 / _wr_data2(INT4 的第二写口),也没有偶 / 奇双 bank。
tpsram_512x128m2b u_WT_buf_mem (
    .QB       (WT_buf_out_mem),

    // Port A: write
    .ADRA     (s_wt_wr_addr_mux),
    .DA       (s_wt_wr_data_mux),
    .WEA      (s_wt_wr_en_mux),
    .MEA      (s_wt_wr_en_mux),

    .CLK      (clk),

    .RME      (1'b0),
    .RM       (4'b0011),
    .WA       (2'b10),
    .WPULSE   (3'b000),
    .TEST_RNM (1'b0),

    // Low-power control
    .LS       (1'b0),

    .BC0      (1'b0),
    .BC1      (1'b1),
    .BC2      (1'b0),

    // Port B: read
    .ADRB     (s_wt_rd_addr_mux),
    .MEB      (s_wt_rd_en_mux),

    .TEST1    (1'b0),
    .TESTRWM  (1'b0)
);

assign s_wt_rd_data_mux = WT_buf_out_mem;

`endif

// 宽装载的第二行:读行号是偶数时偶 bank 给本行、奇 bank 给下一行;奇 bank 那一行在这里另打一拍(和 gemm_wt_buf_ctrl
//   里 BUF2MAC_wt 的输出寄存同一拍),和 BUF2MAC_wt 一起进阵列。纠错与第一行同一种(交织时用解交织后的第二个码字)。
generate if (GEMM_WT_RD_DW == 2 * S_WT_BRAM_WIDTH) begin : g_wt_wide_out
`ifdef T22NM
    GEMM_WT_RD_DW_512_needs_the_dual_bank_buffer u_err ();  // T22NM 的 WT 是单块 SRAM,没有第二个 bank:故意编不过
`else
    wire [S_WT_MUX_DW-1:0] s_wt_hi_raw;
`ifdef WT_ECC_ILV
    assign s_wt_hi_raw = s_wt_ilv_fix_b;
`else
    assign s_wt_hi_raw = wtb1_rd_dat;
`endif
    wire [S_WT_MUX_DW-1:0] s_wt_hi_fixed;
`ifdef WT_ECC_FP16
`ifdef WT_ECC_ILV
    assign s_wt_hi_fixed = s_wt_hi_raw;
`else
    if (S_WT_MUX_DW == 256) begin : g_hi_ecc
        common_misc_wt_ecc_fp16_dec u_wt_ecc_fp16_hi (
            .word_i              (s_wt_hi_raw),
            .rad_on_i            (wt_rad_on_w),
            .wt_o                (s_wt_hi_fixed),
            .err_detected_o      (),
            .err_corrected_o     (),
            .err_uncorrectable_o ()
        );
    end else begin : g_hi_no_ecc
        assign s_wt_hi_fixed = s_wt_hi_raw;
    end
`endif
`else
    assign s_wt_hi_fixed = s_wt_hi_raw;
`endif
    reg [S_WT_MUX_DW-1:0] wt2_r;
    always @(posedge clk) wt2_r <= model_sw ? {S_WT_MUX_DW{1'b0}} : s_wt_hi_fixed;
    assign BUF2MAC_wt2 = wt2_r;
`endif
end else begin : g_wt_narrow_out
    assign BUF2MAC_wt2 = {(S_TIN*s_MAX_WT_DW){1'b0}};
end endgenerate

endmodule
