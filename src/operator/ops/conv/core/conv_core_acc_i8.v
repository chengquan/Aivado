`include "CONV_defines.vh"
`include "acc_dbg.vh"
//=================================================================
// conv_core_acc_i8 —— INT8 档:MAC 部分和的累加 + requant 到 INT8(TOUT 个 lane 并行)。
//   FP 档对应的是 conv_core_acc_fp(FP20 累加),控制骨架相同。
//   pc_mode / mult_i / bias_i / shift_i:每个 lane 的 shift 按 pc_mode 选整层的还是自己的(逐通道参数)。
//   7 根 dbg5_* 是 ILA 探针(`ACC_DBG_PROBE)。
//   谁例化:conv_core_top 的 split[b].g_acc_i8(实例名 u_accumulation_delay2clk);
//           两个端到端 tb 按 ...split[0].g_acc_i8.u_accumulation_delay2clk.<信号> 引用本模块内部信号。
//   例化:common_core_requant ×TOUT(generate 块 in[j] 里的 u_req)。
//
//   每来一拍 dat_vld_i(一个像素、一个归约步的 TOUT 个部分和):
//     adder_out[j] = (load_new_data ? 0 : tp_memory[addr] 的第 j 段) + dat_i 的第 j 段,同拍写回 tp_memory[addr]。
//     addr          = 条带内第几个像素:每拍 dat_vld_i 加 1,带 stripe_pix_loop_end_i 的那拍之后回 0。
//     load_new_data = 1 表示「这个条带的第一个归约步,从 0 起累加、不读 tp_memory」:复位后为 1;
//                     带 CHinKyKx_loop_end_i 的那拍 dat_vld_i 之后置 1,带 stripe_pix_loop_end_i 的那拍之后清 0
//                     (两个标志同拍时置 1 优先)。
//   输出:requant 是挂在 adder_out 上的纯组合逻辑,结果打两拍(tp_out_q → Conv_out_dat,符号扩展到 MAX_BN_DW)。
//         Conv_out_dat_vld = (dat_vld_i & CHinKyKx_max_now_i) 打两拍,与 Conv_out_dat 同拍。
//   握手:只有 vld,没有 rdy —— 本模块不能被下游反压,也不反压上游。
//   参数对齐:mult_i/bias_i/shift_i 必须在「CHinKyKx_max_now_i=1 的那一拍 dat_vld_i」同拍有效
//             (requant 在那一拍组合算完);这个对齐由 conv_core_top 的 param_delay 保证。
//   位宽:部分和 PSUM_DW、累加器 I8_ACC_DW、输出 I8_OUT_DW;shift 的 5 位是写死的(端口和切片里的 5)。
//=================================================================
module conv_core_acc_i8 #
(
    parameter TOUT      = 8,            // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter I8_ACC_DW = `I8_ACC_DW,   // 累加器位宽(32)
    parameter I8_OUT_DW = `I8_OUT_DW,   // 重量化输出位宽(INT8 = 8)
    parameter PSUM_DW   = `I8_PSUM_DW,  // 一次点积的部分和位宽 = 16 + clog2(Tin)
    parameter MAX_BN_DW = `MAX_BN_DW,   // 输出每通道一个槽的位宽(16),INT8 档 INT8 符号扩展在低 8 位、FP 档一个 FP16
    parameter MULT_DW   = 18,           // 逐通道 mult 的位宽,有符号(默认 18)
    parameter BIAS_DW   = 16            // 逐通道 bias 的位宽,有符号(默认 16)
)
(
    input                           clk,                    // 时钟
    input                           rst_n,                  // 复位,低有效
    input                           relu,                   // 1 = 重量化后负数截 0(CSR reg16 bit0)
    input      [4:0]                req_shift,              // requantize 算术右移位数(CSR 可配,0→默认 8 由上层兜底)
    // ---- per-channel requant 参数(pc_mode=1 才用;pc_mode=0 时不被选用)----
    input                           pc_mode,                // 0 = 整层 req_shift,1 = 用逐通道参数(CSR reg16 bit7)
    input      [TOUT*MULT_DW-1:0]   mult_i,                 // 当前输出通道组各 lane 的乘数,lane j = [MULT_DW*j +: MULT_DW]
    input      [TOUT*BIAS_DW-1:0]   bias_i,                 // 各 lane 的 bias
    input      [TOUT*5-1:0]         shift_i,                // 各 lane 的 shift(5 位)
    // dat from MAC
    input                           dat_vld_i,              // dat_i 有效;累加地址每拍加 1
    input                           stripe_pix_loop_end_i,  // 条内最后一个像素:累加地址回 0
    input                           CHinKyKx_max_now_i,     // 最后一个 tap:这一拍的结果要输出
    input                           CHinKyKx_loop_end_i,    // 一个输出通道组的最后一拍:之后从 0 重新累加
    input      [TOUT*PSUM_DW-1:0]   dat_i,                  // TOUT 个有符号部分和,各 PSUM_DW 位,通道 0 在低位
    // dat out
    output reg                      Conv_out_dat_vld,       // 一拍结果有效:只在最后一个 tap 为 1,比 dat_vld_i 晚 2 拍
    output reg [MAX_BN_DW*TOUT-1:0] Conv_out_dat            // TOUT 个 MAX_BN_DW 位的槽,通道 0 在低位,INT8 符号扩展
);

reg [TOUT*I8_ACC_DW-1:0] tp_memory[TOUT-1:0];  // 条带内每个像素一项,每项是 TOUT 个 lane 的累加和
// ⚠ addr 声明成 TOUT 位宽(不是 clog2(TOUT) 位),而 tp_memory 只有 TOUT 项。
reg [TOUT-1:0] addr;
reg            load_new_data;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        load_new_data <= 1'b1;
    else
        if (CHinKyKx_loop_end_i & dat_vld_i)
            load_new_data <= 1'b1;
        else
            if (stripe_pix_loop_end_i & dat_vld_i)
                load_new_data <= 1'b0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        addr <= 'd0;
    else
        if (stripe_pix_loop_end_i & dat_vld_i)
            addr <= 'd0;
        else
            if (dat_vld_i)
                addr <= addr + 'd1;

reg signed  [PSUM_DW-1:0]   adder_in_1[TOUT-1:0];
reg signed  [I8_ACC_DW-1:0] adder_in_0[TOUT-1:0];
wire signed [I8_ACC_DW-1:0] adder_out[TOUT-1:0];
wire signed [I8_OUT_DW-1:0] tp_out[TOUT-1:0];
reg signed  [I8_OUT_DW-1:0] tp_out_q[TOUT-1:0];

genvar j;
generate
    for (j = 0; j < TOUT; j = j + 1)
    begin:in
        always @(*)
            adder_in_1[j] = dat_i[PSUM_DW*j+:PSUM_DW];
        always @(*)
            adder_in_0[j] = load_new_data ? 0 : $signed(tp_memory[addr][I8_ACC_DW*j+:I8_ACC_DW]);
        assign adder_out[j] = adder_in_0[j] + $signed(adder_in_1[j]);

        // 本 lane 的 shift:pc_mode=1 用自己的,pc_mode=0 用整层的 req_shift
        // ⚠ 从 tp_memory 读出 → I8_ACC_DW 位加法 → common_core_requant(乘、舍入、移位、加 bias、饱和)到 tp_out_q 之前
        //   全是组合逻辑,中间没有寄存器。时序是否有余量没有在这里核对过。
        wire [4:0] lane_shift = pc_mode ? shift_i[5*j+:5] : req_shift;
        common_core_requant #(.IN_DW(I8_ACC_DW), .OUT_DW(I8_OUT_DW), .MULT_DW(MULT_DW), .BIAS_DW(BIAS_DW)) u_req(
            .acc_i   (adder_out[j]),
            .shift   (lane_shift),
            .relu    (relu),
            .pc_mode (pc_mode),
            .mult    (mult_i[MULT_DW*j+:MULT_DW]),
            .bias    (bias_i[BIAS_DW*j+:BIAS_DW]),
            .q_o     (tp_out[j])
        );

        always @(posedge clk)
            tp_out_q[j] <= tp_out[j];
        always @(posedge clk)
            Conv_out_dat[MAX_BN_DW*j+:MAX_BN_DW] <= {{(MAX_BN_DW-I8_OUT_DW){tp_out_q[j][I8_OUT_DW-1]}}, tp_out_q[j]};
    end
endgenerate

// ILA dbg5:requant lane0 探针(定位 32×32 L0 饱和:acc/param/输出哪个错)。
//   dbg5_final=某像素最后一次累加脉冲 → 此拍 dbg5_acc0 是最终 conv 和、dbg5_q0 是真特征。
`ACC_DBG_PROBE wire signed [I8_ACC_DW-1:0] dbg5_acc0   = adder_out[0];
`ACC_DBG_PROBE wire        [4:0]           dbg5_shift0 = pc_mode ? shift_i[4:0] : req_shift;
`ACC_DBG_PROBE wire signed [MULT_DW-1:0]   dbg5_mult0  = $signed(mult_i[MULT_DW-1:0]);
`ACC_DBG_PROBE wire signed [BIAS_DW-1:0]   dbg5_bias0  = $signed(bias_i[BIAS_DW-1:0]);
`ACC_DBG_PROBE wire signed [I8_OUT_DW-1:0] dbg5_q0     = tp_out[0];
`ACC_DBG_PROBE wire                        dbg5_final  = CHinKyKx_loop_end_i & dat_vld_i;
`ACC_DBG_PROBE wire                        dbg5_datvld = dat_vld_i;

// tp_memory 的写口:所有 lane 在【同一个 always】里写。
// ⚠ 不要拆成「generate 循环里每个 lane 一个 always、各写自己那一段」:那种写法仿真全对,
//   但 Vivado 推断 RAM 时只留下一个 lane 的写口(同 chpool_mean_acc.v 的 tp_memory)。
integer acc_wj;
always @(posedge clk)
    if (dat_vld_i)
        for (acc_wj = 0; acc_wj < TOUT; acc_wj = acc_wj + 1)
            tp_memory[addr][I8_ACC_DW*acc_wj +: I8_ACC_DW] <= adder_out[acc_wj];

// 输出 vld:与数据一样打两拍
reg Conv_out_dat_vld_d1;
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        Conv_out_dat_vld_d1 <= 1'b0;
        Conv_out_dat_vld    <= 0;
    end
    else begin
        Conv_out_dat_vld_d1 <= dat_vld_i & CHinKyKx_max_now_i;
        Conv_out_dat_vld <= Conv_out_dat_vld_d1;
        end

endmodule
