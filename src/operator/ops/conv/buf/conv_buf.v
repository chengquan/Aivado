`include "CONV_defines.vh"
//=================================================================
// conv_buf —— 卷积的两块片上 SRAM(激活、权重)和取数控制。两档共用:一行激活 = TIN 个 DAT_DW 位
//   (INT8 档 8,FP 档 16),一行权重 = TIN 个 WT_DW 位(INT8 档 8,FP 档 4);权重 SRAM 分 WT_BRAM_NUM 块
//   (INT8 档 TIN ≥ TOUT 时恒 1 块,FP 档 16·TOUT/4/TIN 块)。被 conv_top 例化(实例 u_buf)。
//
//   例化(实例名 : 模块):
//     u_buf_stripe_control  : conv_buf_pace             信用 + 权重 / 激活先后次序 → dat_ch_go、wt_ch_go
//     u_buf_dat_ack         : conv_buf_dat_ack          激活读请求的 rdy(行搬到了没有)
//     u_buf_wt_ack          : conv_buf_wt_ack           权重读请求的 rdy(地址搬到了没有)
//     u_dat_buf_ctrl        : conv_buf_dat_ctrl         坐标 → 激活 SRAM 地址;padding 出 0
//     u_dat_buf             : common_misc_center_buf              激活 SRAM
//     u_wt_buf_ctrl         : conv_buf_wt_ctrl          权重读地址拆块、读数据合并
//     u_wt_buf[i].u_ram     : common_misc_center_buf × WT_BRAM_NUM  权重 SRAM(定义了 WT_ECC 时读出口再串 u_wt_ecc)
//
//   接口:
//     DMA 侧(写):dma2buf_DAT_wr_* / dma2buf_WT_wr_* 是直接的 SRAM 写口,没有握手;
//       wr_dat_hin_num(_updt)= 激活已经搬完的行号,wr_wt_addr_dma(_updt)= 权重已经写到的最高地址。
//     FSM 侧(读请求,vld/rdy,rdy 在本模块里产生):
//       rd_feature_data_vld + (rd_feature_hin, rd_feature_win, rd_feature_chin) → rd_feature_data_rdy
//       rd_wt_addr_vld + rd_wt_addr → rd_wt_addr_rdy
//     MAC 侧:BUF2MAC_dat(_vld)、BUF2MAC_wt(_vld),请求握手之后固定 4 拍
//       (2 拍算地址 + SRAM 读 1 拍 + 输出寄存 1 拍 = TOTAL_BUF_RD_LATENCY),之后没有反压。
//     反压来源:credit_vld(下游 FIFO 每出队一拍还一个信用)、CHinKyKx_max_now_comb /
//       rd_stripe_pix_loop_end_comb / rd_wt_last_comb(FSM 的循环边界,给 conv_buf_pace 计数)。
//     buf_init 清「已搬到哪」的进度;dma_dat_reuse / dma_wt_reuse 为 1 时对应的进度不清。
//     model_sw=1:两块 SRAM 的读写口切给 mem0_*(激活)/ mem1_*(权重),算子这边读不到数据;=0 算子自用。
//
//   宏(都改变结构):
//     T22NM          默认不定义(common/TOP_defines.vh 里那一行是注释掉的)。定义后两块 SRAM 换成
//                    tpsram_2048x64m4b 硬宏拼出来的阵列。⚠ 见第 4、5 段分支开头的说明。
//     MULTI_WT_BUF   CONV_defines.vh 自动定义(Tout=4 档除外)。权重 SRAM 分 WT_BRAM_NUM 块 + model_sw 选择;
//                    不定义时走第 6 段的单块写法。
//     WT_ECC         权重 SRAM 读出口串 SECDED 解码器(wt_rad_on_i 运行时开关);TIN_T8 / TIN_T32 选解码器型号。
//                    解码器按 8 位权重做的,只有 INT8 档的构建会定义它。
//     WT_FORCE_ON    只在 T22NM 且 WT_ECC 的分支里出现。
//
//   ⚠ 没有人读的输入:single_dat_buf_num、CHin_div_Tin(只转给 conv_buf_dat_ctrl,那边也不读)、
//     wr_dat_chin_num、wr_dat_chin_num_updt、wt_tout_cnt_first(只转给 conv_buf_wt_ctrl,那边也不读)。
//
//   目录:
//     1. 参数与端口
//     2. 握手控制:conv_buf_pace / conv_buf_dat_ack / conv_buf_wt_ack
//     3. 激活读地址:conv_buf_dat_ctrl
//     4. 激活 SRAM + model_sw 选择(未定义 T22NM:common_misc_center_buf;定义了 T22NM:硬宏阵列)
//     5. 权重(MULTI_WT_BUF):conv_buf_wt_ctrl + 各块 SRAM + model_sw 选择(内含 T22NM / WT_ECC)
//     6. 权重(未定义 MULTI_WT_BUF):单块
//=================================================================

//=== 1. 参数与端口 ================================================
module conv_buf #
(
    // 激活缓存的容量参数(conv_top 按档位算好传下来)
    parameter DAT_BRAM_NUM        = 1,                                        // 激活 SRAM 块数(`DAT_BRAM_NUM = 1)
    parameter TIN                 = 16,                                       // 输入通道并行度(conv_top 传)
    parameter DAT_DW              = 8,                                        // 激活位宽:INT8 档 8,FP 档 16
    parameter DAT_BRAM_DEPTH      = (1 << 20) / TIN / DAT_DW / DAT_BRAM_NUM,  // 激活 SRAM 阵列深度 = 2^预算 / TIN / 8(默认档 8192)
    parameter LOG2_DAT_BRAM_NUM   = $clog2(DAT_BRAM_NUM),                     // 激活 SRAM 块号位宽
    parameter LOG2_DAT_BRAM_DEPTH = $clog2(DAT_BRAM_DEPTH),                   // 激活 SRAM 块内地址位宽(按 16 位算,比阵列深度少 1 位)
    parameter LOG2_DAT_BUF_DEPTH  = LOG2_DAT_BRAM_DEPTH + LOG2_DAT_BRAM_NUM,  // 激活 SRAM 地址位宽 = 块内地址位宽 + 块号位宽
    // 权重缓存的容量参数(conv_top 按档位算好传下来)
    // WT_BRAM_NUM is Tout-coupled (derived via TOUT, NOT a free knob);
    // WT_BUF_LOG2BITS is the settable total-bit-budget knob.
    parameter TOUT                      = 8,                                                     // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TIN                  = $clog2(TIN),                                           // log2(TIN);分组靠移位,TIN 须是 2 的幂
    parameter Tb                        = 1,                                                     // 并行份数,恒 1
    parameter AXI_DW                    = DAT_DW * TOUT * Tb,                                    // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
    parameter WT_BUF_LOG2BITS           = 20,                                                    // 权重 SRAM 总位数的 log2(容量旋钮,默认 20)
    parameter WT_DW                     = 8,                                                     // 权重位宽:INT8 档 8,FP 档 4
    parameter WT_BRAM_NUM               = ((AXI_DW / WT_DW / TIN) > 0 ? (AXI_DW / WT_DW / TIN) : 1),  // ≥1保护(窄AXI靠wt2buf factor攒笔补足)
    parameter LOG2_WT_BRAM_NUM          = $clog2(WT_BRAM_NUM),                                   // 权重 SRAM 块号位宽
    parameter SINGLE_WT_BRAM_DEPTH      = (1 << WT_BUF_LOG2BITS) / (WT_DW * TIN) / WT_BRAM_NUM,  // 每块权重 SRAM 的行数(一行 `I8_WT_BRAM_WIDTH 位)
    parameter LOG2_SINGLE_WT_BRAM_DEPTH = $clog2(SINGLE_WT_BRAM_DEPTH),                          // 每块权重 SRAM 的块内地址位宽
    parameter LOG2_WT_BUF_DEPTH         = LOG2_SINGLE_WT_BRAM_DEPTH + LOG2_WT_BRAM_NUM,          // 权重 SRAM 地址位宽 = 块内地址位宽 + 块号位宽
    parameter log2_CH                   = `log2_CH,                                              // 通道数 / 通道号的位宽
    parameter log2_H                    = `log2_H,                                               // 高度 / 行号的位宽
    parameter log2_W                    = `log2_W                                                // 宽度 / 列号的位宽
)
(
    input                              clk,                          // 时钟
    input                              rst_n,                        // 复位,低有效

    input                              dma_dat_reuse,                // 1 = 不搬激活,沿用 SRAM 里上一次的(CSR reg25 bit1)
    input                              dma_wt_reuse,                 // 1 = 不搬权重,沿用 SRAM 里上一次的(CSR reg25 bit0)

    // for Backpressure
    input                              CHinKyKx_max_now_comb,        // 当前这一步处在最后一个 tap(这次读会出一拍结果),组合
    input                              credit_vld,                   // MAC 输出 FIFO 出队一拍,还一个信用

    // from CSR
    input                              buf_init,                     // 取数进度清零脉冲(CSR reg33 bit2)
    input  [LOG2_DAT_BRAM_NUM-1:0]     single_dat_buf_num,           // 没有人读(conv_top 里也没有驱动)
    input  [log2_W-1:0]                Win,                          // 输入宽度,像素(CSR reg3)
    input  [log2_H-1:0]                Hin,                          // 输入高度,像素(CSR reg4)
    input  [(log2_W+log2_H-1):0]       Hin_x_Win,                    // Win*Hin
    input  [log2_CH-LOG2_TIN-1:0]      CHin_div_Tin,                 // 输入通道的 Tin 组数 = ceil(CHin / TIN),没有人读

    // dat from DMA
    input                              dma2buf_DAT_wr_en,            // 激活 SRAM 写使能,一拍写一个字;比对应的读响应晚 1 拍
    input  [LOG2_DAT_BUF_DEPTH-1:0]    dma2buf_DAT_wr_addr,          // 激活 SRAM 写地址 = chin·Hin_x_Win + hin·Win + win
    input  [TIN*DAT_DW*Tb-1:0]         dma2buf_DAT_wr_data,          // 一个像素的 TIN 个激活(一个 Tin 组),组内通道 0 在低位

    // row information from DMA
    input                              wr_dat_hin_num_updt,          // 一拍:wr_dat_hin_num 这一行已全部写进 SRAM
    input  [log2_W-1:0]                wr_dat_hin_num,               // ⚠ 装的是行号,位宽却用 log2_W(与 log2_H 现在相等)
    input                              wr_dat_chin_num_updt,         // 一拍:一个 Tin 组的一段搬完(取数侧没有人读)
    input  [log2_CH-1:0]               wr_dat_chin_num,              // 刚搬完的 Tin 组号,与 _updt 同拍有效(取数侧没有人读)

`ifdef WT_ECC
    // 抗辐射模式(convi8_csr 的 mode.rad,三模冗余):1=权重走内嵌 SECDED,0=位精确直通
    input                              wt_rad_on_i,                  // 1 = 权重读出走 SECDED 纠错,0 = 直通(clk 域)
`endif
    // wt from DMA
    input                              dma2buf_WT_wr_en,             // 权重 SRAM 写使能,一拍写一组 WT_BRAM_NUM 行
    input  [LOG2_WT_BUF_DEPTH-1:0]     dma2buf_WT_wr_addr,           // 这一组第一行的地址 = 组号·WT_BRAM_NUM

`ifdef MULTI_WT_BUF
    // conv_dma_wt2buf 攒笔后整组写出 = WT_BRAM_NUM*128(窄AXI下=WRITE_FACTOR*AXI_DW)。
    //   下面 u_wt_buf 按每块 TIN*WT_DW 位切片接,本就期望此宽(原写 AXI_DW 仅 Tout16 巧合相等)。
    input  [WT_BRAM_NUM*TIN*WT_DW-1:0] dma2buf_WT_wr_data,           // 一组 WT_BRAM_NUM 行,先收到的拍在低位
`else
    input  [TIN*WT_DW-1:0]             dma2buf_WT_wr_data,           // 一行 TIN 个权重,先收到的拍在低位
`endif

    // wt information from DMA
    input                              wr_wt_addr_updt,              // = 写使能,wr_wt_addr_dma 更新的那一拍
    input  [LOG2_WT_BUF_DEPTH-1:0]     wr_wt_addr_dma,               // 已写进权重 SRAM 的最高行地址

    // axis from FSM
    input                              rd_feature_data_vld,          // 激活读请求 vld = conv_fsm_dat 工作中
    input  [log2_H:0]                  rd_feature_hin,               // 读坐标:输入行号,多 1 位当符号位(负数是 padding)
    input  [log2_W:0]                  rd_feature_win,               // 读坐标:输入列号,多 1 位当符号位(负数是 padding)
    input  [log2_CH-1:0]               rd_feature_chin,              // 读坐标:第几个 Tin 组
    input                              rd_stripe_pix_loop_end_comb,  // 本条、本 tap 最后一个像素的读请求握手那拍,组合
    output                             rd_feature_data_rdy,          // = vld & 行已搬到(或是 padding)& dat_ch_go,组合

    // rd_wt_addr from FSM
    input                              rd_wt_addr_vld,               // 权重读请求 vld = conv_fsm_wt 工作中
    output                             rd_wt_addr_rdy,               // = vld & 地址已写到 & wt_ch_go,组合
    input                              rd_wt_last_comb,              // 读完一个 tap 整组权重的那次握手,组合
    input  [LOG2_WT_BUF_DEPTH-1:0]     rd_wt_addr,                   // 权重读地址 = 权重 SRAM 行号(低 LOG2_WT_BRAM_NUM 位是块号)
    input                              wt_tout_cnt_first,            // 读组内第 0 个输出通道那一行的握手拍(没有人读)

    // dat to MAC
    output                             BUF2MAC_dat_vld,              // 读请求握手后第 4 拍为 1;padding 也给
    output [TIN*DAT_DW*Tb-1:0]         BUF2MAC_dat,                  // TIN 个激活,组内通道 0 在低位;padding 时全 0
    output                             BUF2MAC_wt_vld,               // 读请求握手后第 4 拍为 1
    output [TIN*WT_DW-1:0]             BUF2MAC_wt,                   // 一行权重:某个输出通道在某个 tap 上的 TIN 个激活

    // revised by chengquan
    input                              model_sw,                     // 1 = 两块 SRAM 交给 mem0_* / mem1_* 外部口;0 = 算子自用

    // ============================================================
    // ⚠ mem0_waddr / mem0_raddr 固定 12 位,下面直接取 [LOG2_DAT_BRAM_DEPTH-1:0]:LOG2_DAT_BRAM_DEPTH 大于 12 的
    //   配置会越界位选(权重侧为同样的问题加了零扩展 mem1_*addr_z,激活侧没有)。没有在那样的配置下验证过。
    // MEM0(激活): 宽度 = base_Tin*DAT_DW(真实数据 = base_Tin*8)。
    //   参数化:Tin16→128, Tin32→256。
    // ============================================================
    input                              mem0_wen,                     // 外部写激活 SRAM 的使能(model_sw=1 时才生效)
    input  [11:0]                      mem0_waddr,                   // 外部写地址 = 激活 SRAM 行号
    input  [TIN*DAT_DW-1:0]            mem0_wdata,                   // 外部写数据:一行 TIN 个激活
    input                              mem0_ren,                     // 外部读激活 SRAM 的使能(model_sw=1 时才生效)
    input  [11:0]                      mem0_raddr,                   // 外部读地址 = 激活 SRAM 行号
    output [TIN*DAT_DW-1:0]            mem0_rdata,                   // 外部读数据,读使能后一拍;model_sw=0 时恒 0

    // ============================================================
    // MEM1(权重): 宽度 = WT_BRAM_NUM*TIN*WT_DW(原因见下面的 )。conv_buf 内部按 WT_BRAM_NUM 片切此口。
    //   ⚠ 上一层 conv_top 的 mem1_* 是 AXI_DW 位,与这里不一定相等(见 conv_shell.v 端口处的说明)。
    // ============================================================
    input                              mem1_wen,                     // 外部写权重 SRAM 的使能,各块同时写(model_sw=1 时才生效)
    input  [12:0]                      mem1_waddr,                   // 外部写地址 = 块内行号,各块共用
    // 权重外部 SRAM 口宽 = WT_BRAM_NUM 个 base_Tin*WT_DW(128) 整组(攒笔后),非 AXI_DW(窄)。
    //   对外 AXI 改窄到 8*Tout 后 AXI_DW≠权重组宽,这里必须用组宽(= 下面 u_wt_buf 各片宽度之和)。
    input  [WT_BRAM_NUM*TIN*WT_DW-1:0] mem1_wdata,                   // 外部写数据:WT_BRAM_NUM 行,第 i 块在第 i 段
    input                              mem1_ren,                     // 外部读权重 SRAM 的使能,各块同时读(model_sw=1 时才生效)
    input  [12:0]                      mem1_raddr,                   // 外部读地址 = 块内行号,各块共用
    // 配置错误寄存器(reg 39):两个应答模块的状态,只读地引出(conv_top 用来判断沿用的前提)
    output                             buf_dat_loaded,               // 激活 SRAM 里已有一次装载的数据
    output [log2_W-1:0]                buf_dat_rows_now,             // 已写完的最新行号
    output                             buf_wt_loaded,                // 权重 SRAM 里已有一次装载的数据
    output [WT_BRAM_NUM*TIN*WT_DW-1:0] mem1_rdata                    // 外部读数据,读使能后一拍;model_sw=0 时恒 0
);

//=== 2. 握手控制 ==================================================
wire dat_ch_go;
wire wt_ch_go;
conv_buf_pace #(.TOUT(TOUT)) u_buf_stripe_control
(
    .clk                         (clk),
    .rst_n                       (rst_n),

    // for Backpressure
    .rd_feature_data_vld         (rd_feature_data_vld),
    .rd_feature_data_rdy         (rd_feature_data_rdy),
    .CHinKyKx_max_now_comb       (CHinKyKx_max_now_comb),
    .credit_vld                  (credit_vld),

    .rd_stripe_pix_loop_end_comb (rd_stripe_pix_loop_end_comb),
    .rd_wt_last_comb             (rd_wt_last_comb),

    .dat_ch_go                   (dat_ch_go),
    .wt_ch_go                    (wt_ch_go)
);

conv_buf_dat_ack #(.log2_H(log2_H), .log2_W(log2_W)) u_buf_dat_ack
(
    .clk                 (clk),
    .rst_n               (rst_n),

    // from CSR
    .buf_init            (buf_init),
    .Hin                 (Hin),
    .dma_dat_reuse       (dma_dat_reuse),
    .wr_dat_hin_num_updt (wr_dat_hin_num_updt),
    .wr_dat_hin_num      (wr_dat_hin_num),
    .dat_ch_go           (dat_ch_go),

    // axis from FSM
    .rd_feature_data_vld (rd_feature_data_vld),
    .rd_feature_hin      (rd_feature_hin),
    .rd_feature_data_rdy (rd_feature_data_rdy),
    .dat_loaded          (buf_dat_loaded),
    .dat_rows_now        (buf_dat_rows_now)
);

conv_buf_wt_ack #(.LOG2_WT_BUF_DEPTH(LOG2_WT_BUF_DEPTH)) u_buf_wt_ack
(
    .clk             (clk),
    .rst_n           (rst_n),

    // from CSR
    .buf_init        (buf_init),
    .dma_wt_reuse    (dma_wt_reuse),

    .wr_wt_addr_updt (wr_wt_addr_updt),
    .wr_wt_addr_dma  (wr_wt_addr_dma),
    .wt_ch_go        (wt_ch_go),

    // rd_wt_addr from FSM
    .rd_wt_addr_vld  (rd_wt_addr_vld),
    .rd_wt_addr      (rd_wt_addr),
    .rd_wt_addr_rdy  (rd_wt_addr_rdy),
    .wt_loaded       (buf_wt_loaded)
);

//=== 3. 激活读地址 ================================================
wire                          DAT_buf_rd_en;
wire [LOG2_DAT_BUF_DEPTH-1:0] DAT_buf_rd_addr;
wire                          DAT_buf_out_vld;
wire [TIN*DAT_DW-1:0]         DAT_buf_out;
conv_buf_dat_ctrl #
(
    .TIN                 (TIN),
    .LOG2_TIN            (LOG2_TIN),
    .DAT_BRAM_NUM        (DAT_BRAM_NUM),
    .LOG2_DAT_BRAM_NUM   (LOG2_DAT_BRAM_NUM),
    .LOG2_DAT_BRAM_DEPTH (LOG2_DAT_BRAM_DEPTH),
    .LOG2_DAT_BUF_DEPTH  (LOG2_DAT_BUF_DEPTH),
    .DAT_DW              (DAT_DW),
    .Tb                  (Tb),
    .log2_CH             (log2_CH),
    .log2_H              (log2_H),
    .log2_W              (log2_W)
) u_dat_buf_ctrl
(
    .clk                 (clk),
    .rst_n               (rst_n),

    // from CSR
    .single_dat_buf_num  (single_dat_buf_num),
    .Win                 (Win),
    .Hin                 (Hin),
    .Hin_x_Win           (Hin_x_Win),  // Win*Hin
    .CHin_div_Tin        (CHin_div_Tin),

    // axis from FSM
    .rd_feature_data_vld (rd_feature_data_vld),
    .rd_feature_data_rdy (rd_feature_data_rdy),
    .rd_feature_hin      (rd_feature_hin),
    .rd_feature_win      (rd_feature_win),
    .rd_feature_chin     (rd_feature_chin),

    // signal to/from logic memorys
    .mem_rd_en           (DAT_buf_rd_en),
    .mem_rd_addr         (DAT_buf_rd_addr),
    .mem_rd_dat_vld      (DAT_buf_out_vld),
    .mem_rd_dat          (DAT_buf_out),

    .BUF2MAC_dat_vld     (BUF2MAC_dat_vld),
    .BUF2MAC_dat         (BUF2MAC_dat)
);


//=== 4. 激活 SRAM + model_sw 选择 =================================
`ifndef T22NM
// 宽 TIN*DAT_DW,深 DAT_BRAM_DEPTH(地址 LOG2_DAT_BRAM_DEPTH 位)
// ============================================================
// DAT buffer mux
// model_sw = 0: original path
// model_sw = 1: mem0 access path
// ============================================================

wire                           DAT_buf_wr_en_mux;
wire [LOG2_DAT_BRAM_DEPTH-1:0] DAT_buf_wr_addr_mux;
wire [TIN*DAT_DW-1:0]          DAT_buf_wr_data_mux;  // mem0 路:= 激活真实宽(原写死256冗余)

wire                           DAT_buf_rd_en_mux;
wire [LOG2_DAT_BRAM_DEPTH-1:0] DAT_buf_rd_addr_mux;
wire                           DAT_buf_out_vld_mux;
wire [TIN*DAT_DW-1:0]          DAT_buf_out_mux;  // mem0 路:= 激活真实宽


// ------------------------------------------------------------
// Write mux
// ------------------------------------------------------------
assign DAT_buf_wr_en_mux = model_sw ? mem0_wen
                                    : dma2buf_DAT_wr_en;

assign DAT_buf_wr_addr_mux = model_sw ? mem0_waddr[LOG2_DAT_BRAM_DEPTH-1:0]
                                      : dma2buf_DAT_wr_addr;

assign DAT_buf_wr_data_mux = model_sw ? mem0_wdata
                                      : dma2buf_DAT_wr_data;


// ------------------------------------------------------------
// Read mux
// ------------------------------------------------------------
assign DAT_buf_rd_en_mux = model_sw ? mem0_ren
                                    : DAT_buf_rd_en;

assign DAT_buf_rd_addr_mux = model_sw ? mem0_raddr[LOG2_DAT_BRAM_DEPTH-1:0]
                                      : DAT_buf_rd_addr;


// ------------------------------------------------------------
// Read data return demux
// ------------------------------------------------------------
assign DAT_buf_out_vld = (!model_sw) ? DAT_buf_out_vld_mux : 1'b0;
assign DAT_buf_out = (!model_sw) ? DAT_buf_out_mux     : {(TIN*DAT_DW){1'b0}};
assign mem0_rdata = model_sw ? DAT_buf_out_mux     : {(TIN*DAT_DW){1'b0}};


// ============================================================
// Real DAT SRAM
// ============================================================
common_misc_center_buf  #
(
   .DATA_WIDTH (TIN * DAT_DW * Tb),
   .DEPTH      (DAT_BRAM_DEPTH),
   .log2_DEPTH (LOG2_DAT_BRAM_DEPTH)
) u_dat_buf
(
    .clk        (clk),
    .rst_n      (rst_n),

    // Wr Port
    .wr_en      (DAT_buf_wr_en_mux),
    .wr_addr    (DAT_buf_wr_addr_mux),
    .wr_dat     (DAT_buf_wr_data_mux),

    // Rd Port
    .rd_en      (DAT_buf_rd_en_mux),
    .rd_addr    (DAT_buf_rd_addr_mux),
    .rd_dat_vld (DAT_buf_out_vld_mux),
    .rd_dat     (DAT_buf_out_mux)
);

`else

// ⚠ T22NM 分支(流片硬宏)。它按「256 位宽 = 4 片 64 位、4096 深 = 2 个 bank」写死,没有跟着 TIN / DAT_DW
//   参数化:DAT_wr_data_mux / DAT_buf_out_mux 只有 TIN*DAT_DW 位(Tin=16 时 128),下面却按 4 片 64 位切、
//   把 256 位的 dat_sram_rd_dat_mux 赋给它;两个 ECC 解码器 u_dat_ecc_dec_0/1 的输出没有接回数据通路。
//   没有任何构建脚本定义 T22NM,这一分支没有被编译验证过。
// 256(W) × 4096(D)
// = 4 width slices × 2 depth banks × tpsram_2048x64m4b
// ============================================================
// DAT SRAM access mux
// model_sw = 0: original DAT path
// model_sw = 1: mem0 debug/config path
// ============================================================

wire                           DAT_wr_en_mux;
wire [LOG2_DAT_BRAM_DEPTH-1:0] DAT_wr_addr_mux;
wire [TIN*DAT_DW-1:0]          DAT_wr_data_mux;  // T22NM 分支:mem0 路 = 激活真实宽

wire                           DAT_rd_en_mux;
wire [LOG2_DAT_BRAM_DEPTH-1:0] DAT_rd_addr_mux;

reg                   DAT_buf_out_vld_mux;
wire [TIN*DAT_DW-1:0] DAT_buf_out_mux;  // T22NM 分支:mem0 路 = 激活真实宽


// ------------------------------------------------------------
// Write mux
// ------------------------------------------------------------
assign DAT_wr_en_mux = model_sw ? mem0_wen
                                : dma2buf_DAT_wr_en;

assign DAT_wr_addr_mux = model_sw ? mem0_waddr[LOG2_DAT_BRAM_DEPTH-1:0]
                                  : dma2buf_DAT_wr_addr;

assign DAT_wr_data_mux = model_sw ? mem0_wdata
                                  : dma2buf_DAT_wr_data;


// ------------------------------------------------------------
// Read mux
// ------------------------------------------------------------
assign DAT_rd_en_mux = model_sw ? mem0_ren
                                : DAT_buf_rd_en;

assign DAT_rd_addr_mux = model_sw ? mem0_raddr[LOG2_DAT_BRAM_DEPTH-1:0]
                                  : DAT_buf_rd_addr;

// ------------------------------------------------------------
// Read data return demux
// ------------------------------------------------------------
assign DAT_buf_out_vld = (!model_sw) ? DAT_buf_out_vld_mux : 1'b0;
assign DAT_buf_out = (!model_sw) ? DAT_buf_out_mux     : {(TIN*DAT_DW){1'b0}};

assign mem0_rdata = model_sw ? DAT_buf_out_mux     : {(TIN*DAT_DW){1'b0}};


// ============================================================
// DAT SRAM implementation
// 256(W) x 4096(D) = 128KB
// = 4 width slices x 2 depth banks x tpsram_2048x64m4b
// ============================================================

localparam DAT_SRAM_W_SLICE_NUM = 4;
localparam DAT_SRAM_D_BANK_NUM  = 2;
localparam DAT_SRAM_AW          = 11;  // 2048 depth
localparam DAT_SRAM_BANK_SEL_W  = 1;   // 2 depth banks


// ------------------------------------------------------------
// Bank decode
// 4096 depth = 2 banks x 2048 depth
// addr[11]   : bank select
// addr[10:0] : address inside bank
// ------------------------------------------------------------

wire [DAT_SRAM_BANK_SEL_W-1:0] dat_wr_bank;
wire [DAT_SRAM_AW-1:0]         dat_wr_addr_in_bank;

wire [DAT_SRAM_BANK_SEL_W-1:0] dat_rd_bank;
wire [DAT_SRAM_AW-1:0]         dat_rd_addr_in_bank;

assign dat_wr_bank = DAT_wr_addr_mux[11];
assign dat_wr_addr_in_bank = DAT_wr_addr_mux[10:0];

assign dat_rd_bank = DAT_rd_addr_mux[11];
assign dat_rd_addr_in_bank = DAT_rd_addr_mux[10:0];


// ------------------------------------------------------------
// SRAM output: [depth bank][width slice]
// ------------------------------------------------------------

wire [63:0] dat_sram_qb [0:DAT_SRAM_D_BANK_NUM-1][0:DAT_SRAM_W_SLICE_NUM-1];

reg [DAT_SRAM_BANK_SEL_W-1:0] dat_rd_bank_d;

// ------------------------------------------------------------
// Delay read bank select by one cycle
// assuming SRAM read latency = 1 cycle
// ------------------------------------------------------------

always @(posedge clk or negedge rst_n) begin
    if (~rst_n) begin
        dat_rd_bank_d <= {DAT_SRAM_BANK_SEL_W{1'b0}};
    end else if (DAT_rd_en_mux) begin
        dat_rd_bank_d <= dat_rd_bank;
    end
end

// ------------------------------------------------------------
// Read valid
// ------------------------------------------------------------

always @(posedge clk or negedge rst_n) begin
    if (~rst_n) begin
        DAT_buf_out_vld_mux <= 1'b0;
    end else begin
        DAT_buf_out_vld_mux <= DAT_rd_en_mux;
    end
end

// ------------------------------------------------------------
// SRAM instances
// ------------------------------------------------------------

genvar dat_bank_id;
genvar dat_w_id;

generate
    for (dat_bank_id = 0; dat_bank_id < DAT_SRAM_D_BANK_NUM; dat_bank_id = dat_bank_id + 1) begin : gen_dat_depth_bank
        for (dat_w_id = 0; dat_w_id < DAT_SRAM_W_SLICE_NUM; dat_w_id = dat_w_id + 1) begin : gen_dat_width_slice

            wire dat_bank_wr_en;
            wire dat_bank_rd_en;

            assign dat_bank_wr_en = DAT_wr_en_mux &&
                                    (dat_wr_bank == dat_bank_id[DAT_SRAM_BANK_SEL_W-1:0]);

            assign dat_bank_rd_en = DAT_rd_en_mux &&
                                    (dat_rd_bank == dat_bank_id[DAT_SRAM_BANK_SEL_W-1:0]);

            tpsram_2048x64m4b u_actmem (
                .QB       (dat_sram_qb[dat_bank_id][dat_w_id]),

                // Port A: write port
                .ADRA     (dat_wr_addr_in_bank),
                .DA       (DAT_wr_data_mux[64*dat_w_id +: 64]),
                .WEA      (dat_bank_wr_en),
                .MEA      (dat_bank_wr_en),

                // Common clock
                .CLK      (clk),

                // SRAM control / test pins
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

                // Port B: read port
                .ADRB     (dat_rd_addr_in_bank),
                .MEB      (dat_bank_rd_en),

                .TEST1    (1'b0),
                .TESTRWM  (1'b0)
            );

        end
    end
endgenerate


// ------------------------------------------------------------
// Read data mux
// Select the delayed read bank and concatenate 4 x 64-bit slices
// ------------------------------------------------------------

reg [255:0] dat_sram_rd_dat_mux;

always @(*) begin
    dat_sram_rd_dat_mux = 256'd0;

    case (dat_rd_bank_d)
        1'd0: begin
            dat_sram_rd_dat_mux[  0 +: 64] = dat_sram_qb[0][0];
            dat_sram_rd_dat_mux[ 64 +: 64] = dat_sram_qb[0][1];
            dat_sram_rd_dat_mux[128 +: 64] = dat_sram_qb[0][2];
            dat_sram_rd_dat_mux[192 +: 64] = dat_sram_qb[0][3];
        end

        1'd1: begin
            dat_sram_rd_dat_mux[  0 +: 64] = dat_sram_qb[1][0];
            dat_sram_rd_dat_mux[ 64 +: 64] = dat_sram_qb[1][1];
            dat_sram_rd_dat_mux[128 +: 64] = dat_sram_qb[1][2];
            dat_sram_rd_dat_mux[192 +: 64] = dat_sram_qb[1][3];
        end

        default: begin
            dat_sram_rd_dat_mux = 256'd0;
        end
    endcase
end

assign DAT_buf_out_mux = dat_sram_rd_dat_mux;
////////////////////////////////////////////////////////////////////


wire [127:0] dat_word_corrected_0;
wire [127:0] dat_word_corrected_1;

// TODO:
// assign DAT_buf_out = {dat_word_corrected_1, dat_word_corrected_0};//dat_sram_rd_dat_mux;


// revised by chengquan
wire [119:0] dat_data_out_0;
wire [119:0] dat_data_out_1;

wire [7:0] dat_ecc_out_0;
wire [7:0] dat_ecc_out_1;

wire [119:0] dat_data_corrected_0;
wire [119:0] dat_data_corrected_1;

wire [7:0] dat_ecc_corrected_0;
wire [7:0] dat_ecc_corrected_1;

wire [6:0] dat_syndrome_0;
wire [6:0] dat_syndrome_1;

wire dat_overall_check_0;
wire dat_overall_check_1;

wire dat_err_detected_0;
wire dat_err_detected_1;

wire dat_err_corrected_0;
wire dat_err_corrected_1;

wire dat_err_uncorrectable_0;
wire dat_err_uncorrectable_1;

common_misc_ecc120_decoder u_dat_ecc_dec_0 (
    .word_in           (dat_sram_rd_dat_mux[127:0]),

    .data_out          (dat_data_out_0),
    .ecc_out           (dat_ecc_out_0),

    .data_corrected    (dat_data_corrected_0),
    .ecc_corrected     (dat_ecc_corrected_0),
    .word_corrected    (dat_word_corrected_0),

    .syndrome          (dat_syndrome_0),
    .overall_check     (dat_overall_check_0),

    .err_detected      (dat_err_detected_0),
    .err_corrected     (dat_err_corrected_0),
    .err_uncorrectable (dat_err_uncorrectable_0)
);

common_misc_ecc120_decoder u_dat_ecc_dec_1 (
    .word_in           (dat_sram_rd_dat_mux[255:128]),

    .data_out          (dat_data_out_1),
    .ecc_out           (dat_ecc_out_1),

    .data_corrected    (dat_data_corrected_1),
    .ecc_corrected     (dat_ecc_corrected_1),
    .word_corrected    (dat_word_corrected_1),

    .syndrome          (dat_syndrome_1),
    .overall_check     (dat_overall_check_1),

    .err_detected      (dat_err_detected_1),
    .err_corrected     (dat_err_corrected_1),
    .err_uncorrectable (dat_err_uncorrectable_1)
);

`endif

//=== 5. 权重(MULTI_WT_BUF):conv_buf_wt_ctrl + 各块 SRAM + model_sw 选择 ==

`ifdef MULTI_WT_BUF
    wire [WT_BRAM_NUM-1:0]               WT_buf_rd_en;
    wire [LOG2_SINGLE_WT_BRAM_DEPTH-1:0] WT_buf_rd_addr;
    wire [WT_BRAM_NUM-1:0]               WT_buf_out_vld;
    wire [WT_BRAM_NUM*TIN*WT_DW-1:0]     WT_buf_out;

    conv_buf_wt_ctrl #(.TOUT(TOUT),
                     .TIN                       (TIN),
                     .WT_DW                     (WT_DW),
                     .AXI_DW                    (AXI_DW),
                     .WT_BRAM_NUM               (WT_BRAM_NUM),
                     .LOG2_WT_BRAM_NUM          (LOG2_WT_BRAM_NUM),
                     .WT_BUF_LOG2BITS           (WT_BUF_LOG2BITS),
                     .SINGLE_WT_BRAM_DEPTH      (SINGLE_WT_BRAM_DEPTH),
                     .LOG2_SINGLE_WT_BRAM_DEPTH (LOG2_SINGLE_WT_BRAM_DEPTH),
                     .LOG2_WT_BUF_DEPTH(LOG2_WT_BUF_DEPTH)) u_wt_buf_ctrl
    (
        .clk               (clk),
        .rst_n             (rst_n),

        // from FSM
        .rd_wt_addr_vld    (rd_wt_addr_vld),
        .rd_wt_addr_rdy    (rd_wt_addr_rdy),
        .rd_wt_addr        (rd_wt_addr),
        .wt_tout_cnt_first (wt_tout_cnt_first),

        // signal to/from logic memorys
        .mem_rd_en         (WT_buf_rd_en),
        .mem_rd_addr       (WT_buf_rd_addr),
        .mem_rd_dat_vld    (WT_buf_out_vld),
        .mem_rd_dat        (WT_buf_out),

        .BUF2MAC_wt_vld    (BUF2MAC_wt_vld),
        .BUF2MAC_wt        (BUF2MAC_wt)
    );


    // ============================================================
    // WT buffer with mem1 debug/config access
    //
    // Normal mode:
    //   model_sw = 0
    //   write enable is shared: dma2buf_WT_wr_en
    //   read enable is independent: WT_buf_rd_en[i]
    //
    // MEM1 mode:
    //   model_sw = 1
    //   mem1 access is split into WT_BRAM_NUM slices of TIN*WT_DW bits
    //   write enable is shared: mem1_wen
    //   read enable is shared: mem1_ren
    // ============================================================

    reg [LOG2_SINGLE_WT_BRAM_DEPTH-1:0] WT_wr_addr [WT_BRAM_NUM-1:0];
    reg [TIN*WT_DW-1:0]                 WT_wr_data [WT_BRAM_NUM-1:0];

    // Tin=64:mem1 调试口固定 13 位(按 Tin≤32 的权重缓冲深度定),但本级地址宽
    //   = LOG2_SINGLE_WT_BRAM_DEPTH(Tin=64 更宽的 WT_BUF_LOG2BITS 下=14)。零扩到当前宽度使切片不越界。
    //   Tin≤32 时 LOG2=13 → _z 恒等于原 13 位口(逐位不变);mem1 路在 CNN build 已 tie-off(恒0),高位无影响。
    wire [LOG2_SINGLE_WT_BRAM_DEPTH-1:0] mem1_waddr_z = mem1_waddr;
    wire [LOG2_SINGLE_WT_BRAM_DEPTH-1:0] mem1_raddr_z = mem1_raddr;

    genvar i;

    generate
        for (i = 0; i < WT_BRAM_NUM; i = i + 1) begin : u_wt_buf

            // ------------------------------------------------------------
            // Original WT write address/data split
            // ------------------------------------------------------------
            always @(*) begin
                WT_wr_addr[i] = dma2buf_WT_wr_addr[
                    LOG2_WT_BUF_DEPTH-1:LOG2_WT_BRAM_NUM
                ];

                WT_wr_data[i] = dma2buf_WT_wr_data[
                    (TIN*WT_DW)*i +: (TIN*WT_DW)
                ];
            end

            // ============================================================
            // Muxed WT access signals
            // ============================================================

            wire                                 wt_wr_en_mux;
            wire [LOG2_SINGLE_WT_BRAM_DEPTH-1:0] wt_wr_addr_mux;
            wire [TIN*WT_DW-1:0]                 wt_wr_data_mux;

            wire                                 wt_rd_en_mux;
            wire [LOG2_SINGLE_WT_BRAM_DEPTH-1:0] wt_rd_addr_mux;

            wire                 wt_rd_dat_vld_mux;
            wire [TIN*WT_DW-1:0] wt_rd_data_mux;

            // ------------------------------------------------------------
            // Write mux
            //
            // Normal mode:
            //   all WT slices share dma2buf_WT_wr_en
            //
            // MEM1 mode:
            //   all WT slices share mem1_wen
            //   mem1_wdata is split into TIN*WT_DW-bit slices
            // ------------------------------------------------------------
            assign wt_wr_en_mux = model_sw ? mem1_wen
                                        : dma2buf_WT_wr_en;

            assign wt_wr_addr_mux = model_sw ? mem1_waddr_z
                                            : WT_wr_addr[i];

            assign wt_wr_data_mux = model_sw ? mem1_wdata[(TIN*WT_DW)*i +: (TIN*WT_DW)]
                                            : WT_wr_data[i];

            // ------------------------------------------------------------
            // Read mux
            //
            // Normal mode:
            //   each WT slice has independent WT_buf_rd_en[i]
            //
            // MEM1 mode:
            //   all slices share mem1_ren
            // ------------------------------------------------------------
            assign wt_rd_en_mux = model_sw ? mem1_ren
                                            : WT_buf_rd_en[i];

            assign wt_rd_addr_mux = model_sw ? mem1_raddr_z
                                            : WT_buf_rd_addr;

            // ------------------------------------------------------------
            // Read data return demux
            // ------------------------------------------------------------
            assign WT_buf_out_vld[i] = (!model_sw) ? wt_rd_dat_vld_mux : 1'b0;

            assign WT_buf_out[
                (TIN*WT_DW)*i +: (TIN*WT_DW)
            ] = (!model_sw) ? wt_rd_data_mux : {(TIN*WT_DW){1'b0}};

            assign mem1_rdata[
                (TIN*WT_DW)*i +: (TIN*WT_DW)
            ] = model_sw ? wt_rd_data_mux : {(TIN*WT_DW){1'b0}};


            `ifndef T22NM

                    // ============================================================
                    // FPGA / 仿真版本:每块 SINGLE_WT_BRAM_DEPTH 深、TIN*WT_DW 位宽
                    // ⚠ WT_ECC 把下面这个实例的端口列表从中间劈开(.rd_dat 有两种接法,右括号各写一次),
                    //   并且 wt_sram_raw_w 是先使用、后声明的。
                    // ============================================================
                    common_misc_center_buf #(
                        .DATA_WIDTH (TIN * WT_DW),
                        .DEPTH      (SINGLE_WT_BRAM_DEPTH),
                        .log2_DEPTH (LOG2_SINGLE_WT_BRAM_DEPTH)
                    ) u_ram (
                        .clk        (clk),
                        .rst_n      (rst_n),

                        // Wr Port
                        .wr_en      (wt_wr_en_mux),
                        .wr_addr    (wt_wr_addr_mux),
                        .wr_dat     (wt_wr_data_mux),

                        // Rd Port
                        .rd_en      (wt_rd_en_mux),
                        .rd_addr    (wt_rd_addr_mux),
                        .rd_dat_vld (wt_rd_dat_vld_mux),
`ifdef WT_ECC
                        .rd_dat     (wt_sram_raw_w)
                    );
                    // 权重内嵌 SECDED(可开关):rad_on_i=0 时位精确直通
                    wire [TIN*WT_DW-1:0] wt_sram_raw_w;
                    // 抗辐射开关来源:convi8_csr 的 mode.rad(三模冗余),经端口 wt_rad_on_i 进来。
                    wire wt_rad_on_eff = wt_rad_on_i;
                    wire wt_ecc_det_w, wt_ecc_cor_w, wt_ecc_unc_w;
    `ifdef TIN_T8
                    common_misc_wt_ecc40_dec  u_wt_ecc (
    `elsif TIN_T32
                    common_misc_wt_ecc160_dec u_wt_ecc (
    `else
                    common_misc_wt_ecc80_dec  u_wt_ecc (
    `endif
                        .word_i              (wt_sram_raw_w),
                        .rad_on_i            (wt_rad_on_eff),
                        .wt_o                (wt_rd_data_mux),
                        .err_detected_o      (wt_ecc_det_w),
                        .err_corrected_o     (wt_ecc_cor_w),
                        .err_uncorrectable_o (wt_ecc_unc_w)
                    );
`else
                        .rd_dat (wt_rd_data_mux)
                    );
`endif

            `else

            // ⚠ T22NM 分支:按「每块 64 位宽、8192 深 = 4 个 bank」写死(wt_wr_addr_mux[12:11] 选 bank、
            //   wt_sram_rd_dat_mux 64 位),没有跟着 TIN / SINGLE_WT_BRAM_DEPTH 参数化;u_wt_ecc_dec 的
            //   .word_corrected 接的 wt_ecc_word_corrected 没有声明,其余输出也没有接回数据通路。没有被编译验证过。
            // ============================================================
            // T22NM SRAM version
            // 8192(D) x 64(W)
            // = 4 banks x 2048(D) x 64(W)
            // ============================================================

            localparam WT_SRAM_BANK_NUM   = 4;
            localparam WT_SRAM_BANK_DEPTH = 2048;
            localparam WT_SRAM_BANK_AW    = 11;  // log2(2048)
            localparam WT_SRAM_BANK_SEL_W = 2;   // log2(4)

            wire [WT_SRAM_BANK_SEL_W-1:0] wt_wr_bank;
            wire [WT_SRAM_BANK_AW-1:0]    wt_wr_addr_in_bank;

            wire [WT_SRAM_BANK_SEL_W-1:0] wt_rd_bank;
            wire [WT_SRAM_BANK_AW-1:0]    wt_rd_addr_in_bank;

            assign wt_wr_bank = wt_wr_addr_mux[12:11];
            assign wt_wr_addr_in_bank = wt_wr_addr_mux[10:0];

            assign wt_rd_bank = wt_rd_addr_mux[12:11];
            assign wt_rd_addr_in_bank = wt_rd_addr_mux[10:0];

            wire [63:0] wt_sram_qb [0:WT_SRAM_BANK_NUM-1];

            reg [WT_SRAM_BANK_SEL_W-1:0] wt_rd_bank_d;

            always @(posedge clk or negedge rst_n) begin
                if (~rst_n)
                    wt_rd_bank_d <= {WT_SRAM_BANK_SEL_W{1'b0}};
                else if (wt_rd_en_mux)
                    wt_rd_bank_d <= wt_rd_bank;
            end

            reg wt_rd_dat_vld_mux_r;

            always @(posedge clk or negedge rst_n) begin
                if (~rst_n)
                    wt_rd_dat_vld_mux_r <= 1'b0;
                else
                    wt_rd_dat_vld_mux_r <= wt_rd_en_mux;
            end

            assign wt_rd_dat_vld_mux = wt_rd_dat_vld_mux_r;

            genvar wt_bank_id;

            for (wt_bank_id = 0; wt_bank_id < WT_SRAM_BANK_NUM; wt_bank_id = wt_bank_id + 1) begin : gen_wt_tpsram_bank

                wire wt_bank_wr_en;
                wire wt_bank_rd_en;

                assign wt_bank_wr_en = wt_wr_en_mux &&
                                        (wt_wr_bank == wt_bank_id[WT_SRAM_BANK_SEL_W-1:0]);

                assign wt_bank_rd_en = wt_rd_en_mux &&
                                        (wt_rd_bank == wt_bank_id[WT_SRAM_BANK_SEL_W-1:0]);

                tpsram_2048x64m4b u_wtmem (
                    .QB       (wt_sram_qb[wt_bank_id]),

                    // Port A: write port
                    .ADRA     (wt_wr_addr_in_bank),
                    .DA       (wt_wr_data_mux),
                    .WEA      (wt_bank_wr_en),
                    .MEA      (wt_bank_wr_en),

                    // Common clock
                    .CLK      (clk),

                    // Read margin / write assist / test pins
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

                    // Port B: read port
                    .ADRB     (wt_rd_addr_in_bank),
                    .MEB      (wt_bank_rd_en),

                    .TEST1    (1'b0),
                    .TESTRWM  (1'b0)
                );
            end

            reg [63:0] wt_sram_rd_dat_mux;

            always @(*) begin
                wt_sram_rd_dat_mux = 64'd0;

                case (wt_rd_bank_d)
                    2'd0: wt_sram_rd_dat_mux = wt_sram_qb[0];
                    2'd1: wt_sram_rd_dat_mux = wt_sram_qb[1];
                    2'd2: wt_sram_rd_dat_mux = wt_sram_qb[2];
                    2'd3: wt_sram_rd_dat_mux = wt_sram_qb[3];
                    default: wt_sram_rd_dat_mux = 64'd0;
                endcase
            end

                // ------------------------------------------------------------------
                // 权重内嵌 SECDED(可开关)。RAD_ON=0 时位精确直通,与未加保护前完全一致;
                // RAD_ON=1 时按 8×5bit 权重 + 6 汉明 + 1 总奇偶解码,纠单错、检双错。
                // 校验位藏在量化权重的空闲高位,存储与 DMA 带宽零增加。
                // 三档 Tin(8/16/32)各有对应解码器,由 TIN_T* 宏选择。
                // ------------------------------------------------------------------
`ifdef WT_ECC
                wire wt_ecc_det_w, wt_ecc_cor_w, wt_ecc_unc_w;
    `ifdef TIN_T8
                common_misc_wt_ecc40_dec  u_wt_ecc (
    `elsif TIN_T32
                common_misc_wt_ecc160_dec u_wt_ecc (
    `else
                common_misc_wt_ecc80_dec  u_wt_ecc (
    `endif
                    .word_i (wt_sram_rd_dat_mux),
                    `ifdef WT_FORCE_ON
                        .rad_on_i (1'b1),         // 已验证:编译期强制开可跑通
`else
                        .rad_on_i (wt_rad_on_i),  // CSR 运行时开关(端口传递待查)
`endif
                    .wt_o                (wt_rd_data_mux),
                    .err_detected_o      (wt_ecc_det_w),
                    .err_corrected_o     (wt_ecc_cor_w),
                    .err_uncorrectable_o (wt_ecc_unc_w)
                );
`else
                assign wt_rd_data_mux = wt_sram_rd_dat_mux;
`endif

                // revised by chengquan
                // ============================================================
                // ECC decoder for 64-bit WT SRAM output
                // 64-bit packed word = 57-bit data + 7-bit ECC
                // ============================================================

                wire [56:0] wt_ecc_data_out;
                wire [6:0]  wt_ecc_ecc_out;

                wire [56:0] wt_ecc_data_corrected;
                wire [6:0]  wt_ecc_ecc_corrected;

                wire [5:0] wt_ecc_syndrome;
                wire       wt_ecc_overall_check;

                wire wt_ecc_err_detected;
                wire wt_ecc_err_corrected;
                wire wt_ecc_err_uncorrectable;

                common_misc_ecc57_decoder u_wt_ecc_dec (
                    .word_in           (wt_sram_rd_dat_mux),

                    .data_out          (wt_ecc_data_out),
                    .ecc_out           (wt_ecc_ecc_out),

                    .data_corrected    (wt_ecc_data_corrected),
                    .ecc_corrected     (wt_ecc_ecc_corrected),
                    .word_corrected    (wt_ecc_word_corrected),

                    .syndrome          (wt_ecc_syndrome),
                    .overall_check     (wt_ecc_overall_check),

                    .err_detected      (wt_ecc_err_detected),
                    .err_corrected     (wt_ecc_err_corrected),
                    .err_uncorrectable (wt_ecc_err_uncorrectable)
                );

            `endif
        end
    endgenerate

`else
//=== 6. 权重(未定义 MULTI_WT_BUF):单块 ===========================
    wire [WT_BRAM_NUM-1:0]           WT_buf_rd_en;
    wire [LOG2_WT_BUF_DEPTH-1:0]     WT_buf_rd_addr;
    wire [WT_BRAM_NUM-1:0]           WT_buf_out_vld;
    wire [WT_BRAM_NUM*TIN*WT_DW-1:0] WT_buf_out;

    conv_buf_wt_ctrl #(.TOUT(TOUT),
                     .TIN                       (TIN),
                     .WT_DW                     (WT_DW),
                     .AXI_DW                    (AXI_DW),
                     .WT_BRAM_NUM               (WT_BRAM_NUM),
                     .LOG2_WT_BRAM_NUM          (LOG2_WT_BRAM_NUM),
                     .WT_BUF_LOG2BITS           (WT_BUF_LOG2BITS),
                     .SINGLE_WT_BRAM_DEPTH      (SINGLE_WT_BRAM_DEPTH),
                     .LOG2_SINGLE_WT_BRAM_DEPTH (LOG2_SINGLE_WT_BRAM_DEPTH),
                     .LOG2_WT_BUF_DEPTH(LOG2_WT_BUF_DEPTH)) u_wt_buf_ctrl
    (
        .clk               (clk),
        .rst_n             (rst_n),

        // from FSM
        .rd_wt_addr_vld    (rd_wt_addr_vld),
        .rd_wt_addr_rdy    (rd_wt_addr_rdy),
        .rd_wt_addr        (rd_wt_addr),
        .wt_tout_cnt_first (wt_tout_cnt_first),

        // signal to/from logic memorys
        .mem_rd_en         (WT_buf_rd_en),
        .mem_rd_addr       (WT_buf_rd_addr),
        .mem_rd_dat_vld    (WT_buf_out_vld),
        .mem_rd_dat        (WT_buf_out),


        .BUF2MAC_wt_vld    (BUF2MAC_wt_vld),
        .BUF2MAC_wt        (BUF2MAC_wt)
    );
    // ⚠ 这一支没有 model_sw 选择:mem1_* 不接,mem1_rdata 没有驱动。
    common_misc_center_buf  #
    (
       .DATA_WIDTH (TIN * WT_DW),
       .DEPTH      (SINGLE_WT_BRAM_DEPTH),
       .log2_DEPTH (LOG2_SINGLE_WT_BRAM_DEPTH)
    )u_wt_buf_single
    (
        .clk        (clk),
        .rst_n      (rst_n),

        // Wr Port
        .wr_en      (dma2buf_WT_wr_en),
        .wr_addr    (dma2buf_WT_wr_addr),
        .wr_dat     (dma2buf_WT_wr_data),

        // Rd Port
        .rd_en      (WT_buf_rd_en),
        .rd_addr    (WT_buf_rd_addr),
        .rd_dat_vld (WT_buf_out_vld),
        .rd_dat     (WT_buf_out)
    );
`endif

endmodule
