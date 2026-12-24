`include "CONV_defines.vh"
//=================================================================
// conv_core_acc_fp —— FP16×INT4 档的按 tap 累加:把同一条 stripe 上各个 tap 的部分和(FP20)加起来,
//   最后一个 tap 时转成 FP16、做可选 ReLU 后输出。INT8 档用的是 conv_core_acc_i8(整数累加 + 重量化),
//   两者的控制骨架(load_new_data、addr、单 always 写 RAM、valid 延 2 拍)相同,对外端口除 INT8 的重量化参数外也相同。
//
//   谁例化:conv_core_top 的 split[b].g_acc_fp(实例名 u_accumulation_delay2clk,与 INT8 档同名,tb 按这个名字找)。
//   例化(每通道一份):common_fp_appx_fp20addfp20_out_fp20_comb(u_add)、common_fp_fp20_to_fp16(u_fp20_to_fp16,1 级寄存)。
//
//   输入:dat_vld_i + dat_i = 一个像素在当前 tap 下的 TOUT 个部分和;三个标志与它同拍。没有反压。
//   tp_memory[TOUT 项]:每项存条内一个像素的 TOUT 个累加值;addr = 条内第几个像素(每拍加 1,
//     一遍扫完即 stripe_pix_loop_end_i 时回 0)。每个有效拍:读 tp_memory[addr] + dat_i → 写回同一项。
//   load_new_data:一条 stripe 的第一遍(第一个 tap)期间为 1,此时不读旧值、从 0 加起。复位后以及上一条
//     stripe 结束(CHinKyKx_loop_end_i)时置 1,第一遍扫完清 0。
//   输出:CHinKyKx_max_now_i(最后一个 tap)期间的每个有效拍都是最终结果:加法(组合)→ common_fp_fp20_to_fp16
//     (寄存)→ ReLU(寄存),Conv_out_dat_vld 比 dat_vld_i 晚 2 拍。
//
//   累加器只有 FP20 一种(没有定点 / FP16 累加的选项)。
//   ⚠ addr 声明成 TOUT 位(它索引的是 TOUT 项,只需要 log2(TOUT) 位)。不出错是因为每条 stripe 最多
//     TOUT 个像素、addr 每遍回 0。
//=================================================================
module conv_core_acc_fp #
(
    parameter TOUT      = 8,           // 输出通道并行度,一组 TOUT 个通道(conv_core_top 传)
    parameter MAX_BN_DW = `MAX_BN_DW,  // 输出每通道一个 FP16 的位宽(16)
    parameter PSUM_DW   = 20           // 点积 / 累加的 FP20 位宽
)
(
    input                           clk,                    // 时钟
    input                           rst_n,                  // 复位,低有效
    input                           relu,                   // 1 = 转回 FP16 后负数截 0(mode.act 的 conv_relu)

    // 来自阵列(控制位来自 conv_core_top 的延迟线)
    input                           dat_vld_i,              // dat_i 有效;累加地址每拍加 1
    input                           stripe_pix_loop_end_i,  // 条内最后一个像素:累加地址回 0
    input                           CHinKyKx_max_now_i,     // 最后一个 tap:这一拍的结果要输出
    input                           CHinKyKx_loop_end_i,    // 一个输出通道组的最后一拍:之后从 0 重新累加
    input      [TOUT*PSUM_DW-1:0]   dat_i,                  // TOUT 个 FP20 点积,通道 0 在低位

    // 结果
    output reg                      Conv_out_dat_vld,       // 一拍结果有效:只在最后一个 tap 为 1,比 dat_vld_i 晚 2 拍
    output reg [MAX_BN_DW*TOUT-1:0] Conv_out_dat            // TOUT 个 FP16,通道 0 在低位(已做可选 ReLU)
);

reg [TOUT*PSUM_DW-1:0] tp_memory[TOUT-1:0];
reg [TOUT-1:0]         addr;  // ⚠ 位宽见文件头
reg                    load_new_data;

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

reg  [PSUM_DW-1:0]   adder_in_0[TOUT-1:0];  // 旧累加值(第一个 tap 时是 0)
reg  [PSUM_DW-1:0]   adder_in_1[TOUT-1:0];  // 本拍的部分和
wire [PSUM_DW-1:0]   adder_out[TOUT-1:0];   // FP20 和,写回 tp_memory
wire [MAX_BN_DW-1:0] tp_out[TOUT-1:0];      // 和转成 FP16(寄存一拍)

genvar j;
generate
    for (j = 0; j < TOUT; j = j + 1)
    begin:in
        always @(*)
            adder_in_1[j] = dat_i[PSUM_DW*j+:PSUM_DW];

        always @(*)
            adder_in_0[j] = load_new_data ? 0 : tp_memory[addr][PSUM_DW*j+:PSUM_DW];

        common_fp_appx_fp20addfp20_out_fp20_comb u_add(.A(adder_in_0[j]), .B(adder_in_1[j]), .out(adder_out[j]));
        common_fp_fp20_to_fp16 u_fp20_to_fp16(clk, rst_n, adder_out[j], tp_out[j]);

        always @(posedge clk)
            Conv_out_dat[MAX_BN_DW*j+:MAX_BN_DW] <= (relu & (tp_out[j][MAX_BN_DW-1])) ? 0 : $signed(tp_out[j]);
    end
endgenerate

// tp_memory 只有一个写口(一个 always 写全部 lane):在 generate 循环里每 lane 一个 always 分片写同一块存储,
//   Vivado 做 RAM 推断时只认一个写驱动、静默丢掉其余 lane(Genesys2 上只有 1 个通道有值,门级仿真二分定位过)。
integer acc_wj;
always @(posedge clk)
    if (dat_vld_i)
        for (acc_wj = 0; acc_wj < TOUT; acc_wj = acc_wj + 1)
            tp_memory[addr][PSUM_DW*acc_wj +: PSUM_DW] <= adder_out[acc_wj];

reg Conv_out_dat_vld_d1;
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        Conv_out_dat_vld_d1 <= 1'b0;
        Conv_out_dat_vld    <= 1'b0;
    end
    else begin
        Conv_out_dat_vld_d1 <= dat_vld_i & CHinKyKx_max_now_i;
        Conv_out_dat_vld    <= Conv_out_dat_vld_d1;
    end

endmodule
