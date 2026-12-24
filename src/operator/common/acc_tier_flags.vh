//=================================================================
// acc_tier_flags.vh —— 逐元素 / 矩阵两个算子的 Tout 档位标志(EL_TOUT_T* / MATRIX_TOUT_T*)的【唯一推导处】。
//
//   只定义档位标志,不定义任何取值宏(没有 `Tout、`AXI_DAT_WIDTH 之类),所以 include 它不会改变别的头给出的值;
//   标志只由命令行上的宏决定(全局 TOUT_T4 / T16 / T32、私有 EL_TOUT_T* / MATRIX_TOUT_T*),
//   RTL 里没有别的地方 `define 这些标志,所以什么时候第一次读到它、结果都一样。带 include guard。
//
//   谁 include 它:ELEM_defines.vh、MATRIX_defines.vh(推导只在这里,两个头不各带一份),
//     平铺顶层 aivado_acc_flat*.v 和 gen_acc_top.py 生成的顶层(它们按这两组标志定 Elem / Matrix 的 M_AXI 位宽)。
//
//   为什么要单独一份(台账第 2 节):平铺顶层用 `ifdef EL_TOUT_T16 / MATRIX_TOUT_T16 定位宽,
//     必须自己 include 推导它们的头。否则只在命令行给全局 TOUT_T16 时,这两个标志要等 ELEM_defines / MATRIX_defines
//     被别的文件读过一次才存在 —— 顶层排在它们前面编译(取决于文件列表顺序)就按 128 位接,核内是 256 位。
//     顶层 include 整个 ELEM_defines / MATRIX_defines 不行:它们会把 `Tout 等同名取值宏改成算子自己的档,
//     混合档的 bit(全局 Tout 8、矩阵 16)里顶层其余部分就跟着变了。
//
//   推导规则:
//     · 给了全局 TOUT_Tn(n = 4 / 16 / 32)、又没给任何一个 EL_TOUT_T* 时,定义 EL_TOUT_Tn;MATRIX_ 同理。
//       私有标志显式给了就以它为准。全局 TOUT_T8 / 不给 = 默认档 8,不定义任何标志。
//=================================================================
`ifndef ACC_TIER_FLAGS_VH
`define ACC_TIER_FLAGS_VH


//////////////////////  矩阵:MATRIX_ 私有标志 + 继承桥  ///////////////////////
`ifdef TOUT_T4
  `ifndef MATRIX_TOUT_T4
  `ifndef MATRIX_TOUT_T8
  `ifndef MATRIX_TOUT_T16
  `ifndef MATRIX_TOUT_T32
    `define MATRIX_TOUT_T4
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TOUT_T16
  `ifndef MATRIX_TOUT_T4
  `ifndef MATRIX_TOUT_T8
  `ifndef MATRIX_TOUT_T16
  `ifndef MATRIX_TOUT_T32
    `define MATRIX_TOUT_T16
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TOUT_T32
  `ifndef MATRIX_TOUT_T4
  `ifndef MATRIX_TOUT_T8
  `ifndef MATRIX_TOUT_T16
  `ifndef MATRIX_TOUT_T32
    `define MATRIX_TOUT_T32
  `endif
  `endif
  `endif
  `endif
`endif

//////////////////////  逐元素:EL_ 私有标志 + 继承桥  ///////////////////////
`ifdef TOUT_T4
  `ifndef EL_TOUT_T4
  `ifndef EL_TOUT_T8
  `ifndef EL_TOUT_T16
  `ifndef EL_TOUT_T32
    `define EL_TOUT_T4
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TOUT_T16
  `ifndef EL_TOUT_T4
  `ifndef EL_TOUT_T8
  `ifndef EL_TOUT_T16
  `ifndef EL_TOUT_T32
    `define EL_TOUT_T16
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TOUT_T32
  `ifndef EL_TOUT_T4
  `ifndef EL_TOUT_T8
  `ifndef EL_TOUT_T16
  `ifndef EL_TOUT_T32
    `define EL_TOUT_T32
  `endif
  `endif
  `endif
  `endif
`endif

`endif // ACC_TIER_FLAGS_VH
