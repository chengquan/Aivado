`include "MATRIX_defines.vh"
`include "acc_dbg.vh"

//=================================================================
// gemm_top —— 矩阵乘 C[M,N] = A[M,K]·B[K,N] 一次 批(= 一个权重 head)的数据通路顶层,只有连线和少量胶水逻辑。
//
//   上级:gemm_ctrl_top。
//   下级(实例名):gemm_dma(u_dma)、gemm_buf(u_buf)、gemm_fsm_dat(u_fsm_dat)、gemm_fsm_wt(u_fsm_wt)、
//                 gemm_systolic_top(u_systolic_top)、gemm_gelu(u_gelu)、common_misc_hs_fifo(u_hs_fifo_cacc_out)、
//                 common_dma_wr(u_activation_wdma,写回)。
//
// 数据流:
//   DDR ─读(激活)─► gemm_dma ─► DAT BUF ┐
//   DDR ─读(权重)─► gemm_dma ─► WT  BUF ┴► gemm_fsm_dat / _wt 按循环次序读 ─► gemm_systolic_top(阵列 + 累加)
//       ─► gemm_gelu(可选 +bias、可选 GELU)─► u_hs_fifo_cacc_out ─► u_activation_wdma(common_dma_wr)─写─► DDR
//
// 控制:
//   start        单拍脉冲,同一拍扇出给两路 DMA、BUF 初始化、两个 FSM 和写回 DMA。
//   完成         本模块不给 done:写回完成由 MCIF 的 wr_rsp_complete 直接报给 gemm_ctrl_top。
//   dma_wt_busy  权重 DMA 忙(定义 TRP_OP_MUTEX 时还含数据 DMA),gemm_ctrl_top 用它挂起下一次 start。
//
// 矩阵的形状:A 是一次 批 的激活,DDR 里按 head × token 排(DMA 按这个读);在核内展平成 M = head 数 × token 数 行,
//   K = 输入通道数、N = 输出通道数,都已在 gemm_ctrl_top 向上取整到 TOUT 的倍数。M、M 的块数在本模块算一次(第 1 段),
//   两个读循环、DAT BUF 读口共用。读循环的次序(内 → 外)块内行 → k 组 → m 块 → n 组,见 gemm_fsm_dat 的文件头。
//
// 主要参数:TOUT(一拍的通道数 = 阵列输入并行度 S_TIN)、S_DAT_BUF_LOG2BITS / S_WT_BUF_LOG2BITS(两块缓存的容量)、
//   S_CACC_OUT_DEP(输出 FIFO 深度 = credit 数 + 阵列与累加的在途拍数)。
//
// 激活复用(dma_dat_reuse):act_hstride==0 表示各 批 共用同一份激活,只有 op 内第一次 批
//   真读(head_first_q),之后不启动数据 DMA、DAT BUF 的装载状态也不清。
//
// 输出侧反压:阵列和 gemm_gelu 都是没有反压的固定延迟流水,靠 gemm_buf 里的 credit 计数限流 ——
//   每发出一次会产出输出的读扣 1,u_hs_fifo_cacc_out 每出队一拍(credit_vld)还 1,初值 TOUT+1。
//
// 文件结构:
//   1. start 扇出与矩阵形状          2. 激活复用判定          3. 内部连线声明
//   4. gemm_dma                  5. gemm_buf            6. 读循环 gemm_fsm_dat / gemm_fsm_wt 与探针
//   7. gemm_systolic_top 与探针        8. gemm_gelu + 输出 FIFO    9. 写回(common_dma_wr)
//=================================================================
module gemm_top
#(
    parameter TOUT                  = 16,                                                 // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_DAT_BUF_LOG2BITS    = 20,                                                    // DAT BUF 总容量 = 2^本值 bit,上层可设(默认 2^20)
    parameter S_WT_BUF_LOG2BITS     = 16,                                                    // WT BUF 总容量 = 2^本值 bit,上层可设(默认 2^16)
    parameter LOG2_TOUT             = $clog2(TOUT),                                          // log2(TOUT),随 TOUT 算出
    parameter AXI_DW                = `MAX_DAT_DW * TOUT * `Tb,                              // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter S_TIN                 = TOUT,                                                  // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter S_LOG2_TIN            = $clog2(S_TIN),                                         // log2(S_TIN)
    parameter S_TN                  = (TOUT / 2),                                            // 一个 gemm_group_col_mac 的输出通道数 = TOUT/2,阵列恒 2 组
    parameter S_DAT_BRAM_DEPTH      = ((1 << S_DAT_BUF_LOG2BITS) / S_TIN / `MAX_DAT_DW / `s_DAT_BRAM_NUM),  // DAT BUF 行数 = 总位数 / 一行(S_TIN 个 FP16)(Tout16 时 4096)
    parameter S_LOG2_DAT_BRAM_DEPTH = $clog2(S_DAT_BRAM_DEPTH),                              // DAT BUF 块内行地址位宽
    parameter S_WT_BRAM_WIDTH       = (`s_MAX_WT_DW * TOUT),                                 // WT BUF 一行的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_DEPTH       = ((1 << S_WT_BUF_LOG2BITS) / S_WT_BRAM_WIDTH / `s_WT_BRAM_NUM),  // WT BUF 总行数 = 总位数 / 行宽(偶 / 奇两个 bank 各一半)
    parameter S_LOG2_WT_BRAM_DEPTH  = $clog2(S_WT_BRAM_DEPTH),                               // WT BUF 行地址位宽
    parameter S_LOG2_DAT_BUF_DEPTH  = (S_LOG2_DAT_BRAM_DEPTH + `s_log2_DAT_BRAM_NUM),        // DAT BUF 行地址位宽 = 块内地址位宽 + 块号位宽(块数恒 1)
    parameter S_SYSTOLIC_DELAY      = (TOUT / S_TN),                                         // 列组个数(恒 2),阵列输出对齐补的拍数
    parameter S_ADD_TREE_DELAY      = (S_LOG2_TIN + 2),                                      // 乘加核 common_fp_fp16fp16_mac_top 的拍数 = log2(S_TIN)+2
    parameter S_MAC_LATENCY         = (S_ADD_TREE_DELAY + `s_DSP_Delay + S_SYSTOLIC_DELAY),  // 进阵列到点积出来的拍数(Tout16 = 9),旁带按它延迟
    parameter S_FSM_CREDIT_NUM      = (TOUT + 1),                                            // credit 初值 = TOUT+1:在途加输出 FIFO 里最多这么多拍
    parameter S_CACC_OUT_DEP        = (S_FSM_CREDIT_NUM + S_MAC_LATENCY + `s_CACC_LATENCY),  // 输出 FIFO 深度 = credit 数 + 阵列与累加的在途拍数(Tout16 = 28)
    parameter S_LOG2_CACC_OUT_DEP   = $clog2(S_CACC_OUT_DEP),                                // 输出 FIFO 地址位宽
    parameter MAX_BN_DW             = `MAX_BN_DW,                                            // 输出每通道的位宽(FP16 = 16)
    parameter MAX_DAT_DW            = `MAX_DAT_DW,                                           // 一个数据元素的位宽(FP16 = 16)
    parameter MAX_FP_DW             = `MAX_FP_DW,                                            // 阵列点积与累加用的浮点位宽(FP20 = 20)
    parameter Tb                    = `Tb,                                                   // 数据宽的倍数,宏 Tb 恒为 1
    parameter log2_AXI_BURST_LEN    = `log2_AXI_BURST_LEN,                                   // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch        = `log2_Matrix_ch,                                       // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel     = `log2_Matrix_pixel,                                    // token 数 / head 数字段的位宽,宏 log2_Matrix_pixel(16)
    parameter s_CACC_LATENCY        = `s_CACC_LATENCY,                                       // 宏 s_CACC_LATENCY 的值(2),只往下透传;S_CACC_OUT_DEP 用的是宏本身
    parameter s_DAT_BRAM_NUM        = `s_DAT_BRAM_NUM,                                       // DAT BUF 块数,宏 s_DAT_BRAM_NUM(1);只往下透传
    parameter s_DSP_Delay           = `s_DSP_Delay,                                          // 宏 s_DSP_Delay 的值(1),只往下透传;S_MAC_LATENCY 用的是宏本身
    parameter s_MAX_WT_DW           = `s_MAX_WT_DW,                                          // 一个权重元素的位宽(FP16 = 16)
    parameter s_WT_BRAM_NUM         = `s_WT_BRAM_NUM,                                        // WT BUF 块数,宏 s_WT_BRAM_NUM(1)
    parameter s_log2_DAT_BRAM_NUM   = `s_log2_DAT_BRAM_NUM,                                  // DAT BUF 块号位宽(块数 1 时为 0)
    parameter s_log2_WT_BRAM_NUM    = `s_log2_WT_BRAM_NUM,                                   // WT BUF 块号位宽(块数 1 时为 0)
    parameter GEMM_WT_PREFETCH      = 0,  // 下一个 head 预取的读命令条数(0 = 不预取;见 gemm_dma_wt_f2w)
    parameter GEMM_WT_RD_DW         = 0                                                    // 权重装载收数宽度:两行(2 × Tout × 16)时 F2W + FP16 一拍两行(读口 2、BUF 双 bank 同读、阵列一拍装两行)
)
(
    input                                       clk,                         // 时钟
    input                                       rst_n,                       // 复位,低有效

    input                                       start,                       // 单拍:启动一次 批,同拍扇出给两路 DMA、BUF、两个 FSM 和写回
    input                                       gelu_en,                     // CSR mode.post.gelu_en:输出过 GELU(接 u_gelu 的 en)
    input                                       bias_en,                     // CSR mode.post.bias_en:输出加逐通道 bias
    input  [31:0]                               bias_base_addr,              // 本批 bias 那一拍的地址(初值 CSR bias_base,每批加一拍),权重 DMA 末尾追加读(读回的 bias_dat 喂 u_gelu)
    output                                      dma_wt_busy,                 // 权重 DMA 忙;gemm_ctrl_top 等它为 0 才放行下一个 批
    input                                       abt_mode,                    // 1 = TRP 模式(= abt_working)
    input                                       aw_mode,                    // 1 = F2W 模式(= aw_working)
    input                                       int4_en,                     // FMT.wt_fmt = INT4:aw 的权重是 INT4
    input                                       wt_rd2_ok,                   // 1 = 本 op 的权重基址 / 组步长 / 批步长都按宽拍对齐(gemm_ctrl_top 判)
    input                                     wt_pf_ok,             // 1 = 还有下一个 head、可以预取它的权重读(gemm_ctrl_top 给)
    input      [31:0]                         wt_pf_base,           // 下一个 head 的权重基址

    input  [31:0]                               wt_base,                // 本 批 的权重基址(字节):初值 CSR wt_base,每个 批 加 wt_hstride
    input  [31:0]                               wt_gstride,              // CSR wt_gstride:权重相邻通道组的地址步长(字节)
    input  [31:0]                               act_base,        // 本 批 的激活基址(字节):初值 CSR act_base,每个 批 加一次 head 偏移
    input  [31:0]                               act_hstride,      // CSR act_hstride
    input  [31:0]                               act_gstride,      // CSR act_gstride
    input  [31:0]                               out_base,       // 本 批 的输出基址(字节):初值 CSR out_base,每个 批 加一次 head 偏移
    input  [31:0]                               out_hstride,     // CSR out_hstride
    input  [31:0]                               out_gstride,     // CSR out_gstride

    input  [log2_Matrix_ch-1:0]                 k_pad,                        // 输入通道数,已向上取整到 TOUT 的倍数(CSR k 取整)
    input  [log2_Matrix_ch-LOG2_TOUT-1:0]       k_groups,               // 输入通道组数 = ceil(k_pad / TOUT)
    input  [log2_Matrix_ch-LOG2_TOUT-1:0]       n_groups,              // 输出通道组数 = ceil(n_pad / TOUT)
    input  [log2_Matrix_pixel-1:0]              wt_rows,                  // wt_rows:权重 DMA 每组的行数(abt 是 n = key token 数,aw 是 k = 输入通道数)
    input  [log2_Matrix_pixel-1:0]              m,                 // CSR m:激活 token 数,当 W 维
    input  [log2_Matrix_pixel-1:0]              act_per_wt,                // = CSR act_per_wt_minus1 + 1:一次 批 的 A head 数,当 H 维
    input  [MAX_FP_DW-1:0]                      out_scale,                  // CSR out_scale:乘在每个输出上的 FP20 系数


    // rd CMD to MCIF (dat)
    output                                      dma2mcif_dat_rd_req_vld,     // MCIF 读请求:有效
    input                                       dma2mcif_dat_rd_req_rdy,     // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       dma2mcif_dat_rd_req_pkt,     // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移
    // rd response from MCIF (dat)
    input                                       mcif2dma_dat_rd_resp_vld,    // MCIF 读响应(数据):有效
    output                                      mcif2dma_dat_rd_resp_rdy,    // = 激活 skid FIFO 不满(与 working 无关)
    input  [AXI_DW-1:0]                         mcif2dma_dat_rd_resp_pkt,    // 一拍读数据:一个 token 的一个通道组(TOUT 个 FP16)
    output                                      dma2mcif_dat_rd_fifo_pop,    // 每收下一拍给一拍,归还 MCIF 的读 credit

    //////////////////////////////////////////////
    // rd CMD to MCIF (Conv_dma wt)
    output                                      dma2mcif_wt_rd_req_vld,      // MCIF 读请求:有效
    input                                       dma2mcif_wt_rd_req_rdy,      // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       dma2mcif_wt_rd_req_pkt,      // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移;bias 那条是 {0, bias_base_addr, 0}
    // rd wt
    input                                       mcif2dma_wt_rd_resp_vld,     // MCIF 读响应(数据):有效
    output                                      mcif2dma_wt_rd_resp_rdy,     // INT4 时 = 解压器 in_rdy;否则 = 两个 scatter 的 rdy 汇聚,bias 相位时恒 1
    input  [AXI_DW-1:0]                         mcif2dma_wt_rd_resp_pkt,     // 一拍读数据:TOUT 个 FP16 权重;INT4 时是 scale 拍或 4·TOUT 个 INT4;末尾的 bias 拍是 TOUT 个 FP16
    output                                      dma2mcif_wt_rd_fifo_pop,     // 每收下一拍给一拍,归还 MCIF 的读 credit
    output                                      dma2mcif_wt2_rd_req_vld,     // 读口 2(GEMM_WT_RD_DW = 两行 时 F2W 的 FP16 权重):命令有效
    input                                       dma2mcif_wt2_rd_req_rdy,     // 读口 2:命令就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       dma2mcif_wt2_rd_req_pkt,     // 读口 2:{len = 宽拍拍数-1, 基址, 偏移}
    input                                       mcif2dma_wt2_rd_resp_vld,    // 读口 2:响应有效
    output                                      mcif2dma_wt2_rd_resp_rdy,    // 读口 2:响应就绪
    input  [2*AXI_DW-1:0]                       mcif2dma_wt2_rd_resp_pkt,    // 读口 2:一拍两行权重(低半偶行)
    output                                      dma2mcif_wt2_rd_fifo_pop,    // 读口 2:每收下一拍给一拍,归还 credit

    // write path to MCIF
    output                                      Activation2mcif_wr_req_vld,  // 命令相 = working;数据相 = 输出 FIFO 有数 & wr_req_rdy(组合依赖 ready)
    input                                       Activation2mcif_wr_req_rdy,  // MCIF 写请求(命令 / 数据):就绪
    output [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] Activation2mcif_wr_req_pkt,  // 最高位 1 = 命令 {1, 0…, 基址[31:0], nonposted, len, 偏移[31:0]};0 = 数据拍 {0…, 数据}

    input                                       model_sw,                    // 1 = DAT / WT 两块缓存的读写口交给 mem4 / mem5(CPU 直接读写),阵列读不到数
    // ============================================================
    // MEM4: 128(W) x 8192(D) = 128KB
    // ============================================================
    input                                       mem4_wen,                    // DAT BUF 写使能(model_sw = 1 时生效)
    input  [12:0]                               mem4_waddr,                  // DAT BUF 写行号(一行 = 一个 token 的一个通道组)
    input  [127:0]                              mem4_wdata,                  // 写入一行的低 128 位,一行更宽时高位写 0
    input                                       mem4_ren,                    // DAT BUF 读使能(model_sw = 1 时生效)
    input  [12:0]                               mem4_raddr,                  // DAT BUF 读行号
    output [127:0]                              mem4_rdata,                  // 读出行的低 128 位,ren 的下一拍;model_sw = 0 时为 0

    // ============================================================
    // MEM5: 128(W) x 512(D) = 8KB
    // ============================================================
    input                                       mem5_wen,                    // WT BUF 写使能(model_sw = 1 时生效)
    input  [8:0]                                mem5_waddr,                  // WT BUF 写行号(最低位选 bank);只有 9 位,超过 512 行时寻不到后面的行
    input  [127:0]                              mem5_wdata,                  // 写入一行的低 128 位,一行更宽时高位写 0
    input                                       mem5_ren,                    // WT BUF 读使能(model_sw = 1 时生效)
    input  [8:0]                                mem5_raddr,                  // WT BUF 读行号(最低位选 bank);只有 9 位,超过 512 行时寻不到后面的行
    output [127:0]                              mem5_rdata                   // 读出行的低 128 位(未经 ECC),ren 的下一拍;model_sw = 0 时为 0

);

//=== 1. start 扇出与矩阵形状 =================================================
// 同一个 start 同拍扇出给各子模块。bias 那一拍由权重 DMA 在权重流的最后追加读(见 gemm_dma_wt_top),
//   不需要单独的启动;FSM 读权重受 WT BUF 的装载进度节流,和 DMA 同拍启动不会读到没写的行。
wire dma_DAT_start = start;
wire dma_wt_start = start;
wire buf_init = start;
wire fsm_dat_start = start;
wire fsm_wt_start = start;
wire conv_wdma_start = start;  // 只接调试探针;写回 DMA 的 start 直接接 start

// 两个读循环的 done:没有功能读者,只接下面的调试探针
wire fsm_dat_done;
wire fsm_wt_done;

// ⚠ 端口 act_per_wt 实际接的是 act_per_wt_minus1 + 1(见 gemm_ctrl_top 的例化):一次 批 内的 feature head 数。
//   DDR 里 A 按 head(外)× token(内)排,DMA 和写回按这两维走地址;核内把它们展平成 M 行。

// M = head 数 × token 数、m 块数 = ceil(M / TOUT):配置在 start 之前就写好了,这里每拍重算、不复位
//   (M 晚一拍、块数晚两拍跟上配置,start 离写配置远不止两拍)。
reg [2*log2_Matrix_pixel-1:0]           M_rows;
reg [2*log2_Matrix_pixel-LOG2_TOUT-1:0] M_tiles;
always @(posedge clk)
begin
    M_rows  <= act_per_wt * m;
    M_tiles <= (M_rows + TOUT - 1) >> LOG2_TOUT;
end

//=== 2. 激活复用判定 ========================================================
// 激活复用:固件把一个 op 拆成多个 批 且各 批 用同一份激活时(mvm_tile_multi,act_hstride = 0),
//   只有 op 的第一个 批 读激活,之后的 批 直接用 DAT BUF 里的。不复用时每个 批 都重读一遍,
//   单拍的激活读还会打断权重流(仿真:交叉读 2.33 拍 / 权重拍,纯权重 1.41)。
//   head_first_q = 下一个 start 是 op 内的第一个 批;两个模式位都为 0(op 之间)时复位成 1。
reg head_first_q;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        head_first_q <= 1'b1;
    else
        if (~(abt_mode | aw_mode))
            head_first_q <= 1'b1;
        else
            if (start)
                head_first_q <= 1'b0;
wire dma_dat_reuse = (act_hstride == 32'd0) & (~head_first_q);

//=== 3. 内部连线声明 ========================================================
// row information to BUF
wire                           wr_dat_rows_updt;
wire [2*log2_Matrix_pixel-1:0] wr_dat_rows;
// dat to BUF
wire                            dma2buf_DAT_wr_en;
wire [S_LOG2_DAT_BUF_DEPTH-1:0] dma2buf_DAT_wr_addr;
wire [TOUT*MAX_DAT_DW*Tb-1:0]   dma2buf_DAT_wr_data;
// wt to BUF
wire                            dma2buf_WT_wr_en;
wire [S_LOG2_WT_BRAM_DEPTH-1:0] dma2buf_WT_wr_addr;
wire [TOUT*s_MAX_WT_DW-1:0]     dma2buf_WT_wr_data;
// wt to BUF, second write port (INT4 pair)
wire                            dma2buf_WT_wr_en2;
wire [S_LOG2_WT_BRAM_DEPTH-1:0] dma2buf_WT_wr_addr2;
wire [TOUT*s_MAX_WT_DW-1:0]     dma2buf_WT_wr_data2;


// wt information to BUF
wire                            wr_wt_addr_updt;
wire [S_LOG2_WT_BRAM_DEPTH-1:0] wr_wt_addr_dma;

// 输出 FIFO 出队一拍,还一个 credit
wire credit_vld;

// 激活读请求(gemm_fsm_dat → gemm_buf)
wire                                rd_dat_vld;
wire [2*log2_Matrix_pixel-1:0]      rd_dat_m;
wire [log2_Matrix_ch-LOG2_TOUT-1:0] rd_dat_k;
wire                                rd_dat_rdy;
wire                                k_last_comb;
wire                                rd_pass_last_comb;

// 权重读请求(gemm_fsm_wt → gemm_buf)
wire                            rd_wt_vld;
wire                            rd_wt_rdy;
wire                            rd_wt_blk_last_comb;
wire [S_LOG2_WT_BRAM_DEPTH-1:0] rd_wt_addr;

// A 的一行 → 阵列,及同拍的旁带
wire                           BUF2MAC_dat_vld;
wire [S_TIN*MAX_DAT_DW*Tb-1:0] BUF2MAC_dat;
wire                           k_last;
wire                           pass_first;
wire                           pass_last;
wire                           tile_last;

// B 的一行 → 阵列
wire                         BUF2MAC_wt_vld;
wire [S_TIN*s_MAX_WT_DW-1:0] BUF2MAC_wt;
wire [LOG2_TOUT-1:0]         wt_row;
wire [S_TIN*s_MAX_WT_DW-1:0] BUF2MAC_wt2;  // 宽装载时同拍读出的下一行(奇行)
// 宽装载(GEMM_WT_RD_DW = 2 × 一行):只有 F2W + FP16、且权重地址按宽拍对齐的 op 走;TRP、INT4、不对齐的 op 照旧一拍一行。
//   一个 op 里 aw_mode / int4_en / wt_rd2_ok 都不变(后者只看 CSR 的基址和两个步长)。
wire                         wt_wide = (GEMM_WT_RD_DW == 2 * `s_MAX_WT_DW * TOUT) & aw_mode & ~int4_en & wt_rd2_ok;

// 阵列 + 累加的输出:C 的一行
wire                          mac_out_vld;
wire [MAX_DAT_DW*TOUT*Tb-1:0] mac_out;

//=== 4. gemm_dma ==========================================================
// bias 由权重 DMA 在权重流的最后追加读一拍(和 LN 的 γ / β 读法相同),与权重共用一条读通道、不另抢总线;
//   读回的那一拍由 gemm_dma 的 bias_dat 输出,喂 u_gelu。
wire [MAX_BN_DW*TOUT*Tb-1:0] bias_dat;
wire                         bias_pending;  // 这次 start 带 bias,而 bias 那一拍还没有收下(见 gemm_dma_wt_top 第 2 段)

gemm_dma #(
    .TOUT               (TOUT),
    .S_DAT_BUF_LOG2BITS (S_DAT_BUF_LOG2BITS),
    .S_WT_BUF_LOG2BITS  (S_WT_BUF_LOG2BITS),
    .MAX_DAT_DW         (MAX_DAT_DW),
    .Tb                 (Tb),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .s_MAX_WT_DW        (s_MAX_WT_DW),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel),
    .GEMM_WT_RD_DW      (GEMM_WT_RD_DW),
    .GEMM_WT_PREFETCH   (GEMM_WT_PREFETCH)
) u_dma
(
    .clk                      (clk),
    .rst_n                    (rst_n),

    .abt_mode                 (abt_mode),
    .aw_mode                 (aw_mode),
    .int4_en                  (int4_en),
    .wt_rd2_ok                (wt_rd2_ok),
    .wt_pf_ok                 (wt_pf_ok),
    .wt_pf_base                (wt_pf_base),
    .dma_DAT_start            (dma_DAT_start),
    .dma_wt_start             (dma_wt_start),
    .dma_wt_busy              (dma_wt_busy),
    .bias_pending             (bias_pending),

    .k_pad                     (k_pad),
    .m                      (m),
    .act_per_wt                      (act_per_wt),
    .wt_rows               (wt_rows),
    .k_groups            (k_groups),
    .n_groups           (n_groups),

    .act_base     (act_base),
    .act_hstride   (act_hstride),
    .act_gstride   (act_gstride),
    .wt_base             (wt_base),
    .wt_gstride           (wt_gstride),

    .dma_dat_reuse            (dma_dat_reuse),

    // rd CMD to MCIF (dat)
    .dma2mcif_dat_rd_req_vld  (dma2mcif_dat_rd_req_vld),
    .dma2mcif_dat_rd_req_rdy  (dma2mcif_dat_rd_req_rdy),
    .dma2mcif_dat_rd_req_pkt  (dma2mcif_dat_rd_req_pkt),
    // rd response from MCIF (dat)
    .mcif2dma_dat_rd_resp_vld (mcif2dma_dat_rd_resp_vld),
    .mcif2dma_dat_rd_resp_rdy (mcif2dma_dat_rd_resp_rdy),
    .mcif2dma_dat_rd_resp_pkt (mcif2dma_dat_rd_resp_pkt),
    .dma2mcif_dat_rd_fifo_pop (dma2mcif_dat_rd_fifo_pop),

    // rd CMD to MCIF (wt)
    .dma2mcif_wt_rd_req_vld   (dma2mcif_wt_rd_req_vld),
    .dma2mcif_wt_rd_req_rdy   (dma2mcif_wt_rd_req_rdy),
    .dma2mcif_wt_rd_req_pkt   (dma2mcif_wt_rd_req_pkt),
    // rd response from MCIF (wt)
    .mcif2dma_wt_rd_resp_vld  (mcif2dma_wt_rd_resp_vld),
    .mcif2dma_wt_rd_resp_rdy  (mcif2dma_wt_rd_resp_rdy),
    .mcif2dma_wt_rd_resp_pkt  (mcif2dma_wt_rd_resp_pkt),
    .dma2mcif_wt_rd_fifo_pop  (dma2mcif_wt_rd_fifo_pop),
    .dma2mcif_wt2_rd_req_vld  (dma2mcif_wt2_rd_req_vld),
    .dma2mcif_wt2_rd_req_rdy  (dma2mcif_wt2_rd_req_rdy),
    .dma2mcif_wt2_rd_req_pkt  (dma2mcif_wt2_rd_req_pkt),
    .mcif2dma_wt2_rd_resp_vld (mcif2dma_wt2_rd_resp_vld),
    .mcif2dma_wt2_rd_resp_rdy (mcif2dma_wt2_rd_resp_rdy),
    .mcif2dma_wt2_rd_resp_pkt (mcif2dma_wt2_rd_resp_pkt),
    .dma2mcif_wt2_rd_fifo_pop (dma2mcif_wt2_rd_fifo_pop),

    // bias:配置进、锁存的那一拍出
    .bias_en                  (bias_en),
    .bias_base_addr           (bias_base_addr),
    .bias_dat                 (bias_dat),

    // dat to BUF
    .dma2buf_DAT_wr_en        (dma2buf_DAT_wr_en),
    .dma2buf_DAT_wr_addr      (dma2buf_DAT_wr_addr),
    .dma2buf_DAT_wr_data      (dma2buf_DAT_wr_data),
    // row information to BUF
    .wr_dat_rows_updt         (wr_dat_rows_updt),
    .wr_dat_rows              (wr_dat_rows),

    // wt to BUF
    .dma2buf_WT_wr_en         (dma2buf_WT_wr_en),
    .dma2buf_WT_wr_addr       (dma2buf_WT_wr_addr),
    .dma2buf_WT_wr_data       (dma2buf_WT_wr_data),
    .dma2buf_WT_wr_en2        (dma2buf_WT_wr_en2),
    .dma2buf_WT_wr_addr2      (dma2buf_WT_wr_addr2),
    .dma2buf_WT_wr_data2      (dma2buf_WT_wr_data2),
    // wt information to BUF
    .wr_wt_addr_updt          (wr_wt_addr_updt),
    .wr_wt_addr_dma           (wr_wt_addr_dma)
);

//=== 5. gemm_buf ==========================================================
gemm_buf #(
    .TOUT               (TOUT),
    .S_DAT_BUF_LOG2BITS (S_DAT_BUF_LOG2BITS),
    .S_WT_BUF_LOG2BITS  (S_WT_BUF_LOG2BITS),
    .MAX_DAT_DW         (MAX_DAT_DW),
    .Tb                 (Tb),
    .log2_Matrix_ch     (log2_Matrix_ch),
    .log2_Matrix_pixel  (log2_Matrix_pixel),
    .s_MAX_WT_DW        (s_MAX_WT_DW),
    .s_WT_BRAM_NUM      (s_WT_BRAM_NUM),
    .s_log2_WT_BRAM_NUM (s_log2_WT_BRAM_NUM),
    .GEMM_WT_RD_DW      (GEMM_WT_RD_DW)
) u_buf
(
    .clk                 (clk),
    .rst_n               (rst_n),
    .dma_dat_reuse       (dma_dat_reuse),

    // 节流与装载
    .k_last_comb         (k_last_comb),
    .credit_vld          (credit_vld),
    .buf_init            (buf_init),
    .M_rows              (M_rows),

    // dat from DMA
    .dma2buf_DAT_wr_en   (dma2buf_DAT_wr_en),
    .dma2buf_DAT_wr_addr (dma2buf_DAT_wr_addr),
    .dma2buf_DAT_wr_data (dma2buf_DAT_wr_data),
    .wr_dat_rows_updt    (wr_dat_rows_updt),
    .wr_dat_rows         (wr_dat_rows),

    // wt from DMA
    .dma2buf_WT_wr_en    (dma2buf_WT_wr_en),
    .dma2buf_WT_wr_addr  (dma2buf_WT_wr_addr),
    .dma2buf_WT_wr_data  (dma2buf_WT_wr_data),
    .dma2buf_WT_wr_en2   (dma2buf_WT_wr_en2),
    .dma2buf_WT_wr_addr2 (dma2buf_WT_wr_addr2),
    .dma2buf_WT_wr_data2 (dma2buf_WT_wr_data2),
    .wr_wt_addr_updt     (wr_wt_addr_updt),
    .wr_wt_addr_dma      (wr_wt_addr_dma),

    // 激活读请求
    .rd_dat_vld          (rd_dat_vld),
    .rd_dat_m            (rd_dat_m),
    .rd_dat_k            (rd_dat_k),
    .rd_pass_last_comb   (rd_pass_last_comb),
    .rd_dat_rdy          (rd_dat_rdy),

    // 权重读请求
    .rd_wt_vld           (rd_wt_vld & ~bias_pending),  // bias 那一拍没到,不放行权重读,免得前几拍输出加上旧的 bias
    .rd_wt_rdy           (rd_wt_rdy),
    .rd_wt_blk_last_comb (rd_wt_blk_last_comb),
    .rd_wt_addr          (rd_wt_addr),

    // → 阵列
    .BUF2MAC_dat_vld     (BUF2MAC_dat_vld),
    .BUF2MAC_dat         (BUF2MAC_dat),
    .BUF2MAC_wt_vld      (BUF2MAC_wt_vld),
    .BUF2MAC_wt          (BUF2MAC_wt),
    .wt_wide             (wt_wide),
    .BUF2MAC_wt2         (BUF2MAC_wt2),

    .model_sw            (model_sw),
    // MEM4: DAT BUF 的 CPU 口(model_sw = 1 时生效)
    .mem4_wen            (mem4_wen),
    .mem4_waddr          (mem4_waddr),
    .mem4_wdata          (mem4_wdata),
    .mem4_ren            (mem4_ren),
    .mem4_raddr          (mem4_raddr),
    .mem4_rdata          (mem4_rdata),
    // MEM5: WT BUF 的 CPU 口(model_sw = 1 时生效)
    .mem5_wen            (mem5_wen),
    .mem5_waddr          (mem5_waddr),
    .mem5_wdata          (mem5_wdata),
    .mem5_ren            (mem5_ren),
    .mem5_raddr          (mem5_raddr),
    .mem5_rdata          (mem5_rdata)
);

//=== 6. 读循环 gemm_fsm_dat / gemm_fsm_wt 与探针 =============================
// 两个读循环各自从 start 跑到 done,彼此不握手;先后次序由 gemm_buf_pace 的节流协调(权重最多领先激活两块)。
gemm_fsm_dat #(
    .TOUT              (TOUT),
    .log2_Matrix_ch    (log2_Matrix_ch),
    .log2_Matrix_pixel (log2_Matrix_pixel)
) u_fsm_dat
(
    .clk               (clk),
    .rst_n             (rst_n),
    .start             (fsm_dat_start),
    .done              (fsm_dat_done),
    .M_rows            (M_rows),
    .M_tiles           (M_tiles),
    .K_grps            (k_groups),
    .N_grps            (n_groups),
    .rd_dat_vld        (rd_dat_vld),
    .rd_dat_m          (rd_dat_m),
    .rd_dat_k          (rd_dat_k),
    .rd_dat_rdy        (rd_dat_rdy),
    .k_last_comb       (k_last_comb),
    .rd_pass_last_comb (rd_pass_last_comb),
    .k_last            (k_last),
    .pass_first        (pass_first),
    .pass_last         (pass_last),
    .tile_last         (tile_last)
);

gemm_fsm_wt #(
    .TOUT              (TOUT),
    .S_WT_BUF_LOG2BITS (S_WT_BUF_LOG2BITS),
    .log2_Matrix_ch    (log2_Matrix_ch),
    .log2_Matrix_pixel (log2_Matrix_pixel),
    .GEMM_WT_RD_DW     (GEMM_WT_RD_DW)
) u_fsm_wt
(
    .clk                 (clk),
    .rst_n               (rst_n),
    .start               (fsm_wt_start),
    .done                (fsm_wt_done),
    .M_tiles             (M_tiles),
    .K_grps              (k_groups),
    .N_grps              (n_groups),
    .rd_wt_vld           (rd_wt_vld),
    .rd_wt_addr          (rd_wt_addr),
    .rd_wt_rdy           (rd_wt_rdy),
    .rd_wt_blk_last_comb (rd_wt_blk_last_comb),
    .wt_wide             (wt_wide),
    .wt_row              (wt_row)
);

// 调试探针(只在定义 ACC_DBG 时引到 ILA):两个读循环的启停和读请求握手,用来看「权重已装载但阵列不出数」时卡在哪一路。
`ACC_DBG_PROBE wire dbg_fsmDatStart = fsm_dat_start;
`ACC_DBG_PROBE wire dbg_fsmWtStart  = fsm_wt_start;
`ACC_DBG_PROBE wire dbg_fsmDatDone  = fsm_dat_done;
`ACC_DBG_PROBE wire dbg_fsmWtDone   = fsm_wt_done;
`ACC_DBG_PROBE wire dbg_rdDatVld    = rd_dat_vld;
`ACC_DBG_PROBE wire dbg_rdDatRdy    = rd_dat_rdy;
`ACC_DBG_PROBE wire dbg_rdWtVld     = rd_wt_vld;
`ACC_DBG_PROBE wire dbg_rdWtRdy     = rd_wt_rdy;
`ACC_DBG_PROBE wire dbg_kLast       = k_last;
`ACC_DBG_PROBE wire dbg_passLast    = pass_last;
`ACC_DBG_PROBE wire dbg_tileLast    = tile_last;

//=== 7. gemm_systolic_top 与探针 ===============================================
gemm_systolic_top #(
    .TOUT        (TOUT),
    .MAX_BN_DW   (MAX_BN_DW),
    .MAX_DAT_DW  (MAX_DAT_DW),
    .MAX_FP_DW   (MAX_FP_DW),
    .s_MAX_WT_DW (s_MAX_WT_DW),
    .GEMM_WT_RD_DW (GEMM_WT_RD_DW)
) u_systolic_top
(
    .clk         (clk),
    .rst_n       (rst_n),
    .out_scale  (out_scale),
    .abt_mode    (abt_mode),
    .aw_mode    (aw_mode),

    // A 的一行(下面四个旁带来自 gemm_fsm_dat,已延迟到与 BUF2MAC_dat 对齐)
    .dat_vld     (BUF2MAC_dat_vld),
    .dat         (BUF2MAC_dat),
    .k_last      (k_last),
    .pass_first  (pass_first),
    .pass_last   (pass_last),
    .tile_last   (tile_last),

    // B 的一行(wt_row 来自 gemm_fsm_wt,同样已对齐)
    .wt_vld      (BUF2MAC_wt_vld),
    .wt          (BUF2MAC_wt),
    .wt2         (BUF2MAC_wt2),
    .wt_wide     (wt_wide),
    .wt_row      (wt_row),

    .mac_out_vld (mac_out_vld),
    .mac_out     (mac_out)
);

wire                         hs_fifo_cacc_out_data_out_vld;
wire [MAX_BN_DW*TOUT*Tb-1:0] hs_fifo_cacc_out_data_out_dat;
wire                         hs_fifo_cacc_out_data_out_rdy;
assign credit_vld = hs_fifo_cacc_out_data_out_vld & hs_fifo_cacc_out_data_out_rdy;
// 调试探针:阵列输出、GELU 输出、输出 FIFO 出队与 credit 归还、写回请求 —— 用来看 credit 环在哪一段停住。
`ACC_DBG_PROBE wire dbg_caccOutVld  = mac_out_vld;
// ⚠ gelu_out_vld 在下面 gemm_gelu 例化之前才声明,这里是先用后声明(工具目前放行)。
`ACC_DBG_PROBE wire dbg_geluOutVld  = gelu_out_vld;
`ACC_DBG_PROBE wire dbg_fifoOutVld  = hs_fifo_cacc_out_data_out_vld;
`ACC_DBG_PROBE wire dbg_fifoOutRdy  = hs_fifo_cacc_out_data_out_rdy;
`ACC_DBG_PROBE wire dbg_creditVld   = credit_vld;
`ACC_DBG_PROBE wire dbg_actWrReqVld = Activation2mcif_wr_req_vld;
`ACC_DBG_PROBE wire dbg_convStart   = start;
`ACC_DBG_PROBE wire dbg_convWdmaStart = conv_wdma_start;
`ACC_DBG_PROBE wire dbg_buf2macWtVld = BUF2MAC_wt_vld;    // 权重进 MAC?
`ACC_DBG_PROBE wire dbg_buf2macDatVld = BUF2MAC_dat_vld;  // 激活进 MAC?

//=== 8. gemm_gelu + 输出 FIFO ==================================================
// gemm_gelu 放在输出 FIFO 的入口而不是写回路径上:写回 DMA 的 dat_in_vld / rdy 是紧握手,在那里插流水会打乱
//   命令相 / 数据相;而 FIFO 入口这一侧没有反压,只受 credit 限流(在途 ≤ TOUT+1 拍),GELU 的固定流水延迟
//   不占 FIFO 深度。流水 5 级:入口寄存 | bias 加 | z→u→u2 | au2→Lp→g0 | g→y;定义 GELU_PIPE7 时 7 级(见 gemm_gelu.v)。
wire                         gelu_out_vld;
wire [MAX_BN_DW*TOUT*Tb-1:0] gelu_out_dat;
gemm_gelu #(
    .TOUT  (TOUT),
    .FP_DW (MAX_BN_DW)
) u_gelu
(
    .clk      (clk),
    .rst_n    (rst_n),
    .en       (gelu_en),
    .bias_en  (bias_en),   // 1 = 输出加 bias_dat
    .bias_dat (bias_dat),  // 权重 DMA 末尾读回并锁存的那一拍 bias(TOUT 个通道),一次 批 内不变
    .in_vld   (mac_out_vld),
    .in_dat   (mac_out),
    .out_vld  (gelu_out_vld),
    .out_dat  (gelu_out_dat)
);

common_misc_hs_fifo #
(
    .DATA_WIDTH      (MAX_BN_DW * TOUT * Tb),
    .FIFO_DEPTH      (S_CACC_OUT_DEP),
    .log2_FIFO_DEPTH (S_LOG2_CACC_OUT_DEP)
) u_hs_fifo_cacc_out
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (gelu_out_vld),
    .data_in      (gelu_out_dat),
    .data_in_rdy  (),  // 不接:在途 + FIFO 内的输出拍数由 credit 限制在 TOUT+1 以内,小于 FIFO 深度

    .data_out_vld (hs_fifo_cacc_out_data_out_vld),
    .data_out     (hs_fifo_cacc_out_data_out_dat),
    .data_out_rdy (hs_fifo_cacc_out_data_out_rdy)
);

//=== 9. 写回(common_dma_wr) ===================================================
// 写回:公共写 DMA,三层(内 → 外):一个 head 的 m 个 token 切成的突发 → head(偏移 += out_hstride)
//   → n 组(偏移 += out_gstride)。输出按 n 组连续写回,与读循环 n 组在最外层一致。
wire [15:0] wr_n_n = n_groups;  // n 组数,补到 16 位
common_dma_wr #(
    .AXI_DW    (AXI_DW),
    .LEN_W     (log2_AXI_BURST_LEN),
    .NLVL      (3),
    .BLVL      (0),
    .CW        (16)
) u_activation_wdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (),
    .base       (out_base),
    .lvl_n      ({wr_n_n, act_per_wt, m}),
    .lvl_stride ({out_gstride, out_hstride, 32'd0}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .dat_in_vld (hs_fifo_cacc_out_data_out_vld),
    .dat_in_rdy (hs_fifo_cacc_out_data_out_rdy),
    .dat_in_dat (hs_fifo_cacc_out_data_out_dat),
    .wr_req_vld (Activation2mcif_wr_req_vld),
    .wr_req_rdy (Activation2mcif_wr_req_rdy),
    .wr_req_pkt (Activation2mcif_wr_req_pkt),
    .done       ()
);


endmodule
