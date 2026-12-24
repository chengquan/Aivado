`include "MATRIX_defines.vh"
`include "acc_dbg.vh"

//=================================================================
// gemm_ctrl_top —— matrix 算子里 MVM(矩阵-向量乘)核的 op 级控制。
//
//   上级:gemm_shell(实例名 u_ctrl_top)。
//   下级:common_misc_vld_shift u_start_shift(start 延 3 拍)、gemm_top(一次 批 的数据通路)。
//
// 做三件事:
//   ① 接 gemm_csr 的字段(见「2. CSR 字段」)。字段是组合直取的,没有在 start 时锁存
//      (只有三个基址在 start 时锁存成运行基址)。
//      shape.heads = {act_per_wt_minus1, heads};mode.post = {bias_en, gelu_en};FMT.wt_fmt 给 int4_en。
//   ② 维护两个模式位 abt_working(下层叫 abt_mode)/ aw_working(下层叫 aw_mode)。
//      k(归约长度)、n(输出个数)两个子功能含义一样,直接取整:k_pad = k 取到 TOUT 的倍数,k_groups = ⌈k/TOUT⌉,
//      n_groups = ⌈n/TOUT⌉(打一拍,无复位)。只有给权重 DMA 的 wt_rows 按模式选:aw 是 k,abt 是 n。
//   ③ 把一个 op 拆成 heads 次 批:每次给 gemm_top 一个 start 脉冲,等写回完成
//      (gemm2mcif_wr_rsp_complete)后四个运行基址各加一个步长,再发下一次;
//      最后一次完成后给出 abt_wdma_done / aw_wdma_done,清模式位。
//      步长:权重 += wt_hstride;激活 / 输出 += act_hstride / out_hstride × (act_per_wt_minus1 + 1);偏置 += 一拍。
//
// 接口:
//   abt_start / aw_start  单拍脉冲;对应的 *_working 从 start 保持到 *_wdma_done。
//   sCONV2mcif_dat_* / _wt_*     两路读通道(激活 / 权重):rd_req vld/rdy/pkt、rd_resp vld/rdy/pkt;
//                                sCONV_*_rd_fifo_pop = 响应握手成功(vld & rdy)的那一拍。
//   sCONV2mcif_wr_*              一路写通道 req vld/rdy/pkt;wr_rsp_complete = 一次 批 的写回已完成。
//   model_sw + mem4_* / mem5_*   CPU 直接读写片上 DAT / WT 缓存的旁路,原样穿到 gemm_buf。
//
// 批 的三种推进都要等 dma_wt_busy = 0:op 的第一个 start、head 之间的推进、最后一个 head 的完成,
//   各有一个挂起位(op_start_pend / head_adv_pend / last_done_pend)。放行后再经 u_start_shift 延 3 拍
//   才到 gemm_top(实例 u_top)的 start —— 这 3 拍留给 模式位 → k_pad / 组数 这串寄存器和运行基址更新。
//
// 主要参数:TOUT(一拍的通道数,也是阵列的输入并行度)、S_DAT_BUF_LOG2BITS / S_WT_BUF_LOG2BITS(两块缓存的容量);
//   S_* 派生量(缓存深度、阵列延迟、credit 数、输出 FIFO 深度)都由这三个算出,往下逐级透传。
//
// 宏:TRP_OP_MUTEX —— 定义时,一个 op 的 start 若撞上另一个 op 的 *_working 仍为 1,就挂起到对方清零
//   再置自己的 working(两位不会同时为 1);不定义时 start 直接置位。
//
// 文件结构:
//   1. op 互斥与模式位              2. CSR 字段                3. 维度映射与取整
//   4. 每次 批 的地址步长         5. 批 计数、挂起放行与运行基址
//   6. start 延 3 拍与调试探针       7. done 与 gemm_top 例化
//=================================================================
module gemm_ctrl_top
#(
    parameter TOUT                  = 16,                                                 // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter S_DAT_BUF_LOG2BITS    = 20,                                                    // DAT BUF 总容量 = 2^本值 bit,上层可设(默认 2^20)
    parameter S_WT_BUF_LOG2BITS     = 16,                                                    // WT BUF 总容量 = 2^本值 bit,上层可设(默认 2^16)
    parameter LOG2_TOUT             = $clog2(TOUT),                                          // log2(TOUT),随 TOUT 算出
    parameter TN                    = TOUT / 2,                                              // = TOUT/2,与 S_TN 同值;没有逻辑用它
    parameter LOG2_TN               = $clog2(TN),                                            // log2(TN),没有逻辑用它
    parameter AXI_DW                = `MAX_DAT_DW * TOUT * `Tb,                              // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter LOG2_AXI_DW           = $clog2(AXI_DW),                                        // log2(AXI_DW),没有逻辑用它
    parameter PIXEL_DATA_BYTES      = (AXI_DW >> 3),                                         // 一拍 AXI 数据的字节数(AXI_DW / 8)
    parameter S_TIN                 = TOUT,                                                  // 输入并行度,恒 = TOUT(matrix 没有独立的 Tin)
    parameter S_LOG2_TIN            = $clog2(S_TIN),                                         // log2(S_TIN)
    parameter S_TN                  = (TOUT / 2),                                            // 一个 gemm_group_col_mac 的输出通道数 = TOUT/2,阵列恒 2 组
    parameter S_LOG2_TN             = $clog2(S_TN),                                          // log2(S_TN),没有逻辑用它
    parameter S_DAT_BRAM_DEPTH      = ((1 << S_DAT_BUF_LOG2BITS) / S_TIN / `MAX_DAT_DW / `s_DAT_BRAM_NUM),  // DAT BUF 行数 = 总位数 / 一行(S_TIN 个 FP16)(Tout16 时 4096)
    parameter S_LOG2_DAT_BRAM_DEPTH = $clog2(S_DAT_BRAM_DEPTH),                              // DAT BUF 块内行地址位宽
    parameter S_WT_BRAM_WIDTH       = (`s_MAX_WT_DW * TOUT),                                 // WT BUF 一行的位宽 = TOUT 个 FP16
    parameter S_WT_BRAM_DEPTH       = ((1 << S_WT_BUF_LOG2BITS) / S_WT_BRAM_WIDTH / `s_WT_BRAM_NUM),  // WT BUF 总行数 = 总位数 / 行宽(偶 / 奇两个 bank 各一半)
    parameter S_LOG2_WT_BRAM_DEPTH  = $clog2(S_WT_BRAM_DEPTH),                               // WT BUF 行地址位宽
    parameter S_LOG2_DAT_BUF_DEPTH  = (S_LOG2_DAT_BRAM_DEPTH + `s_log2_DAT_BRAM_NUM),        // DAT BUF 行地址位宽 = 块内地址位宽 + 块号位宽(块数恒 1)
    parameter S_LOG2_WT_BUF_DEPTH   = (S_LOG2_WT_BRAM_DEPTH + `s_log2_WT_BRAM_NUM),          // WT BUF 行地址位宽 = 块内地址位宽 + 块号位宽(块数恒 1)
    parameter S_SYSTOLIC_DELAY      = (TOUT / S_TN),                                         // 列组个数(恒 2),阵列输出对齐补的拍数
    parameter S_ADD_TREE_DELAY      = (S_LOG2_TIN + 2),                                      // 乘加核 common_fp_fp16fp16_mac_top 的拍数 = log2(S_TIN)+2
    parameter S_MAC_LATENCY         = (S_ADD_TREE_DELAY + `s_DSP_Delay + S_SYSTOLIC_DELAY),  // 进阵列到点积出来的拍数(Tout16 = 9),旁带按它延迟
    parameter S_FSM_CREDIT_NUM      = (TOUT + 1),                                            // credit 初值 = TOUT+1:在途加输出 FIFO 里最多这么多拍
    parameter S_LOG2_FSM_CREDIT_NUM = $clog2(S_FSM_CREDIT_NUM),                              // = clog2(S_FSM_CREDIT_NUM),给 credit 计数器定宽
    parameter S_CACC_OUT_DEP        = (S_FSM_CREDIT_NUM + S_MAC_LATENCY + `s_CACC_LATENCY),  // 输出 FIFO 深度 = credit 数 + 阵列与累加的在途拍数(Tout16 = 28)
    parameter S_LOG2_CACC_OUT_DEP   = $clog2(S_CACC_OUT_DEP),                                // 输出 FIFO 地址位宽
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
    parameter GEMM_WT_RD_DW         = 0                                                    // 权重装载收数宽度(见 gemm_top)
)
(
    input                                           clk,                         // 时钟
    input                                           rst_n,                       // 复位,低有效

    // from CSR
    input                                           abt_start,                 // 单拍:启动 TRP op(Q·Kᵀ),gemm_shell 按 subfunc 给
    output reg                                      abt_working,               // TRP 模式位:abt_go 置 1、abt_wdma_done 清 0;下层叫 abt_mode
    output                                          abt_wdma_done,             // 一拍:TRP op 最后一个 批 写回完成且权重 DMA 已空闲

    input                                           aw_start,               // 单拍:启动 F2W op,gemm_shell 按 subfunc 给
    output reg                                      aw_working,             // F2W 模式位:aw_go 置 1、aw_wdma_done 清 0;下层叫 aw_mode
    output                                          aw_wdma_done,           // 一拍:F2W op 最后一个 批 写回完成且权重 DMA 已空闲

    input      [31:0]                               act_base,                    // addr:A 的基址(字节),op 的第一个批用
    input      [31:0]                               act_gstride,                 // addr:A 相邻通道组(16 路)的字节距离
    input      [31:0]                               act_hstride,                 // addr:A 相邻 head 的字节距离;为 0 时各批复用同一份 A
    input      [31:0]                               wt_base,                     // addr:W(或 B)的基址(字节),op 的第一个批用
    input      [31:0]                               wt_gstride,                  // addr:W 相邻 16 路组的字节距离(aw:沿输出 n;abt:沿归约 k)
    input      [31:0]                               wt_hstride,                  // addr:W 相邻批的字节距离
    input      [31:0]                               out_base,                    // addr:C 的基址(字节)
    input      [31:0]                               out_gstride,                 // addr:C 相邻输出组的字节距离
    input      [31:0]                               out_hstride,                 // addr:C 相邻 head 的字节距离
    input      [31:0]                               bias_base,                   // addr:偏置首地址(字节),第 b 批读第 b 拍;bias_en 时用
    input      [15:0]                               m,                           // shape:每个 A head 的行数(token 数)
    input      [15:0]                               k,                           // shape:归约长度(元素个数,≤ 65520,gemm_shell 起跑时查)
    input      [15:0]                               n,                           // shape:输出个数(元素个数,≤ 65520,gemm_shell 起跑时查)
    input      [7:0]                                heads,                       // shape.heads[7:0]:B 的 head 数 = 批数(gemm_csr 拦下 0)
    input      [7:0]                                act_per_wt_minus1,           // shape.heads[23:16]:每个 B head 对应的 A head 数 - 1(GQA)
    input      [19:0]                               out_scale,                   // mode.scale:乘在每个输出上的 FP20 系数
    input                                           gelu_en,                     // mode.post:输出过 GELU
    input                                           bias_en,                     // mode.post:加偏置
    input                                           int4_en,                     // FMT.wt_fmt = INT4:aw 的 W 是 INT4

    // rd CMD to MCIF
    output                                          gemm2mcif_dat_rd_req_vld,   // MCIF 读请求:有效
    input                                           gemm2mcif_dat_rd_req_rdy,   // MCIF 读请求:就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0]       gemm2mcif_dat_rd_req_pkt,   // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移
    // rd response from MCIF
    input                                           mcif2gemm_dat_rd_resp_vld,  // MCIF 读响应(数据):有效
    output                                          mcif2gemm_dat_rd_resp_rdy,  // = 激活 skid FIFO 不满(与 working 无关)
    input      [AXI_DW-1:0]                         mcif2gemm_dat_rd_resp_pkt,  // 一拍读数据:一个 token 的一个通道组(TOUT 个 FP16)
    output                                          gemm_dat_rd_fifo_pop,       // 每收下一拍给一拍,归还 MCIF 的读 credit

    // rd CMD to MCIF wt
    output                                          gemm2mcif_wt_rd_req_vld,    // MCIF 读请求:有效
    input                                           gemm2mcif_wt_rd_req_rdy,    // MCIF 读请求:就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0]       gemm2mcif_wt_rd_req_pkt,    // {len = 拍数-1, 基址[31:0], 偏移[31:0]},MCIF 读 基址+偏移;bias 那条是 {0, bias_base_addr, 0}
    // rd response from MCIF
    input                                           mcif2gemm_wt_rd_resp_vld,   // MCIF 读响应(数据):有效
    output                                          mcif2gemm_wt_rd_resp_rdy,   // INT4 时 = 解压器 in_rdy;否则 = 两个 scatter 的 rdy 汇聚,bias 相位时恒 1
    input      [AXI_DW-1:0]                         mcif2gemm_wt_rd_resp_pkt,   // 一拍读数据:TOUT 个 FP16 权重;INT4 时是 scale 拍或 4·TOUT 个 INT4;末尾的 bias 拍是 TOUT 个 FP16
    output                                          gemm_wt_rd_fifo_pop,        // 每收下一拍给一拍,归还 MCIF 的读 credit
    output                                          gemm2mcif_wt2_rd_req_vld,   // 读口 2(GEMM_WT_RD_DW = 两行 时 F2W 的 FP16 权重):命令有效
    input                                           gemm2mcif_wt2_rd_req_rdy,   // 读口 2:命令就绪
    output     [log2_AXI_BURST_LEN+32+32-1:0]       gemm2mcif_wt2_rd_req_pkt,   // 读口 2:{len = 宽拍拍数-1, 基址, 偏移}
    input                                           mcif2gemm_wt2_rd_resp_vld,  // 读口 2:响应有效
    output                                          mcif2gemm_wt2_rd_resp_rdy,  // 读口 2:响应就绪
    input      [2*AXI_DW-1:0]                       mcif2gemm_wt2_rd_resp_pkt,  // 读口 2:一拍两行权重
    output                                          gemm_wt2_rd_fifo_pop,       // 读口 2:收下一拍回一拍


    // write path to MCIF
    output                                          gemm2mcif_wr_req_vld,       // 命令相 = working;数据相 = 输出 FIFO 有数 & wr_req_rdy(组合依赖 ready)
    input                                           gemm2mcif_wr_req_rdy,       // MCIF 写请求(命令 / 数据):就绪
    output     [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] gemm2mcif_wr_req_pkt,       // 最高位 1 = 命令 {1, 0…, 基址[31:0], nonposted, len, 偏移[31:0]};0 = 数据拍 {0…, 数据}
    input                                           gemm2mcif_wr_rsp_complete,  // 一拍:nonposted 那条突发写完 = 本 批 写回完成

    input                                           model_sw,                    // 1 = DAT / WT 两块缓存的读写口交给 mem4 / mem5(CPU 直接读写),阵列读不到数
    // ============================================================
    // MEM4: 128(W) x 8192(D) = 128KB
    // ============================================================
    input                                           mem4_wen,                    // DAT BUF 写使能(model_sw = 1 时生效)
    input      [12:0]                               mem4_waddr,                  // DAT BUF 写行号(一行 = 一个 token 的一个通道组)
    input      [127:0]                              mem4_wdata,                  // 写入一行的低 128 位,一行更宽时高位写 0
    input                                           mem4_ren,                    // DAT BUF 读使能(model_sw = 1 时生效)
    input      [12:0]                               mem4_raddr,                  // DAT BUF 读行号
    output     [127:0]                              mem4_rdata,                  // 读出行的低 128 位,ren 的下一拍;model_sw = 0 时为 0

    // ============================================================
    // MEM5: 128(W) x 512(D) = 8KB
    // ============================================================
    input                                           mem5_wen,                    // WT BUF 写使能(model_sw = 1 时生效)
    input      [8:0]                                mem5_waddr,                  // WT BUF 写行号(最低位选 bank);只有 9 位,超过 512 行时寻不到后面的行
    input      [127:0]                              mem5_wdata,                  // 写入一行的低 128 位,一行更宽时高位写 0
    input                                           mem5_ren,                    // WT BUF 读使能(model_sw = 1 时生效)
    input      [8:0]                                mem5_raddr,                  // WT BUF 读行号(最低位选 bank);只有 9 位,超过 512 行时寻不到后面的行
    output     [127:0]                              mem5_rdata                   // 读出行的低 128 位(未经 ECC),ren 的下一拍;model_sw = 0 时为 0


);
//=== 1. op 互斥与模式位 =====================================================
// 两个模式位不能同时为 1:{aw_working, abt_working} = 2'b11 时,gemm_dma_wt_top 的权重写口复用
//   走 default(写口全 0),wt_rows 也按 abt 选成 n。上一个 op 的权重 DMA 还在排空(它的
//   working 被「等权重 DMA 空闲」撑着)时若来了另一个 op 的 start,排空中的权重拍就写不进 WT BUF,
//   FSM 等不到这些行,op 永远不结束。
// TRP_OP_MUTEX:start 撞上对方的 working 时先挂起(*_start_pend;CSR 的 start 只有一拍),等对方清零再置自己的
//   working。不定义时 start 直接置位;交付固件严格顺序发 op,两种写法行为相同。
`ifdef TRP_OP_MUTEX
reg  trp_start_pend, fw_start_pend;
wire abt_go = (abt_start   | trp_start_pend) & ~aw_working;
wire aw_go = (aw_start | fw_start_pend ) & ~abt_working & ~abt_go;  // 两边同拍放行时让 TRP 先(顺序发 op 时不会出现)
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin trp_start_pend <= 1'b0; fw_start_pend <= 1'b0; end
    else begin
        if (abt_start   & aw_working) trp_start_pend <= 1'b1; else if (abt_go) trp_start_pend <= 1'b0;
        if (aw_start & abt_working  ) fw_start_pend <= 1'b1; else if (aw_go ) fw_start_pend <= 1'b0;
    end
`else
wire abt_go = abt_start;
wire aw_go = aw_start;
`endif

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        abt_working <= 1'b0;
    else
        if (abt_go)
            abt_working <= 1'b1;
        else
            if (abt_wdma_done)
                abt_working <= 1'b0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        aw_working <= 1'b0;
    else
        if (aw_go)
            aw_working <= 1'b1;
        else
            if (aw_wdma_done)
                aw_working <= 1'b0;
////////////////////////////////////////////////////////

//=== 2. CSR 字段(gemm_csr 的输出,含义见 docs/csr/gemm_csr.md) ================
wire [log2_Matrix_ch-1:0]    act_per_wt = $unsigned(act_per_wt_minus1) + 1;
// heads = 0 的 start 在 gemm_csr 那里就被拦下(start_ok_i,置 err),到不了这里。
wire [log2_Matrix_pixel-1:0] batches = $unsigned(heads);
// mode.post 的三个开关:
//   gelu_en  输出过 GELU(FFN 第一层用);为 0 时 gemm_gelu 原样直通。
//   bias_en  输出加逐通道 bias,bias 那一拍的地址是 bias_base;为 0 时不读 bias、不加。
//   int4_en  F2W 的权重是 INT4(每 128 个输入通道带一拍 scale),在 gemm_dma_wt_top 里解压成 FP16。

//=== 3. 维度映射与取整 ======================================================
// k / n 就是归约长度和输出个数,两个子功能一样(CSR v1 的 ch / weight_win 随子功能对调,这里有一个按模式的选择器;
//   ch 还只有 12 位,装的却是没除以 TOUT 的元素个数,n(aw)/ k(abt)到 4096 就截掉:改进清单 §22 的 3a)。
// 下层的 wt_rows 是「W 每个 16 路组有几行」:aw 时 W 按输出组存、每组 k 行;abt 时 B 像激活一样存、每组 n 行。
wire [log2_Matrix_pixel-1:0]       wt_rows = abt_working ? n : k;

reg [log2_Matrix_ch-1:0]           k_pad;            // k 向上取到 TOUT 的倍数
reg [log2_Matrix_ch-LOG2_TOUT-1:0] k_groups, n_groups;  // ⌈k/TOUT⌉、⌈n/TOUT⌉;k、n ≤ 65520(gemm_shell 起跑时查),放得进 12 位
always @(posedge clk)
begin
    k_pad    <= ((k + TOUT - 1) >> LOG2_TOUT) << LOG2_TOUT;
    k_groups <= (k + TOUT - 1) >> LOG2_TOUT;
    n_groups <= (n + TOUT - 1) >> LOG2_TOUT;
end

//=== 4. 每次 批 的地址步长 ===============================================
reg [31:0] batch_wt_base;
// 偏置:第 b 批读 bias_base + b × 每拍字节数 那一拍(一批的输出都加它;改进清单 §22 的 3f)。
//   一批里有多个输出组时一拍偏置不够,gemm_shell 起跑时拒绝(bias_en 且 n > TOUT)。
reg [31:0] batch_bias_base;
reg [31:0] batch_act_base;
reg [31:0] batch_out_base;

reg [31:0] act_batch_step, out_batch_step;
always @(posedge clk)
    act_batch_step  <= act_hstride * act_per_wt;
always @(posedge clk)
    out_batch_step <= out_hstride * act_per_wt;


//=== 5. 批 计数、挂起放行与运行基址 ======================================
// ⚠ op_start 用的是没有经过 abt_go / aw_go 门控的原始 start,而模式位用的是门控后的。定义 TRP_OP_MUTEX 且
//   start 真的撞上对方的 working 时,batch_cnt 与三个运行基址会在对方 op 结束前被清零 / 重新锁存。
//   外层 common_mcif_share 的放行门控只看别的算子,不看 gemm 自己,所以这种情况到得了这里(固件严格顺序发 op 时不会出现)。
wire                      op_start = abt_start | aw_start;
wire                      last_batch_done;
reg  [log2_Matrix_ch-1:0] batch_cnt;
// 为什么三种推进都要等权重 DMA 空闲(dma_wt_busy = 0):
//   一个 批 的计算和写回可以比权重 scatter 的补零尾巴(≤ 127 拍)先结束。
//   · 下一个 批 的 start 若在 scatter 仍 working 时到达,会被 scatter 吞掉:它不再启动,新 批 的权重拍没人收,读总线卡死。
//   · op 的最后一次完成若不等,模式位先落下,common_mcif_share 的读响应复用走 default、RREADY 为 0,尾巴拍停在总线上。
//   所以 op 的第一个 start(op_start_ok)、批 之间的推进(head_adv)、op 的完成(last_batch_done)都先挂起,
//   等 dma_wt_busy = 0 再放行。尾巴已排空的常见情形下 busy 早已为 0,放行不晚一拍。
wire dma_wt_busy;
reg  head_adv_pend, op_start_pend, last_done_pend;
wire batch_cnt_is_max_pre;  // = batch_cnt_is_max_now(后者在下面定义,这里先引一根线)
wire head_adv_raw = gemm2mcif_wr_rsp_complete & (!batch_cnt_is_max_pre);
wire head_adv = (head_adv_raw | head_adv_pend) & ~dma_wt_busy;
wire op_start_ok = (op_start | op_start_pend) & ~dma_wt_busy;
wire last_done_raw = gemm2mcif_wr_rsp_complete & batch_cnt_is_max_pre;
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin head_adv_pend <= 1'b0; op_start_pend <= 1'b0; last_done_pend <= 1'b0; end
    else begin
        if (head_adv_raw  & dma_wt_busy) head_adv_pend <= 1'b1; else if (head_adv)       head_adv_pend <= 1'b0;
        if (op_start   & dma_wt_busy) op_start_pend <= 1'b1; else if (op_start_ok)    op_start_pend <= 1'b0;
        if (last_done_raw & dma_wt_busy) last_done_pend <= 1'b1; else if (last_batch_done) last_done_pend <= 1'b0;
    end
wire batch_cnt_will_update_now = (op_start_ok | head_adv);
// 这一段的模型和定理在 formal/AivadoFormal/HeadLoop.lean:不管 dma_wt_busy 怎么来,只要一次 op 结束前
//   软件不再发 start、内层每启动一次只回一个完成,就正好启动 batches 次内层、宣告完成一次,第 k 次启动时运行基址 = 初值 + k × 步长
//   (hl_refines / hl_run_refines)。对拍:formal/cosim/run_mvm.sh 的 MVMSET=36..41、43(固件 mvm_tile_multi 的几种调法)。
// ⚠ batches 为 0 时下面这个等号永远不成立(右边按 32 位算是 0xFFFFFFFF):每个 head 写完都当成「还有下一个」,
//   op 不会完成,而且一直往后启动新的 head、输出基址一直往后加 —— 会写到输出区后面的 DRAM(仿真里复现:MVMSET=42,3000 次轮询里启动了 111 个 head)。
//   gemm_shell 在起跑时检查(start_ok 含 heads != 0),为 0 不起跑、置 err,所以到不了这里。
wire batch_cnt_is_max_now = (batch_cnt == batches - 1);
assign batch_cnt_is_max_pre = batch_cnt_is_max_now;
// op 完成同样等权重 DMA 空闲:模式位撑到在途的权重拍全部收下
assign last_batch_done = (last_done_raw | last_done_pend) & (~dma_wt_busy);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        batch_cnt <= 0;
    else
        if (op_start | last_batch_done)
            batch_cnt <= 0;
        else
            if (head_adv)                      // 权重 DMA 空闲后才推进
                batch_cnt <= batch_cnt + 1;


always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        batch_wt_base   <= 0;
        batch_act_base  <= 0;
        batch_out_base  <= 0;
        batch_bias_base <= 0;
    end
    else
        if (op_start | last_batch_done)
            begin
                batch_wt_base   <= wt_base;
                batch_act_base  <= act_base;
                batch_out_base  <= out_base;
                batch_bias_base <= bias_base;
            end
        else
            if (head_adv)                      // 与 batch_cnt 同拍推进
                begin
                    batch_wt_base   <= batch_wt_base   + wt_hstride;
                    batch_act_base  <= batch_act_base  + act_batch_step;
                    batch_out_base  <= batch_out_base  + out_batch_step;
                    batch_bias_base <= batch_bias_base + PIXEL_DATA_BYTES;  // 下一批读下一拍偏置
                end

// 调试探针(只在定义 ACC_DBG 时引到 ILA):运行基址锁存的输入(wt_base 高位)与输出、三个 start 脉冲、op 完成。
//   用来区分「CSR 写丢了」和「start 没把新基址锁进来」。
`ACC_DBG_PROBE wire [11:0] dbg_cvReg2   = wt_base[31:20];
`ACC_DBG_PROBE wire [11:0] dbg_cvTpWt   = batch_wt_base[31:20];
`ACC_DBG_PROBE wire        dbg_cvScStr  = op_start;
`ACC_DBG_PROBE wire        dbg_cvFwStr  = aw_start;
`ACC_DBG_PROBE wire        dbg_cvTrStr  = abt_start;
`ACC_DBG_PROBE wire        dbg_cvLastDn = last_batch_done;

//=== 6. start 延 3 拍与调试探针 =============================================
wire batch_start;
common_misc_vld_shift #
(
   .DATA_WIDTH (1),
   .DEPTH      (3)  // 等模式位 → k_pad / 组数 和运行基址这几级寄存器更新完
) u_start_shift
(
   .clk      (clk),
   .rst_n    (rst_n),
   .data_in  (batch_cnt_will_update_now),
   .data_out (batch_start)
);

// 调试计数器:发出的 批 start 个数、收到的写回完成个数、当前 批 号。两者对不上时就是有 start 被吞或完成丢失。
reg [7:0] dbg_hs_r, dbg_wrc_r;
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin dbg_hs_r <= 0; dbg_wrc_r <= 0; end
    else begin
        if (batch_start)      dbg_hs_r <= dbg_hs_r + 1;
        if (gemm2mcif_wr_rsp_complete) dbg_wrc_r <= dbg_wrc_r + 1;
    end
`ACC_DBG_PROBE wire [7:0] dbg_ctlHeadStarts = dbg_hs_r;
`ACC_DBG_PROBE wire [7:0] dbg_ctlWrComplete = dbg_wrc_r;
`ACC_DBG_PROBE wire [7:0] dbg_ctlSconvCnt   = batch_cnt[7:0];

//=== 7. done 与 gemm_top 例化 =============================================
assign abt_wdma_done = last_batch_done & abt_working;
assign aw_wdma_done = last_batch_done & aw_working;

// 宽装载(GEMM_WT_RD_DW = 2 × 一行)要权重地址按宽拍对齐(平台的拆路 / 拆 4 KB 模块按整拍切):
//   CSR 的基址、组步长、批步长都对齐时本 op 走读口 2,否则自动退回一拍一行(结果相同,只是慢)。不宽装载时恒 0。
localparam integer WIDE_B = (GEMM_WT_RD_DW >= 8) ? GEMM_WT_RD_DW / 8 : 1;  // 宽拍的字节数(不宽装载时随便取 1,免得模 0)
wire wt_rd2_ok = (GEMM_WT_RD_DW == 2 * `s_MAX_WT_DW * TOUT)
               & (wt_base % WIDE_B == 0) & (wt_gstride % WIDE_B == 0) & (wt_hstride % WIDE_B == 0);

// 下一个 head 的权重预取(GEMM_WT_PREFETCH > 0):还有下一个 head、F2W、FP16、不开 bias 时允许;基址 = 本 head 的 + wt_hstride。
//   batch_wt_base 在 head_adv 那拍才走到下一个 head,loader 在本 head 的最后一条命令被收下时锁存 wt_pf_base(那时还没推进)。
wire        wt_pf_ok   = (GEMM_WT_PREFETCH > 0) & aw_working & ~int4_en & ~bias_en & ~batch_cnt_is_max_now;
wire [31:0] wt_pf_base = batch_wt_base + wt_hstride;

gemm_top #(
    .TOUT                (TOUT),
    .S_DAT_BUF_LOG2BITS  (S_DAT_BUF_LOG2BITS),
    .S_WT_BUF_LOG2BITS   (S_WT_BUF_LOG2BITS),
    .MAX_DAT_DW          (MAX_DAT_DW),
    .MAX_FP_DW           (MAX_FP_DW),
    .Tb                  (Tb),
    .log2_AXI_BURST_LEN  (log2_AXI_BURST_LEN),
    .log2_Matrix_ch      (log2_Matrix_ch),
    .log2_Matrix_pixel   (log2_Matrix_pixel),
    .s_CACC_LATENCY      (s_CACC_LATENCY),
    .s_DAT_BRAM_NUM      (s_DAT_BRAM_NUM),
    .s_DSP_Delay         (s_DSP_Delay),
    .s_MAX_WT_DW         (s_MAX_WT_DW),
    .s_WT_BRAM_NUM       (s_WT_BRAM_NUM),
    .s_log2_DAT_BRAM_NUM (s_log2_DAT_BRAM_NUM),
    .s_log2_WT_BRAM_NUM  (s_log2_WT_BRAM_NUM),
    .GEMM_WT_RD_DW       (GEMM_WT_RD_DW),
    .GEMM_WT_PREFETCH    (GEMM_WT_PREFETCH)
) u_top
(
    .clk                        (clk),
    .rst_n                      (rst_n),

    // to datapath
    .start                      (batch_start),
    .gelu_en                    (gelu_en),
    .bias_en                    (bias_en),
    .bias_base_addr             (batch_bias_base),
    .dma_wt_busy                (dma_wt_busy),
    .abt_mode                   (abt_working),
    .aw_mode                   (aw_working),
    .int4_en                    (int4_en),
    .wt_rd2_ok                  (wt_rd2_ok),
    .wt_pf_ok                   (wt_pf_ok),
    .wt_pf_base                  (wt_pf_base),

    .wt_base               (batch_wt_base),
    .wt_gstride             (wt_gstride),
    .act_base       (batch_act_base),
    // 一批内相邻 A head / C head 的字节距离(GQA 时一批有 act_per_wt 个 A head)
    .act_hstride     (act_hstride),
    .act_gstride     (act_gstride),
    .out_base      (batch_out_base),
    .out_hstride    (out_hstride),
    .out_gstride    (out_gstride),
    .k_pad                       (k_pad),
    .k_groups              (k_groups),
    .n_groups             (n_groups),
    .wt_rows                 (wt_rows),
    .m                (m),
    // ⚠ 下层端口名叫 act_per_wt,接的是 act_per_wt(= head_ratio_minus1 + 1)。
    .act_per_wt               (act_per_wt),
    .out_scale                 (out_scale),

    // rd CMD to MCIF
    .dma2mcif_dat_rd_req_vld    (gemm2mcif_dat_rd_req_vld),
    .dma2mcif_dat_rd_req_rdy    (gemm2mcif_dat_rd_req_rdy),
    .dma2mcif_dat_rd_req_pkt    (gemm2mcif_dat_rd_req_pkt),
    // rd response from MCIF
    .mcif2dma_dat_rd_resp_vld   (mcif2gemm_dat_rd_resp_vld),
    .mcif2dma_dat_rd_resp_rdy   (mcif2gemm_dat_rd_resp_rdy),
    .mcif2dma_dat_rd_resp_pkt   (mcif2gemm_dat_rd_resp_pkt),
    .dma2mcif_dat_rd_fifo_pop   (gemm_dat_rd_fifo_pop),

    // rd CMD to MCIF
    .dma2mcif_wt_rd_req_vld     (gemm2mcif_wt_rd_req_vld),
    .dma2mcif_wt_rd_req_rdy     (gemm2mcif_wt_rd_req_rdy),
    .dma2mcif_wt_rd_req_pkt     (gemm2mcif_wt_rd_req_pkt),
    // rd response from MCIF
    .mcif2dma_wt_rd_resp_vld    (mcif2gemm_wt_rd_resp_vld),
    .mcif2dma_wt_rd_resp_rdy    (mcif2gemm_wt_rd_resp_rdy),
    .mcif2dma_wt_rd_resp_pkt    (mcif2gemm_wt_rd_resp_pkt),
    .dma2mcif_wt_rd_fifo_pop    (gemm_wt_rd_fifo_pop),
    .dma2mcif_wt2_rd_req_vld    (gemm2mcif_wt2_rd_req_vld),
    .dma2mcif_wt2_rd_req_rdy    (gemm2mcif_wt2_rd_req_rdy),
    .dma2mcif_wt2_rd_req_pkt    (gemm2mcif_wt2_rd_req_pkt),
    .mcif2dma_wt2_rd_resp_vld   (mcif2gemm_wt2_rd_resp_vld),
    .mcif2dma_wt2_rd_resp_rdy   (mcif2gemm_wt2_rd_resp_rdy),
    .mcif2dma_wt2_rd_resp_pkt   (mcif2gemm_wt2_rd_resp_pkt),
    .dma2mcif_wt2_rd_fifo_pop   (gemm_wt2_rd_fifo_pop),

    // write path to MCIF
    .Activation2mcif_wr_req_vld (gemm2mcif_wr_req_vld),
    .Activation2mcif_wr_req_rdy (gemm2mcif_wr_req_rdy),
    .Activation2mcif_wr_req_pkt (gemm2mcif_wr_req_pkt),

    .model_sw                   (model_sw),
    // ============================================================
    // MEM4: 128(W) x 8192(D)
    // ============================================================
    .mem4_wen                   (mem4_wen),
    .mem4_waddr                 (mem4_waddr),
    .mem4_wdata                 (mem4_wdata),
    .mem4_ren                   (mem4_ren),
    .mem4_raddr                 (mem4_raddr),
    .mem4_rdata                 (mem4_rdata),

    // ============================================================
    // MEM5: 128(W) x 512(D)
    // ============================================================
    .mem5_wen                   (mem5_wen),
    .mem5_waddr                 (mem5_waddr),
    .mem5_wdata                 (mem5_wdata),
    .mem5_ren                   (mem5_ren),
    .mem5_raddr                 (mem5_raddr),
    .mem5_rdata                 (mem5_rdata)

);


endmodule
