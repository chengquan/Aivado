//=================================================================
// ELEM_defines.vh —— group/elem(elem 算子 = 逐元素运算 + Filter 子功能)的私有宏。
//   本目录的 .v 只 include 这一个头,不 include TOP_defines.vh。本头 include common/acc_tier_flags.vh(只有档位标志)。
//
//   内容(按出现顺序):
//     数据位宽   MAX_DAT_DW=16(FP16)、MAX_FP_DW=20(FP20)、Tb=1
//     Tout 档位  `Tout = 每拍 AXI 数据里的 FP16 个数,4 / 8 / 16 / 32,由 EL_TOUT_T4 / T16 / T32 选
//                (三个都没定义 = 8)。外部只给了全局 TOUT_T4 / T16 / T32 而没给任何 EL_TOUT_T* 时,
//                「继承桥」(common/acc_tier_flags.vh)自动定义同档的 EL_TOUT_T*;显式给了 EL_TOUT_T* 就以它为准。
//     AXI        AXI_DAT_WIDTH = 16*Tout;AXI_BURST_LEN 默认 128 拍,构建期可用 +define 覆盖
//     几何位宽   log2_CH / log2_H / log2_W / log2_Matrix_ch / log2_Matrix_pixel 全是 16
//     逐元素     Elementwise_credit_cnt=3(结果 FIFO 深度,也是 credit 上限)
//     Filter     CONV1D_*(1D 卷积:每组 tap 数、权重缓冲、行缓冲长度、credit、输出个数上限)、
//                Filter_*(平方累加与峰值检测用到的个数)、FP16FP16_MAC_21ACC_*(MAC 的延迟与输出格式)
//
// ⚠ 宏名没有 EL_ 前缀(Tout、MAX_DAT_DW、log2_CH …),别的算子头(如 ops/conv/CONV_FP16_defines.vh)里
//   有同名的宏。算子的 Tout 不要靠宏去猜:elem_group 的参数 ELEM_TOUT 一路以 TOUT 传给每个子模块。
//
//   elem 需的全局宏在本头里定义(与 TOP_defines.vh 同名同值),
//   与全局 / 其它算子解耦。elem 无 Tin / MULTI_WT_BUF。CONV1D / Filter 专区宏(elem 专属)原样内置。
//=================================================================
`ifndef ELEM_DEFINES_VH
`define ELEM_DEFINES_VH

`define ACC_SRAM_AW 20

/////////////////////  DATA WIDTH 基础  //////////////////////
`define MAX_DW        16
`define log2_MAX_DW    ($clog2(`MAX_DW))
`define MAX_DAT_DW     `MAX_DW
`define log2_MAX_DAT_DW `log2_MAX_DW
`define MAX_FP_DW  (16+4)
`define Tb 1

//////////////////////  Tout 档位(EL_ 私有标志 + 继承桥)  ///////////////////////
// 继承桥(只给了全局 TOUT_T* 时定义同档的 EL_TOUT_T*)在 common/acc_tier_flags.vh,平铺顶层也读它。
`include "acc_tier_flags.vh"

`ifdef EL_TOUT_T4
    `define Tout 4
`elsif EL_TOUT_T16
    `define Tout 16
`elsif EL_TOUT_T32
    `define Tout 32
`else                      // 默认 / EL_TOUT_T8
    `define Tout 8
`endif

`define AXI_DAT_WIDTH (`MAX_DAT_DW*`Tout*`Tb)

//////////////////////  AXI interface  ///////////////////////
`ifndef AXI_BURST_LEN            // 构建期可覆盖(与 MATRIX_defines 同款守卫)
`define AXI_BURST_LEN (128)
`endif
`define log2_AXI_BURST_LEN ($clog2(`AXI_BURST_LEN))

///////////////////////  几何/杂项  ////////////////////////
`define log2_CH 16
`define log2_H 16
`define log2_W `log2_H
`define log2_Matrix_pixel 16
`define log2_Matrix_ch 16

`define Elementwise_credit_cnt 3
`define log2_Elementwise_credit_cnt ($clog2(`Elementwise_credit_cnt))

///////////////////  1D conv & Filter 专区(elem 专属)  ////////////////////
`define CONV1D_MAX_WT_NUM 256
`define log2_CONV1D_MAX_WT_NUM ($clog2(`CONV1D_MAX_WT_NUM))

// 每个权重组(= 权重缓冲的一个字 = MAC 的一次点积)的 tap 数:默认 21;定义 CONV1D_Tin42 则是 42。
// ⚠ CONV1D_Tin42 与 CONV1D_Tin21 是两个独立的开关:filter_s1_cal.v 里各有一段 `ifdef,不是 `else 关系。
//   只定义 CONV1D_Tin42 而不去掉下面的 CONV1D_Tin21,两段同时展开,同名信号 / 实例重复声明,编译不过。
//   没有任何构建脚本打开 CONV1D_Tin42;Tin42 那一段没有被编译验证过。
// `define CONV1D_Tin42
`define CONV1D_Tin21

`ifdef  CONV1D_Tin42
    `define CONV1D_Tin 42
`else
    `define CONV1D_Tin 21
`endif

`define CONV1D_BRAM_WT_WIDTH (`CONV1D_Tin*`MAX_DAT_DW )
// ⚠ 权重缓冲深度(组数)= (MAX_WT_NUM + Tin - 1) >> clog2(Tin)。Tin=21 时 clog2=5,是除以 32 而不是除以 21:
//   默认 256 → 深度 8 → 最多 8 组 × 21 = 168 个 tap(不是 256 个)。filter_shell.v 的参数
//   ELEM_FILTER_WT_DEPTH 用的是同一个式子。整个宏外面没有括号,只在 $clog2( ) 里和当参数默认值时用。
`define CONV1D_WT_DEPTH (`CONV1D_MAX_WT_NUM+`CONV1D_Tin-1)>>($clog2(`CONV1D_Tin))
`define log2_CONV1D_WT_DEPTH $clog2(`CONV1D_WT_DEPTH)

// 行缓冲长度须 >= 单片 normal_in = out_step + 2*(Px+vld_start)。
//   out_step 必须是 Tout 的整数倍(否则写 DMA 的 out_bias 字节地址不落在像素边界上→
//   后续片写歪、输出整体前移 Tout 个样本)。
//   Tout=8 : normal_in=264;Tout=16/32 或 ELEM_OP_T16 混合档 → 288。
//   档位标志用 EL_TOUT_T*(私有);ELEM_OP_T16 混合档标志由生成器外部传入,原样保留。
`ifdef EL_TOUT_T16
    `define CONV1D_LINE_BUF_LEN  (288)
`elsif EL_TOUT_T32
    `define CONV1D_LINE_BUF_LEN  (288)   // 288 = 9*32,既是 16 也是 32 的整数倍
`elsif ELEM_OP_T16
    `define CONV1D_LINE_BUF_LEN  (288)
`else
    `define CONV1D_LINE_BUF_LEN  (264)
`endif
`define log2_CONV1D_LINE_BUF_LEN $clog2(`CONV1D_LINE_BUF_LEN)

// CONV1D_credit_cnt  :Filter S1 结果 FIFO 的深度(filter_s1_top 的 fifo_in),S1 两个 fsm 的 credit 以它为倍数。
// CONV1D_MAX_OUT_NUM :平方累加缓冲 acc25_buf 的深度;S2 的索引 FIFO 深度 = 它 / Tout。
`define CONV1D_credit_cnt 2
`define log2_CONV1D_credit_cnt ($clog2(`CONV1D_credit_cnt))
`define CONV1D_MAX_OUT_NUM 512
`define log2_CONV1D_MAX_OUT_NUM ($clog2(`CONV1D_MAX_OUT_NUM))

// 平方累加 / 峰值检测的个数关系(filter_s2_acc25、filter_s2_cal_a / cal_B / compare 用):
//   Total_Dat_In_Num        平方累加一共吃多少个平方值(数满即停)
//   Square_Num_in_Group     每多少个平方值求和成一组             → 一共 Square_Acc_Group_Num 组
//   Pattern_Num             pattern 个数;每个 pattern 占 Pattern_cycle_in_Group 组
//   Square_Acc_factor       滑窗长度(组);Square_Acc_Num = 每个 pattern 里的滑窗个数(40 - 2 + 1 = 39)
`define Filter_Total_Dat_In_Num 10000
`define Filter_Square_Num_in_Group 25
`define Filter_Square_Acc_Group_Num 400   //10000/25
`define Filter_Pattern_Num 10
`define Filter_Pattern_cycle_in_Group 40    //1000/25
`define Filter_Square_Acc_factor 2
`define Filter_Square_Acc_Num 39

///////////////////  FP16 MAC 21ACC(Filter 用)  ////////////////////
// 等于 common_fp_fp16fp16_mac_21acc_top 里 vld 链的长度(那边的 localparam TOTAL_DELAY = 1 + clog2(21) + 1 = 7),
// filter_s1_cal 用它把 dat_in_vld 延到与 MAC 输出对齐;改 MAC 的流水级数时两处要一起改。
`define FP16FP16_MAC_21ACC_DELAY ($clog2(21)+1+1)
`ifndef FP16FP16_MAC_21ACC_Out_Width_FP20
`ifndef FP16FP16_MAC_21ACC_Out_Width_FP16
    `define FP16FP16_MAC_21ACC_Out_Width_FP20
`endif
`endif

`endif // ELEM_DEFINES_VH
