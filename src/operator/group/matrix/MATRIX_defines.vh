//=================================================================
// MATRIX_defines.vh —— Matrix(softmax/LN/chpool/mvm)算子私有宏(自包含)。
//   matrix 需的全局宏在本头里定义(与 TOP_defines.vh 同名同值),GEMM 专属的宏也在这里,
//   group/matrix 不 include TOP_defines → 与全局/其它算子解耦。
//   Tout 档位用 MATRIX_ 私有标志(MATRIX_TOUT_T*)+继承桥(外部传全局 TOUT_T* 自动同档,
//   显式 MX_ 优先);matrix 无 Tin(MVM 锁死 Tin=Tout)、无 MULTI_WT_BUF。
//=================================================================
`ifndef MATRIX_DEFINES_VH
`define MATRIX_DEFINES_VH

`define ACC_SRAM_AW 20

/////////////////////  DATA WIDTH 基础  //////////////////////
`define MAX_DW        16
`define log2_MAX_DW    ($clog2(`MAX_DW))
`define MAX_DAT_DW     `MAX_DW
`define log2_MAX_DAT_DW `log2_MAX_DW
`define MAX_FP_DW  (16+4)
`define MAX_Matrix_FP_DW  (16+4)
`define MAX_BN_DW     16
`define log2_MAX_BN_DW ($clog2(`MAX_BN_DW))
`define WT_quant_scale_DW 16
`define Tb 1

//////////////////////  Tout 档位(MATRIX_ 私有标志 + 继承桥)  ///////////////////////
// 别名 MX_TOUT_T* 和继承桥(只给了全局 TOUT_T* 时定义同档的 MATRIX_TOUT_T*)在 common/acc_tier_flags.vh,
//   平铺顶层也读它。
`include "acc_tier_flags.vh"

`ifdef MATRIX_TOUT_T4
    `define Tout 4
`elsif MATRIX_TOUT_T16
    `define Tout 16
`elsif MATRIX_TOUT_T32
    `define Tout 32
`else                      // 默认 / MATRIX_TOUT_T8
    `define Tout 8
`endif
`define log2_Tout ($clog2(`Tout))

// GEMM 的 MX 档的阵列行数(一遍权重流同时服务几个 token);1 = 一排 64 路(默认)。
//   build_llm_mx*.tcl 用 MX_ROWS=<n> 覆盖。
`ifndef MX_ROWS
    `define MX_ROWS 1
`endif
// GEMM 的 MX 档的激活缓存容量 = 一行权重 K 的上限(2 的幂,2048 .. 32768);默认 8192。
//   DSE 在层表里有更长的行时导出 MX_KMAX=<n>(models/dse_to_build.py pick_mx_kmax)。
`ifndef MX_KMAX
    `define MX_KMAX 8192
`endif
// GEMM 的 MX 档一拍读几位:256(交付),或 512(两个 256 位半拍各进一份 mx_core_mac;
//   读口要接一条 512 位的权重通路,见 docs/rtl-cleanup/2026-12-09-MX-lane.md)。
`ifndef MX_RD_DW
    `define MX_RD_DW 256
`endif

`define AXI_DAT_WIDTH (`MAX_DAT_DW*`Tout*`Tb)

// matrix 私有对外位宽宏(供 aivado_acc_flat 顶层用,不受全局 `Tout 污染):
//   顶层 include TOP_defines(全局 Tout=8)但接 matrix 算子时,若用全局 `AXI_DAT_WIDTH=128
//   而 matrix 内部 MATRIX_TOUT_T16→256 → 写命令包 295bit 被截到 167bit → LN 挂死。
//   故独立算出 matrix 档位宽,名字区别于 `AXI_DAT_WIDTH 避免 include 顺序冲突。
`ifdef MATRIX_TOUT_T4
    `define MATRIX_TOUT_VAL 4
`elsif MATRIX_TOUT_T16
    `define MATRIX_TOUT_VAL 16
`elsif MATRIX_TOUT_T32
    `define MATRIX_TOUT_VAL 32
`elsif TOUT_T4
    `define MATRIX_TOUT_VAL 4       // 无 per-op 档时跟随全局档(三方同配 by construction;
`elsif TOUT_T16
    `define MATRIX_TOUT_VAL 16      //   只传全局 TOUT_T* 时 AXI 口也按同档算,否则口宽 128、包 297 位截断 tag → 写死锁;
`elsif TOUT_T32
    `define MATRIX_TOUT_VAL 32      //   显式 MATRIX_TOUT_T* 仍最高优先)
`else
    `define MATRIX_TOUT_VAL 8
`endif
`define MATRIX_AXI_DAT_WIDTH (`MAX_DAT_DW*`MATRIX_TOUT_VAL*`Tb)

//////////////////////  AXI interface  ///////////////////////
`ifndef AXI_BURST_LEN            // 构建期可覆盖(+define+AXI_BURST_LEN=32):
`define AXI_BURST_LEN (128)      //   ZCU102 带宽档默认 128;Genesys 写路 128 拍未板验时可回 32
`endif
`define log2_AXI_BURST_LEN ($clog2(`AXI_BURST_LEN))
`define WT_AXI_BURST_LEN (`AXI_BURST_LEN)
`define log2_WT_AXI_BURST_LEN ($clog2(`WT_AXI_BURST_LEN))

///////////////////////  几何  ////////////////////////
`define log2_CH 16
`define log2_H 16
`define log2_W `log2_H
`define log2_Matrix_pixel 16
`define log2_Matrix_ch 16

///////////////////  Softmax 专区  ////////////////////
`define AXI_BURST_LEN_SOFTMAX `AXI_BURST_LEN
`define log2_AXI_BURST_LEN_SOFTMAX ($clog2(`AXI_BURST_LEN_SOFTMAX))
// Softmax_delay:softmax_top 输出 FIFO 的深度,也是 softmax_dat2buf 里 credit 的初值。
`define Softmax_delay 5
`define Softmax_DW 20

///////////////////  LayerNorm 专区  ////////////////////
`define Sqrt_delay 5
`define LN_stage1_delay (`Sqrt_delay+2)
`define LN_cal_delay 5
`define LN_credit_cnt (`LN_cal_delay+3)//3 is for backup

// COMP_DELAY1:Softmax 比较树(common_fp_fp16_argmax_tree)每一级是否打拍,一个字符对应一级,"1" = 打一拍。
`define COMP_DELAY1 "1111111" //`log2_Tout

///////////////////  GEMM 专区(矩阵专属)  ////////////////////
// 权重缓存总 bit 预算 log2:默认 16(=8KB,Tout16 深度 256 行)。
//   +define+s_WT_BUF_LOG2BITS=17 → 16KB,Tout16 深度 512 行(KV decode 长序列 Lp>256 时 AV 需要,否则挂死)。
//   不加 define = 16。matrix_group 的参数 MATRIX_S_WT_BUF_LOG2BITS 默认值用此宏。
`ifndef s_WT_BUF_LOG2BITS
`define s_WT_BUF_LOG2BITS 16
`endif
`define s_MAX_WT_DW 16
`define s_DAT_BRAM_NUM 1
`define s_log2_DAT_BRAM_NUM ($clog2(`s_DAT_BRAM_NUM))
`define s_WT_BRAM_NUM 1
`define s_log2_WT_BRAM_NUM ($clog2(`s_WT_BRAM_NUM))
`define s_BUF_ADDR_LATENCY 3
`define s_TOTAL_BUF_RD_LATENCY (`s_BUF_ADDR_LATENCY+1)
`define s_DSP_Delay 1
`define s_CACC_LATENCY 2
// GEMM 权重装载的收数宽度(位):= 一行(Tout 个 FP16,Tout 16 时 256)= 一拍收 B 的一行(交付);= 两行 = 一拍收两行
//   (F2W 的 FP16 权重走平台的宽读口,WT BUF 两个 bank 同拍各写一行、同拍各读一行,阵列一拍装两行)。
//   只有 F2W + FP16、且权重基址 / 组步长 / 批步长按宽拍对齐的 op 用宽读口;TRP、INT4、bias、不对齐的 op 照旧走一行宽的读口 1。
//   ACC_GEMM_WT_RD512 打开平台一侧的通路(matrix_mcif 的读口 2 → 平铺顶层 dmax_*(ACC_RD512)→ axi_rd_2path → HP2 / HP3),
//   并把这里设成两行;Tout 16 时正好 512 位(名字由来)。Tout 32 的一行已经是 512 位,不需要也不支持(平铺顶层报错)。
`ifndef GEMM_WT_RD_DW
`ifdef ACC_GEMM_WT_RD512
    `define GEMM_WT_RD_DW (2*`s_MAX_WT_DW*`MATRIX_TOUT_VAL)
`else
    `define GEMM_WT_RD_DW (`s_MAX_WT_DW*`MATRIX_TOUT_VAL)
`endif
`endif

// GEMM 多 head 的权重预取:本 head 的读命令发完后先发下一个 head 的前 GEMM_WT_PREFETCH 条(0 / 1 / 2;0 = 不预取,交付)。
//   省掉每个 head 起跑时的一个读往返(gemm_dma_wt_f2w.v 第 1 段)。不是 0 时网表变化,所以是参数,不进交付 bit。
`ifndef GEMM_WT_PREFETCH
    `define GEMM_WT_PREFETCH 0
`endif

///////////////////  权重格式掩码(B6:逐算子构建期精度)  ////////////////////
// 编进来的权重格式,位号见 common/fmt/acc_fmt.vh。构建时用 -verilog_define <宏>=16'h.... 改;不给就是交付的那一组。
//   两处默认值和 gui/ops_builtin.json 的 formats.<算子>.default、scripts/csr/specs/<算子>.json 的 fmt_set 要一致
//   (scripts/check_fmt_decl.py 核对)。壳的参数 WT_FMT_SET 默认取这里,超出壳的 WT_FMT_SUPPORTED 时展开就报错。
`ifndef GEMM_WT_FMT_SET
`define GEMM_WT_FMT_SET 16'h0005   // gemm:INT4 | FP16
`endif
`ifndef MX_WT_FMT_SET
`define MX_WT_FMT_SET 16'h1080     // GEMM 的 MX 档:MXINT8 | MXFP4
`endif

`endif // MATRIX_DEFINES_VH
