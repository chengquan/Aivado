//=================================================================
// CONV_defines.vh —— 卷积算子(ops/conv 下全部文件)的宏。INT8 档和 FP16×INT4 档共用这一份。
//
//   谁 include:ops/conv 下全部 .v;还有 ops/dw、ops/convdw、平铺顶层(它们用 `Tout / `base_Tin / `I8_AXI_DAT_WIDTH)。
//   模块里不直接读档位宏:每个实例的 TOUT / TIN / 位宽都是 conv_shell → conv_top → 子模块逐级传的参数,
//   这里的宏只给壳的参数当默认值(两档可以同时编在一个工程里,宏是全局的,不能拿来区分实例)。
//   本文件不 include TOP_defines.vh。按顺序:
//     1. include guard 之外:AXI_BURST_LEN 一族 —— 每次 include 都重新定义(原因见下面「AXI_BURST_LEN 放在 guard 之外」那一段)。
//     2. 两档各自的档位:INT8 档看 CI8_TOUT_T* / CI8_TIN_T*,FP 档看 CV_TOUT_T* / CV_TIN_T*;
//        只给了全局 TOUT_T* / TIN_T* 时两档都翻译成同档,显式给了私有标志则私有优先。
//        结果:CONV_I8_TOUT / CONV_I8_TIN / CONV_FP_TOUT / CONV_FP_TIN(数字,conv_shell 的默认值)。
//        全局 `Tout / `base_Tin 取 INT8 档的值(别的算子和平铺顶层读它们)。
//     3. 从 TOP_defines.vh 原样抄来的同名宏:位宽基础、Tb、log2_CH/H/W/K/P/S、激活 BRAM、读延迟、MAC 延迟、BN FIFO。
//     4. I8_ 前缀的宏:INT8 档专用件(累加、重量化、输出打包)和平铺顶层用。
//   MULTI_WT_BUF:除 CI8_TOUT_T4 外都定义(决定 DMA → BUF 权重写口的宽度,两档共用)。
//=================================================================
// AXI_BURST_LEN 放在 guard 之外:AXI_BURST_LEN 及派生宏放在 include guard 之外,使每次 `include
//   "CONV_defines.vh" 都【重新断言】128(与无 guard 的 TOP_defines 行为一致)。否则本文件被
//   guard 跳过时,op_convint8 数据通路会继承其它算子(op_conv/elem/matrix=32)泄漏进全局宏的值 →
//   wrapper 端口 log2=5 而共享 mcif(走 TOP_defines)=7,ARLEN 位宽不匹配、burst 被悄悄截回 32 拍。
//   放 guard 外 → 每个 convint8 模块在自己顶部 include 时都拿到 128 → 全链一致 7 位。
`define AXI_BURST_LEN (128)
`define log2_AXI_BURST_LEN ($clog2(`AXI_BURST_LEN))
`define WT_AXI_BURST_LEN (`AXI_BURST_LEN)
`define log2_WT_AXI_BURST_LEN ($clog2(`WT_AXI_BURST_LEN))

`ifndef CONV_DEFINES_VH
`define CONV_DEFINES_VH


`define ACC_SRAM_AW 20

/////////////////////  DATA WIDTH 基础  //////////////////////
`define MAX_DW        16
`define log2_MAX_DW    ($clog2(`MAX_DW))

`define MAX_DAT_DW     `MAX_DW
`define log2_MAX_DAT_DW `log2_MAX_DW

`define MAX_BN_DW     16  //`MAX_DAT_DW
`define log2_MAX_BN_DW ($clog2(`MAX_BN_DW))

`define Tb 1                       // 各模块里 for(b<Tb) / split[b] 的并行份数,恒为 1

//////////////////////  Parallelism 档位(CI8_ 私有标志)  ///////////////////////
// 档位继承桥:默认【跟随全局档标志】(外部传 +define+TOUT_T16 时 convint8 自动同档,
//   全 SoC 统一档、tb 无需改);但若外部显式传 CI8_ 私有标志,则优先走私有(单独切
//   convint8 档不影响别的算子)。这只是【读】外部编译标志,不 include/依赖任何全局宏定义,
//   故仍满足"不依赖 TOP_defines"。私有标志显式时不看全局(私有优先)。
// 无私有 Tout 标志时,逐个把全局 Tout 档标志翻译成私有(每块独立 ifdef,不嵌套,避免
//   单行 ifdef/endif 在部分 verilator 版本下解析异常)。私有标志显式时这些 ifdef 不命中→私有优先。
`ifdef TOUT_T4
  `ifndef CI8_TOUT_T4
  `ifndef CI8_TOUT_T8
  `ifndef CI8_TOUT_T16
  `ifndef CI8_TOUT_T32
    `define CI8_TOUT_T4
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TOUT_T16
  `ifndef CI8_TOUT_T4
  `ifndef CI8_TOUT_T8
  `ifndef CI8_TOUT_T16
  `ifndef CI8_TOUT_T32
    `define CI8_TOUT_T16
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TOUT_T32
  `ifndef CI8_TOUT_T4
  `ifndef CI8_TOUT_T8
  `ifndef CI8_TOUT_T16
  `ifndef CI8_TOUT_T32
    `define CI8_TOUT_T32
  `endif
  `endif
  `endif
  `endif
`endif
// ⚠ TIN_T8 / TIN_T32 这两段不检查 CI8_TIN_T64(下面 TIN_T64 那段四个都查):
//   同时给了 CI8_TIN_T64 和全局 TIN_T8(或 TIN_T32)时,两个 CI8_TIN 宏都会被定义,
//   `base_Tin 按下面 ifdef / elsif 的先后取 T8 > T32 > T64。没有哪个构建脚本这样组合,未验证。
`ifdef TIN_T8
  `ifndef CI8_TIN_T8
  `ifndef CI8_TIN_T16
  `ifndef CI8_TIN_T32
    `define CI8_TIN_T8
  `endif
  `endif
  `endif
`endif
`ifdef TIN_T32
  `ifndef CI8_TIN_T8
  `ifndef CI8_TIN_T16
  `ifndef CI8_TIN_T32
    `define CI8_TIN_T32
  `endif
  `endif
  `endif
`endif
`ifdef TIN_T64
  `ifndef CI8_TIN_T8
  `ifndef CI8_TIN_T16
  `ifndef CI8_TIN_T32
  `ifndef CI8_TIN_T64
    `define CI8_TIN_T64
  `endif
  `endif
  `endif
  `endif
`endif

`ifdef CI8_TIN_T8
    `define base_Tin 8
    `define CONV_I8_TIN 8
`elsif CI8_TIN_T32
    `define base_Tin 32
    `define CONV_I8_TIN 32
`elsif CI8_TIN_T64
    `define base_Tin 64      // 64×32 = Tin=2·Tout(架构上限, ratio-2 原生点)
    `define CONV_I8_TIN 64
`else                      // 默认 / CI8_TIN_T16
    `define base_Tin 16
    `define CONV_I8_TIN 16
`endif
// CONV_I8_TIN / CONV_I8_TOUT:INT8 档的数字(conv_shell 的默认值)。不写成 `base_Tin / `Tout:那两个宏别的头文件也定义,
//   展开时取的是最后一次定义,与本档无关。
`define log2_base_Tin ($clog2(`base_Tin))

`ifdef CI8_TOUT_T4
    `define Tout 4
    `define CONV_I8_TOUT 4
`elsif CI8_TOUT_T16
    `define Tout 16
    `define CONV_I8_TOUT 16
`elsif CI8_TOUT_T32
    `define Tout 32
    `define CONV_I8_TOUT 32
`else                      // 默认 / CI8_TOUT_T8
    `define Tout 8
    `define CONV_I8_TOUT 8
`endif
`define log2_Tout ($clog2(`Tout))

// CONV_WT_SCALE_SET:INT8 档编进来的权重缩放方式(位号 = common/fmt/acc_fmt.vh 的 WT_SCALE 编码:
//   位 1 = TENSOR,整层一个右移 req_shift;位 2 = CHANNEL,每个输出通道一组 mult / bias / shift)。
//   缺省 8'h06 = 两种都有(交付的 bit);只有 TENSOR(8'h02)时不生成逐通道参数的装载、缓冲和延迟线,
//   mode.act.pc_mode 写 1 起跑会报配置错误。构建时用 -verilog_define CONV_WT_SCALE_SET=8'h02 选。
// CONV_WT_FMT_SET:INT8 档的权重格式(位号 = acc_fmt.vh 的 ACC_FMT:位 0 INT4、位 1 INT8)。缺省 16'h0002 = INT8(交付的 bit);
//   16'h0001 = INT4 权重(W4A8):权重 SRAM 一行 TIN 个 4 位权重、DRAM 里两两挤一个字节,乘法前符号扩展成 8 位;
//   激活、累加、重量化、输出都不变。一颗 bit 只编一种(两种都要时没有运行期切换,构建期报错)。
`ifndef CONV_WT_FMT_SET
`define CONV_WT_FMT_SET 16'h0002
`endif
`ifndef CONV_WT_SCALE_SET
`define CONV_WT_SCALE_SET 8'h06
`endif

//////////////////////  FP16×INT4 档的档位(CV_ 私有标志)  ///////////////////////
// 与上面 INT8 档同一套继承规则:没有显式 CV_ 标志时翻译全局 TOUT_T* / TIN_T*。
`ifdef TOUT_T4
  `ifndef CV_TOUT_T4
  `ifndef CV_TOUT_T8
  `ifndef CV_TOUT_T16
  `ifndef CV_TOUT_T32
    `define CV_TOUT_T4
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TOUT_T16
  `ifndef CV_TOUT_T4
  `ifndef CV_TOUT_T8
  `ifndef CV_TOUT_T16
  `ifndef CV_TOUT_T32
    `define CV_TOUT_T16
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TOUT_T32
  `ifndef CV_TOUT_T4
  `ifndef CV_TOUT_T8
  `ifndef CV_TOUT_T16
  `ifndef CV_TOUT_T32
    `define CV_TOUT_T32
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TIN_T8
  `ifndef CV_TIN_T8
  `ifndef CV_TIN_T16
  `ifndef CV_TIN_T32
  `ifndef CV_TIN_T64
    `define CV_TIN_T8
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TIN_T32
  `ifndef CV_TIN_T8
  `ifndef CV_TIN_T16
  `ifndef CV_TIN_T32
  `ifndef CV_TIN_T64
    `define CV_TIN_T32
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef TIN_T64
  `ifndef CV_TIN_T8
  `ifndef CV_TIN_T16
  `ifndef CV_TIN_T32
  `ifndef CV_TIN_T64
    `define CV_TIN_T64
  `endif
  `endif
  `endif
  `endif
`endif
`ifdef CV_TOUT_T4
    `define CONV_FP_TOUT 4
`elsif CV_TOUT_T16
    `define CONV_FP_TOUT 16
`elsif CV_TOUT_T32
    `define CONV_FP_TOUT 32
`else                      // 默认 / CV_TOUT_T8
    `define CONV_FP_TOUT 8
`endif
`ifdef CV_TIN_T8
    `define CONV_FP_TIN 8
`elsif CV_TIN_T32
    `define CONV_FP_TIN 32
`elsif CV_TIN_T64
    `define CONV_FP_TIN 64
`else                      // 默认 / CV_TIN_T16
    `define CONV_FP_TIN 16
`endif

`define Tn  (`Tout/2)//the num of vector size

`define AXI_DAT_WIDTH (`MAX_DAT_DW*`Tout*`Tb)

// MULTI_WT_BUF 私有档位联动:仅 CI8_TOUT_T4 时关,其余开
`ifndef CI8_TOUT_T4
    `define MULTI_WT_BUF
`endif

//////////////////////  AXI interface  ///////////////////////
// AXI_BURST_LEN / log2_AXI_BURST_LEN / WT_AXI_BURST_LEN / log2_WT_AXI_BURST_LEN
//   定义在本文件 include guard 之外(见文件头「AXI_BURST_LEN 放在 guard 之外」那一段),此处不重复定义。

`define WT_quant_scale_DW 16

///////////////////////  Conv and Matmul  ////////////////////////
`define log2_CH 16
`define log2_H 16
`define log2_W `log2_H
`define log2_KyKx 12
`define log2_P 8
`define log2_S 8
`define log2_K 8

////////////////////////  ON-CHIP BUF  /////////////////////////
`define DAT_BRAM_NUM 1
`define log2_DAT_BRAM_NUM ($clog2(`DAT_BRAM_NUM))
`define DAT_BRAM_DEPTH ((1<<20)/`base_Tin/`MAX_DAT_DW/`DAT_BRAM_NUM)
`define log2_DAT_BRAM_DEPTH ($clog2(`DAT_BRAM_DEPTH))

`define BUF_ADDR_LATENCY 3
`define TOTAL_BUF_RD_LATENCY (`BUF_ADDR_LATENCY+1)
`define log2_DAT_BUF_DEPTH   (`log2_DAT_BRAM_DEPTH+`log2_DAT_BRAM_NUM)

/////////////////////  Conv and Matmul delay  //////////////////////
`define DSP_Delay 2
`define Add_Tree_Delay (`log2_base_Tin+5)
`define ACC_LATENCY 2
`define CACC_LATENCY `ACC_LATENCY

////////////////////////  BN FIFO  /////////////////////////
`define SINGLE_BN_FIFO_DEP ((`AXI_BURST_LEN*`MAX_DAT_DW*`Tb)/(`MAX_BN_DW*2))
`define BN_FIFO_DEP (4*`SINGLE_BN_FIFO_DEP)
`define log2_BN_FIFO_DEP ($clog2(`BN_FIFO_DEP))

////////////////////////////////////////////////////////////////////////////
// 以下 = INT8 算子自身的私有结构宏(原有内容,依赖上面内置的全局宏)
////////////////////////////////////////////////////////////////////////////

`define I8_DAT_DW   8        // 激活位宽:真 INT8(8bit)。激活 SRAM/DMA 结构按此重算
`define I8_WT_DW    8        // 权重位宽:真 INT8(8bit)。权重 SRAM 结构按此重算
`define I8_MAC_DW   8        // MAC 实际运算的 INT8 位宽(= 数据通路位宽,无需取槽)

// INT8 算子对外 AXI 总线宽 = DAT_DW*Tout = 8*Tout(紧密,不传0)。
//   FP16 算子用 MAX_DAT_DW(16)*Tout;INT8 是真 8bit,对外只需 8*Tout。
//   一笔 8*Tout = Tout 个 INT8 = 1 个像素组(满载)。激活 conv_dma_dat2buf / 权重 conv_dma_wt2buf
//   各自攒 base_Tin/Tout 笔拼成 base_Tin*8=128 位的片上 SRAM 行(照 Chaos996/FP16)。
`define I8_AXI_DAT_WIDTH (`I8_DAT_DW*`Tout*`Tb)                     // 8*Tout(Tout8→64)

// 激活 SRAM(mem0)结构宏:全局版用 MAX_DAT_DW(=16 FP16)算,这里按 DAT_DW(=8)重算。
// DAT_BRAM_WIDTH = base_Tin*8 = 128(= convint8 mem0 dw),DAT_BRAM_NUM 沿用全局(=1)。
`define I8_DAT_BRAM_WIDTH (`base_Tin*`I8_DAT_DW)                    // 16*8 = 128
`define I8_DAT_BRAM_DEPTH ((1<<20)/`base_Tin/`I8_DAT_DW/`DAT_BRAM_NUM)

// 权重 SRAM(mem1)结构宏:全局版用 MAX_WT_DW(=4 INT4)算,这里按 WT_DW(=8)重算。
// 对外 AXI 改窄到 8*Tout 后:一笔窄 AXI 装不下一整组权重(base_Tin*8=128),
//   靠 conv_dma_wt2buf 纵向攒 factor=128/(8*Tout) 笔拼成一行。WT_BRAM_NUM 是"一笔横向装几组",
//   窄 AXI 下 <1,照 FP16(永远≥1)用 max 保护成 1,bank 数=1、每 bank 128 位整行,
//   攒笔补足。Tout8:64/8/16=0→保护1;Tout16:128/8/16=1;Tout32:256/8/16=2。
`define I8_WT_BRAM_NUM_RAW (`I8_AXI_DAT_WIDTH/`I8_WT_DW/`base_Tin)
`define I8_WT_BRAM_NUM   ((`I8_WT_BRAM_NUM_RAW>0)?`I8_WT_BRAM_NUM_RAW:1)  // ≥1 保护(照FP16)
`define I8_WT_BRAM_WIDTH (`I8_WT_DW*`base_Tin)                      // 8*16 = 128
`define I8_SINGLE_WT_BRAM_DEPTH ((1<<20)/`I8_WT_BRAM_WIDTH/`I8_WT_BRAM_NUM)
`define I8_log2_WT_BRAM_NUM ($clog2(`I8_WT_BRAM_NUM))
`define I8_log2_SINGLE_WT_BRAM_DEPTH ($clog2(`I8_SINGLE_WT_BRAM_DEPTH))
`define I8_log2_WT_BUF_DEPTH (`I8_log2_SINGLE_WT_BRAM_DEPTH+`I8_log2_WT_BRAM_NUM)

// 单个 MAC 部分和位宽:INT8×INT8=16, + 加法树 clog2(base_Tin) 级增长。
// 必须 == MAC 核 OUT_DW = 16+clog2(base_Tin),否则 conv_core_col_pair 把 out_o 塞进窄槽会丢高位:
//   base_Tin=16→20、32→21、64→22。不能写死 20:Tin=32 时只是碰巧丢的是符号位,
//   Tin=64 最坏 64×128²=1048576 需 22bit,丢 2 个真 MSB → 静默算错。所以随 base_Tin 计算。
`define I8_PSUM_DW  (16 + `log2_base_Tin)   // 16→20 / 32→21 / 64→22(= OUT_DW,零截断)

// 累加器:多组部分和累加(卷积 Kx×Ky×CHin 项),用 INT32 防溢出。
`define I8_ACC_DW   32

// 输出:requantize 后回 INT8(原 MAX_BN_DW=16 FP16 输出)。
`define I8_OUT_DW   8

// requantize 右移位数:INT32 累加和算术右移 N 位再饱和到 INT8。
// 等效定点缩放 1/2^N。tb 的 golden 用同样的右移+饱和算,保证位级匹配。
`define I8_REQ_SHIFT 5'd8

`endif
