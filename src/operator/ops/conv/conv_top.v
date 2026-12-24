`include "CONV_defines.vh"
`include "acc_dbg.vh"
//=================================================================
// conv_top —— 卷积算子的核。两档共用这一份骨架,
//   参数 PREC 选档:
//     "INT8"      激活 INT8 × 权重 INT8,整数累加后重量化到 INT8(逐层一个 shift,或 pc_mode=1 时每个输出通道一组参数);
//                 交付的 CNN bit 都是这一档。
//     "FP16_INT4" 激活 FP16 × 权重 INT4,FP20 累加后转 FP16;可选 BN、残差(FP16 运算)。只是构建选项,不在交付 bit 里。
//   两档相同的部分:DMA、缓存、读地址 FSM、阵列骨架、写回、CHout 拆分;不同的只有寄存器文件(convi8_csr / convfp_csr)、
//   点积单元和累加件(conv_core_top 里选)、残差的算法和 INT8 的输出打包(conv_post_top 里选)、INT8 的逐通道参数通路(本文件 g_pc)。
//   位宽都由 PREC 推出来:激活 DAT_DW 8 / 16,权重 WT_DW 8 / 4,一个点积 PSUM_DW(16 + log2 TIN)/ 20。
//
//   数据怎么走(实例名见下面「例化」):
//     CSR ── 配置 + 起始脉冲 ──> 本文件第 2~4 节 ──> 各子块
//     DRAM ─MCIF 读─> conv_dma ─> conv_buf ─(dat / wt)─> conv_core_top ─> common_misc_hs_fifo ─> conv_post_top ─MCIF 写─> DRAM
//                                        ↑ 读地址                    ↑ 当前组的 mult/bias/shift
//                                   conv_fsm              conv_buf_param <─ conv_dma_param <─MCIF 读─ DRAM
//
//   INT8 档独有:
//     · pc_mode = mode.act 的 pc_mode:运行期开关,0 = 整层同一个 shift(conv_req_shift),1 = 每个输出通道一组参数;
//       pc_param_base = addr.bn_base —— 与 BN_in_base_addr 是【同一个寄存器】;
//     · 参数表装载 conv_dma_param + 参数缓冲 conv_buf_param(g_pc 块);pc_mode=1 时 BN 那一路 MCIF 读槽让给装载;
//     · 起始互锁(宏 I8_PC_PARAM_INTERLOCK)、参数读组号取数据侧(宏 I8_PC_GRP_FROM_DAT)。
//     FP 档的寄存器文件没有 chout_split_minus1 / req_shift / pc_mode / rad 这几个字段,本文件里接 0(g_csr_fp)。
//   两档都有:宏 SPLIT_POW2_SHIFT(chout_split_minus1 拆分的除法改右移)、I8_DAT_ADDR(激活缓存地址位宽的算法);fuse_en / fo_* 端口。
//   谁例化:conv_shell(本目录的独立算子壳,fuse 口接死);convdw_shell(ops/convdw/convdw_shell.v,融合壳)。
//           所以本模块的端口和参数是跨目录的,不要只看一个壳就改。
//   例化(模块 实例名):convi8_csr / convfp_csr g_csr_i8 / g_csr_fp 里的 u_csr;common_conv_launch u_launch;conv_dma u_dma;
//       conv_buf u_buf;conv_fsm u_fsm;conv_buf_param g_pc.u_pc_parambuf;conv_dma_param g_pc.u_pc_paramdma;
//       conv_core_top u_systolic_top;common_misc_hs_fifo u_hs_fifo_cacc_out;conv_post_top u_activation_top。
//
//   端口(按组):
//     S_AXI_*                             控制窗口,进本文件里的寄存器文件(docs/csr/convi8_csr.md、convfp_csr.md)
//     dma2mcif_dat_* / dma2mcif_wt_*      读激活 / 读权重:命令 vld/rdy + pkt,响应 vld/rdy + pkt,外加 fifo_pop
//     Activation_BN2mcif_* / Activation_ResAdd2mcif_*   BN / ResAdd 的读通道,形状同上
//     Activation2mcif_wr_*                写回 DRAM:req vld/rdy + pkt,rsp_complete
//     mem0_* / mem1_* + model_sw          激活 / 权重缓存的私有 SRAM 口,直通 conv_buf
//     final_Conv_done_o                   clk 域:整个 op 写回完成(chout_split_minus1 拆分时 = 最后一趟完成)
//     done_o                              STATUS.done 的电平(寄存器文件给出)
//     fuse_en / fo_vld / fo_dat / fo_rdy  直通 conv_post_top 的同名端口(融合壳用)
//   内部的背压:FSM → BUF 的两条读地址流各有 vld/rdy;BUF → Systolic → u_hs_fifo_cacc_out 这一段只有 vld
//     (FIFO 的 data_in_rdy 没接),FIFO 出口每握手一次产生一个 credit_vld 送回 conv_buf。
//
//   per-channel 参数通路(INT8 档,pc_mode=1):
//     装载:CSR 的 dma_WT_start 脉冲起 conv_dma_param,读 CHout_div_Tout 行写进 conv_buf_param(无握手);
//     读  :读哪一组由宏决定 —— 定义了 I8_PC_GRP_FROM_DAT:conv_fsm_dat 的组号(与它送给 MAC 的标志走同一条延迟线);
//           没定义:权重侧首通道号的「上一个不同值」pc_chb_prev;
//     对齐:parambuf 输出寄存 1 拍 + conv_core_top 里 param_delay 的 MAC_LATENCY-1 拍 = MAC_LATENCY 拍,
//           与 dat_vld 的延迟相同。
//
//   宏(都在本文件里分支;前四个「不定义」走的是另一条支路,而 fpga/ 下并不是所有构建脚本都定义它们,
//       默认的仿真也不定义 —— 两条支路都是在用的代码):
//     I8_PC_GRP_FROM_DAT / I8_PC_PARAM_INTERLOCK / SPLIT_POW2_SHIFT / I8_DAT_ADDR;MULTI_WT_BUF(头文件按档位定义)
//
//   目录:
//      1. CSR 别名与模式位
//      2. 由 CSR 派生的量(各寄存一拍)
//      3. chout_split_minus1 硬件 CHout 拆分:每趟派生量、split_seq_fsm、起始脉冲 mux
//      4. per-channel 参数起始互锁 + 每趟旋钮 mux
//      5. 内部连线声明、final_Conv_done_o
//      6. 寄存器文件(按档)/ common_conv_launch / conv_dma / conv_buf
//      7. per-channel 参数通路的连线与探针
//      8. conv_fsm
//      9. 参数读组号选择、conv_buf_param、conv_dma_param、BN 读槽 mux
//     10. conv_core_top + u_hs_fifo_cacc_out
//     11. conv_post_top
//
//   改之前要知道:
//   · 两个端到端 tb(本目录 tb/tb_convint8_pc.v、ops/convdw/tb/tb_convdw_fuse.v)按层次路径引用本模块的
//     pc_wt_chout_base / pc_chb_cur / pc_chb_prev / pc_rd_chout_base / pc_dma_rd_req_vld / pc_wr_vld /
//     pc_wr_group / pc_dma_done / pc_mode / dma_WT_start / dma_DAT_start / ResAdd_start /
//     Activation_AXI_wdma_done,以及实例名 u_fsm、u_systolic_top、g_pc.u_pc_parambuf、u_activation_top。
//   · ⚠ pc_mode=1 与 chout_split_minus1 拆分(split_en)同时用,读代码看是走不通的(见第 4 节和第 9 节的 ⚠),没有仿真验证过。
//   · ⚠ 定义了 I8_PC_PARAM_INTERLOCK 且 pc_mode=1 时,FSM / wdma 的起始只有在同一次 op 里出现过权重 DMA 起始
//     才会被放行(见第 4 节)。
//=================================================================

module conv_top #
(
    // ---- 档与阵列 ----
    parameter PREC      = "INT8",        // 档:"INT8"(INT8 × INT8,逐层 / 逐通道重量化)或 "FP16_INT4"(FP16 × INT4,FP20 累加)
    parameter TOUT      = 8,             // 输出通道并行度,一组 TOUT 个通道(壳总是传;CNN bit 32)
    parameter LOG2_TOUT = $clog2(TOUT),  // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter TIN       = 16,            // 输入通道并行度(壳总是传);约束 TOUT ≤ TIN ≤ 2·TOUT
    parameter LOG2_TIN  = $clog2(TIN),   // log2(TIN);分组靠移位,TIN 须是 2 的幂
    parameter DAT_DW    = (PREC == "INT8") ? 8 : 16,             // 激活位宽,由 PREC 定
    parameter [15:0] WT_FMT_SET = 16'h0002,                      // INT8 档的权重格式(ACC_FMT 位号):16'h0002 INT8、16'h0001 INT4;FP 档不看
    parameter WT_DW     = (PREC != "INT8") ? 4 : (WT_FMT_SET == 16'h0001) ? 4 : 8,  // 权重位宽:FP 档 4;INT8 档按 WT_FMT_SET 8 或 4
    parameter PSUM_DW   = (PREC == "INT8") ? 16 + LOG2_TIN : 20, // 一个点积的位宽:INT8 档整数部分和(16 + 加法树级数),FP 档 FP20
    parameter Tb          = 1,                   // 并行份数,恒 1
    parameter AXI_DW      = DAT_DW * TOUT * Tb,  // 对外 AXI 数据宽,一拍 = 一个像素的 TOUT 个激活
    parameter LOG2_AXI_DW = $clog2(AXI_DW),      // log2(AXI_DW)
    // 权重读口一拍几位(壳传):缺省 = AXI_DW,权重和激活走同一个 MCIF;2·AXI_DW(64×32 档 512)时权重走壳里单独的读口,
    //   一拍装一整行(TIN = 64)或两行(TIN = 32);权重在 DRAM 里的字节次序不变(一拍 512 位 = 两拍 256 位依次拼起来)。
    parameter WT_RD_DW      = AXI_DW,
    parameter LOG2_WT_RD_DW = $clog2(WT_RD_DW),  // log2(WT_RD_DW),权重位数换算成拍数时用

    // ---- MAC 流水与输出 FIFO ----
    parameter Add_Tree_Delay    = LOG2_TIN + 5,                                  // 加法树级数,与 DSP_Delay 一起凑 MAC_LATENCY
    parameter DSP_Delay         = 2,                                             // 乘法级数
    parameter SYSTOLIC_DELAY    = TOUT / (TOUT / 2),                             // 列组个数(恒 2),阵列输出对齐补的拍数
    parameter MAC_LATENCY       = Add_Tree_Delay + DSP_Delay + SYSTOLIC_DELAY,   // MAC 入口到部分和出来的拍数(默认档 13,CNN 档 14)
    parameter FSM_CREDIT_NUM    = TOUT + 1,                                      // 信用数 = TOUT+1,这里只用来算 FIFO 深度
    parameter CACC_OUT_DEP      = FSM_CREDIT_NUM + MAC_LATENCY + `CACC_LATENCY,  // MAC 输出 FIFO 深度 = 信用数 + MAC 与累加的在途拍数
    parameter LOG2_CACC_OUT_DEP = $clog2(CACC_OUT_DEP),                          // MAC 输出 FIFO 地址位宽

    // ---- 激活缓存(容量旋钮:DAT_BUF_LOG2BITS 和 DAT_BRAM_NUM,其余由它们推出)----
    parameter DAT_BRAM_NUM      = 1,                                                      // 激活 SRAM 块数
    parameter DAT_BUF_LOG2BITS  = 20,                                                     // 激活总位预算的 log2(默认 1 Mbit)
    parameter DAT_BRAM_DEPTH    = (1 << DAT_BUF_LOG2BITS) / TIN / DAT_DW / DAT_BRAM_NUM,  // 每块的行数(一行 TIN 个激活)
    parameter LOG2_DAT_BRAM_NUM = $clog2(DAT_BRAM_NUM),                                   // 激活 SRAM 块号位宽
    // 地址位宽(INT8 档):存储深度按 8 位激活算;地址宽度若按 16 位算,一半行不可寻址,输入平面超过一半时写侧绕回、覆盖读侧还要用的行。
    //   宏 I8_DAT_ADDR 让地址位宽也按 DAT_DW 算(与存储深度一致);没定义时按 16 位算(64×32 bit 没定义它)。FP 档两者相同。
`ifdef I8_DAT_ADDR
    parameter LOG2_DAT_BRAM_DEPTH = $clog2((1 << DAT_BUF_LOG2BITS) / TIN / DAT_DW / DAT_BRAM_NUM),  // 激活 SRAM 块内地址位宽(与存储深度一致)
`else
    parameter LOG2_DAT_BRAM_DEPTH = $clog2((1 << DAT_BUF_LOG2BITS) / TIN / 16 / DAT_BRAM_NUM),  // 激活 SRAM 块内地址位宽(按 16 位激活算,见上)
`endif
    parameter LOG2_DAT_BUF_DEPTH  = LOG2_DAT_BRAM_DEPTH + LOG2_DAT_BRAM_NUM,                    // 激活 SRAM 地址位宽 = 块内地址位宽 + 块号位宽

    // ---- 权重缓存(容量旋钮只有 WT_BUF_LOG2BITS;块数由 AXI 宽度推出,一拍 AXI 横向写满几块)----
    parameter WT_BUF_LOG2BITS           = 20,                                                    // 权重总位预算的 log2
    parameter WT_BRAM_NUM               = ((WT_RD_DW / WT_DW / TIN) > 0 ? (WT_RD_DW / WT_DW / TIN) : 1),  // 一拍权重横向写满几块;不足一行时取 1,由 conv_dma_wt2buf 纵向攒拍补足
    parameter LOG2_WT_BRAM_NUM          = $clog2(WT_BRAM_NUM),                                   // 权重 SRAM 块号位宽
    parameter SINGLE_WT_BRAM_DEPTH      = (1 << WT_BUF_LOG2BITS) / (WT_DW * TIN) / WT_BRAM_NUM,  // 每块的行数(一行 TIN 个权重)
    parameter LOG2_SINGLE_WT_BRAM_DEPTH = $clog2(SINGLE_WT_BRAM_DEPTH),                          // 每块权重 SRAM 的块内地址位宽
    parameter LOG2_WT_BUF_DEPTH         = LOG2_SINGLE_WT_BRAM_DEPTH + LOG2_WT_BRAM_NUM,          // 权重 SRAM 地址位宽 = 块内地址位宽 + 块号位宽

    // ---- 其余位宽常数 ----
    parameter MAX_BN_DW             = `MAX_BN_DW,              // MAC 输出 / 后处理每通道一个槽的位宽(16):FP 档一个 FP16,INT8 档 INT8 档 INT8 符号扩展在低 8 位、FP 档一个 FP16
    parameter I8_REQ_SHIFT          = `I8_REQ_SHIFT,           // INT8 档:mode.act 的 req_shift 写 0 时用的右移位数(默认 8)
    parameter log2_AXI_BURST_LEN    = `log2_AXI_BURST_LEN,     // 读写命令长度字段的位宽(128 拍 → 7)
    parameter log2_WT_AXI_BURST_LEN = `log2_WT_AXI_BURST_LEN,  // 权重读命令长度字段的位宽(128 拍 → 7)
    parameter log2_CH               = `log2_CH,                // 通道数 / 通道号的位宽
    parameter log2_W                = `log2_W,                 // 宽度 / 列号的位宽
    parameter log2_H                = `log2_H,                 // 高度 / 行号的位宽
    parameter log2_P                = `log2_P,                 // padding Px / Py 的位宽
    parameter log2_S                = `log2_S,                 // stride Sx / Sy 的位宽
    parameter log2_K                = `log2_K,                 // 核尺寸 Kx / Ky 的位宽
    parameter [7:0] WT_SCALE_SET    = 8'h06                    // INT8 档编进来的权重缩放:位 1 TENSOR(整层 req_shift)、位 2 CHANNEL(逐通道参数),至少一位
)
(
    input                                       clk,                                 // 时钟
    input                                       rst_n,                               // 复位,低有效

    // from TOP_AXI_Lite Master
    // ---- 控制窗口(AXI-Lite 从口,寄存器表见 docs/csr/convi8_csr.md / convfp_csr.md) ----
    input                                       S_AXI_AWVALID,                       // 写地址有效
    output                                      S_AXI_AWREADY,                       // 写地址就绪
    input  [31:0]                               S_AXI_AWADDR,                        // 窗口内偏移
    input  [31:0]                               S_AXI_WDATA,                         // 写数据
    input                                       S_AXI_WVALID,                        // 写数据有效
    output                                      S_AXI_WREADY,                        // 写数据就绪
    input  [3:0]                                S_AXI_WSTRB,                         // 忽略
    output [1:0]                                S_AXI_BRESP,                         // 恒 OKAY
    output                                      S_AXI_BVALID,                        // 写响应有效
    input                                       S_AXI_BREADY,                        // 写响应就绪
    input                                       S_AXI_ARVALID,                       // 读地址有效
    output                                      S_AXI_ARREADY,                       // 读地址就绪
    input  [31:0]                               S_AXI_ARADDR,                        // 窗口内偏移
    output [31:0]                               S_AXI_RDATA,                         // 读数据
    output [1:0]                                S_AXI_RRESP,                         // 恒 OKAY
    output                                      S_AXI_RVALID,                        // 读数据有效
    input                                       S_AXI_RREADY,                        // 读数据就绪


    // rd CMD to MCIF (dat)
    output                                      dma2mcif_dat_rd_req_vld,             // MCIF 读请求:有效
    input                                       dma2mcif_dat_rd_req_rdy,             // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       dma2mcif_dat_rd_req_pkt,             // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}

    // rd response from MCIF (dat)
    input                                       mcif2dma_dat_rd_resp_vld,            // MCIF 读响应(数据):有效
    output                                      mcif2dma_dat_rd_resp_rdy,            // MCIF 读响应(数据):就绪
    input  [AXI_DW-1:0]                         mcif2dma_dat_rd_resp_pkt,            // 读回的一拍:一个像素的 TOUT 个激活(INT8 / FP16),通道 0 在低位
    output                                      dma2mcif_dat_rd_fifo_pop,            // 每收下一拍给一拍,还 MCIF 一个信用

    //////////////////////////////////////////////
    // rd CMD to MCIF (Conv_dma wt)
    output                                      dma2mcif_wt_rd_req_vld,              // MCIF 读请求:有效
    input                                       dma2mcif_wt_rd_req_rdy,              // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       dma2mcif_wt_rd_req_pkt,              // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}
    // rd wt
    input                                       mcif2dma_wt_rd_resp_vld,             // MCIF 读响应(数据):有效
    output                                      mcif2dma_wt_rd_resp_rdy,             // MCIF 读响应(数据):就绪
    input  [WT_RD_DW-1:0]                       mcif2dma_wt_rd_resp_pkt,             // 读回的一拍权重,WT_RD_DW 位
    output                                      dma2mcif_wt_rd_fifo_pop,             // 每收下一拍给一拍,还 MCIF 一个信用

    // rd CMD to MCIF (Activation_BN)
    output                                      Activation_BN2mcif_rd_req_vld,       // pc_mode=1 时是参数装载 DMA 的命令 vld,0 时是 BN 的
    input                                       Activation_BN2mcif_rd_req_rdy,       // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       Activation_BN2mcif_rd_req_pkt,       // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]};pc_mode 选参数 DMA 还是 BN

    // rd response from MCIF (Activation_BN)
    input                                       mcif2Activation_BN_rd_resp_vld,      // MCIF 读响应(数据):有效
    output                                      mcif2Activation_BN_rd_resp_rdy,      // pc_mode=1 时恒 1(参数 DMA 不反压),0 时来自 BN
    input  [AXI_DW-1:0]                         mcif2Activation_BN_rd_resp_pkt,      // 读回的一拍,AXI_DW 位:pc_mode=1 时是参数表的一段,0 时是 BN 参数
    output                                      Activation2mcif_BN_rd_fifo_pop,      // 每收下一拍给一拍,还 MCIF 一个信用;pc_mode=1 时 = resp_vld

    // rd CMD to MCIF (Activation_ResAdd)
    output                                      Activation_ResAdd2mcif_rd_req_vld,   // MCIF 读请求:有效
    input                                       Activation_ResAdd2mcif_rd_req_rdy,   // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       Activation_ResAdd2mcif_rd_req_pkt,   // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}

    // rd response from MCIF (Activation_ResAdd)
    input                                       mcif2Activation_ResAdd_rd_resp_vld,  // MCIF 读响应(数据):有效
    output                                      mcif2Activation_ResAdd_rd_resp_rdy,  // MCIF 读响应(数据):就绪
    input  [AXI_DW-1:0]                         mcif2Activation_ResAdd_rd_resp_pkt,  // 读回的一拍残差:一个像素的 TOUT 个激活(INT8 / FP16),通道 0 在低位
    output                                      Activation2mcif_ResAdd_rd_fifo_pop,  // 残差每被消费一拍给一拍,还 MCIF 一个信用

    // write path to MCIF
    output                                      Activation2mcif_wr_req_vld,          // MCIF 写请求(命令 / 数据):有效
    input                                       Activation2mcif_wr_req_rdy,          // MCIF 写请求(命令 / 数据):就绪
    output [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] Activation2mcif_wr_req_pkt,          // 最高位 1 = 命令拍 {1, 0…, 基址[31:0], nonposted, 拍数-1, 偏移[31:0]};0 = 数据拍,低 AXI_DW 位是数据
    input                                       Activation2mcif_wr_rsp_complete,     // MCIF 给:nonposted 那个 burst 最后一拍 W 握手,一拍脉冲

    output                                      final_Conv_done_o,                   // clk 域:整个 op 写回完成(chout_split_minus1 拆分时 = 最后一趟完成);两个壳都没有读者

    // 2026-07 算子 done 中断:把 CSR reg[1] 的 done(syn_wdma_done_r,与 C 代码 CR(1) 同源)透传到顶层。
    output                                      done_o,                              // STATUS.done 的电平
    input                                       bus_err_i,                           // 壳的主口这一拍读 / 写响应出错,busy 期间进 STATUS.berr

    // revised by chengquan
    input                                       model_sw,                            // 1 = 两块 SRAM 交给 mem0_* / mem1_* 外部口;0 = 算子自用

    // ============================================================
    // MEM0:激活缓存的私有 SRAM 口,数据宽 TIN*DAT_DW,直通 conv_buf
    // ⚠ mem0 / mem1 的地址线写死 12 / 13 位,而缓存深度由 LOG2_DAT_BRAM_DEPTH / LOG2_WT_BUF_DEPTH 等参数决定
    //   (上面 I8_DAT_ADDR 的 else 支路注释也提到「一行改会破 mem0_waddr[11:0] 切片」)。
    //   参数调大到超过这个位宽时会怎样,没有验证过。
    // ============================================================
    input                                       mem0_wen,                            // 外部写激活 SRAM 的使能(model_sw=1 时才生效)
    input  [11:0]                               mem0_waddr,                          // 外部写地址 = 激活 SRAM 行号
    input  [TIN*DAT_DW-1:0]                     mem0_wdata,                          // 激活:base_Tin*8(Tin16→128,Tin32→256)
    input                                       mem0_ren,                            // 外部读激活 SRAM 的使能(model_sw=1 时才生效)
    input  [11:0]                               mem0_raddr,                          // 外部读地址 = 激活 SRAM 行号
    output [TIN*DAT_DW-1:0]                     mem0_rdata,                          // 外部读数据,读使能后一拍;model_sw=0 时恒 0

    // ============================================================
    // MEM1(权重): 宽度 = AXI_DW(= DAT_DW*TOUT*Tb,即 8*Tout). 原写死128
    // ============================================================
    input                                       mem1_wen,                            // 外部写权重 SRAM 的使能,各块同时写(model_sw=1 时才生效)
    input  [12:0]                               mem1_waddr,                          // 外部写地址 = 块内行号,各块共用
    input  [AXI_DW-1:0]                         mem1_wdata,                          // 外部写数据(位宽与 conv_buf 那一层不一定相同)
    input                                       mem1_ren,                            // 外部读权重 SRAM 的使能,各块同时读(model_sw=1 时才生效)
    input  [12:0]                               mem1_raddr,                          // 外部读地址 = 块内行号,各块共用
    output [AXI_DW-1:0]                         mem1_rdata,                          // 外部读数据,读使能后一拍;model_sw=0 时恒 0(位宽同 mem1_wdata)



    // ---- 算子融合:把 conv_post_top 的输出流引到本层端口 ----
    //   独立算子壳(conv_shell)里 tie-off → 独立算子行为与历史逐位一致;
    //   融合壳直接例化本模块并把 fo_* 接到 dw_engine 的 s_*。
    //   这样做是为了【把影响面压到最小】:不给 conv_shell 加端口,
    //     否则 gen_acc_top.py、各扁平文件、各级 tb 的所有例化点都要跟着改。
    input                                       fuse_en,                             // 1 = 融合:输出同时经 fo_* 送下游算子
    output                                      fo_vld,                              // 融合输出有效 = fuse_en & pack 级有效 & wdma 可收
    output [AXI_DW-1:0]                         fo_dat,                              // 融合输出:写进 DRAM 的同一拍数据(TOUT 个 INT8)
    input                                       fo_rdy                               // 下游算子 ready;fuse_en=1 时要它和 wdma 都 ready 才推进
);

//=== 1. CSR 字段、别名与模式位 ============================================
// 寄存器文件 u_csr 的输出(生成的,布局见 docs/csr/convi8_csr.md / convfp_csr.md;例化在后面)。字段名一律加 csr_ 前缀,下面的别名就是它们。
wire        csr_start;
wire [15:0] csr_chin, csr_win, csr_hin, csr_wout, csr_hout, csr_chout, csr_chout_split_minus1;
wire [31:0] csr_effect_pixel, csr_wt_size_bits;
wire [31:0] csr_in_base, csr_wt_base, csr_out_base, csr_bn_base, csr_resadd_base;
wire [31:0] csr_in_surface_stride, csr_in_line_stride, csr_out_surface_stride, csr_out_line_stride;
wire [7:0]  csr_kx, csr_ky, csr_sx, csr_sy, csr_px, csr_py;
wire        csr_launch_dma_dat, csr_launch_dma_wt, csr_launch_buf_init, csr_launch_fsm_dat, csr_launch_fsm_wt;
wire        csr_launch_wdma, csr_launch_bn, csr_launch_resadd;
wire        csr_conv_relu, csr_ew_mode, csr_pc_mode, csr_dma_wt_reuse, csr_dma_dat_reuse, csr_resadd_relu, csr_bn_relu;
wire [4:0]  csr_req_shift;
wire [31:0] dma_dat_cycles, dma_wt_cycles, fsm_dat_cycles, fsm_wt_cycles;
wire [7:0]  cfg_err_q;
wire        wt_rad_on;               // 抗辐射开关(mode.rad,三模冗余表决后);只有 WT_ECC 构建的 u_buf 用它
wire        wt_rad_on_tmr_mismatch;  // 它的三份副本不一致,回读到状态寄存器 rad_tmr
wire        cfg_err_pulse;

// 启动脉冲(u_launch 给出)
wire dma_DAT_start;
wire dma_WT_start;
wire buf_init;
wire fsm_dat_start;
wire fsm_wt_start;
wire conv_wdma_start;
wire BN_start;
wire ResAdd_start;

wire BN_mode;
wire ResAdd_mode;
wire BN_ResAdd_mode;
wire Conv_mode;

// to CSR
wire dma_dat_done;
wire dma_wt_done;
wire fsm_dat_done;
wire fsm_wt_done;


wire [log2_CH-1:0]       CHin = csr_chin;
wire [log2_W-1:0]        Win = csr_win;
wire [log2_H-1:0]        Hin = csr_hin;
wire [log2_W-1:0]        Wout = csr_wout;
wire [log2_H-1:0]        Hout = csr_hout;
wire [log2_CH-1:0]       CHout = csr_chout;
wire [log2_W+log2_H-1:0] effect_pixel = csr_effect_pixel;

// 起跑检查(寄存器文件的 start_ok_i;为 0 时不起跑、STATUS.err 置位、什么也不读写):
//   到得了公共 DMA 地址循环 common_dma_nest 的计数不能是 0 —— 某层次数为 0 时那一层永远等不到「最后一次」,
//   循环走 2^32 步、写到输出区外面(formal 的 DmaNest 定理)。到得了那里的计数:写回 = effect_pixel × ⌈CHout/TOUT⌉,
//   残差读 = Wout·Hout × ⌈CHout/TOUT⌉,BN / 逐通道参数表 = ⌈CHout/TOUT⌉。effect_pixel 截成 log2_W+log2_H 位、
//   ⌈CHout/TOUT⌉ 截成 log2_CH-LOG2_TOUT 位(CHout 大于 2^log2_CH - TOUT 时回绕成 0),截了以后是 0 也拦。
//   别的 0(CHin、Hin、Win、卷积核、步长)走的是各自的计数器,只记在 cfg_err[4]。
//   这几个 0 现在也拒(FP16、INT8 两档):Kx = 0 时 op 记下错误码 10 却永远不结束 —— FP16 档 2026-12-10 冻结回归 D5(浮点卷积集合 11),
//   INT8 档同一天在 tb_convint8_pc 的 +zero_field 上复现(docs/rtl-cleanup/2026-12-10-dw-burst.md §5、§11)。
//   INT8 档这一项改变交付的 INT8 卷积网表,随统一重建进 bit(docs/重建清单-2026-12-09.md);生成的固件由 conv.acc32 静态挡住,行为不变。
wire [log2_CH-LOG2_TOUT:0] chout_groups_w = (CHout + TOUT - 1) >> LOG2_TOUT;   // 多留一位,看回绕
wire [32-1:0]            feature_in_base_addr = csr_in_base;
wire [32-1:0]            wt_base_addr = csr_wt_base;
wire [32-1:0]            wt_size_in_bits = csr_wt_size_bits;
wire [32-1:0]            feature_out_base_addr = csr_out_base;
wire [log2_CH-1:0]       CHout_Split_Times_minus1 = csr_chout_split_minus1;

wire [1-1:0] ew_mode = csr_ew_mode;
wire [1-1:0] Conv_relu = csr_conv_relu;
// requantize 算术右移位数:mode.act 的 req_shift(5 位)。写 0 时用默认 I8_REQ_SHIFT(8)。各层可独立选 shift。
wire [5-1:0] conv_req_shift = (csr_req_shift == 5'd0) ? I8_REQ_SHIFT : csr_req_shift;

wire [log2_P-1:0] Py = csr_py;
wire [log2_P-1:0] Px = csr_px;
wire [log2_S-1:0] Sx = csr_sx;
wire [log2_S-1:0] Sy = csr_sy;
wire [log2_K-1:0] Kx = csr_kx;
wire [log2_K-1:0] Ky = csr_ky;
wire [1-1:0]      dma_dat_reuse = csr_dma_dat_reuse;
wire [1-1:0]      dma_wt_reuse = csr_dma_wt_reuse;
wire [32-1:0]     BN_in_base_addr = csr_bn_base;
wire [32-1:0]     ResAdd_in_base_addr = csr_resadd_base;
wire [1-1:0]      BN_relu = csr_bn_relu;
wire [1-1:0]      ResAdd_relu = csr_resadd_relu;

//========================================================================
// 逐通道 requant(可选):pc_mode = mode.act 的 pc_mode,复位 0 = 整层一个 shift。
//   pc_mode=1 时 INT8 用不到的 BN 读通路改作参数表装载:addr.bn_base 是参数表基址,BN 那一路 MCIF 读槽给参数 DMA。
//   下面凡是按 pc_mode 选的都是这件事。
//========================================================================
//   WT_SCALE_SET 决定编进来哪几种:只有 TENSOR 时逐通道这一套(g_pc、conv_core_top 的参数延迟线)不生成,pc_mode 恒 0;
//   只有 CHANNEL 时 pc_mode 恒 1。写了没编进来的那一种,起跑时报 cfg_err[5]。FP 档不用 pc_mode。
localparam   SCALE_TENSOR  = (PREC == "INT8") & WT_SCALE_SET[1];
localparam   SCALE_CHANNEL = (PREC == "INT8") & WT_SCALE_SET[2];
wire          pc_mode = SCALE_CHANNEL & (csr_pc_mode | ~SCALE_TENSOR);
wire [31:0]   pc_param_base = csr_bn_base;  // reuse dead BN base as param-table base
wire [32-1:0] surface_stride_in = csr_in_surface_stride;
wire [32-1:0] line_stride_in = csr_in_line_stride;
wire [32-1:0] surface_stride_out = csr_out_surface_stride;
wire [32-1:0] line_stride_out = csr_out_line_stride;

//=== 2. 由 CSR 派生的量(自由运行的寄存器,有的串了两级;配置要在起始脉冲之前稳定下来)===
// ⚠ single_dat_buf_num 在本文件里【没有驱动】(lint UNDRIVEN),却接到了 conv_dma 和 conv_buf 的同名输入上。
//   DAT_BRAM_NUM=1 时 LOG2_DAT_BRAM_NUM=0,位宽写出来是 [-1:0]。两个子块拿它做什么不在本文件,没有核对。
wire [LOG2_DAT_BRAM_NUM-1:0] single_dat_buf_num;
reg  [log2_W+log2_H-1:0]     Hin_x_Win;
reg  [log2_W+log2_H-1:0]     Hout_x_Wout;
reg  [log2_CH-LOG2_TOUT-1:0] CHin_div_Tout;
reg  [log2_CH-LOG2_TIN-1:0]  CHin_div_Tin;
reg  [log2_CH-LOG2_TOUT-1:0] CHin_res_Tin_div_Tout_minus1;
reg  [log2_CH-LOG2_TOUT-1:0] CHout_div_Tout;
// INT8 输出紧密打包:一笔 128bit 装 2*Tout 个 INT8,故输出 wdma 的通道组循环次数减半。
// 只给 conv_post_top 的 wdma 用;systolic 那路(CHout_div_Tout)保持不变。
reg [log2_CH-LOG2_TOUT-1:0]     CHout_div_2Tout;
reg [2*log2_W-LOG2_TOUT-1:0]    Hout_x_Wout_div_Tout;
reg [32-1:0]                    total_transfer_nums;
reg [32-1:0]                    total_burst_nums_minus1;
reg [log2_WT_AXI_BURST_LEN-1:0] last_burst_len;


wire               CHin_res_Tin_zero = CHin[LOG2_TIN-1:0] == 0;
wire [log2_CH-1:0] CHin_minus1 = CHin - 1;
wire [log2_CH-1:0] CHin_res_Tin_minus1 = CHin_minus1[LOG2_TIN-1:0];
// 「切片数 - 1」= (r-1)>>LOG2_TOUT(r = CHin mod Tin;r = 0 时取 TIN/TOUT-1)。(r-1) 是 Tout 的整数倍时也正确。
wire [log2_CH-1:0] CHin_res_Tin_div_Tout_minus1_tp = CHin_res_Tin_zero ? TIN / TOUT - 1 : (CHin_res_Tin_minus1 >> LOG2_TOUT);
always @(posedge clk)
begin
    Hin_x_Win                    <= Win * Hin                            ;
    Hout_x_Wout                  <= Wout * Hout                          ;
    CHin_div_Tout                <= (CHin + TOUT - 1) >> LOG2_TOUT         ;
    CHin_div_Tin                 <= (CHin + TIN - 1) >> LOG2_TIN;
    CHin_res_Tin_div_Tout_minus1 <= CHin_res_Tin_div_Tout_minus1_tp        ;
    CHout_div_Tout               <= (CHout + TOUT - 1) >> LOG2_TOUT        ;
    // 减半:ceil(CHout / (2*Tout)),输出紧密打包后通道组数减半
    CHout_div_2Tout              <= (CHout + 2 * TOUT - 1) >> (LOG2_TOUT + 1)   ;
    Hout_x_Wout_div_Tout         <= (Wout * Hout + TOUT - 1) >> LOG2_TOUT    ;
    total_transfer_nums          <= wt_size_in_bits >> LOG2_WT_RD_DW;
    total_burst_nums_minus1      <= (total_transfer_nums - 1) >> log2_WT_AXI_BURST_LEN;
    last_burst_len               <= (total_transfer_nums == 0) ? 0 : total_transfer_nums[log2_WT_AXI_BURST_LEN-1:0] - 1;
end

wire [31:0] ResAdd_in_surface_stride = surface_stride_out;
wire [31:0] ResAdd_in_line_stride = line_stride_out;
wire [31:0] wdma_surface_stride_out = surface_stride_out;
wire [31:0] wdma_line_stride_out = line_stride_out;

//=== 3. chout_split_minus1 硬件 CHout 拆分:每趟派生量、split_seq_fsm、起始脉冲 mux ======
// ============================================================
// chout_split_minus1 硬件 CHout 拆分循环(简单阻塞版)。规格 docs/reg14-硬件CHout拆分-RTL实施规格.md §2-§9
//   (规格里的 reg14 即 shape.chout_split_minus1)。
//   CHout_Split_Times_minus1 = chout_split_minus1,split_times = chout_split_minus1+1。
//   chout_split_minus1==0 → split_is_last 第一趟即真 → 只跑一趟,所有 per-split 量 = 全层量 → 与不拆分逐 bit 相同。
//   chout_split_minus1>0  → split_seq_fsm 串行跑 split_times 趟,每趟:重搬本趟权重子集 → 跑 fsm/wdma 本趟子集。
//   整除假设(driver 保证):split_times 整除 CHout_div_Tout 和 CHout_div_2Tout。
// ============================================================
wire split_en = (CHout_Split_Times_minus1 != 0);  // chout_split_minus1>0 才启用硬件循环

// 每趟组合/寄存量(整除,driver 保证)。与现有派生量同节奏寄存一拍。
reg [log2_CH-LOG2_TOUT-1:0]     chout_per_split;            // CHout_div_Tout / split_times(给 fsm)
reg [log2_CH-LOG2_TOUT-1:0]     chout_per_split_2T;         // CHout_div_2Tout/ split_times(给 wdma/pack)
reg [log2_CH-1:0]               chout_max_chan_split;       // chout_per_split*TOUT-1(尾组满载)
reg [32-1:0]                    wt_bytes_per_split;         // 本趟权重字节数 = wt_size_in_bits/split_times/8
reg [32-1:0]                    total_transfer_nums_split;  // 本趟 AXI 传输笔数
reg [32-1:0]                    total_burst_nums_minus1_split;
reg [log2_WT_AXI_BURST_LEN-1:0] last_burst_len_split;
// SPLIT_POW2_SHIFT:split_times = chout_split_minus1+1 恒为 2 的幂(driver 保证整除 pow2 的
//   CHout_div_Tout / CHout_div_2Tout),故"除以 split_times" ≡ 右移 log2(split_times)。这样省掉
//   运行时【变量除法器】(它综合成 84 级 CARRY8 组合除法,19.8ns 关键路径,post_route WNS -9.6ns,上不了 100MHz)。
//   默认关 = 用除法(结果与移位相同);VGG/CNN 建 100MHz bit 时开。
`ifdef SPLIT_POW2_SHIFT
wire [log2_CH-1:0] split_times_comb = CHout_Split_Times_minus1 + 1'b1;
reg  [4:0] split_shift_comb; integer bit_idx;
always @(*) begin
    split_shift_comb = 5'd0;
    for (bit_idx = 0; bit_idx < log2_CH; bit_idx = bit_idx + 1) if (split_times_comb[bit_idx]) split_shift_comb = bit_idx;  // pow2 → 最高置位 = log2
end
wire [32-1:0] wt_bits_per_split_comb = wt_size_in_bits >> split_shift_comb;
`else
wire [32-1:0] wt_bits_per_split_comb = wt_size_in_bits / (CHout_Split_Times_minus1 + 1'b1);
`endif
// 权重读口比 AXI_DW 宽时(单独的 512 位读口,经平台的两路读分发):权重基址和每趟权重的位数都要是一拍的整数倍 ——
//   基址不对齐时下游的两路分发会把一拍拆错,位数不是整拍时最后不足一拍的那部分读不到(权重少一截,输出错而不报)。
//   不满足就不起跑,和上面几项一样只置 STATUS.err(cfg_err 是起跑那拍才锁的,拒绝时不变)。WT_RD_DW = AXI_DW 时这一项恒为真,和原来一样。
wire wt_rd_aligned = (WT_RD_DW == AXI_DW)
                   | ((wt_base_addr[LOG2_WT_RD_DW-3:0] == 0) & (wt_size_in_bits[LOG2_WT_RD_DW-1:0] == 0)
                      & (wt_bits_per_split_comb[LOG2_WT_RD_DW-1:0] == 0));
wire conv_shape_ok = (CHin != 0) & (Hin != 0) & (Win != 0) & (Kx != 0) & (Ky != 0) & (Sx != 0) & (Sy != 0);  // cfg_err[4] 的其余几项
wire conv_start_ok = (CHout != 0) & (Wout != 0) & (Hout != 0) & (effect_pixel != 0)
                   & ((csr_effect_pixel >> (log2_W + log2_H)) == 0)
                   & (chout_groups_w[log2_CH-LOG2_TOUT-1:0] != 0)
                   & wt_rd_aligned
                   & conv_shape_ok;   // 核 / 步长 / CHin / Hin / Win 为 0 也拒(见上)
always @(posedge clk)
begin
`ifdef SPLIT_POW2_SHIFT
    chout_per_split              <= CHout_div_Tout  >> split_shift_comb;
    chout_per_split_2T           <= CHout_div_2Tout >> split_shift_comb;
    chout_max_chan_split         <= (CHout_div_Tout >> split_shift_comb) * TOUT - 1'b1;
`else
    // 整除:用除法(配置低频路径,功能正确优先)。chout_split_minus1==0 时 split_times=1 → 原值。
    chout_per_split              <= CHout_div_Tout  / (CHout_Split_Times_minus1 + 1'b1);
    chout_per_split_2T           <= CHout_div_2Tout / (CHout_Split_Times_minus1 + 1'b1);
    chout_max_chan_split         <= (CHout_div_Tout / (CHout_Split_Times_minus1 + 1'b1)) * TOUT - 1'b1;
`endif
    wt_bytes_per_split           <= wt_bits_per_split_comb >> 3;
    total_transfer_nums_split    <= wt_bits_per_split_comb >> LOG2_WT_RD_DW;
end
// burst 派生量:从已寄存的 total_transfer_nums_split 再算一拍(照原 total_transfer_nums→burst 链)。
always @(posedge clk)
begin
    total_burst_nums_minus1_split <= (total_transfer_nums_split - 1) >> log2_WT_AXI_BURST_LEN;
    last_burst_len_split          <= (total_transfer_nums_split == 0) ? 0 :
                                    total_transfer_nums_split[log2_WT_AXI_BURST_LEN-1:0] - 1;
end

// ---- split_seq_fsm:最外层趟循环。持 split_cnt(0..chout_split_minus1),跨引擎握手 ----
localparam S_IDLE = 3'd0,
           S_WT_DMA = 3'd1,
           S_RUN    = 3'd2,
           S_NEXT   = 3'd3,
           S_DONE   = 3'd4;
reg  [2:0]         split_state;
reg  [log2_CH-1:0] split_cnt;
wire               split_is_last = (split_cnt == CHout_Split_Times_minus1);

// 趟权威完成信号:wdma AXI_done(数据真写回)。规格 §5/§3.3。
// Activation_AXI_wdma_done 前置声明(实例在下方 conv_post_top 产生);dma_wt_done 已在第 1 节(to CSR 那一组)声明。
wire Activation_AXI_wdma_done;

// op_start:复用 CSR 的 wdma start 脉冲(每个 conv op driver 都发,见 CWc(33)=0x11F bit8)。
wire op_start = conv_wdma_start;

// 内部每趟 start 脉冲(只在 split_en 时有效;split_state 转移沿产生 1 拍脉冲)
reg split_dma_WT_start_r;
reg split_fsm_start_r;  // conv_fsm_dat & conv_fsm_wt & wdma 同拍起
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        split_state          <= S_IDLE;
        split_cnt            <= 'd0;
        split_dma_WT_start_r <= 1'b0;
        split_fsm_start_r    <= 1'b0;
    end
    else
    begin
        split_dma_WT_start_r <= 1'b0;  // 默认不发,只在进入 S_WT_DMA 那拍发
        split_fsm_start_r    <= 1'b0;  // 默认不发,只在进入 S_RUN  那拍发
        case (split_state)
            S_IDLE:
                if (op_start & split_en)
                begin
                    split_cnt            <= 'd0;
                    split_dma_WT_start_r <= 1'b1;   // 起第 0 趟权重 DMA
                    split_state          <= S_WT_DMA;
                end
            S_WT_DMA:
                if (dma_wt_done)
                begin
                    split_fsm_start_r <= 1'b1;      // 权重就位 → 起本趟 fsm/wdma
                    split_state       <= S_RUN;
                end
            S_RUN:
                if (Activation_AXI_wdma_done)       // 本趟数据真写回
                    split_state <= S_NEXT;
            S_NEXT:
                if (split_is_last)
                    split_state <= S_DONE;
                else
                begin
                    split_cnt            <= split_cnt + 1'b1;
                    split_dma_WT_start_r <= 1'b1;   // 起下一趟权重 DMA
                    split_state          <= S_WT_DMA;
                end
            S_DONE:
                split_state <= S_IDLE;
            default: split_state <= S_IDLE;
        endcase
    end
// op 整体完成(最后趟 wdma done)。chout_split_minus1==0 时 split_en=0,此信号恒 0,done 走原 wdma_done。
wire split_op_done = (split_state == S_DONE);

// ---- 每趟地址偏移 ----
wire [31:0] wt_base_this_split = wt_base_addr          + split_cnt * wt_bytes_per_split;
// conv_post_pack 直通后输出每槽 1 个通道组(非配对 2 组),每趟输出基址按【全值】chout_per_split 偏移(原 _2T 是配对减半)。
wire [31:0] feature_out_this_split = feature_out_base_addr + split_cnt * chout_per_split * surface_stride_out;

// ============================================================
// start / 旋钮 MUX(规格 §9):
//   split_en==0 → 引擎 start/旋钮 = CSR 信号本身(与不拆分逐 bit 相同)。
//   split_en==1 → 由 split_seq_fsm 驱动本趟子集。
// 注意:dma_DAT_start / buf_init 不参与拆分(激活只搬一次,所有 chout 组复用)→ 直接透传。
// ============================================================
wire eng_dma_WT_start = split_en ? split_dma_WT_start_r : dma_WT_start;
wire eng_fsm_dat_start = split_en ? split_fsm_start_r    : fsm_dat_start;
wire eng_fsm_wt_start = split_en ? split_fsm_start_r    : fsm_wt_start;
wire eng_wdma_start = split_en ? split_fsm_start_r    : conv_wdma_start;

//=== 4. per-channel 参数起始互锁 + 每趟旋钮 mux ============================
// 互锁做的事(只在定义了 I8_PC_PARAM_INTERLOCK 且 pc_mode=1 时起作用):
//   eng_dma_WT_start 那拍起进入「等参数」状态(pc_param_wait_q);等待期间到达的 conv_fsm_dat / conv_fsm_wt / wdma 起始脉冲
//   各记一位(pc_pend_*_q);pc_dma_done 的下一拍 pc_start_release_q 为 1(单拍),就在这一拍把记下的起始
//   一起放出去(eng_*_start_gated)。pc_mode=0 或没定义宏时,三个 *_gated 就是原脉冲。
// ⚠ 使用约束(读代码得出,没有仿真验证):
//   · 起始脉冲只在「正在等,或与 eng_dma_WT_start 同拍」时才会被记下。pc_mode=1 的一次 op 如果不带权重 DMA
//     起始就去起 FSM / wdma,这些起始既不被记下也不被透传 —— 永远不会启动。
//   · 与 chout_split_minus1 拆分(split_en)一起用:每一趟的 eng_dma_WT_start 都会重新进入等待,而参数装载只由 CSR 的
//     dma_WT_start 起一次(见第 9 节),第 2 趟起等不到 pc_dma_done。
// ⚠ 这里用到的 pc_dma_done 声明在第 7 节(先用后声明);Vivado / Verilator 目前都接受,挪动代码时留意。
// ============================================================================
// 「组数>=3 时首条带输出为 X」(MobileNetV2 的 L3 16->96 等层):
//   激活/权重都经 BUF 的握手背压,DMA 没填完读侧自然停;但 per-channel 参数 buffer 是
//   【无握手的分布式 RAM】,没有这条路径。参数 DMA 每组约 1.2us 送一行,而计算约 350ns
//   出一组条带 —— 到第 3 组就被追过,读到未初始化的行 → requant 参数 X → 输出 X。
//   iverilog(CHOUT=96/W=112,不带互锁):组2 首条带写数据 @4875ns 全 X,组2 参数行 @5215ns 才写入。
//   所以 pc_mode 下把 FSM/wdma 的起始脉冲挂到 pc_dma_done 之后再放。
//   ⚠ DMA 自己的起始脉冲(eng_dma_WT_start / dma_DAT_start)必须原样放行 —— 参数 DMA 正是
//     由 dma_WT_start 起的,一并挂起会死锁。
//   pc_mode=0 时本段完全透传(BN 路径逐 bit 不受影响)。
// ============================================================================
`ifdef I8_PC_PARAM_INTERLOCK
reg pc_param_wait_q, pc_start_release_q, pc_pend_fsm_dat_q, pc_pend_fsm_wt_q, pc_pend_wdma_q;
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        pc_param_wait_q <= 1'b0; pc_start_release_q <= 1'b0;
        pc_pend_fsm_dat_q <= 1'b0; pc_pend_fsm_wt_q <= 1'b0; pc_pend_wdma_q <= 1'b0;
    end else begin
        pc_start_release_q <= 1'b0;
        if (pc_mode & eng_dma_WT_start)        pc_param_wait_q <= 1'b1;   // op 起始:开始等参数
        else if (pc_param_wait_q & pc_dma_done) begin pc_param_wait_q <= 1'b0; pc_start_release_q <= 1'b1; end
        // 等待期间把到达的起始请求记下(一次 start 的各启动脉冲同拍出来,但这里不假设同拍)
        if (pc_mode & (pc_param_wait_q | eng_dma_WT_start)) begin
            if (eng_fsm_dat_start) pc_pend_fsm_dat_q  <= 1'b1;
            if (eng_fsm_wt_start ) pc_pend_fsm_wt_q   <= 1'b1;
            if (eng_wdma_start   ) pc_pend_wdma_q <= 1'b1;
        end
        if (pc_start_release_q) begin pc_pend_fsm_dat_q <= 1'b0; pc_pend_fsm_wt_q <= 1'b0; pc_pend_wdma_q <= 1'b0; end
    end
wire eng_fsm_dat_start_gated = pc_mode ? (pc_start_release_q & pc_pend_fsm_dat_q ) : eng_fsm_dat_start;
wire eng_fsm_wt_start_gated = pc_mode ? (pc_start_release_q & pc_pend_fsm_wt_q  ) : eng_fsm_wt_start;
wire eng_wdma_start_gated = pc_mode ? (pc_start_release_q & pc_pend_wdma_q) : eng_wdma_start;
`else
wire eng_fsm_dat_start_gated = eng_fsm_dat_start;
wire eng_fsm_wt_start_gated = eng_fsm_wt_start;
wire eng_wdma_start_gated = eng_wdma_start;
`endif

// 每趟旋钮 mux(属于第 3 节的 chout_split_minus1 拆分:split_en=0 时全部等于原全层量)
wire [31:0]                      eng_wt_base_addr = split_en ? wt_base_this_split         : wt_base_addr;
wire [31:0]                      eng_total_transfer_nums = split_en ? total_transfer_nums_split  : total_transfer_nums;
wire [31:0]                      eng_total_burst_nums_minus1 = split_en ? total_burst_nums_minus1_split : total_burst_nums_minus1;
wire [log2_WT_AXI_BURST_LEN-1:0] eng_last_burst_len = split_en ? last_burst_len_split : last_burst_len;
wire [log2_CH-LOG2_TOUT-1:0]     eng_chout_div_2Tout = split_en ? chout_per_split_2T : CHout_div_2Tout;
wire [31:0]                      eng_feature_out_base_addr = split_en ? feature_out_this_split     : feature_out_base_addr;
// fsm 通道组上限:split_en 时本趟子集组数 / 尾组通道号;否则全层值。
wire [log2_CH-LOG2_TOUT-1:0] eng_chout_per_split = split_en ? chout_per_split    : CHout_div_Tout;
wire [log2_CH-1:0]           eng_chout_max_chan_in = split_en ? chout_max_chan_split : (CHout - 1);

wire [31:0] wdma_dat_out_base_addr = eng_feature_out_base_addr;

//=== 5. 内部连线声明、final_Conv_done_o ====================================
///////////////////////////////////////////////////////////////////////
// row information to BUF
wire               wr_dat_hin_num_updt;
wire [log2_W-1:0]  wr_dat_hin_num;
wire               wr_dat_chin_num_updt;
wire [log2_CH-1:0] wr_dat_chin_num;
// dat to BUF
wire                          dma2buf_DAT_wr_en;
wire [LOG2_DAT_BUF_DEPTH-1:0] dma2buf_DAT_wr_addr;
wire [TIN*DAT_DW*Tb-1:0]      dma2buf_DAT_wr_data;
// wt to BUF
wire                         dma2buf_WT_wr_en;
wire [LOG2_WT_BUF_DEPTH-1:0] dma2buf_WT_wr_addr;

`ifdef MULTI_WT_BUF
wire [WT_BRAM_NUM*TIN*WT_DW-1:0] dma2buf_WT_wr_data;
`else
wire [TIN*WT_DW-1:0]             dma2buf_WT_wr_data;
`endif

// wt information to BUF
wire                         wr_wt_addr_updt;
wire [LOG2_WT_BUF_DEPTH-1:0] wr_wt_addr_dma;
wire                         CHinKyKx_max_now_comb;

// for FSM Backpressure
wire credit_vld;

// Conv feature addr from FSM
wire               rd_feature_data_vld;
wire [log2_H:0]    rd_feature_hin;
wire [log2_W:0]    rd_feature_win;
wire [log2_CH-1:0] rd_feature_chin;
wire               rd_stripe_pix_loop_end_comb;
wire               rd_feature_data_rdy;

// rd_wt_addr from FSM
wire                         rd_wt_addr_vld;
wire                         rd_wt_addr_rdy;
wire                         rd_wt_last_comb;
wire [LOG2_WT_BUF_DEPTH-1:0] rd_wt_addr;
wire                         rd_wt_tout_cnt_first;
// dat to CMAC
wire                     BUF2MAC_dat_vld;
wire [TIN*DAT_DW*Tb-1:0] BUF2MAC_dat;

// wt to CMAC
wire                 BUF2MAC_wt_vld;
wire [TIN*WT_DW-1:0] BUF2MAC_wt;

// data to CMAC
wire CHinKyKx_max_now;
wire stripe_pix_loop_start;
wire stripe_pix_loop_end;
wire CHinKyKx_loop_end;

// wt to CMAC
wire [LOG2_TOUT-1:0]         wt_tout_cnt;
wire                         CACC_dat_out_vld;
wire [MAX_BN_DW*TOUT*Tb-1:0] CACC_dat_out;
// Activation_AXI_wdma_done 已在上方 split_seq_fsm 区前置声明。
// done:chout_split_minus1==0(split_en=0)→ 单趟 wdma done;
//       chout_split_minus1>0(split_en=1)→ split_seq_fsm 的 op_done(=最后趟 wdma done)。规格 §5。
assign final_Conv_done_o = split_en ? split_op_done : Activation_AXI_wdma_done;

// 权重格式只能二选一:INT8 档的 WT_FMT_SET 必须恰好是 INT8 或 INT4(两种都要时没有运行期切换)。不合法就让展开失败。
generate
if (PREC == "INT8" && WT_FMT_SET != 16'h0001 && WT_FMT_SET != 16'h0002) begin : g_bad_wt_fmt_set
    conv_top_invalid_WT_FMT_SET u_error ();   // 故意不存在的模块:构建时报错
end
endgenerate

//=== 6. 寄存器文件(按档)/ common_conv_launch / conv_dma / conv_buf ========
// 配置错误(状态寄存器 cfg_err):这一次启动的配置里,硬件一定处理不了的几种。这里组合出来,
//   common_conv_launch 在 fsm_dat 启动那一拍锁存;不为 0 时置 STATUS.err。
//   [0] 沿用特征图,但激活 SRAM 里没有装过数据 —— 读请求永远不放行,op 不结束(formal:cfAck_reuse_never_loaded)
//   [1] 沿用权重,但权重 SRAM 里没有装过数据   —— 同上
//   [2] 沿用特征图,而 Hin 比已经装载的行数多   —— 第 now+1 行永远不放行(cfAck_reuse_short)
//   [3] 不沿用权重,而权重不足一拍 AXI          —— total_transfer_nums = 0,权重搬运启动后不结束
//   [4] 通道数 / 尺寸 / 卷积核 / 步长里有 0
//   [5] mode.act.pc_mode 选了这颗 bit 没编进来的权重缩放方式(WT_SCALE_SET)
//   只查「一定不对」的;数字合理但不是想要的那个,这里看不出来。
wire              buf_dat_loaded;
wire [log2_W-1:0] buf_dat_rows_now;
wire              buf_wt_loaded;
wire [7:0]        cfg_err;
assign cfg_err[0] = dma_dat_reuse & ~buf_dat_loaded;
assign cfg_err[1] = dma_wt_reuse & ~buf_wt_loaded;
assign cfg_err[2] = dma_dat_reuse & buf_dat_loaded & ({1'b0, Hin} > {1'b0, buf_dat_rows_now} + 1'b1);
assign cfg_err[3] = ~dma_wt_reuse & (total_transfer_nums == 0);
assign cfg_err[4] = (CHin == 0) | (CHout == 0) | (Hin == 0) | (Win == 0) | (Hout == 0) | (Wout == 0)
                  | (Kx == 0) | (Ky == 0) | (Sx == 0) | (Sy == 0);
assign cfg_err[5] = (PREC == "INT8") & (csr_pc_mode ? ~SCALE_CHANNEL : ~SCALE_TENSOR);
assign cfg_err[7:6] = 2'd0;

// 寄存器文件:两档各用自己的规格(scripts/csr/specs/convi8.json / convfp.json),FP 档少了
//   shape.chout_split_minus1、mode.act 的 req_shift / pc_mode、mode.rad 和状态 rad_tmr,这几根线在 FP 档接 0。
generate
if (PREC == "INT8") begin : g_csr_i8
    convi8_csr #(.FMT_SET_WT(WT_FMT_SET)) u_csr (
        .clk                    (clk),
        .rst_n                  (rst_n),
        .S_AXI_AWVALID          (S_AXI_AWVALID),
        .S_AXI_AWREADY          (S_AXI_AWREADY),
        .S_AXI_AWADDR           (S_AXI_AWADDR),
        .S_AXI_WDATA            (S_AXI_WDATA),
        .S_AXI_WVALID           (S_AXI_WVALID),
        .S_AXI_WREADY           (S_AXI_WREADY),
        .S_AXI_WSTRB            (S_AXI_WSTRB),
        .S_AXI_BRESP            (S_AXI_BRESP),
        .S_AXI_BVALID           (S_AXI_BVALID),
        .S_AXI_BREADY           (S_AXI_BREADY),
        .S_AXI_ARVALID          (S_AXI_ARVALID),
        .S_AXI_ARREADY          (S_AXI_ARREADY),
        .S_AXI_ARADDR           (S_AXI_ARADDR),
        .S_AXI_RDATA            (S_AXI_RDATA),
        .S_AXI_RRESP            (S_AXI_RRESP),
        .S_AXI_RVALID           (S_AXI_RVALID),
        .S_AXI_RREADY           (S_AXI_RREADY),
        .start                  (csr_start),
        .start_ok_i             (conv_start_ok),     // 地址循环里没有 0 次的层(见上)
        .subfunc                (),                   // 只有一个子功能;跑哪些部件由 mode.launch 定
        .act_fmt                (),                   // 只支持一种格式
        .wt_fmt                 (),
        .out_fmt                (),
        .done_i                 (final_Conv_done_o),  // 整个 op 写回完成;chout_split_minus1 拆分时 = 最后一趟完成
        .err_i                  (cfg_err_pulse),
        .berr_i                 (bus_err_i),
        .done_o                 (done_o),
        .dma_dat_cycles         (dma_dat_cycles),
        .dma_wt_cycles          (dma_wt_cycles),
        .fsm_dat_cycles         (fsm_dat_cycles),
        .fsm_wt_cycles          (fsm_wt_cycles),
        .cfg_err                (cfg_err_q),
        .rad_mismatch           (wt_rad_on_tmr_mismatch),
        .in_base                (csr_in_base),
        .wt_base                (csr_wt_base),
        .out_base               (csr_out_base),
        .bn_base                (csr_bn_base),
        .resadd_base            (csr_resadd_base),
        .in_surface_stride      (csr_in_surface_stride),
        .in_line_stride         (csr_in_line_stride),
        .out_surface_stride     (csr_out_surface_stride),
        .out_line_stride        (csr_out_line_stride),
        .chin                   (csr_chin),
        .win                    (csr_win),
        .hin                    (csr_hin),
        .wout                   (csr_wout),
        .hout                   (csr_hout),
        .chout                  (csr_chout),
        .effect_pixel           (csr_effect_pixel),
        .wt_size_bits           (csr_wt_size_bits),
        .chout_split_minus1     (csr_chout_split_minus1),
        .kx                     (csr_kx),
        .ky                     (csr_ky),
        .sx                     (csr_sx),
        .sy                     (csr_sy),
        .px                     (csr_px),
        .py                     (csr_py),
        .launch_dma_dat         (csr_launch_dma_dat),
        .launch_dma_wt          (csr_launch_dma_wt),
        .launch_buf_init        (csr_launch_buf_init),
        .launch_fsm_dat         (csr_launch_fsm_dat),
        .launch_fsm_wt          (csr_launch_fsm_wt),
        .launch_wdma            (csr_launch_wdma),
        .launch_bn              (csr_launch_bn),
        .launch_resadd          (csr_launch_resadd),
        .conv_relu              (csr_conv_relu),
        .ew_mode                (csr_ew_mode),
        .req_shift              (csr_req_shift),
        .pc_mode                (csr_pc_mode),
        .dma_wt_reuse           (csr_dma_wt_reuse),
        .dma_dat_reuse          (csr_dma_dat_reuse),
        .resadd_relu            (csr_resadd_relu),
        .bn_relu                (csr_bn_relu),
        .wt_rad_on              (wt_rad_on),
        .wt_rad_on_tmr_mismatch (wt_rad_on_tmr_mismatch)
    );
end else begin : g_csr_fp
    convfp_csr u_csr (
        .clk                (clk),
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
        .start              (csr_start),
        .start_ok_i         (conv_start_ok),
        .subfunc            (),                   // 只有一个子功能;跑哪些部件由 mode.launch 定
        .act_fmt            (),                   // 只支持一种格式
        .wt_fmt             (),
        .out_fmt            (),
        .done_i             (final_Conv_done_o),  // 整个 op 写回完成;chout_split_minus1 拆分时 = 最后一趟完成
        .err_i              (cfg_err_pulse),
        .berr_i             (bus_err_i),
        .done_o             (done_o),
        .dma_dat_cycles     (dma_dat_cycles),
        .dma_wt_cycles      (dma_wt_cycles),
        .fsm_dat_cycles     (fsm_dat_cycles),
        .fsm_wt_cycles      (fsm_wt_cycles),
        .cfg_err            (cfg_err_q),
        .in_base            (csr_in_base),
        .wt_base            (csr_wt_base),
        .out_base           (csr_out_base),
        .bn_base            (csr_bn_base),
        .resadd_base        (csr_resadd_base),
        .in_surface_stride  (csr_in_surface_stride),
        .in_line_stride     (csr_in_line_stride),
        .out_surface_stride (csr_out_surface_stride),
        .out_line_stride    (csr_out_line_stride),
        .chin               (csr_chin),
        .win                (csr_win),
        .hin                (csr_hin),
        .wout               (csr_wout),
        .hout               (csr_hout),
        .chout              (csr_chout),
        .effect_pixel       (csr_effect_pixel),
        .wt_size_bits       (csr_wt_size_bits),
        .kx                 (csr_kx),
        .ky                 (csr_ky),
        .sx                 (csr_sx),
        .sy                 (csr_sy),
        .px                 (csr_px),
        .py                 (csr_py),
        .launch_dma_dat     (csr_launch_dma_dat),
        .launch_dma_wt      (csr_launch_dma_wt),
        .launch_buf_init    (csr_launch_buf_init),
        .launch_fsm_dat     (csr_launch_fsm_dat),
        .launch_fsm_wt      (csr_launch_fsm_wt),
        .launch_wdma        (csr_launch_wdma),
        .launch_bn          (csr_launch_bn),
        .launch_resadd      (csr_launch_resadd),
        .conv_relu          (csr_conv_relu),
        .ew_mode            (csr_ew_mode),
        .dma_wt_reuse       (csr_dma_wt_reuse),
        .dma_dat_reuse      (csr_dma_dat_reuse),
        .resadd_relu        (csr_resadd_relu),
        .bn_relu            (csr_bn_relu)
    );
    assign csr_chout_split_minus1 = 16'd0;
    assign csr_req_shift          = 5'd0;
    assign csr_pc_mode            = 1'b0;
    assign wt_rad_on              = 1'b0;
    assign wt_rad_on_tmr_mismatch = 1'b0;
end
endgenerate

// CSR 的 start → 各部件的启动脉冲 / 模式位 / 性能计数 / 配置错误(见 common_conv_launch.v 文件头)
common_conv_launch u_launch (
    .clk             (clk),
    .rst_n           (rst_n),
    .start           (csr_start),
    .launch_dma_dat  (csr_launch_dma_dat),
    .launch_dma_wt   (csr_launch_dma_wt),
    .launch_buf_init (csr_launch_buf_init),
    .launch_fsm_dat  (csr_launch_fsm_dat),
    .launch_fsm_wt   (csr_launch_fsm_wt),
    .launch_wdma     (csr_launch_wdma),
    .launch_bn       (csr_launch_bn),
    .launch_resadd   (csr_launch_resadd),
    .dma_dat_reuse   (dma_dat_reuse),
    .dma_wt_reuse    (dma_wt_reuse),
    .dma_DAT_start   (dma_DAT_start),
    .dma_WT_start    (dma_WT_start),
    .buf_init        (buf_init),
    .fsm_dat_start   (fsm_dat_start),
    .fsm_wt_start    (fsm_wt_start),
    .wdma_start      (conv_wdma_start),
    .BN_start        (BN_start),
    .ResAdd_start    (ResAdd_start),
    .dma_dat_done    (dma_dat_done),
    .dma_wt_done     (dma_wt_done),
    .fsm_dat_done    (fsm_dat_done),
    .fsm_wt_done     (fsm_wt_done),
    .wdma_done       (Activation_AXI_wdma_done),
    .cfg_err_i       (cfg_err),
    .Conv_mode       (Conv_mode),
    .BN_mode         (BN_mode),
    .ResAdd_mode     (ResAdd_mode),
    .BN_ResAdd_mode  (BN_ResAdd_mode),
    .dma_dat_cycles  (dma_dat_cycles),
    .dma_wt_cycles   (dma_wt_cycles),
    .fsm_dat_cycles  (fsm_dat_cycles),
    .fsm_wt_cycles   (fsm_wt_cycles),
    .cfg_err         (cfg_err_q),
    .err_o           (cfg_err_pulse)
);

conv_dma #
(
    .TOUT                  (TOUT),
    .LOG2_TOUT             (LOG2_TOUT),
    .TIN                   (TIN),
    .LOG2_TIN              (LOG2_TIN),
    .AXI_DW                (AXI_DW),
    .WT_RD_DW              (WT_RD_DW),
    .DAT_BRAM_NUM          (DAT_BRAM_NUM),
    .DAT_BRAM_DEPTH        (DAT_BRAM_DEPTH),
    .LOG2_DAT_BRAM_NUM     (LOG2_DAT_BRAM_NUM),
    .LOG2_DAT_BRAM_DEPTH   (LOG2_DAT_BRAM_DEPTH),
    .LOG2_DAT_BUF_DEPTH    (LOG2_DAT_BUF_DEPTH),
    .WT_BUF_LOG2BITS       (WT_BUF_LOG2BITS),
    .WT_BRAM_NUM           (WT_BRAM_NUM),
    .SINGLE_WT_BRAM_DEPTH  (SINGLE_WT_BRAM_DEPTH),
    .LOG2_WT_BUF_DEPTH     (LOG2_WT_BUF_DEPTH),
    .DAT_DW                (DAT_DW),
    .WT_DW                 (WT_DW),
    .Tb                    (Tb),
    .log2_CH               (log2_CH),
    .log2_H                (log2_H),
    .log2_W                (log2_W),
    .log2_K                (log2_K),
    .log2_AXI_BURST_LEN    (log2_AXI_BURST_LEN),
    .log2_WT_AXI_BURST_LEN (log2_WT_AXI_BURST_LEN)
) u_dma
(
    .clk                          (clk),
    .rst_n                        (rst_n),

    .dma_DAT_start                (dma_DAT_start),
    .dma_WT_start                 (eng_dma_WT_start),         // chout_split_minus1:split FSM 起每趟权重 DMA(chout_split_minus1==0 透传)
    .dma_dat_done                 (dma_dat_done),
    .dma_wt_done                  (dma_wt_done),

    .Kx                           (Kx),
    .Win                          (Win),
    .Hin                          (Hin),
    .Hin_x_Win                    (Hin_x_Win),
    .CHin_res_Tin_div_Tout_minus1 (CHin_res_Tin_div_Tout_minus1),
    .CHin_div_Tin                 (CHin_div_Tin),
    .CHin_div_Tout                (CHin_div_Tout),
    .dat_base_addr                (feature_in_base_addr),
    .surface_stride_in            (surface_stride_in),
    .line_stride_in               (line_stride_in),
    .single_dat_buf_num           (single_dat_buf_num),
    .wt_size_in_bits              (wt_size_in_bits),
    .total_transfer_nums          (eng_total_transfer_nums),  // chout_split_minus1:本趟子集传输笔数(chout_split_minus1==0 透传全层)
    .total_burst_nums_minus1      (eng_total_burst_nums_minus1),
    .last_burst_len               (eng_last_burst_len),

    .wt_base_addr                 (eng_wt_base_addr),         // chout_split_minus1:本趟权重基址 = base+cnt*bytes_per_split
    .dma_dat_reuse                (dma_dat_reuse),
    .dma_wt_reuse                 (dma_wt_reuse),


    // rd CMD to MCIF (dat)
    .dma2mcif_dat_rd_req_vld      (dma2mcif_dat_rd_req_vld),
    .dma2mcif_dat_rd_req_rdy      (dma2mcif_dat_rd_req_rdy),
    .dma2mcif_dat_rd_req_pkt      (dma2mcif_dat_rd_req_pkt),

    // rd response from MCIF (dat)
    .mcif2dma_dat_rd_resp_vld     (mcif2dma_dat_rd_resp_vld),
    .mcif2dma_dat_rd_resp_rdy     (mcif2dma_dat_rd_resp_rdy),
    .mcif2dma_dat_rd_resp_pkt     (mcif2dma_dat_rd_resp_pkt),
    .dma2mcif_dat_rd_fifo_pop     (dma2mcif_dat_rd_fifo_pop),

    // rd CMD to MCIF (wt)
    .dma2mcif_wt_rd_req_vld       (dma2mcif_wt_rd_req_vld),
    .dma2mcif_wt_rd_req_rdy       (dma2mcif_wt_rd_req_rdy),
    .dma2mcif_wt_rd_req_pkt       (dma2mcif_wt_rd_req_pkt),

    // rd response from MCIF (wt)
    .mcif2dma_wt_rd_resp_vld      (mcif2dma_wt_rd_resp_vld),
    .mcif2dma_wt_rd_resp_rdy      (mcif2dma_wt_rd_resp_rdy),
    .mcif2dma_wt_rd_resp_pkt      (mcif2dma_wt_rd_resp_pkt),
    .dma2mcif_wt_rd_fifo_pop      (dma2mcif_wt_rd_fifo_pop),

    // dat to BUF
    .dma2buf_DAT_wr_en            (dma2buf_DAT_wr_en),
    .dma2buf_DAT_wr_addr          (dma2buf_DAT_wr_addr),
    .dma2buf_DAT_wr_data          (dma2buf_DAT_wr_data),
    // row information to BUF
    .wr_dat_hin_num_updt          (wr_dat_hin_num_updt),
    .wr_dat_hin_num               (wr_dat_hin_num),
    .wr_dat_chin_num_updt         (wr_dat_chin_num_updt),
    .wr_dat_chin_num              (wr_dat_chin_num),

    // wt to BUF
    .dma2buf_WT_wr_en             (dma2buf_WT_wr_en),
    .dma2buf_WT_wr_addr           (dma2buf_WT_wr_addr),
    .dma2buf_WT_wr_data           (dma2buf_WT_wr_data),
    // wt information to BUF
    .wr_wt_addr_updt              (wr_wt_addr_updt),
    .wr_wt_addr_dma               (wr_wt_addr_dma)
);

conv_buf #
(
    .TOUT                      (TOUT),
    .TIN                       (TIN),
    .LOG2_TIN                  (LOG2_TIN),
    .AXI_DW                    (AXI_DW),
    .DAT_BRAM_NUM              (DAT_BRAM_NUM),
    .DAT_BRAM_DEPTH            (DAT_BRAM_DEPTH),
    .LOG2_DAT_BRAM_NUM         (LOG2_DAT_BRAM_NUM),
    .LOG2_DAT_BRAM_DEPTH       (LOG2_DAT_BRAM_DEPTH),
    .LOG2_DAT_BUF_DEPTH        (LOG2_DAT_BUF_DEPTH),
    .WT_BUF_LOG2BITS           (WT_BUF_LOG2BITS),
    .WT_BRAM_NUM               (WT_BRAM_NUM),
    .LOG2_WT_BRAM_NUM          (LOG2_WT_BRAM_NUM),
    .SINGLE_WT_BRAM_DEPTH      (SINGLE_WT_BRAM_DEPTH),
    .LOG2_SINGLE_WT_BRAM_DEPTH (LOG2_SINGLE_WT_BRAM_DEPTH),
    .LOG2_WT_BUF_DEPTH         (LOG2_WT_BUF_DEPTH),
    .DAT_DW                    (DAT_DW),
    .WT_DW                     (WT_DW),
    .Tb                        (Tb),
    .log2_CH                   (log2_CH),
    .log2_H                    (log2_H),
    .log2_W                    (log2_W)
) u_buf
(
    .clk                         (clk),
    .rst_n                       (rst_n),
`ifdef WT_ECC
    .wt_rad_on_i                 (wt_rad_on),
`endif

    .dma_dat_reuse               (dma_dat_reuse),
    .dma_wt_reuse                (dma_wt_reuse),
    // for Backpressure
    .CHinKyKx_max_now_comb       (CHinKyKx_max_now_comb),
    .credit_vld                  (credit_vld),

    // from CSR
    .buf_init                    (buf_init),
    .single_dat_buf_num          (single_dat_buf_num),
    .Win                         (Win),
    .Hin                         (Hin),
    .Hin_x_Win                   (Hin_x_Win),
    .CHin_div_Tin                (CHin_div_Tin),

    // dat from DMA
    .dma2buf_DAT_wr_en           (dma2buf_DAT_wr_en),
    .dma2buf_DAT_wr_addr         (dma2buf_DAT_wr_addr),
    .dma2buf_DAT_wr_data         (dma2buf_DAT_wr_data),

    // row information from DMA
    .wr_dat_hin_num_updt         (wr_dat_hin_num_updt),
    .wr_dat_hin_num              (wr_dat_hin_num),
    .wr_dat_chin_num_updt        (wr_dat_chin_num_updt),
    .wr_dat_chin_num             (wr_dat_chin_num),

    // wt from DMA
    .dma2buf_WT_wr_en            (dma2buf_WT_wr_en),
    .dma2buf_WT_wr_addr          (dma2buf_WT_wr_addr),
    .dma2buf_WT_wr_data          (dma2buf_WT_wr_data),

    // wt information from DMA
    .wr_wt_addr_updt             (wr_wt_addr_updt),
    .wr_wt_addr_dma              (wr_wt_addr_dma),

    // Conv feature from FSM
    .rd_feature_data_vld         (rd_feature_data_vld),
    .rd_feature_hin              (rd_feature_hin),
    .rd_feature_win              (rd_feature_win),
    .rd_feature_chin             (rd_feature_chin),
    .rd_stripe_pix_loop_end_comb (rd_stripe_pix_loop_end_comb),
    .rd_feature_data_rdy         (rd_feature_data_rdy),

    // rd_wt_addr from FSM
    .rd_wt_addr_vld              (rd_wt_addr_vld),
    .rd_wt_addr_rdy              (rd_wt_addr_rdy),
    .rd_wt_last_comb             (rd_wt_last_comb),
    .rd_wt_addr                  (rd_wt_addr),
    .wt_tout_cnt_first           (rd_wt_tout_cnt_first),

    // dat / wt to MAC
    .BUF2MAC_dat_vld             (BUF2MAC_dat_vld),
    .BUF2MAC_dat                 (BUF2MAC_dat),
    .BUF2MAC_wt_vld              (BUF2MAC_wt_vld),
    .BUF2MAC_wt                  (BUF2MAC_wt),

    // revised by chengquan
    .model_sw                    (model_sw),

    // ============================================================
    // MEM0:激活缓存私有 SRAM 口(直通本模块的同名端口)
    // ============================================================
    .mem0_wen                    (mem0_wen),
    .mem0_waddr                  (mem0_waddr),
    .mem0_wdata                  (mem0_wdata),
    .mem0_ren                    (mem0_ren),
    .mem0_raddr                  (mem0_raddr),
    .mem0_rdata                  (mem0_rdata),

    // ============================================================
    // MEM1:权重缓存私有 SRAM 口(直通本模块的同名端口)
    // ============================================================
    .mem1_wen                    (mem1_wen),
    .mem1_waddr                  (mem1_waddr),
    .mem1_wdata                  (mem1_wdata),
    .mem1_ren                    (mem1_ren),
    .mem1_raddr                  (mem1_raddr),
    .mem1_rdata                  (mem1_rdata),
    .buf_dat_loaded              (buf_dat_loaded),
    .buf_dat_rows_now            (buf_dat_rows_now),
    .buf_wt_loaded               (buf_wt_loaded)
);

//=== 7. per-channel 参数通路的连线与探针(pc_mode)=========================
// 参数位宽和一行的布局(行 = {mult, bias, shift},见 conv_buf_param.v 文件头)。
// ⚠ 这组常数在别处各有一份,必须恰好相等:
//   · PC_AXI_DW / PC_BEATS / PC_ROW_PAD 只用来定 pc_wr_row 的线宽;conv_dma_param 里按自己的参数默认值另算了一遍
//     (本文件没有把这三个数传给它);
//   · PC_MULT_DW / PC_BIAS_DW / PC_SHFT_DW 传给了 parambuf 和 paramdma,但【没有】传给 conv_core_top
//     (那边 MULT_DW / BIAS_DW 用默认值,shift 的 5 是字面量)。
localparam PC_MULT_DW = 18, PC_BIAS_DW = 16, PC_SHFT_DW = 5;
localparam PC_ROW_DW  = TOUT * (PC_MULT_DW + PC_BIAS_DW + PC_SHFT_DW);  // 39*TOUT(TOUT=8 → 312,32 → 1248)
localparam PC_AXI_DW  = DAT_DW * TOUT * Tb;                             // 8*TOUT(TOUT=8 → 64)
localparam PC_BEATS   = (PC_ROW_DW + PC_AXI_DW - 1) / PC_AXI_DW;        // 一行几拍:5
localparam PC_ROW_PAD = PC_BEATS * PC_AXI_DW;                           // 40*TOUT(TOUT=8 → 320)
localparam PC_GRP_AW  = log2_CH - LOG2_TOUT;

wire [log2_CH-1:0]         pc_wt_chout_base;  // 权重侧(conv_fsm_wt)当前输出通道组的首通道号
`ifdef I8_PC_GRP_FROM_DAT
wire [log2_CH-1:0]         pc_chout_grp_dat;  // 数据侧(conv_fsm_dat)的输出通道组【组号】,见第 9 节的 pc_rd_chout_base
`endif
wire [TOUT*PC_MULT_DW-1:0] pc_mult_g;
wire [TOUT*PC_BIAS_DW-1:0] pc_bias_g;
wire [TOUT*PC_SHFT_DW-1:0] pc_shift_g;
wire                       pc_wr_vld;
wire [PC_GRP_AW-1:0]       pc_wr_group;
wire [PC_ROW_PAD-1:0]      pc_wr_row;
wire                       pc_dma_done;
// ILA dbg6:定位 param 损坏在 DMA 侧还是 buffer 侧。dbg6_dma_* = DMA 送进 buffer 的行(lane0 字段,
//   触发 dbg6_wr_vld 抓写入拍);dbg6_buf_* = buffer 输出(lane0)。若 dma 对而 buf 坏 → 分布式RAM;dma 已坏 → DMA/fabric。
`ACC_DBG_PROBE wire [PC_MULT_DW-1:0] dbg6_dma_mult0  = pc_wr_row[TOUT*(PC_SHFT_DW+PC_BIAS_DW) +: PC_MULT_DW];
`ACC_DBG_PROBE wire [PC_BIAS_DW-1:0] dbg6_dma_bias0  = pc_wr_row[TOUT*PC_SHFT_DW +: PC_BIAS_DW];
`ACC_DBG_PROBE wire [PC_SHFT_DW-1:0] dbg6_dma_shift0 = pc_wr_row[0 +: PC_SHFT_DW];
`ACC_DBG_PROBE wire                  dbg6_wr_vld     = pc_wr_vld;
`ACC_DBG_PROBE wire [PC_GRP_AW-1:0]  dbg6_wr_group   = pc_wr_group;
`ACC_DBG_PROBE wire [PC_MULT_DW-1:0] dbg6_buf_mult0  = pc_mult_g[0 +: PC_MULT_DW];
`ACC_DBG_PROBE wire [PC_SHFT_DW-1:0] dbg6_buf_shift0 = pc_shift_g[0 +: PC_SHFT_DW];
wire                                pc_dma_rd_req_vld;  // 参数装载 DMA 发给 MCIF 的读命令
wire [log2_AXI_BURST_LEN+32+32-1:0] pc_dma_rd_req_pkt;
// conv_post_top 的 BN 读通道先接到这四根线上,再在第 9 节与参数装载 DMA 按 pc_mode 二选一后接到模块端口
wire                                act_bn_rd_req_vld;
wire [log2_AXI_BURST_LEN+32+32-1:0] act_bn_rd_req_pkt;
wire                                act_bn_rd_resp_rdy;
wire                                act_bn_rd_fifo_pop;

//=== 8. conv_fsm ====================================================
conv_fsm #(.TOUT(TOUT),
              .LOG2_TOUT         (LOG2_TOUT),
              .TIN               (TIN),
              .LOG2_TIN          (LOG2_TIN),
              .LOG2_WT_BUF_DEPTH (LOG2_WT_BUF_DEPTH),
              .log2_P            (log2_P),
              .log2_S            (log2_S),
              .log2_K            (log2_K),
              .log2_CH           (log2_CH),
              .log2_W            (log2_W),
              .log2_H(log2_H)) u_fsm
(
    .clk                         (clk),
    .rst_n                       (rst_n),

    // from CSR
    .fsm_dat_start               (eng_fsm_dat_start_gated),  // chout_split_minus1:split FSM 起每趟 fsm(chout_split_minus1==0 透传);再过第 4 节的 pc 互锁
    .fsm_wt_start                (eng_fsm_wt_start_gated),
    .Conv_mode                   (Conv_mode),                // conv_fsm 里没有读者
    // to CSR
    .fsm_dat_done                (fsm_dat_done),
    .fsm_wt_done                 (fsm_wt_done),

    .Py                          (Py),
    .Px                          (Px),
    .Sx                          (Sx),
    .Sy                          (Sy),
    .Kx                          (Kx),
    .Ky                          (Ky),
    .CHin_div_Tin                (CHin_div_Tin),
    .CHout_div_Tout              (CHout_div_Tout),
    // chout_split_minus1:本趟通道组数 + 尾组最大通道号(chout_split_minus1==0 时 == 全层 CHout_div_Tout / CHout-1)
    .chout_per_split             (eng_chout_per_split),
    .chout_max_chan_in           (eng_chout_max_chan_in),

    .Wout                        (Wout),
    .Hout_x_Wout                 (Hout_x_Wout),
    .Hout                        (Hout),
    .Hout_x_Wout_div_Tout        (Hout_x_Wout_div_Tout),


    // to BUF for Backpressure
    .CHinKyKx_max_now_comb       (CHinKyKx_max_now_comb),

    // Conv feature addr to BUF
    .rd_feature_data_vld         (rd_feature_data_vld),
    .rd_feature_hin              (rd_feature_hin),
    .rd_feature_win              (rd_feature_win),
    .rd_feature_chin             (rd_feature_chin),
    .rd_stripe_pix_loop_end_comb (rd_stripe_pix_loop_end_comb),
    .rd_feature_data_rdy         (rd_feature_data_rdy),

    // rd_wt_addr to BUF
    .rd_wt_addr_vld              (rd_wt_addr_vld),
    .rd_wt_addr                  (rd_wt_addr),
    .rd_wt_last_comb             (rd_wt_last_comb),
    .rd_wt_addr_rdy              (rd_wt_addr_rdy),
    .wt_tout_cnt_first           (rd_wt_tout_cnt_first),

    // data to CMAC
    .CHinKyKx_max_now            (CHinKyKx_max_now),
    .stripe_pix_loop_start       (stripe_pix_loop_start),
    .stripe_pix_loop_end         (stripe_pix_loop_end),
    .CHinKyKx_loop_end           (CHinKyKx_loop_end),
    .wt_cnt                      (wt_tout_cnt),
    .chout_grp_base_o            (pc_wt_chout_base)          // 权重侧当前输出通道组的首通道号
`ifdef I8_PC_GRP_FROM_DAT
    ,.chout_grp_dat       (pc_chout_grp_dat     )
`endif
);

//=== 9. 参数读组号选择、conv_buf_param、conv_dma_param、BN 读槽 mux ====
// 送给 parambuf 的读索引 pc_rd_chout_base(组首通道号)有两个来源,由宏 I8_PC_GRP_FROM_DAT 选:
//   定义了  :pc_chout_grp_dat << LOG2_TOUT —— 数据侧的组号;
//   没定义  :pc_chb_prev —— 权重侧首通道号的「上一个不同值」(下面的追踪器)。
// 追踪器 pc_chb_cur / pc_chb_prev 写在条件编译【外面】:定义了宏时它照样存在,只是没有读者。
// ⚠ 两种来源给的都是【本趟内】的相对组号(fsm 的 chout 每趟从 0 数起),没有加上 chout_split_minus1 拆分的趟偏移;
//   参数表是按整层的组排的。pc_mode=1 与 split_en 同时用时第 2 趟起会读到第 0 组起的参数 —— 读代码得出,没有验证。
// (下面这段英文说明「没定义宏」那条支路为什么用 pc_chb_prev。)
// align param group-index to the OUTPUT group. conv_fsm_wt's chout_bias tracks the FED group; a group's
//   OUTPUT emerges only after its full reduction is fed, by which time chout_bias has advanced to the
//   NEXT group. So output group g coincides with live chout_bias==g+1 (offset = one full reduction,
//   which is data-dependent — a fixed cycle delay can't track it). Hence use the PREVIOUS
//   distinct chout_bias value (latched on each group change): it lags by exactly one group and is
//   CONSTANT across the whole next group's feed, so the small MAC_LATENCY/buffer delays are harmless.
reg [log2_CH-1:0] pc_chb_cur, pc_chb_prev;
// 每个 op 起始(dma_WT_start,权重 DMA 启动 = 最早的 op-start 脉冲)把 pc_chb 清 0,不能只靠 rst_n:
//   一个 conv op 只含【单个】输出组时(batch==TOUT,Tout16 深层 CHIN=512 时权重 BRAM 只装得下 1 组),op 内
//   chout_bias 恒为 0(相对)、从不变化,pc_chb_prev 若不清就停留在【上一个多组 op】的 stale 值 →
//   parambuf 读错组(rd_group=stale/TOUT)→ param 全错(MobileNetV2 L8 是第一个这样的层)。
//   chout_bias 每 op 从 0 起,故清到 0 与首组一致、不产生多余更新:单组 op 读相对组 0,多组 op 首组也从 0 起追踪。
//   iverilog:2 组 warmup + 单组 op,输出 bit-exact。
always @(posedge clk or negedge rst_n)
    if (~rst_n)             begin pc_chb_cur <= 0; pc_chb_prev <= 0; end
    else if (dma_WT_start)  begin pc_chb_cur <= 0; pc_chb_prev <= 0; end  // op 起始清 stale
    else if (pc_wt_chout_base != pc_chb_cur) begin pc_chb_prev <= pc_chb_cur; pc_chb_cur <= pc_wt_chout_base; end
`ifdef I8_PC_GRP_FROM_DAT
// 「单归约步 + 多输出组」param 错组(MobileNetV2 的 1x1 pointwise 全中):
//   pc_chb_prev 的前提是「权重 FSM 恰好领先输出一个组」。权重取自 BRAM、不被数据侧背压节流,
//   当每个输出组只有 1 个归约步(Kx*Ky*CHin_div_Tin==1)时它会一路跑完【全部】组,于是 pc_chb_prev
//   冻结在倒数第二个值上 —— 整个 op 的每个输出(含第 0 组)都用了最后一组的 param。
//   iverilog 复现:CHIN<=32 & 1x1 & CHOUT=64 -> 组0 全错、组1 基本对;CHOUT=32 或 K=2 或 CHIN=64 则不复现。
//   正解是把组号锚在【数据】侧:conv_fsm_dat 的 chout 就是正在喂进 MAC 的那一组,且已随同一条
//   TOTAL_BUF_RD_LATENCY 延迟线与 dat_vld 对齐;parambuf 的 +1 拍与 Systolic_TOP_pc 的
//   param_delay(MAC_LATENCY-1)不变,净延迟仍是 MAC_LATENCY,对齐关系与 pc_chb_prev 那条支路相同。
wire [log2_CH-1:0] pc_rd_chout_base = pc_chout_grp_dat << LOG2_TOUT;
`else
wire [log2_CH-1:0] pc_rd_chout_base = pc_chb_prev;
`endif

// 参数表缓冲和装载 DMA 只有编进了 CHANNEL 的 INT8 档有;否则 pc_mode 恒 0,BN 读槽恒归 conv_post_top。
generate
if (SCALE_CHANNEL) begin : g_pc
    conv_buf_param #(.TOUT(TOUT), .LOG2_TOUT(LOG2_TOUT), .log2_CH(log2_CH),
                       .MULT_DW(PC_MULT_DW), .BIAS_DW(PC_BIAS_DW), .SHFT_DW(PC_SHFT_DW)) u_pc_parambuf
    (
        .clk           (clk),
        .wr_vld        (pc_wr_vld),
        .wr_group      (pc_wr_group),
        .wr_row        (pc_wr_row[PC_ROW_DW-1:0]),
        .rd_chout_base (pc_rd_chout_base),
        .mult_g        (pc_mult_g),
        .bias_g        (pc_bias_g),
        .shift_g       (pc_shift_g)
    );

    conv_dma_param #(.TOUT(TOUT), .LOG2_TOUT(LOG2_TOUT), .log2_CH(log2_CH), .AXI_DW(PC_AXI_DW),
                       .MULT_DW (PC_MULT_DW),
                       .BIAS_DW (PC_BIAS_DW),
                       .SHFT_DW (PC_SHFT_DW),
                       .log2_AXI_BURST_LEN(log2_AXI_BURST_LEN)) u_pc_paramdma
    (
        .clk         (clk),
        .rst_n       (rst_n),
        // 装载在权重 DMA 起始那拍开始(一层里最早的起始脉冲)。不用 BN_start 的理由,原注释记的是:
        // 那会把 BN 数据通路也打开、破坏输出。
        // 装载并不保证赶在计算前面完成 —— parambuf 没有握手,组数多时计算会追上装载(见第 4 节「参数起始互锁」),
        // 定义了 I8_PC_PARAM_INTERLOCK 时由互锁把 FSM / wdma 的起始压到 pc_dma_done 之后。
        // ⚠ start 用的是 CSR 的原始脉冲 dma_WT_start,不是经过 chout_split_minus1 拆分 mux 的 eng_dma_WT_start;
        //   n_groups 用的是整层的 CHout_div_Tout。也就是每次 op 只装一次、装整层(与第 4 节的 ⚠ 是同一件事)。
        .start       (pc_mode & dma_WT_start),
        .n_groups    (CHout_div_Tout),
        .param_base  (pc_param_base),
        // 占用 BN 那一路 MCIF 读槽(在下面的模块端口处二选一);本模块的 rd_resp_rdy 恒 1,所以这里不接,
        // 端口上的 rdy / fifo_pop 直接由下面的 assign 给。
        .rd_req_vld  (pc_dma_rd_req_vld),
        .rd_req_rdy  (Activation_BN2mcif_rd_req_rdy),
        .rd_req_pkt  (pc_dma_rd_req_pkt),
        .rd_resp_vld (pc_mode & mcif2Activation_BN_rd_resp_vld),
        .rd_resp_rdy (),
        .rd_resp_pkt (mcif2Activation_BN_rd_resp_pkt),
        .wr_vld      (pc_wr_vld),
        .wr_group    (pc_wr_group),
        .wr_row      (pc_wr_row),
        .done        (pc_dma_done)
    );
end else begin : g_no_pc
    assign pc_mult_g         = {(TOUT*PC_MULT_DW){1'b0}};
    assign pc_bias_g         = {(TOUT*PC_BIAS_DW){1'b0}};
    assign pc_shift_g        = {(TOUT*PC_SHFT_DW){1'b0}};
    assign pc_wr_vld         = 1'b0;
    assign pc_wr_group       = {PC_GRP_AW{1'b0}};
    assign pc_wr_row         = {PC_ROW_PAD{1'b0}};
    assign pc_dma_done       = 1'b0;
    assign pc_dma_rd_req_vld = 1'b0;
    assign pc_dma_rd_req_pkt = {(log2_AXI_BURST_LEN+32+32){1'b0}};
end
endgenerate

// BN 那一路 MCIF 读槽:pc_mode=1 归参数装载 DMA,pc_mode=0 归 conv_post_top 的 BN(act_bn_*)。
//   四根线一起切:req_vld / req_pkt / resp_rdy / fifo_pop;req_rdy 和 resp_vld / resp_pkt 两边都看得到
//   (参数 DMA 那边的 resp_vld 已用 pc_mode 门过)。pc_mode 在一次 op 中途不能变。
assign Activation_BN2mcif_rd_req_vld = pc_mode ? pc_dma_rd_req_vld : act_bn_rd_req_vld;
assign Activation_BN2mcif_rd_req_pkt = pc_mode ? pc_dma_rd_req_pkt : act_bn_rd_req_pkt;
assign mcif2Activation_BN_rd_resp_rdy = pc_mode ? 1'b1       : act_bn_rd_resp_rdy;
// fifo_pop = the outstanding-read credit the MCIF (rd_fifo_pop3) uses. In pc_mode the param DMA
//   consumes each response (resp_rdy=1), so pop = resp_vld. WITHOUT this the credit drifts over
//   successive convs (conv_post_bn_buf drove a stale pop) -> tiled/multi-conv nets corrupt after ~2-3 convs.
assign Activation2mcif_BN_rd_fifo_pop = pc_mode ? mcif2Activation_BN_rd_resp_vld : act_bn_rd_fifo_pop;

//=== 10. conv_core_top + u_hs_fifo_cacc_out ============================
// ⚠ 这里没有传 MULT_DW / BIAS_DW(见第 7 节的 ⚠)。
conv_core_top #(.PREC(PREC), .TOUT(TOUT),
                  .LOG2_TOUT      (LOG2_TOUT),
                  .PSUM_DW        (PSUM_DW),
                  .TIN            (TIN),
                  .LOG2_TIN       (LOG2_TIN),
                  .DAT_DW         (DAT_DW),
                  .WT_DW          (WT_DW),
                  .MAX_BN_DW      (MAX_BN_DW),
                  .Tb             (Tb),
                  .Add_Tree_Delay (Add_Tree_Delay),
                  .DSP_Delay(DSP_Delay),
                  .PC_EN          (SCALE_CHANNEL)) u_systolic_top
(
    .clk                   (clk),
    .rst_n                 (rst_n),

    .relu                  (Conv_relu),
    .req_shift             (conv_req_shift),
    // per-channel requant 参数(pc_mode=0 时不被选用,走整层 req_shift)
    .pc_mode               (pc_mode),
    .mult_g                (pc_mult_g),
    .bias_g                (pc_bias_g),
    .shift_g               (pc_shift_g),
    // data from BUF(下面四个控制位来自 FSM,已经延迟到与 BUF2MAC_dat 对齐)
    .dat_vld               (BUF2MAC_dat_vld),
    .dat                   (BUF2MAC_dat),
    .CHinKyKx_max_now      (CHinKyKx_max_now),
    .stripe_pix_loop_start (stripe_pix_loop_start),
    .stripe_pix_loop_end   (stripe_pix_loop_end),
    .CHinKyKx_loop_end     (CHinKyKx_loop_end),

    // wt from BUF(wt_cnt 来自 FSM,同样已对齐)
    .wt_vld                (BUF2MAC_wt_vld),
    .wt                    (BUF2MAC_wt),
    .wt_cnt                (wt_tout_cnt),

    // dat to ACT
    .Conv_out_dat_vld      (CACC_dat_out_vld),
    .Conv_out_dat          (CACC_dat_out)
);

// MAC 输出 → FIFO → ACTIVATION。FIFO 入口的 data_in_rdy 没接:Systolic 这一段不能被反压。
// FIFO 出口每握手一次给 conv_buf 一个 credit_vld(BUF 里怎么用它限流不在本文件);FIFO 深度 CACC_OUT_DEP 见参数表。
wire                         hs_fifo_cacc_out_data_out_vld;
wire [MAX_BN_DW*TOUT*Tb-1:0] hs_fifo_cacc_out_data_out_dat;
wire                         hs_fifo_cacc_out_data_out_rdy;
assign credit_vld = hs_fifo_cacc_out_data_out_vld & hs_fifo_cacc_out_data_out_rdy;

common_misc_hs_fifo #
(
    .DATA_WIDTH      (MAX_BN_DW * TOUT * Tb),
    .FIFO_DEPTH      (CACC_OUT_DEP),
    .log2_FIFO_DEPTH (LOG2_CACC_OUT_DEP)
)u_hs_fifo_cacc_out
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (CACC_dat_out_vld),
    .data_in      (CACC_dat_out),
    .data_in_rdy  (),

    .data_out_vld (hs_fifo_cacc_out_data_out_vld),
    .data_out     (hs_fifo_cacc_out_data_out_dat),
    .data_out_rdy (hs_fifo_cacc_out_data_out_rdy)
);

//=== 11. conv_post_top ================================================
// ⚠ conv_post_top 的 8 个 Argmax* 端口在这里没有连(lint PINMISSING),其中有输入。
//   它们在 conv_post_top 里怎么用没有核对。
//////////////////////////////////////////////////
conv_post_top #(.PREC(PREC), .TOUT(TOUT),
                    .LOG2_TOUT          (LOG2_TOUT),
                    .AXI_DW             (AXI_DW),
                    .DAT_DW             (DAT_DW),
                    .MAX_BN_DW          (MAX_BN_DW),
                    .Tb                 (Tb),
                    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
                    .log2_CH            (log2_CH),
                    .log2_H             (log2_H),
                    .log2_W(log2_W)) u_activation_top
(
    .clk                             (clk),
    .rst_n                           (rst_n),

    // from Conv Path (CACC)
    .Conv2Activation_dat_vld         (hs_fifo_cacc_out_data_out_vld),
    .Conv2Activation_dat             (hs_fifo_cacc_out_data_out_dat),
    .Conv2Activation_dat_rdy         (hs_fifo_cacc_out_data_out_rdy),

    // rd CMD to MCIF (Activation_BN) -- muxed with param-DMA at the top-level ports (pc_mode)
    .Activation_BN2mcif_rd_req_vld   (act_bn_rd_req_vld),
    .Activation_BN2mcif_rd_req_rdy   (Activation_BN2mcif_rd_req_rdy),
    .Activation_BN2mcif_rd_req_pkt   (act_bn_rd_req_pkt),

    // rd response from MCIF (Activation_BN)
    .mcif2Activation_BN_rd_resp_vld  (mcif2Activation_BN_rd_resp_vld),
    .mcif2Activation_BN_rd_resp_rdy  (act_bn_rd_resp_rdy),
    .mcif2Activation_BN_rd_resp_pkt  (mcif2Activation_BN_rd_resp_pkt),
    .Activation2mcif_BN_rd_fifo_pop  (act_bn_rd_fifo_pop),

    // rd CMD to MCIF (Activation_ResAdd)
    .Activation_ResAdd2mcif_rd_req_vld (Activation_ResAdd2mcif_rd_req_vld),
    .Activation_ResAdd2mcif_rd_req_rdy (Activation_ResAdd2mcif_rd_req_rdy),
    .Activation_ResAdd2mcif_rd_req_pkt (Activation_ResAdd2mcif_rd_req_pkt),

    // rd response from MCIF (Activation_ResAdd)
    .mcif2Activation_ResAdd_rd_resp_vld (mcif2Activation_ResAdd_rd_resp_vld),
    .mcif2Activation_ResAdd_rd_resp_rdy (mcif2Activation_ResAdd_rd_resp_rdy),
    .mcif2Activation_ResAdd_rd_resp_pkt (mcif2Activation_ResAdd_rd_resp_pkt),
    .Activation2mcif_ResAdd_rd_fifo_pop (Activation2mcif_ResAdd_rd_fifo_pop),

    // write path to MCIF
    .Activation2mcif_wr_req_vld      (Activation2mcif_wr_req_vld),
    .Activation2mcif_wr_req_rdy      (Activation2mcif_wr_req_rdy),
    .Activation2mcif_wr_req_pkt      (Activation2mcif_wr_req_pkt),
    .Activation2mcif_wr_rsp_complete (Activation2mcif_wr_rsp_complete),
    .Activation_wdma_done            (Activation_AXI_wdma_done),
    // 融合分叉口:直通本模块的 fuse_en / fo_* 端口。独立算子壳 conv_shell 在例化本模块时把它们接死
    //   (fuse_en=0,输出恒走 DRAM);融合壳 convdw_shell 把 fo_* 接到它内部的 depthwise 一侧。fuse_en=0 时分叉完全不参与,与历史逐位一致。
    //   ⚠ 加了端口就必须【每个例化点都显式连】——悬空在仿真里是 z,会静默改变行为(总账 §9.7)。
    .fuse_en                         (fuse_en),
    .fo_vld                          (fo_vld),
    .fo_dat                          (fo_dat),
    .fo_rdy                          (fo_rdy),

    .ew_mode                         (ew_mode),
    .conv_wdma_start                 (eng_wdma_start_gated),  // chout_split_minus1:split FSM 起每趟 wdma(chout_split_minus1==0 透传 conv_wdma_start)
    .conv_Wout                       (Wout),
    .conv_Hout                       (Hout),
    .conv_effect_pixel               (effect_pixel),
    .conv_CHout_div_Tout             (eng_chout_div_2Tout),   // chout_split_minus1:本趟减半组数(给 wdma + conv_post_pack pair_per_stripe;chout_split_minus1==0=CHout_div_2Tout)
    .conv_CHout_div_Tout_full        (CHout_div_Tout),        // 全值(给 ResAdd 残差读:每通道组一笔,不减半)
    .conv_wdma_dat_out_base_addr     (wdma_dat_out_base_addr),
    .conv_wdma_surface_stride_out    (wdma_surface_stride_out),
    .conv_wdma_line_stride_out       (wdma_line_stride_out),

    .BN_in_base_addr                 (BN_in_base_addr),
    .ResAdd_in_base_addr             (ResAdd_in_base_addr),
    .BN_relu                         (BN_relu),
    .ResAdd_relu                     (ResAdd_relu),
    .ResAdd_in_surface_stride        (ResAdd_in_surface_stride),
    .ResAdd_in_line_stride           (ResAdd_in_line_stride),
    .BN_start                        (BN_start),
    .ResAdd_start                    (ResAdd_start),
    .BN_mode                         (BN_mode),
    .ResAdd_mode                     (ResAdd_mode),
    .BN_ResAdd_mode                  (BN_ResAdd_mode)
);

endmodule
