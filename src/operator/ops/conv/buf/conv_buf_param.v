`include "CONV_defines.vh"
//=================================================================
// conv_buf_param —— per-channel requant 的参数缓冲:每个输出通道组一行,
//                     存这一组 TOUT 个 lane 的 {mult, bias, shift}。
//
//   只有 INT8 档有(conv_top 的 g_pc 块)。
//   谁例化:conv_top(实例 g_pc.u_pc_parambuf);单元 tb:tb_parambuf、tb_paramdma。
//   写口接 conv_dma_param;读出的三条总线经 conv_top 送进 conv_core_top。
//   两个端到端 tb 按层次路径读 g_pc.u_pc_parambuf.mem[..] —— 存储数组的名字不要随手改。
//
//   一行的位布局(ROW_DW = TOUT*(MULT_DW+BIAS_DW+SHFT_DW) 位;每个字段里 lane l 占第 l 段):
//       低位    [TOUT*SHFT_DW-1 : 0]                  shift,lane l = [SHFT_DW*l +: SHFT_DW]
//       中间    [TOUT*SHFT_DW +: TOUT*BIAS_DW]        bias, lane l = 段内 [BIAS_DW*l +: BIAS_DW]
//       高位    [ROW_DW-1 -: TOUT*MULT_DW]            mult, lane l = 段内 [MULT_DW*l +: MULT_DW]
//
//   存储:分布式 RAM(ram_style="distributed"),DEPTH 行 × ROW_DW 位。没有复位,没写过的行内容不定。
//   写  :同步。wr_vld 那一拍把 wr_row 写进 mem[wr_group]。没有 rdy —— 本模块不能反压写入方。
//   读  :没有握手。组号 rd_group = rd_chout_base >> LOG2_TOUT(低 LOG2_TOUT 位不看);
//         组合读出一行,再【寄存一拍】输出:rd_chout_base 变了之后,下一拍 mult_g/bias_g/shift_g 才跟着变。
//         这一拍由 conv_core_top 的 param_delay 少打一拍来抵(那边的深度是 MAC_LATENCY-1)。
//   读侧不看「这一行写过没有」:计算如果跑到参数装载前面,读到的就是未初始化的行。
//         conv_top 在定义了 I8_PC_PARAM_INTERLOCK 时用起始互锁挡住这种情况;不定义就没有保护。
//   pc_mode=0 时没有人写它,它的输出在 conv_core_acc_i8 / common_core_requant 里不被选用。
//=================================================================
module conv_buf_param #
(
    parameter TOUT       = 8,                                     // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT  = $clog2(TOUT),                          // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter log2_CH    = `log2_CH,                              // 通道数 / 通道号的位宽
    parameter MULT_DW    = 18,                                    // 逐通道 mult 的位宽,有符号(默认 18)
    parameter BIAS_DW    = 16,                                    // 逐通道 bias 的位宽,有符号(默认 16)
    parameter SHFT_DW    = 5,                                     // 逐通道 shift 的位宽,无符号(5)
    parameter ROW_DW     = TOUT * (MULT_DW + BIAS_DW + SHFT_DW),  // 一行(一个通道组)的位宽
    parameter MAX_GROUPS = (1 << (log2_CH - LOG2_TOUT)),          // 组号位宽能表示的组数
    parameter GRP_AW     = log2_CH - LOG2_TOUT                    // 组号位宽
)
(
    input                         clk,            // 时钟

    // ---- 写(来自 conv_dma_param):一拍一行,组号 0..n_groups-1 依次到 ----
    input                         wr_vld,         // 写使能,单拍:把 wr_row 写进第 wr_group 行(没有 rdy)
    input      [GRP_AW-1:0]       wr_group,       // 要写的那一行 = 输出通道组号
    input      [ROW_DW-1:0]       wr_row,         // 这一组的 {mult, bias, shift},布局见文件头

    // ---- 读(读索引由 conv_top 的 pc_rd_chout_base 给)----
    input      [log2_CH-1:0]      rd_chout_base,  // 要读的那一组的首通道号 = 组号*TOUT
    output reg [TOUT*MULT_DW-1:0] mult_g,         // 读出行里的 mult,lane j = [MULT_DW*j +: MULT_DW];比 rd_chout_base 晚 1 拍
    output reg [TOUT*BIAS_DW-1:0] bias_g,         // 读出行里的 bias,lane j = [BIAS_DW*j +: BIAS_DW];比 rd_chout_base 晚 1 拍
    output reg [TOUT*SHFT_DW-1:0] shift_g         // 读出行里的 shift,lane j = [SHFT_DW*j +: SHFT_DW];比 rd_chout_base 晚 1 拍
);
    // 行数上限钳在 1024。默认 log2_CH=16 时 MAX_GROUPS = 65536/TOUT,TOUT<=64 时 DEPTH 都是 1024 行
    // (TOUT=32:1024 行 × 1248 位的 LUT-RAM)。
    // ⚠ 组号是 GRP_AW 位,能表示到 MAX_GROUPS-1,而存储只有 DEPTH 行:MAX_GROUPS > 1024 时,组号 >= 1024
    //   的读写落在数组之外(lint 报地址高位没用上)。CHout 超过 1024*TOUT 才会碰到;越界时的行为没有验证过。
    localparam DEPTH = (MAX_GROUPS > 1024) ? 1024 : MAX_GROUPS;

    (* ram_style = "distributed" *) reg [ROW_DW-1:0] mem [DEPTH-1:0];

    // 读组号:首通道号去掉低 LOG2_TOUT 位
    wire [GRP_AW-1:0] rd_group = rd_chout_base[log2_CH-1:LOG2_TOUT];

    always @(posedge clk)
        if (wr_vld)
            mem[wr_group] <= wr_row;

    // 组合读(分布式 RAM 的异步读口),下面再寄存一拍输出
    wire [ROW_DW-1:0] rd_row = mem[rd_group];

    // 【寄存输出】(+1 拍延迟):若组合输出,pc_chb_prev→[mem读+624bit切片+跨模块布线]→
    //   Systolic_TOP_pc/param_delay 成一条长组合路径,Tout16(624bit)下差 0.668ns,时序不满足时 param
    //   位偶错→requant off-by-1~3。寄存一拍把慢逻辑后的布线移出关键路径。
    //   param 在一个输出组内恒定数百拍,1拍延迟只在组边界差1拍→由 Systolic_TOP_pc 的 param_delay
    //   深度 -1 精确补偿(净延迟仍 MAC_LATENCY,对齐不变;仿真多组 bit-exact)。pc_mode=0 时
    //   本 buffer 输出被忽略。
    always @(posedge clk) begin
        mult_g  <= rd_row[ROW_DW-1                       -: TOUT*MULT_DW];
        bias_g  <= rd_row[TOUT*BIAS_DW+TOUT*SHFT_DW-1     -: TOUT*BIAS_DW];
        shift_g <= rd_row[TOUT*SHFT_DW-1                  -: TOUT*SHFT_DW];
    end
endmodule
