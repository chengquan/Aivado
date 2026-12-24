`include "CONV_defines.vh"
//=================================================================
// conv_post_top —— 卷积的后处理链:(BN)→(残差)→(INT8 档:取低 8 位)→ 写回 DRAM,外加融合分叉。
//   被 conv_top 例化(实例 u_activation_top),两档共用;PREC 选残差的算法和要不要打包。
//
//   例化(实例名 : 模块):
//     u_activation_bn_top     : conv_post_bn      BN_mode=0 时直通
//     u_activation_resadd_top : conv_post_res  ResAdd_mode=0 时直通
//     g_pack.u_i8_out_pack    : conv_post_pack          INT8 档:每通道 16 位槽取低 8 位(组合直通);FP 档直连
//     u_activation_wdma       : common_dma_wr           写回 DRAM
//
//   数据格式:Conv2Activation_dat 到 Activation_ResAdd_out_dat,每通道一个 MAX_BN_DW(16)位的槽,
//     INT8 档符号扩展放在低 8 位、FP 档就是一个 FP16;pack2wdma_dat 起是紧密的 AXI_DW = DAT_DW*Tout 位,
//     一拍 = 一个像素的 Tout 个通道。写回和残差读都要求 DRAM 里没有行 padding(两档相同)。
//   数据顺序(上游 FSM 决定,残差读和写回都照它数):像素条(≤Tout 个连续像素)在外,
//     输出通道组在中,条内像素在内。
//   握手:全程 vld/rdy,没有固定延迟。两个模式位都为 0 时从输入到 wdma 是纯组合。
//
//   融合分叉(fuse_en / fo_vld / fo_dat / fo_rdy):把要写进 DRAM 的同一批字节同时送给下游算子。
//     fuse_en=1:pack 级要等 fo_rdy 和 wdma 都 ready 才推进;wdma 照旧收每一拍、照旧出 done。
//     fuse_en=0:fo_vld 恒 0,其余与没有分叉时相同。
//   Activation_wdma_done:写回侧最后一个 burst(nonposted)的最后一拍 W 握手(MCIF 给的 wr_rsp_complete)。
//     上层用它置 CSR done、清模式位。
//
//   ⚠ 端口里的遗留物:
//     · conv_CHout_div_Tout(「减半值」)没有人读;三个子模块用的都是 conv_CHout_div_Tout_full。
//     · Argmax_* 八个口:五个输入没有人读,三个输出没有驱动。
//     · BN_ResAdd_mode 没有人读。
//
//   目录:
//     1. 端口
//     2. 配置别名线
//     3. BN、残差加
//     4. 写回侧的配置线、融合分叉
//     5. conv_post_pack、写回(common_dma_wr)
//=================================================================

//=== 1. 端口 ======================================================
module conv_post_top #
(
    parameter PREC               = "INT8",                   // 档:INT8 档有输出打包、残差是饱和整数运算;FP 档残差是 FP16 运算
    parameter TOUT               = 8,                    // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT          = $clog2(TOUT),         // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter DAT_DW             = 8,                    // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb                 = 1,                    // 并行份数,恒 1
    parameter AXI_DW             = DAT_DW * TOUT * Tb,   // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
    parameter MAX_BN_DW          = `MAX_BN_DW,           // 输出每通道一个槽的位宽(16),INT8 档 INT8 符号扩展在低 8 位、FP 档一个 FP16
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,  // 读写命令长度字段的位宽(128 拍 → 7)
    parameter log2_CH            = `log2_CH,             // 通道数 / 通道号的位宽
    parameter log2_H             = `log2_H,              // 高度 / 行号的位宽
    parameter log2_W             = `log2_W               // 宽度 / 列号的位宽
)
(
    input                                       clk,                                 // 时钟
    input                                       rst_n,                               // 复位,低有效

    // from Conv Path
    input                                       Conv2Activation_dat_vld,
    input  [(MAX_BN_DW*TOUT)*Tb-1:0]            Conv2Activation_dat,                 // TOUT 个 MAX_BN_DW 位的槽,通道 0 在低位,INT8 符号扩展
    output                                      Conv2Activation_dat_rdy,             // 就绪:本级能收 Conv2Activation_dat(与 _vld 同拍为 1 才算收下)

    // rd CMD to MCIF (Activation_BN)
    output                                      Activation_BN2mcif_rd_req_vld,       // MCIF 读请求:有效
    input                                       Activation_BN2mcif_rd_req_rdy,       // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0]       Activation_BN2mcif_rd_req_pkt,       // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}

    // rd response from MCIF (Activation_BN)
    input                                       mcif2Activation_BN_rd_resp_vld,      // MCIF 读响应(数据):有效
    output                                      mcif2Activation_BN_rd_resp_rdy,      // MCIF 读响应(数据):就绪
    input  [AXI_DW-1:0]                         mcif2Activation_BN_rd_resp_pkt,      // 读回的一拍 BN 参数,AXI_DW 位
    output                                      Activation2mcif_BN_rd_fifo_pop,      // 每收下一拍给一拍,还 MCIF 一个信用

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
    output                                      Activation_wdma_done,                // = wr_rsp_complete:本次写回完成,一拍脉冲

    // ---- 算子融合:输出流分叉到下游算子,不落 DRAM ----
    //   分叉点 = pack2wdma_*:已过完 requant/ReLU/残差加、【已打包成 AXI_DW 的 INT8】,
    //   正是要写进 DRAM 的同一批字节,所以下游看到的和它从 DRAM 读回来的逐位相同。
    //   fuse_en=0 时 fo_* 不动、wdma 照旧收 pack2wdma,与不带融合的 conv 逐位相同。
    //   ⚠ rdy 必须跟着切:融合时背压来自下游算子而不是 wdma,两个消费者不能同时"收"
    //     —— 否则同一拍两边都以为拿到了 → 静默丢拍(总账 §9.8 那一类)。
    input                                       fuse_en,                             // 1 = 融合:输出同时经 fo_* 送下游算子
    output                                      fo_vld,                              // 融合输出有效 = fuse_en & pack 级有效 & wdma 可收
    output [AXI_DW-1:0]                         fo_dat,                              // 融合输出:写进 DRAM 的同一拍数据(TOUT 个 INT8)
    input                                       fo_rdy,                              // 下游算子 ready;fuse_en=1 时要它和 wdma 都 ready 才推进

    input                                       ew_mode,                             // 残差级:0 = 饱和加,1 = 饱和乘(CSR reg16 bit1)
    input                                       conv_wdma_start,                     // 写回启动脉冲(CSR reg33 bit8;reg14 拆分时由拆分状态机发)
    input  [log2_W-1:0]                         conv_Wout,                           // 输出宽度,像素(CSR reg5)
    input  [log2_H-1:0]                         conv_Hout,                           // 输出高度,像素(CSR reg6)
    input  [(log2_W+log2_H-1):0]                conv_effect_pixel,                   // 输出像素总数(CSR reg9)
    input  [log2_CH-LOG2_TOUT-1:0]              conv_CHout_div_Tout,                 // ⚠ 减半值,模块内没有人读
    input  [log2_CH-LOG2_TOUT-1:0]              conv_CHout_div_Tout_full,            // 全值 ceil(CHout/Tout):BN 读、残差读、写回都用它
    input  [31:0]                               conv_wdma_dat_out_base_addr,         // 输出特征图在 DRAM 的基址,字节(CSR reg13;reg14 拆分时是本趟的)
    input  [31:0]                               conv_wdma_surface_stride_out,        // 输出面间距:相邻两组 TOUT 通道相隔几字节(CSR reg31)
    input  [31:0]                               conv_wdma_line_stride_out,           // 输出行间距(CSR reg32),没有人读

    input  [31:0]                               BN_in_base_addr,                     // BN 参数在 DRAM 的基址,字节(CSR reg26)
    input  [31:0]                               ResAdd_in_base_addr,                 // 残差在 DRAM 的基址,字节(CSR reg27)
    input                                       BN_relu,                             // 1 = BN 之后负数截 0(CSR reg28 bit1)
    input                                       ResAdd_relu,                         // 1 = 残差运算之后负数截 0(CSR reg28 bit0)
    input  [31:0]                               ResAdd_in_surface_stride,            // 残差面间距:相邻两组 TOUT 通道相隔几字节(取 CSR reg31)
    input  [31:0]                               ResAdd_in_line_stride,               // 残差行间距(取 CSR reg32),没有人读
    input                                       BN_start,                            // BN 参数读启动脉冲(CSR reg33 bit9)
    input                                       ResAdd_start,                        // 残差读启动脉冲(CSR reg33 bit10)
    input                                       BN_mode,                             // 1 = 走 BN 级,0 = 直通;电平,BN_start 置位、写回完成清零
    input                                       ResAdd_mode,                         // 1 = 走残差级,0 = 直通;电平,ResAdd_start 置位、写回完成清零
    input                                       BN_ResAdd_mode,                      // 没有人读

    input                                       Argmax_start,                        // 没有人读
    input                                       Argmax_mode,                         // 没有人读
    input  [32-1:0]                             Argmax_dat_out_addr,                 // 没有人读
    output                                      Argmax2mcif_wr_req_vld,              // 没有驱动
    input                                       Argmax2mcif_wr_req_rdy,              // 没有人读
    output [2+log2_AXI_BURST_LEN+32+AXI_DW-1:0] Argmax2mcif_wr_req_pkt,              // 没有驱动
    input                                       Argmax2mcif_wr_rsp_complete,         // 没有人读
    output                                      Argmax_AXI_done                      // 没有驱动
);

//=== 2. 配置别名线 ================================================
wire Activation_BN_mode = BN_mode;
wire Activation_ResAdd_mode = ResAdd_mode;
wire Activation_BN_and_ResAdd_mode = BN_ResAdd_mode;

// From AXI-lite: Activation_rdma_BN
wire                       Activation_rdma_BN_start = BN_start;
wire [31:0]                Activation_rdma_BN_in_base_addr = BN_in_base_addr;
wire [(log2_W+log2_H-1):0] effect_pixel_out = conv_effect_pixel;

// From AXI-lite: Activation_rdma_ResAdd
wire              Activation_rdma_ResAdd_start = ResAdd_start;
wire [log2_H-1:0] Activation_rdma_ResAdd_Hout = conv_Hout;
wire [log2_W-1:0] Activation_rdma_ResAdd_Wout = conv_Wout;
// 残差读用**全**通道组数(不减半):残差是 INT8、每通道组(Tout=8)一笔,和 conv 输出的
//   每组一笔逐一配对;减半只用于最终紧密输出 pack/wdma,不能用在残差读,否则残差只读一半 →
//   ResAdd 等不到 s1 → 死锁(s0_vld=1,s1_vld=0)。
wire [log2_CH-LOG2_TOUT-1:0] Activation_rdma_ResAdd_CHout_div_Tout = conv_CHout_div_Tout_full;
wire [31:0]                  Activation_rdma_ResAdd_in_base_addr = ResAdd_in_base_addr;
wire [31:0]                  Activation_rdma_ResAdd_in_surface_stride = ResAdd_in_surface_stride;
wire [31:0]                  Activation_rdma_ResAdd_in_line_stride = ResAdd_in_line_stride;

// 写回的配置
wire              Activation_wdma_start = conv_wdma_start;
wire [log2_H-1:0] Activation_wdma_Hout = conv_Hout;
wire [log2_W-1:0] Activation_wdma_Wout = conv_Wout;
// conv_post_pack 直通(无配对)后:wdma 一拍写一组,通道组数用【全值】(不再减半)。原 conv_CHout_div_Tout 是为 pack 配对减半的值。
wire [log2_CH-LOG2_TOUT-1:0] Activation_wdma_CHout_div_Tout = conv_CHout_div_Tout_full;
wire [31:0]                  Activation_wdma_out_base_addr = conv_wdma_dat_out_base_addr;
wire [31:0]                  Activation_wdma_out_surface_stride = conv_wdma_surface_stride_out;
wire [31:0]                  Activation_wdma_out_line_stride = conv_wdma_line_stride_out;

wire                           Activation_BN_out_vld;
wire [(MAX_BN_DW*TOUT)*Tb-1:0] Activation_BN_out_dat;
wire                           Activation_BN_out_rdy;

wire                           Activation_ResAdd_out_vld;
wire [(MAX_BN_DW*TOUT)*Tb-1:0] Activation_ResAdd_out_dat;
wire                           Activation_ResAdd_out_rdy;

//=== 3. BN、残差加 ================================================
conv_post_bn #(
    .PREC               (PREC),
    .TOUT               (TOUT),
    .LOG2_TOUT          (LOG2_TOUT),
    .AXI_DW             (AXI_DW),
    .DAT_DW             (DAT_DW),
    .MAX_BN_DW          (MAX_BN_DW),
    .Tb                 (Tb),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_CH            (log2_CH),
    .log2_H             (log2_H),
    .log2_W             (log2_W)
) u_activation_bn_top
(
    .clk                            (clk),
    .rst_n                          (rst_n),

    // from CSR
    .BN_mode                        (Activation_BN_mode),

    .BN_relu                        (BN_relu),
    .BN_start                       (Activation_rdma_BN_start),
    .BN_base_addr                   (Activation_rdma_BN_in_base_addr),
    .effect_pixel_out               (effect_pixel_out),
    // BN 参数每输出通道一份,要全值组数(与 ResAdd 一样用 _full),不能用减半值(CHout_div_2Tout):
    //   那样 BN 只读一半参数 → CHOUT>16 时反压卡死。
    .CHout_div_Tout                 (conv_CHout_div_Tout_full),

    // from Conv Path
    .Conv2Activation_dat_vld        (Conv2Activation_dat_vld),
    .Conv2Activation_dat            (Conv2Activation_dat),
    .Conv2Activation_dat_rdy        (Conv2Activation_dat_rdy),

    // rd CMD to MCIF (Activation_BN)
    .Activation_BN2mcif_rd_req_vld  (Activation_BN2mcif_rd_req_vld),
    .Activation_BN2mcif_rd_req_rdy  (Activation_BN2mcif_rd_req_rdy),
    .Activation_BN2mcif_rd_req_pkt  (Activation_BN2mcif_rd_req_pkt),

    // from AXI_read
    .mcif2Activation_BN_rd_resp_vld (mcif2Activation_BN_rd_resp_vld),
    .mcif2Activation_BN_rd_resp_rdy (mcif2Activation_BN_rd_resp_rdy),
    .mcif2Activation_BN_rd_resp_pkt (mcif2Activation_BN_rd_resp_pkt),
    .Activation2mcif_BN_rd_fifo_pop (Activation2mcif_BN_rd_fifo_pop),

    // to Activation
    .Activation_BN_out_vld          (Activation_BN_out_vld),
    .Activation_BN_out_dat          (Activation_BN_out_dat),
    .Activation_BN_out_rdy          (Activation_BN_out_rdy)
);


conv_post_res #(
    .PREC               (PREC),
    .TOUT               (TOUT),
    .LOG2_TOUT          (LOG2_TOUT),
    .AXI_DW             (AXI_DW),
    .DAT_DW             (DAT_DW),
    .MAX_BN_DW          (MAX_BN_DW),
    .Tb                 (Tb),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
    .log2_CH            (log2_CH),
    .log2_H             (log2_H),
    .log2_W             (log2_W)
) u_activation_resadd_top
(
    .clk                        (clk),
    .rst_n                      (rst_n),
    .start                      (Activation_rdma_ResAdd_start),
    .ResAdd_mode                (Activation_ResAdd_mode),
    .ew_mode                    (ew_mode),

    // from REG
    .Wout                       (Activation_rdma_ResAdd_Wout),
    .Hout                       (Activation_rdma_ResAdd_Hout),
    .CHout_div_Tout             (Activation_rdma_ResAdd_CHout_div_Tout),
    .ResAdd_dat_base_addr       (Activation_rdma_ResAdd_in_base_addr),
    .ResAdd_surface_stride_in   (Activation_rdma_ResAdd_in_surface_stride),
    .ResAdd_line_stride_in      (Activation_rdma_ResAdd_in_line_stride),
    .ResAdd_relu_en             (ResAdd_relu),

    // rd CMD to MCIF (res)
    .dma2mcif_ResAdd_rd_req_vld (Activation_ResAdd2mcif_rd_req_vld),
    .dma2mcif_ResAdd_rd_req_rdy (Activation_ResAdd2mcif_rd_req_rdy),
    .dma2mcif_ResAdd_rd_req_pkt (Activation_ResAdd2mcif_rd_req_pkt),

    // from ResAdd_RD
    .mcif2ResAdd_rd_resp_vld    (mcif2Activation_ResAdd_rd_resp_vld),
    .mcif2ResAdd_rd_resp_rdy    (mcif2Activation_ResAdd_rd_resp_rdy),
    .mcif2ResAdd_rd_resp_pkt    (mcif2Activation_ResAdd_rd_resp_pkt),
    .ResAdd_rd_fifo_pop         (Activation2mcif_ResAdd_rd_fifo_pop),

    // from BN
    .in_dat_vld                 (Activation_BN_out_vld),
    .in_dat                     (Activation_BN_out_dat),
    .in_dat_rdy                 (Activation_BN_out_rdy),

    // to wdma
    .out_dat_vld                (Activation_ResAdd_out_vld),
    .out_dat                    (Activation_ResAdd_out_dat),
    .out_dat_rdy                (Activation_ResAdd_out_rdy)
);

//=== 4. 写回侧的配置线、融合分叉 ==================================
// 下面几根「A|B」的线,两边在本模块里是同一个信号(B 就是 A 的别名),结果等于原信号。
// Activation_wdma_cycle_done:接 wdma 的 cycle_done 输出,没有读者。留着是因为删掉这根输出口会让综合映射结果变化
//   (行为不变,但拿不到「网表相同」的证明;ops/conv 的同名口同理)。
wire                       Activation_wdma_cycle_done;
wire [log2_W-1:0]          wdma_Wout = conv_Wout | Activation_wdma_Wout;
wire [log2_H-1:0]          wdma_Hout = conv_Hout | Activation_wdma_Hout;
wire [(log2_W+log2_H-1):0] wdma_effect_pixel = conv_effect_pixel | effect_pixel_out;
// conv_post_pack 直通(无配对):wdma 每拍写一组,通道组数必须用【全值】。
//   conv_CHout_div_Tout 是给 pack 配对用的【减半】值(=CHout_div_2Tout),不能再 OR 进来:
//   2|4=6 会让 wdma 期望 6 组而上游只产 4 组 → 残条最后一组的像素消费错位 → px8 丢 + 死锁。
//   Activation_wdma_CHout_div_Tout 已等于 conv_CHout_div_Tout_full(全值),直接用它。
wire [log2_CH-LOG2_TOUT-1:0] wdma_CHout_div_Tout = Activation_wdma_CHout_div_Tout;
wire [31:0]                  wdma_dat_out_base_addr = Activation_wdma_out_base_addr | conv_wdma_dat_out_base_addr;
wire [31:0]                  wdma_surface_stride_out = Activation_wdma_out_surface_stride | conv_wdma_surface_stride_out;
wire [31:0]                  wdma_line_stride_out = Activation_wdma_out_line_stride | conv_wdma_line_stride_out;

// ResAdd 输出(每通道 16 位槽)→ conv_post_pack(取低 8 位,组合直通)→ wdma(AXI_DW = 8*Tout 位)
wire              pack2wdma_vld;
wire [AXI_DW-1:0] pack2wdma_dat;
wire              pack2wdma_rdy;
// 融合分叉:pack 级的背压来源二选一 —— 融合时来自下游算子,否则来自写 DMA。
wire wdma_dat_in_rdy;
// 融合时【不能把 wdma 掐死】,要让它跑完整生命周期。
//   若 fuse_en 时 dat_in_vld 恒 0,wdma 永不产生 wdma_done;而 common_conv_launch 里有一整族状态
//   是「start 置位、wdma_done 清零」的(Conv_mode / BN_mode / ResAdd_mode),conv_top 的 split_seq_fsm
//   也靠 wdma_done 推进。没有 wdma_done,融合调用之后这些状态【全部留在上一次的值上】,紧随其后的
//   普通 conv 调用第一个像素块就是错的(MobileNetV2 L7 融合、L8 普通 conv 时出现)。
//   ⚠ tb 的 A/B 两边若【几何和权重都一样】,残留状态恰好等于正确状态,测不出这类问题;
//     A/B 两侧必须不同,才可能看见状态泄漏。
//   所以分叉成【两路都要 ready 才推进】,wdma 照旧收每一拍、照旧产生 wdma_done;
//   它的 AXI 写由外层(convdw_shell)在 fuse_en 下【就地假 ready 吞掉】,不落 DRAM。
//   省下来的流量一分不少,而 conv 的状态机回到干净的终态。
assign pack2wdma_rdy = fuse_en ? (fo_rdy & wdma_dat_in_rdy) : wdma_dat_in_rdy;
assign fo_vld = fuse_en & pack2wdma_vld & wdma_dat_in_rdy;
assign fo_dat = pack2wdma_dat;

//=== 5. conv_post_pack、写回(common_dma_wr)===========================
// INT8 档:每通道 16 位槽取低 8 位、打紧(conv_post_pack);FP 档每通道本来就是一个 FP16,直接给写回。
generate
if (PREC == "INT8") begin : g_pack
    conv_post_pack #(
        .TOUT      (TOUT),
        .LOG2_TOUT (LOG2_TOUT),
        .DAT_DW    (DAT_DW),
        .MAX_BN_DW (MAX_BN_DW),
        .Tb        (Tb),
        .log2_H    (log2_H),
        .log2_W    (log2_W),
        .AXI_DW    (AXI_DW)
    ) u_i8_out_pack
    (
        .clk          (clk),
        .rst_n        (rst_n),
        // from CSR:输出总像素数(conv_post_pack 里只有不参与输出的逻辑在读)
        .effect_pixel (wdma_effect_pixel),
        // 上游:ResAdd 输出(16bit 槽)
        .in_vld       (Activation_ResAdd_out_vld),
        .in_dat       (Activation_ResAdd_out_dat),
        .in_rdy       (Activation_ResAdd_out_rdy),
        // 下游:紧密 INT8 到 wdma
        .out_vld      (pack2wdma_vld),
        .out_dat      (pack2wdma_dat),
        .out_rdy      (pack2wdma_rdy)
    );
end else begin : g_no_pack
    assign pack2wdma_vld             = Activation_ResAdd_out_vld;
    assign pack2wdma_dat             = Activation_ResAdd_out_dat;
    assign Activation_ResAdd_out_rdy = pack2wdma_rdy;
end
endgenerate

// 写回:公共写 DMA,两层(内 → 外):通道组(偏移 += wdma_surface_stride_out)→ 像素条
//   (突发层:effect_pixel 个像素按 TOUT 个一条切,最后一条是余数,偏移每条加 TOUT × 每拍字节数)。
//   通道组数用全值(wdma_CHout_div_Tout = conv_CHout_div_Tout_full),原因见第 4 段 wdma_CHout_div_Tout 那一处。w / h / line_stride 不用。
//   Activation_wdma_cycle_done = 最后一拍数据握手;Activation_wdma_done = 最后一条命令(带 nonposted)的 wr_rsp_complete。
wire [31:0] wdma_pixel_n = wdma_effect_pixel;    // 输出像素数,补到 32 位(common_dma_wr 的计数器宽度)
wire [31:0] wdma_ch_n    = wdma_CHout_div_Tout;  // 通道组数,补到 32 位
common_dma_wr #(
    .AXI_DW    (AXI_DW),
    .LEN_W     (log2_AXI_BURST_LEN),
    .BURST_LEN (TOUT),
    .NLVL      (2),
    .BLVL      (1),
    .CW        (32)
) u_activation_wdma (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (Activation_wdma_start),
    .busy       (),
    .base       (wdma_dat_out_base_addr),
    .lvl_n      ({wdma_pixel_n, wdma_ch_n}),
    .lvl_stride ({32'd0, wdma_surface_stride_out}),
    .len_fix    ({log2_AXI_BURST_LEN{1'b0}}),
    .dat_in_vld (fuse_en ? (pack2wdma_vld & fo_rdy) : pack2wdma_vld),   // 融合时下游也要收得下
    .dat_in_rdy (wdma_dat_in_rdy),
    .dat_in_dat (pack2wdma_dat),
    .wr_req_vld (Activation2mcif_wr_req_vld),
    .wr_req_rdy (Activation2mcif_wr_req_rdy),
    .wr_req_pkt (Activation2mcif_wr_req_pkt),
    .done       (Activation_wdma_cycle_done)
);
assign Activation_wdma_done = Activation2mcif_wr_rsp_complete;

endmodule
