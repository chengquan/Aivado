//=================================================================
// POOL_defines.vh —— ops/pool(INT8 空间池化)的【私有】宏,全部带 POOL_ 前缀,与 TOP_defines 的全局宏互不影响。
//
//   谁 include:ops/pool 下的每个 .v;
//               平铺顶层 aivado_acc_flat*.v 也 include(用 `POOL_AXI_DAT_WIDTH 定 pool_shell 数据口的宽度)。
//   没有 include guard:同一编译单元里会被重复 include,每次展开的值相同。
//
//   能改变行为的只有这些:
//     +define+POOL_T8 / POOL_T16 / POOL_T32   选 `POOL_Tout = 8 / 16 / 32(每拍并行的通道数);都不给 = 16
//     `POOL_AXI_BURST_LEN(16)                   一个 burst 的最大拍数;1D / 2D ping-pong 缓冲深度、读 MCIF 的 credit 都由它导出(pool_shell 传给公共 mcif_rd_1r)
//     `POOL_log2_CH / _H / _W / _K / _S / _P      CSR 字段与各计数器的位宽
//   ops/pool 的 RTL 实际用到的宏:POOL_Tout、POOL_log2Tout、POOL_MAX_DAT_DW、POOL_MAX_DW、
//     (POOL_AXI_DAT_WIDTH 在 ops/pool 里只出现在注释中,真正用它的是平铺顶层)
//     POOL_AXI_BURST_LEN、POOL_log2AXI_BURST_LEN、POOL_log2_CH / H / W / K / S / P、
//     POOL_1D_DAT_IN_DEP、POOL_2D_DAT_IN_DEP 及各自的 log2、POOL_MCIF_RD_CREDIT_NUM、POOL_log2MCIF_RD_CREDIT_NUM。
//   其余的宏(BRAM / DisRAM / WT / BN / MAC / CACC / FSM_CREDIT / Systolic …)在 ops/pool 的 RTL 里没有使用者。
//
// ⚠ `POOL_Multi_Precision、`POOL_Multi_Approx_Precision 没有任何文件或构建脚本定义(下面两行 `define 是注释掉的)。
//   后者在 pool_2d_calculation.v 里被 `ifdef 测试,所以那里的 `ifdef 分支不参与编译。
// ⚠ `POOL_2D_DAT_IN_DEP 的宏体(`POOL_AXI_BURST_LEN*2)没有加括号,用进表达式时要自己留意优先级。
//=================================================================
`define POOL_DDR_WIDTH 32

`define POOL_log2_CH 16
`define POOL_log2_H 12
`define POOL_log2_W `POOL_log2_H
`define POOL_log2_P 4
`define POOL_log2_S 4
`define POOL_log2_K 4

`define POOL_Column_Systolic_MAC   // 只门控本文件里的 POOL_Systolic_Delay、POOL_FSM_CREDIT_NUM 两组宏(ops/pool 的 RTL 不用它们)
// `define POOL_Multi_Precision

`ifndef POOL_Multi_Precision
// `define POOL_Multi_Approx_Precision
`define POOL_Single_8b_Precision
`endif

`ifdef POOL_Multi_Approx_Precision
// `define STD_MODE
// `define HAS_ENCODER
`endif


`define POOL_base_Tin 16              //Parallel factor of CH_in
`define POOL_base_log2Tin 4
// pool 阵列并行度 Tout:用 pool【私有】宏 +define+POOL_T{8,16,32} 切档,**不能**复用全局
//   TOUT_T*(那会把整个 SoC `Tout 改掉)。pool 私有 POOL_ 命名空间,只动 POOL_Tout。默认=16 与原版一致。
//   注意:tb_soc_pool 编译必须带 +define+ACC_TOP_5OP(build.sh 已带)否则 acc_4op_top 无 Pool→挂死。
`ifdef POOL_T8
`define POOL_Tout 8
`define POOL_log2Tout 3
`elsif POOL_T32
`define POOL_Tout 32
`define POOL_log2Tout 5
`elsif POOL_T16
`define POOL_Tout 16
`define POOL_log2Tout 4
`else
`define POOL_Tout 16                  //Parallel factor of CH_out
`define POOL_log2Tout 4
`endif

`define POOL_Tw   1                  //Weight data reuse of each systolic block
`define POOL_log2Tw   0


`define POOL_Max_Tin (`POOL_base_Tin*`POOL_MAX_DAT_DW)        // 1 is for the 1bit base
`define POOL_Max_log2Tin (`POOL_base_log2Tin+`POOL_MAX_log2DAT_DW)

`define POOL_MAX_DW    8                 // datawidth
`define POOL_MAX_log2DW   3

`define POOL_MAX_DAT_DW `POOL_MAX_DW
`define POOL_MAX_log2DAT_DW `POOL_MAX_log2DW
`define POOL_AXI_DAT_WIDTH (`POOL_MAX_DAT_DW *`POOL_Tout)

`define POOL_MAX_WT_DW `POOL_MAX_DW
`define POOL_MAX_log2WT_DW `POOL_MAX_log2DW

`define POOL_MAX_BN_DW `POOL_MAX_DAT_DW
`define POOL_MAX_log2BN_DW `POOL_MAX_log2DAT_DW

////////////////////Define the on chip BUF   4Mb
`define POOL_log2BRAM_DEPTH (21-`POOL_base_log2Tin-`POOL_MAX_log2DAT_DW-`POOL_log2BRAM_NUM)
`define POOL_BRAM_NUM 2
`define POOL_log2BRAM_NUM 1


// Todo: revised by chengquan
`define POOL_BUF_DAT_RD_LATENCY 2

`ifdef POOL_Column_Systolic_MAC
    `define POOL_Systolic_Delay (`POOL_Tout)
`else
    `define POOL_Systolic_Delay 0
`endif

`ifdef POOL_Multi_Approx_Precision
    `define POOL_Add_Tree_Delay (`POOL_base_log2Tin-2)
`elsif POOL_Single_8b_Precision
    `define POOL_Add_Tree_Delay (`POOL_base_log2Tin-2)
`else
    `define POOL_Add_Tree_Delay (`POOL_base_log2Tin+1)
`endif

`define POOL_MAC_LATENCY (`POOL_Add_Tree_Delay + `POOL_Systolic_Delay)
`define POOL_CACC_LATENCY 2



//////////////////////define on the sys buf   author: chengquan
// DisRAM = distributed_RAM


`define POOL_DisRAM_NUM `POOL_Tout/`POOL_Tw
`define POOL_log2DisRAM_DEPTH (21-`POOL_base_log2Tin-`POOL_MAX_log2WT_DW-`POOL_log2DisRAM_NUM)


`define POOL_log2DisRAM_NUM (`POOL_log2Tout-`POOL_log2Tw)

///////////////////// AXI BUS
// revised by chengquan
`define POOL_AXI_BURST_LEN 16
`define POOL_log2AXI_BURST_LEN 4

///////////////////Credit of the FSM->ACC buf vld
`ifdef  POOL_Column_Systolic_MAC
    `define POOL_FSM_CREDIT_NUM   (`POOL_Tout+1)    //it means how many feature pixels there are in the conv_stripe
    `define POOL_log2FSM_CREDIT_NUM (`POOL_log2Tout+1)
`else
    `define POOL_FSM_CREDIT_NUM   `POOL_Tout            //it means how many feature pixels there are in the conv_stripe
    `define POOL_log2FSM_CREDIT_NUM `POOL_log2Tout
`endif

`define POOL_1D_DAT_IN_DEP `POOL_AXI_BURST_LEN
`define POOL_log2_1D_DAT_IN_DEP (`POOL_log2AXI_BURST_LEN)
`define POOL_2D_DAT_IN_DEP `POOL_AXI_BURST_LEN*2   // ⚠ 宏体没有括号
`define POOL_log2_2D_DAT_IN_DEP (`POOL_log2AXI_BURST_LEN+1)

`define POOL_MCIF_RD_CREDIT_NUM `POOL_AXI_BURST_LEN
`define POOL_log2MCIF_RD_CREDIT_NUM   `POOL_log2AXI_BURST_LEN
