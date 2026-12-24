//=================================================================
// mx_fmt.vh -- GEMM 的 MX 档里随「编进来的权重格式」变的位宽和延迟,写成带参数的宏(端口位宽要用,所以不能是模块体里的 localparam)。
//   在文件头 `include(和 MATRIX_defines.vh 一样),宏的参数是模块参数 WT_FMT_SET(acc_fmt.vh 位号的掩码,由 mx_shell 传下来)。
//   使用者:mx_shell、mx_fsm、mx_core_scale、mx_core_mac、mx_core_dot、mx_post。
//
// 只编 MXINT8 / MXFP4(交付的掩码 0x1080)时这些宏都取最小值(256 位点积拍、9 位 tbuf 格等),其它格式的逻辑不生成;
//   编进 NVFP4 时:每 16 个元素一个 E4M3 块缩放,一个缩放拍只管 16 块(K <= 8192 时一行最多 16 个缩放拍),块结果多一级乘法、
//   从 21 位到 35 位,行累加从 48 位到 64 位(formal/AivadoFormal/MxNv.lean);
//   编进 MXFP6 E2M3 时:6 位元素,4 块(128 个元素)放 3 个数据拍,mx_core_mac 入口的变速箱把 3 拍拼成 2 个 384 位的点积拍
//   (formal/AivadoFormal/MxF6.lean);块结果、累加位宽不变(|qw| <= 60)。
//   编进 FP8 E4M3 按通道(F8)或 MXFP8 E4M3(M8)时:元素一个字节(摆法同 MXINT8),预移位后 |qw| <= 448·2^9 < 2^18,点积的 lane 从 9 位到 19 位,
//   浮点元素的符号挪到激活上(激活 9 位);块结果 |P| < 2^30(32 位),行累加 64 位(formal/AivadoFormal/MxF8.lean)。
//   F8 每行一个缩放拍(低 32 位是 FP32 行缩放),T = SA + 127;行缩放是权重的性质,一组里各行共用一个队列,接在 tmax FIFO 的队头上(QW 多 32 位)。
//   M8 的缩放拍同 MXINT8(E8M0);E4M3 的 NaN 码让这一行出 NaN(F8 / M8 都是)。
//   编进 MXFP8 E5M2(M5)时:元素一个字节,预移位 wv < 2^18,另有 wh(再乘 2^16),乘积之后左移 16,|P| < 2^44(48 位);累加器预移位 G = 11(不是 16),
//   256 块之内 64 位够,所以编进 E5M2 时 KMAX <= 8192;±Inf 元素乘非 0 激活给这一行(这个 token)±Inf 旗标、乘 0 给 NaN —— 和激活有关,每行一份。
//   格式旗标 fmt:[0] 是 MXINT8;之后依次是编进了的 NVFP4、MXFP6、FP8 按通道、MXFP8 E4M3、MXFP8 E5M2 各一位;全 0 = MXFP4。
//=================================================================
`ifndef MX_FMT_VH
`define MX_FMT_VH

`define MX_HAS_NV(set)   (((set) & 16'h2000) != 16'd0)       // 编进了 NVFP4(acc_fmt.vh 的 ACC_FMT_NVFP4 = 13)
`define MX_HAS_F6(set)   (((set) & 16'h0800) != 16'd0)       // 编进了 MXFP6 E2M3(ACC_FMT_MXFP6_E2M3 = 11)
`define MX_HAS_F8(set)   (((set) & 16'h0010) != 16'd0)       // 编进了 FP8 E4M3 按通道(ACC_FMT_FP8_E4M3 = 4)
`define MX_HAS_M8(set)   (((set) & 16'h0100) != 16'd0)       // 编进了 MXFP8 E4M3(ACC_FMT_MXFP8_E4M3 = 8)
`define MX_HAS_E4(set)   (`MX_HAS_F8(set) || `MX_HAS_M8(set)) // 编进了 E4M3 元素(两种之一)
`define MX_HAS_M5(set)   (((set) & 16'h0200) != 16'd0)       // 编进了 MXFP8 E5M2(ACC_FMT_MXFP8_E5M2 = 9)
`define MX_HAS_FP8E(set) (`MX_HAS_E4(set) || `MX_HAS_M5(set)) // 编进了 FP8 元素(E4M3 或 E5M2):lane 19 位、符号挪到激活上
`define MX_FW(set)       (1 + (`MX_HAS_NV(set) ? 1 : 0) + (`MX_HAS_F6(set) ? 1 : 0) + (`MX_HAS_F8(set) ? 1 : 0) + (`MX_HAS_M8(set) ? 1 : 0) + (`MX_HAS_M5(set) ? 1 : 0))  // 格式旗标 fmt 的位数
`define MX_FB_NV(set)    (`MX_HAS_NV(set) ? 1 : 0)           // NVFP4 旗标的位号(没编进时指第 0 位,用处都与上 HAS_NV)
`define MX_FB_F6(set)    (`MX_HAS_F6(set) ? 1 + (`MX_HAS_NV(set) ? 1 : 0) : 0)  // MXFP6 旗标的位号(同上)
`define MX_FB_F8(set)    (`MX_HAS_F8(set) ? 1 + (`MX_HAS_NV(set) ? 1 : 0) + (`MX_HAS_F6(set) ? 1 : 0) : 0)  // FP8 按通道旗标的位号(同上)
`define MX_FB_M8(set)    (`MX_HAS_M8(set) ? 1 + (`MX_HAS_NV(set) ? 1 : 0) + (`MX_HAS_F6(set) ? 1 : 0) + (`MX_HAS_F8(set) ? 1 : 0) : 0)  // MXFP8 E4M3 旗标的位号
`define MX_FB_M5(set)    (`MX_HAS_M5(set) ? 1 + (`MX_HAS_NV(set) ? 1 : 0) + (`MX_HAS_F6(set) ? 1 : 0) + (`MX_HAS_F8(set) ? 1 : 0) + (`MX_HAS_M8(set) ? 1 : 0) : 0)  // MXFP8 E5M2 旗标的位号
`define MX_WQ(set)       (`MX_HAS_FP8E(set) ? 19 : 9)        // 点积一个 lane 的整数 qw 的位数(FP8 元素预移位后 < 2^18;E5M2 另有 wh:再乘 2^16)
`define MX_AQW(set)      (`MX_HAS_FP8E(set) ? 9 : 8)         // 进乘法的激活位数(编进 FP8 元素时浮点元素的符号乘到激活上,-(-128) 要 9 位)
`define MX_PRSH(set)     (`MX_HAS_M5(set) ? 16 : 0)          // 乘积之后的再左移(E5M2 的 wh)让乘积多出的位数
`define MX_WW(set)       (`MX_HAS_F6(set) ? 384 : 256)       // 进点积的一拍的位数:MXFP6 一拍 64 个 6 位码
`define MX_SIW(set, kl)  ((kl) - 10 + (`MX_HAS_NV(set) ? 1 : 0))  // 缩放拍号的位数:一行最多 K_max/1024 个缩放拍(NVFP4 每拍 16 块,多一倍);
                                                              //   kl = KMAX_LOG2(K 的上限 2^kl,缺省 13 = 8192 → 3 / 4 位)
`define MX_TW(set)       (`MX_HAS_NV(set) ? 27 : 9)          // tbuf 一格(一块):T 9 位;NVFP4 再带 {d1, d0, sm1, sm0} 18 位
`define MX_QW(set)       (9 + (`MX_HAS_NV(set) ? 1 : 0) + (`MX_HAS_F8(set) ? 32 : 0))  // tmax FIFO 队头:[8:0] T_max;NVFP4 另有 [9] 行有 NaN 缩放;F8 另有最高 32 位行缩放
`define MX_PW(set)       (`MX_HAS_M5(set) ? 48 : `MX_HAS_NV(set) ? 35 : `MX_HAS_E4(set) ? 32 : 21)  // 块结果 P 的位数(|P| <= 2^19;NVFP4 |P| < 2^34;E4M3 |P| < 2^30;E5M2 |P| < 2^44,加法树按 48 位)
`define MX_ACC_W(set)    ((`MX_HAS_NV(set) || `MX_HAS_FP8E(set)) ? 64 : 48)  // 行累加的位数(E5M2 的 G = 11,256 块之内 64 位够)
`define MX_DOT_LAT(set)  (`MX_HAS_NV(set) ? 6 : 5)           // mx_core_dot 的延迟

`endif // MX_FMT_VH
