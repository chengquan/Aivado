`include "CONV_defines.vh"
//=================================================================
// conv_fsm —— 卷积读地址 FSM 的包装:只把 conv_fsm_dat(激活侧)和 conv_fsm_wt(权重侧)
//                   并排例化、端口接出去,自己没有任何逻辑。
//
//   两个给 INT8 档逐通道参数通路用的输出(FP 档没有读者):
//     · chout_grp_base_o:权重侧当前输出通道组的首通道号(conv_fsm_wt 给);
//     · chout_grp_dat   :数据侧当前输出通道组的【组号】(conv_fsm_dat 的 chout_grp_aligned),
//                         只在定义了 I8_PC_GRP_FROM_DAT 时存在 —— 同一个宏也控制 FSM/conv_fsm_dat.v 里
//                         那个端口有没有,两边必须同开同关。
//   谁例化:conv_top(实例 u_fsm)。
//   例化:conv_fsm_dat(实例名 u_fsm_dat)、conv_fsm_wt(实例名 u_fsm_wt)。两个端到端 tb 按 u_fsm.u_fsm_dat / .u_fsm_wt
//         的层次路径读里面的计数器,实例名不要随手改。
//
//   接口:两条互相独立的读地址流送给 conv_buf,各自 vld/rdy 握手(BUF 用 rdy 让 FSM 等):
//           激活:rd_feature_data_vld/rdy + hin/win/chin;权重:rd_wt_addr_vld/rdy + rd_wt_addr。
//         两个 start 各起一个 FSM,各回一个单拍 done。
//         给 MAC 的标志(CHinKyKx_max_now / stripe_pix_loop_start / stripe_pix_loop_end /
//         CHinKyKx_loop_end / wt_cnt)没有握手,由各 FSM 内部打 TOTAL_BUF_RD_LATENCY 拍后送出
//         (用意是与 BUF 读出的数据同拍;BUF 那一侧的延迟不在本文件里,这里没有核对)。
//   ⚠ 输入 Conv_mode 在本模块里没有任何读者。
//=================================================================
module conv_fsm #
(
    parameter TOUT              = 8,             // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT         = $clog2(TOUT),  // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter TIN               = 16,            // 输入通道并行度(conv_top 传)
    parameter LOG2_TIN          = $clog2(TIN),   // log2(TIN);分组靠移位,TIN 须是 2 的幂
    parameter LOG2_WT_BUF_DEPTH = 13,            // 权重 SRAM 地址位宽 = 块内地址位宽 + 块号位宽(conv_top 按档位传,13 只是占位)
    parameter log2_P            = `log2_P,       // padding Px / Py 的位宽
    parameter log2_S            = `log2_S,       // stride Sx / Sy 的位宽
    parameter log2_K            = `log2_K,       // 核尺寸 Kx / Ky 的位宽
    parameter log2_CH           = `log2_CH,      // 通道数 / 通道号的位宽
    parameter log2_W            = `log2_W,       // 宽度 / 列号的位宽
    parameter log2_H            = `log2_H        // 高度 / 行号的位宽
)
(
    input                                  clk,                          // 时钟
    input                                  rst_n,                        // 复位,低有效

    // from CSR
    input                                  fsm_dat_start,                // 激活侧循环启动脉冲(CSR reg33 bit3;经 reg14 拆分 mux 和参数起始互锁)
    input                                  fsm_wt_start,                 // 权重侧循环启动脉冲(CSR reg33 bit4;经 reg14 拆分 mux 和参数起始互锁)
    input                                  Conv_mode,                    // 没有人读

    input  [log2_P-1:0]                    Py,                           // 纵向 padding:上边补几行(CSR reg19)
    input  [log2_P-1:0]                    Px,                           // 横向 padding:左边补几列(CSR reg20)
    input  [log2_S-1:0]                    Sx,                           // 横向 stride(CSR reg21)
    input  [log2_S-1:0]                    Sy,                           // 纵向 stride(CSR reg22)
    input  [log2_K-1:0]                    Kx,                           // 核宽(CSR reg23)
    input  [log2_K-1:0]                    Ky,                           // 核高(CSR reg24)
    input  [log2_CH-LOG2_TIN-1:0]          CHin_div_Tin,                 // 输入通道的 Tin 组数 = ceil(CHin / TIN)
    input  [log2_CH-LOG2_TOUT-1:0]         CHout_div_Tout,               // ceil(CHout/Tout)
    // reg14 硬件 CHout 拆分:本趟通道组数 + 本趟尾组最大通道号(conv_top 算,reg14==0 时等价原全层值)。
    input  [log2_CH-LOG2_TOUT-1:0]         chout_per_split,              // 本趟要算的输出通道组数(reg14=0 时 = CHout_div_Tout)
    input  [log2_CH-1:0]                   chout_max_chan_in,            // 本趟最后一组的最大输出通道号(reg14=0 时 = CHout-1)

    input  [log2_W-1:0]                    Wout,                         // 输出宽度,像素(CSR reg5)
    input  [(log2_W+log2_H-1):0]           Hout_x_Wout,                  // Wout*Hout
    input  [log2_H-1:0]                    Hout,                         // 输出高度,像素(CSR reg6),没有人读
    input  [(log2_W+log2_H-LOG2_TOUT-1):0] Hout_x_Wout_div_Tout,         // ceil(Wout*Hout/Tout) = 像素条条数

    // to CSR
    output                                 fsm_dat_done,                 // 激活侧最后一步读请求握手的那一拍,一拍脉冲
    output                                 fsm_wt_done,                  // 权重侧最后一步读请求握手的那一拍,一拍脉冲

    // to BUF for Backpressure
    output                                 CHinKyKx_max_now_comb,        // 当前这一步处在最后一个 tap(这次读会出一拍结果),组合

    // Conv feature addr to BUF
    output                                 rd_feature_data_vld,          // 激活读请求 vld = 工作中(start 置位、done 清零)
    output [log2_H:0]                      rd_feature_hin,               // 读坐标:输入行号,多 1 位当符号位(负数是 padding)
    output [log2_W:0]                      rd_feature_win,               // 读坐标:输入列号,多 1 位当符号位(负数是 padding)
    output [log2_CH-1:0]                   rd_feature_chin,              // 读坐标:第几个 Tin 组
    output                                 rd_stripe_pix_loop_end_comb,  // 本条、本 tap 最后一个像素的读请求握手那拍,组合
    input                                  rd_feature_data_rdy,          // 就绪:BUF 能收这次激活读请求(与 rd_feature_data_vld 同拍为 1 才算发出)

    // rd_wt_addr to BUF
    output                                 rd_wt_addr_vld,               // 权重读请求 vld = 工作中(start 置位、done 清零)
    output [LOG2_WT_BUF_DEPTH-1:0]         rd_wt_addr,                   // 权重读地址 = 权重 SRAM 行号(低 LOG2_WT_BRAM_NUM 位是块号)
    output                                 rd_wt_last_comb,              // 读完一个 tap 整组权重的那次握手,组合
    input                                  rd_wt_addr_rdy,               // 就绪:BUF 能收这次权重读请求(与 rd_wt_addr_vld 同拍为 1 才算发出)
    output                                 wt_tout_cnt_first,            // 读组内第 0 个输出通道那一行的握手拍(没有人读)

    // data to CMAC
    output                                 CHinKyKx_max_now,             // 这一拍进 MAC 的数据属于最后一个 tap(已与 BUF2MAC_dat 对齐)
    output                                 stripe_pix_loop_start,        // 这一拍进 MAC 的是条内第一个像素(已与 BUF2MAC_dat 对齐)
    output                                 stripe_pix_loop_end,          // 这一拍进 MAC 的是条内最后一个像素(已与 BUF2MAC_dat 对齐)
    output                                 CHinKyKx_loop_end,            // 这一拍是一个输出通道组最后一个 tap 的最后一个像素(已对齐)
    output [LOG2_TOUT-1:0]                 wt_cnt,                       // BUF2MAC_wt 这一行是组内第几个输出通道(已与 BUF2MAC_wt 对齐)

    // per-channel requant 用:权重侧当前输出通道组的首通道号(= 组号*TOUT),直接来自 conv_fsm_wt。
    //  ⚠ 下面那个条件编译的端口是用「前导逗号」接在它后面的,所以它必须留在无条件端口的最后一个。
    output [log2_CH-1:0]                   chout_grp_base_o              // 权重侧正在取的那一组的首通道号(= 组号*TOUT),没有延迟对齐
`ifdef I8_PC_GRP_FROM_DAT
    // 数据侧的输出通道组号(是组号,不是首通道号),已与 dat_vld 对齐。conv_fsm_wt 的 chout_bias 跟的是
    //   「正在喂权重的那一组」,可以领先输出流任意远;这一个不会。
    ,output [log2_CH-1:0]chout_grp_dat  // 这一拍进 MAC 的数据属于第几个输出通道组(已与 BUF2MAC_dat 对齐)
`endif
);

conv_fsm_dat #(.TOUT(TOUT), .LOG2_TOUT(LOG2_TOUT), .TIN(TIN), .LOG2_TIN(LOG2_TIN),
             .log2_P (log2_P),
             .log2_S (log2_S),
             .log2_K (log2_K),
             .log2_CH(log2_CH), .log2_W(log2_W), .log2_H(log2_H)) u_fsm_dat
(
    .clk                         (clk),
    .rst_n                       (rst_n),

    // from CSR
    .start                       (fsm_dat_start),
    .done                        (fsm_dat_done),

    .Py                          (Py),
    .Px                          (Px),
    .Sx                          (Sx),
    .Sy                          (Sy),
    .Kx                          (Kx),
    .Ky                          (Ky),

    .CHin_div_Tin                (CHin_div_Tin),
    .CHout_div_Tout              (CHout_div_Tout),
    .chout_per_split             (chout_per_split),
    .Wout                        (Wout),
    .Hout_x_Wout                 (Hout_x_Wout),           // Wout*Hout
    .Hout                        (Hout),
    .Hout_x_Wout_div_Tout        (Hout_x_Wout_div_Tout),  // ceil(Wout*Hout/Tout) = 像素条条数

    // to BUF for Backpressure
    .CHinKyKx_max_now_comb       (CHinKyKx_max_now_comb),
    // axis to BUF
    .rd_feature_data_vld         (rd_feature_data_vld),
    .rd_feature_hin              (rd_feature_hin),
    .rd_feature_win              (rd_feature_win),
    .rd_feature_chin             (rd_feature_chin),
    .rd_stripe_pix_loop_end_comb (rd_stripe_pix_loop_end_comb),
    .rd_feature_data_rdy         (rd_feature_data_rdy),

    // data to CMAC
    .CHinKyKx_max_now            (CHinKyKx_max_now),
    .stripe_pix_loop_start       (stripe_pix_loop_start),
    .stripe_pix_loop_end         (stripe_pix_loop_end),
    .CHinKyKx_loop_end           (CHinKyKx_loop_end)
`ifdef I8_PC_GRP_FROM_DAT
    ,.chout_grp_aligned(chout_grp_dat)
`endif
);

conv_fsm_wt #(.TOUT(TOUT),
            .LOG2_TOUT         (LOG2_TOUT),
            .TIN               (TIN),
            .LOG2_TIN          (LOG2_TIN),
            .LOG2_WT_BUF_DEPTH (LOG2_WT_BUF_DEPTH),
            .log2_K            (log2_K),
            .log2_CH           (log2_CH),
            .log2_W            (log2_W),
            .log2_H(log2_H)) u_fsm_wt
(
    .clk                  (clk),
    .rst_n                (rst_n),

    // from CSR
    .start                (fsm_wt_start),
    .done                 (fsm_wt_done),

    .Ky                   (Ky),
    .Kx                   (Kx),
    .CHin_div_Tin         (CHin_div_Tin),
    .chout_per_split      (chout_per_split),
    .chout_max_chan_in    (chout_max_chan_in),
    .Hout_x_Wout_div_Tout (Hout_x_Wout_div_Tout),  // ceil(Wout*Hout/Tout) = 像素条条数

    // rd_wt_addr to BUF
    .rd_wt_addr_vld       (rd_wt_addr_vld),
    .rd_wt_addr           (rd_wt_addr),
    .rd_wt_last_comb      (rd_wt_last_comb),
    .rd_wt_addr_rdy       (rd_wt_addr_rdy),
    .wt_tout_cnt_first    (wt_tout_cnt_first),

    // wt to CMAC
    .wt_cnt               (wt_cnt),
    .chout_grp_base_o     (chout_grp_base_o)

);

endmodule
