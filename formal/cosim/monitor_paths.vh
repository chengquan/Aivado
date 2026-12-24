//=================================================================
// monitor_paths.vh —— cosim 监视器用到的层次路径,全部集中在这一个文件里。
//   监视器(formal/cosim/lean_*_monitor.v)只读被测设计内部的信号,要按「实例名.实例名.信号」找过去。
//   实例名一改,这些路径就断 —— Verilator 报「找不到」还算好的,监视器若因此读到别的同名信号,
//   计数就悄悄变成别的意思。所以路径只写在这里:改实例名时只改这个文件,监视器本身不动。
//
//   约定:
//     · 宏名 MP_<算子>_<部件>,值是从测试台顶层算起的完整路径(或者在前一个宏上再接一段);
//     · 监视器里只写 `MP_xxx.<信号名>,不再自己往下接实例名;
//     · bind 进模块里的监视器(lean_convfp_monitor.v、lean_mx_monitor.v)用的是相对那个模块的路径,也写在这里(MP_CONVFP_REL_*、MP_MX_REL_*)。
//   谁 include:lean_{mvm,softmax,ln,chpool,elem,filter,pool,dw,fuse,convfp,mx}_monitor.v;
//   编译这些监视器的 run_*.sh 都带 +incdir+formal/cosim(Verilator 不在 include 它的文件所在目录里找)。
//   被测设计:tb_mvm_lean.dut / tb_pool_lean.dut 是 aivado_acc_flat 或单个算子外壳(见各 tb 的文件头),
//            tb_convdw_fuse.u_dut 是融合外壳(src/operator/ops/convdw/tb/tb_convdw_fuse.v)。
//=================================================================
`ifndef MONITOR_PATHS_VH
`define MONITOR_PATHS_VH

// ---- 矩阵组(tb_mvm_lean.dut = aivado_acc_flat,matrix_group 的实例名 u_matrix;每个算子一个外壳 u_<算子>)----
`define MP_MATRIX            tb_mvm_lean.dut.u_matrix
//      GEMM(矩阵乘核)
`define MP_GEMM              `MP_MATRIX.u_gemm.u_ctrl_top.u_top
`define MP_GEMM_BUF_PACE     `MP_GEMM.u_buf.u_buf_pace
`define MP_GEMM_BUF_WT_ACK   `MP_GEMM.u_buf.u_buf_wt_ack
`define MP_GEMM_SYS_CTRL     `MP_GEMM.u_systolic_top.u_systolic_control
`define MP_GEMM_DMA_WT       `MP_GEMM.u_dma.u_dma_wt_top
`define MP_GEMM_GELU         `MP_GEMM.u_gelu
//      softmax
`define MP_SOFTMAX           `MP_MATRIX.u_softmax.u_ctrl_top.u_top
`define MP_SOFTMAX_DAT2BUF   `MP_SOFTMAX.u_dat2buf
//      LayerNorm
`define MP_LN                `MP_MATRIX.u_ln.u_ctrl_top.u_top
`define MP_LN_STAGE0         `MP_LN.u_stage_0
`define MP_LN_CTRL           `MP_LN.u_stage_2.u_ctrl
`define MP_LN_CAL            `MP_LN.u_stage_2.u_calculation
//      通道池化
`define MP_CHPOOL            `MP_MATRIX.u_chpool.u_ctrl_top.u_top
`define MP_CHPOOL_MEAN_ACC   `MP_CHPOOL.u_mean_acc

// ---- 逐元素组(tb_mvm_lean.dut 里 elem_group 的实例名 u_elem;组里 elem / filter 各一个外壳)----
`define MP_ELEM              tb_mvm_lean.dut.u_elem.u_elem.u_ctrl_top
`define MP_ELEM_DAT2BUF      `MP_ELEM.u_dat2buf
`define MP_ELEM_FIFO_CAL_IN  `MP_ELEM.u_fifo_cal_in
//      filter(在逐元素组里)
`define MP_FILTER            tb_mvm_lean.dut.u_elem.u_filter.u_ctrl_top
`define MP_FILTER_S1         `MP_FILTER.u_s1_top
`define MP_FILTER_S1_DAT_FSM `MP_FILTER_S1.u_s1_dat_fsm
`define MP_FILTER_S1_WT_FSM  `MP_FILTER_S1.u_s1_wt_fsm
`define MP_FILTER_S1_FIFO_IN `MP_FILTER_S1.u_fifo_in
`define MP_FILTER_S1_CAL     `MP_FILTER_S1.u_s1_cal
`define MP_FILTER_S1_ACC0    `MP_FILTER_S1.u_s1_cal.u0_21ACC
`define MP_FILTER_S2         `MP_FILTER.u_s2_top
`define MP_FILTER_S2_FIFO    `MP_FILTER_S2.u_hs_fifo
`define MP_FILTER_S2_WDMA    `MP_FILTER_S2.u_s2_wdma

// ---- 池化外壳(tb_pool_lean.dut = 池化外壳,池化核的实例名 u_pool)----
`define MP_POOL1D            tb_pool_lean.dut.u_pool.u_1d_top
`define MP_POOL1D_FSM        `MP_POOL1D.u_1d_fsm
`define MP_POOL1D_DAT2BUF    `MP_POOL1D.u_1d_dat2buf
`define MP_POOL1D_PP0        `MP_POOL1D.u_1d_buf.u_pingpong_buf0
`define MP_POOL1D_PP1        `MP_POOL1D.u_1d_buf.u_pingpong_buf1
`define MP_POOL1D_CAL_FIFO   `MP_POOL1D.u_1d_calculation.u_hs_fifo_pool_1d_out
`define MP_POOL2D            tb_pool_lean.dut.u_pool.u_2d_top
`define MP_POOL2D_FSM        `MP_POOL2D.u_2d_fsm
`define MP_POOL2D_DAT2BUF    `MP_POOL2D.u_2d_dat2buf
`define MP_POOL2D_PP0        `MP_POOL2D.u_2d_buf.u_pingpong_buf0
`define MP_POOL2D_PP1        `MP_POOL2D.u_2d_buf.u_pingpong_buf1
`define MP_POOL2D_OUT_FIFO   `MP_POOL2D.u_hs_fifo_pool_1d_out
`define MP_POOL2D_CAL_FIFO   `MP_POOL2D.u_2d_calculation.u_hs_fifo_pool_1d_out

// ---- depthwise(tb_pool_lean.dut = depthwise 外壳,引擎实例名 u_eng)和融合外壳 ----
`define MP_DW_ENG            tb_pool_lean.dut.u_eng
`define MP_FUSE              tb_convdw_fuse.u_dut
`define MP_FUSE_DW_ENG       `MP_FUSE.u_dw_eng

// ---- ops/conv(FP16×INT4 卷积):lean_convfp_monitor 用 bind 挂在卷积数据通路顶层里,路径相对那个模块 ----
//      DMA 的 Working 标志在启动逻辑 common_conv_launch(u_launch)里,叫 dma_*_busy
`define MP_CONVFP_REL_LAUNCH u_launch

// ---- GEMM 的 MX 档:lean_mx_monitor 用 bind 挂在外壳 mx_shell 里,路径相对外壳(各层的实例名)----
`define MP_MX_REL_FSM        u_fsm
`define MP_MX_REL_DMA_RD     u_dma_rd
`define MP_MX_REL_QUANT      u_core_quant
`define MP_MX_REL_SCALE      u_core_scale
`define MP_MX_REL_MAC        u_core_mac
`define MP_MX_REL_POST       u_post

`endif
