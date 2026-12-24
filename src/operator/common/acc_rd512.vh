// acc_rd512.vh —— 平台 512 位读口(平铺顶层的 dmax_*,板级经 axi_rd_2path 拆到 HP2 / HP3)的总开关 ACC_RD512 的【唯一推导处】。
//   谁要用这条读口就开自己的宏,这里推出 ACC_RD512;端口、SoC 的穿线、板级的拆路都只看 ACC_RD512:
//     ACC_MX_RD512       MX 算子的读口(mx_shell 的 RD_DW = 512)
//     ACC_GEMM_WT_RD512  矩阵组 GEMM 的宽装载(F2W + FP16 权重一拍两行,见 group/matrix/MATRIX_defines.vh 的 GEMM_WT_RD_DW)
//     ACC_CONV_WT_RD512  INT8 卷积(convint8)的权重装载 512 位:这里再推出 CONV_WT_RD_DW = 512(conv_shell 的 WT_RD_DW,
//                        M_AXI_WT_* 接 dmax_*)。DSE / 导出写的是 ACC_RD512 + CONV_WT_RD_DW=512(models/platform_rd.json),效果相同。
//                        只在生成的平铺顶层(gen_acc_top.py,CNN bit 用的 aivado_acc_flat_pc.v)里接,手写的 aivado_acc_flat.v 不接
//   MX 和 GEMM 两个都开时平铺顶层用 axi_rd_arb2_rr 在两家之间按突发轮流(在手写顶层里;卷积和它们不在同一份顶层)。
//   都不开时什么都不定义,交付的 bit 不受影响。
`ifndef ACC_RD512_VH
`define ACC_RD512_VH
`ifdef ACC_MX_RD512
  `ifndef ACC_RD512
    `define ACC_RD512
  `endif
`endif
`ifdef ACC_GEMM_WT_RD512
  `ifndef ACC_RD512
    `define ACC_RD512
  `endif
`endif
`ifdef ACC_CONV_WT_RD512
  `ifndef ACC_RD512
    `define ACC_RD512
  `endif
  `ifndef CONV_WT_RD_DW
    `define CONV_WT_RD_DW 512
  `endif
`endif
`endif
