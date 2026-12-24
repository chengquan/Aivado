//=================================================================
// acc_dbg.vh —— 加速器 RTL 里 ILA 调试探针的【唯一开关】。
//
//   用法:要给一根线挂探针,在声明前写 `ACC_DBG_PROBE(不要再直接写 (* mark_debug="true" *)):
//       `ACC_DBG_PROBE wire [31:0] dbg_something = ...;
//
//   默认:探针【保留】—— `ACC_DBG_PROBE 展开成 (* mark_debug="true" *)。
//         所以不带任何新宏重建现有的 bit,综合器看到的输入与直接写属性相同。
//   出生产 bit:构建时加 -verilog_define ACC_NO_DBG_PROBES,`ACC_DBG_PROBE 展开成空。
//         mark_debug 会强制保留网线、挡住跨层次优化(src/soc/biriscv_soc.v 里 SOC_DBG_PROBES
//         那段注释记着同一件事),去掉之后只为探针而存在的计数器/寄存器也会被综合裁掉。
//
// 为什么默认是「保留」而不是像 SOC_DBG_PROBES 那样默认关:
//   默认关 = 所有 bit 下次重建时网表都变,每一族 bit 都要带 ACC_NO_DBG_PROBES 重建并过板级 golden
//   之后才能把默认翻过来(改下面这一处即可)。
//   已验:CNN 的 build_cnn_from_src 那颗(时序过、ResNet-20 golden 20/20;在这颗上去掉探针
//        几乎没有收益 —— 探针的大头在 matrix)。数据见 docs/archive/RTL清理-板级验证-2026-11-17.md。
//   未验:CNN 的 floor / dw / fuse 变体,以及所有 transformer bit。
//
// 生成器发射的探针(gen_acc_top.py --ila,在 aivado_acc_flat_*.v 里)不归这个开关管:
//   那一批由生成器的命令行选项决定,要去掉就重生成时不带 --ila。
//=================================================================
`ifndef ACC_DBG_PROBE
  `ifdef ACC_NO_DBG_PROBES
    `define ACC_DBG_PROBE
  `else
    `define ACC_DBG_PROBE (* mark_debug="true" *)
  `endif
`endif
