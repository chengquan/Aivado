//=================================================================
// TOP_defines.vh —— 加速器的全局宏。
//   谁 include 它:common 下的积木(fp 浮点库、mcif、misc、axi)、
//   平铺顶层 aivado_acc_flat*.v、src/soc/soc.v 和几个 tb。
//   各算子内部用的是自己的头(CONV_FP16_defines / ELEM_defines / MATRIX_defines /
//   CONV_INT8_defines / POOL_defines .vh)。
//
// 本文件没有 include guard:每 include 一次,下面的宏就按【当时】的档位标志重新定义一遍。
//
//=== 宏的分类 ===
// 1) 全局档位开关 —— 构建时在命令行给,本文件只读它们、不定义它们:
//      TIN_T8 / TIN_T32 / TIN_T64    → `base_Tin = 8 / 32 / 64(都不给 = 16)
//      TOUT_T4 / TOUT_T16 / TOUT_T32 → `Tout     = 4 / 16 / 32(都不给 = 8)
//      AXI_BURST_LEN=<n>             → 覆盖默认的 128(这里带 `ifndef 守卫)
//      MCIF_CREDIT_2X                → MCIF 读 credit 上限从 1 个突发变成 2 个
//      T22NM                         → 流片用的 SRAM 硬宏(这里是注释掉的,见下一段)
// 2) 由上面派生的 —— 不要单独改:
//      `log2_base_Tin、`log2_AXI_BURST_LEN、`MCIF_RD_CREDIT_NUM、`log2_MCIF_CREDIT_NUM、
//      `AXI_DAT_WIDTH = `MAX_DAT_DW * `Tout * `Tb(算子侧 AXI 数据位宽)、
//      `log2_W、`log2_other。
// 3) 固定常数:`Tb(1)、`MAX_DW / `MAX_DAT_DW(16)、`MAX_WT_DW(4)、
//      `MAX_DW2(20,不是 2*MAX_DW)、`MAX_BN_DW(16)、
//      `log2_CH / _H / _KyKx / _P / _S / _K / _scale(各配置字段的位宽)。
// 4) 给 common/fp 浮点库选流水级数 / 输出格式的开关和常数(文件后半):
//      `Mode_C_delay2、`*_BUF_ADD_OUT、`*_ADD_R_DW、`*_Out_Width_FP20。
//      旁边注释掉的 `define 是另一档的写法(fp 里有对应的 `ifdef 分支),不是废代码。
//
// ⚠ 这里的很多名字在算子头里还有一份同名定义(Tout、base_Tin、AXI_DAT_WIDTH、AXI_BURST_LEN、
//   Tb、MAX_DW、MAX_DAT_DW、MAX_BN_DW、log2_CH … )。定义文本相同,生效值却可以不同:
//   · `Tout / `base_Tin(以及由它们派生的 `AXI_DAT_WIDTH 等):本文件只看全局标志 TOUT_T* / TIN_T*;
//     算子头看各自的私有标志(CONV_FP16 看 CV_*,ELEM 看 EL_*,MATRIX 看 MX_*,CONV_INT8 看 CI8_*;
//     没给私有标志时才继承全局的)。只传私有标志、不传全局标志时,两边的值就不一样。
//     算子头有 include guard 而本文件没有,所以在「宏跨文件延续」的编译方式下,
//     一个文件看到的 `Tout 取决于排在它前面、最后生效的是哪个头。
//   · `AXI_BURST_LEN:本文件、ELEM、MATRIX 的定义带 `ifndef 守卫;CONV_FP16 和 CONV_INT8 的头不带,
//     会把命令行给的值无条件改回 128。
//   · 因此,本目录下有几个文件(common_misc_center_buf、generate_*_shift、common_mcif_rr_arb4、common_mcif_arb_comb4、
//     common_axi_lite_xbar_1ton)虽然一个宏都不用也 include 了本文件 —— 拿掉那一行会改变宏被重新定义的
//     位置,影响的是排在后面编译的文件,不能只看它们自己。
//   scripts/check_axi_param_consistency.py 守的就是这一类不一致。
//=================================================================

// T22NM selects the tapeout SRAM macro variant (tpsram_* hard cells).
// Left undefined for behavioral simulation, which selects the common_misc_center_buf /
// reg-array fallback models instead. Re-enable for tapeout / real macros.
// `define T22NM


///////////////////     Parallelism    ////////////////////
// 输入并行度 base_Tin(内积长度 = 一次算多少输入通道)可外部 +define+ 编译期分档,
//   机制与 Tout 的 TOUT_T* 完全对称:不传任何标志 → base_Tin=16(默认档);
//   GUI 导出按档位传 +define+TIN_T8 / TIN_T16 / TIN_T32 之一。
//   约束:base_Tin 必须 >= Tout 且整除关系合理(base_Tin/Tout 比值用于数据通路分组);
//   conv_post_pack 当前写死比值=2,故 Tin≠2*Tout 的组合需先参数化 conv_post_pack(见交接 §3.2)。
`ifdef TIN_T8
    `define base_Tin 8
`elsif TIN_T32
    `define base_Tin 32
`elsif TIN_T64
    `define base_Tin 64      // Tin=64:仅当 Tout=32 时合法(base_Tin<=2*Tout);conv_post_pack 比值=2 原生点
`else                      // 默认 / TIN_T16
    `define base_Tin 16
`endif
`define log2_base_Tin ($clog2(`base_Tin))


// 阵列并行度 Tout 可外部 +define+ 编译期分档(Verilog 预处理器不支持算术 `if,故用档位标志宏):
//   不传任何标志 → 默认 Tout=8;
//   GUI 导出按档位传 +define+TOUT_T4 / TOUT_T8 / TOUT_T16 / TOUT_T32 之一,生成对应规模阵列+缓存。
//   约束:MAX_AXI_DW(512) >= Tout*MAX_DW(16) → Tout<=32;Tn=Tout/2(保持比例,见下)。
//   另:base_Tin <= 2*Tout(权重缓存 WT_BRAM_NUM=2*Tout/base_Tin>=1,见 CONV_INT8_defines)。
`ifdef TOUT_T4
    `define Tout 4
`elsif TOUT_T16
    `define Tout 16
`elsif TOUT_T32
    `define Tout 32
`else                      // 默认 / TOUT_T8
    `define Tout 8
`endif

`define Tb 1


///////////////////   AXI interface    ////////////////////

// 长 burst 32→128 拍(4KB@256bit):单笔在途下把 AR→R 往返 L=62 摊到 128 拍 → 效率 34%→~67% → 深层 ~2×。
//   命令路径/ARLEN 宽 = log2_AXI_BURST_LEN,必须一起到 7 位才不截断。写通道条带受限不受影响(安全),读走 4KB splitter。
`ifndef AXI_BURST_LEN            // 构建期可覆盖(+define+AXI_BURST_LEN=32):无守卫时 CLI=32 被此处改回 128!
`define AXI_BURST_LEN (128)
`endif
`define log2_AXI_BURST_LEN ($clog2(`AXI_BURST_LEN))
// per-app credit(单一源):CNN 单笔在途用 1×(默认,已 byte-exact 板验);LLM/ViT/DeiT 用 2×
//   (部署真相 = 2*AXI_BURST_LEN,mcif_rd_2r 的 port*_rd_credit_cnt 需 9 位)。build 侧定义 MCIF_CREDIT_2X 切换。
//   这两个宏只给 mcif_rd_1r / 2r / 4r 用:`MCIF_RD_CREDIT_NUM 是每个读口 credit 计数器的上限和复位值,
//   计数器宽 [`log2_MCIF_CREDIT_NUM:0]。(log2 那个名字里没有 RD_,指的是同一个东西。)
`ifdef MCIF_CREDIT_2X
`define MCIF_RD_CREDIT_NUM (2*`AXI_BURST_LEN)
`define log2_MCIF_CREDIT_NUM (`log2_AXI_BURST_LEN+1)
`else
`define MCIF_RD_CREDIT_NUM `AXI_BURST_LEN
`define log2_MCIF_CREDIT_NUM `log2_AXI_BURST_LEN
`endif


///////////////////     DATA WIDTH    ////////////////////
`define MAX_DW        16

`define MAX_DAT_DW     `MAX_DW
`define AXI_DAT_WIDTH (`MAX_DAT_DW*`Tout*`Tb)

`define MAX_WT_DW 4


`define FP16INT4_MAC_BUF_ADD_OUT "1111110"
// `define FP16INT4_MAC_Out_Width_FP16
`define Mode_C_delay2
// `define Mode_B_delay1
// `define Mode_A_delay0

// (下面注释掉的 `ifdef FP16INT4_mac_auto_expcompare / `else:这个开关在仓库里已经没有任何读者,
//   生效的只有 `FP16INT4_MAC_ADD_R_DW 5 这一行。)
// `ifdef FP16INT4_mac_auto_expcompare
`define FP16INT4_MAC_ADD_R_DW 5
// `else
//    `define FP16INT4_MAC_ADD_R_DW 15
// `endif
// ⚠ 名字像「2×MAX_DW」,实际值是 20 = 数据 16 + 权重 4(行尾注释里的 MAX_DAT_DW+MAX_WT_DW),而且是写死的字面量。
`define MAX_DW2   20//(`MAX_DAT_DW+`MAX_WT_DW)     // for example: multiply=datawidth*2, 


`define MAX_BN_DW     16  //`MAX_DAT_DW


///////////////////   Conv and Matmul  ////////////////////
`define log2_CH 16
`define log2_H 16
`define log2_W `log2_H
`define log2_KyKx 12
`define log2_other (`log2_CH-`log2_base_Tin-4)
`define log2_P 8
`define log2_S 8
`define log2_K 8
`define log2_scale 6      //[5:0], [5]for sign, [4:0]for shift value, always positive 


///////////////////   Transformer   ////////////////////


`define Tout_ACC_Out_Width_FP20
`define Tout_ACC_BUF_ADD_OUT "111110"
`define Tout_SQUARE_ACC_BUF_ADD_OUT "111110"


///////////////////  FP16*FP16 Tout_ACC delay  ////////////////////
`define FP16FP16_MAC_BUF_ADD_OUT "111110"
`define FP16FP16_MAC_ADD_R_DW 5
// `define FP16FP16_MAC_Out_Width_FP16
`define FP16FP16_MAC_Out_Width_FP20


///////////////////  FP20*FP20 ToutACC delay  ////////////////////
`define Tout_ACC_ADD_R_DW 5 //FP20

///////////////////  FP16*FP16 21ACC delay  ////////////////////
`define FP16FP16_MAC_21ACC_ADD_R_DW 5
// `define FP16FP16_MAC_21ACC_Out_Width_FP16
`define FP16FP16_MAC_21ACC_Out_Width_FP20
