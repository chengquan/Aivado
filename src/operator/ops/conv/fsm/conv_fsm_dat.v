`include "CONV_defines.vh"
//=================================================================
// conv_fsm_dat —— 激活侧的卷积循环计数器:决定每一拍从激活 SRAM 读哪个 (行, 列, Tin 组)。
//   被 conv_fsm 例化(实例 u_fsm_dat),两档共用。例化 u_shift_reg : common_misc_vld_shift(控制位延迟线)。
//   两档都是下面这个次序(像素条在外、输出通道组在里)。
//
//   六层循环(内 → 外),每次读请求握手(rd_feature_data_vld & rd_feature_data_rdy)前进一步:
//     stripe_pix_cnt  像素条内的第几个像素(0..N-1,N ≤ TOUT)
//     kx → ky         卷积核内的位置
//     chin            输入的第几个 Tin 组(0..CHin_div_Tin-1)
//     chout           输出的第几个通道组(0..chout_per_split-1)
//     stripe_cnt      第几条像素条(0..Hout_x_Wout_div_Tout-1)
//   也就是:对每条像素条、每个输出通道组,把 Ky*Kx*CHin_div_Tin 个 tap 各扫一遍这条像素。
//   「像素条」= 按行主序连续的 ≤TOUT 个输出像素,可以跨行。(wout, hout) 是当前输出像素的坐标:
//     条内逐像素前进;一个 tap 扫完回到条首(wout_stripe_start / hout_stripe_start);
//     这一条的所有输出通道组都算完才进下一条。
//   读坐标:rd_feature_hin = hout*Sy - Py + ky,rd_feature_win = wout*Sx - Px + kx,各多 1 位当符号位(负 = padding)。
//
//   输出:
//     rd_feature_data_vld   = 工作中(start 置位;最后一步握手的那一拍给 done 并清零)。
//     当拍的组合标志(给 BUF 做反压计数):
//       CHinKyKx_max_now_comb         正处在最后一个 tap(这一拍的读会产生一拍输出)
//       rd_stripe_pix_loop_end_comb   这一步是本条、本 tap 的最后一个像素
//     给 MAC 的四个标志(延迟 TOTAL_BUF_RD_LATENCY 拍,与 BUF2MAC_dat 对齐):
//       CHinKyKx_max_now、stripe_pix_loop_start / stripe_pix_loop_end(条内第一个 / 最后一个像素)、
//       CHinKyKx_loop_end(一个输出通道组的最后一个 tap 的最后一个像素)。
//     定义了 I8_PC_GRP_FROM_DAT 时多一个 chout_grp_aligned:chout 走同一条延迟线。
//
//   ⚠ stripe_len_now 存的是「条长减 1」。最后一条取 Hout_x_Wout 的低 LOG2_TOUT 位减 1;
//     Hout_x_Wout 是 TOUT 的整数倍时,这个减 1 靠位宽回绕得到 TOUT-1。
//   ⚠ 输入 CHout_div_Tout、Hout 没有人读(通道组的上限用的是 chout_per_split)。
//   testbench 按层次路径读 stripe_cnt、stripe_pix_cnt、chout。
//
//   目录:
//     1. 六层计数器
//     2. 输出像素坐标 (wout, hout)
//     3. working、读坐标、组合标志
//     4. 控制位延迟线(I8_PC_GRP_FROM_DAT 的两个分支各例化一次)
//=================================================================
module conv_fsm_dat #
(
    parameter TOUT                 = 8,                     // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT            = $clog2(TOUT),          // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter TIN                  = 16,                    // 输入通道并行度(conv_top 传)
    parameter LOG2_TIN             = $clog2(TIN),           // log2(TIN);分组靠移位,TIN 须是 2 的幂
    parameter log2_P               = `log2_P,               // padding Px / Py 的位宽
    parameter log2_S               = `log2_S,               // stride Sx / Sy 的位宽
    parameter log2_K               = `log2_K,               // 核尺寸 Kx / Ky 的位宽
    parameter log2_CH              = `log2_CH,              // 通道数 / 通道号的位宽
    parameter log2_W               = `log2_W,               // 宽度 / 列号的位宽
    parameter log2_H               = `log2_H,               // 高度 / 行号的位宽
    parameter TOTAL_BUF_RD_LATENCY = `TOTAL_BUF_RD_LATENCY  // 读请求握手到数据出 BUF 的拍数(4),给 MAC 的控制位按它延迟
)
(
    input                                  clk,                          // 时钟
    input                                  rst_n,                        // 复位,低有效

    // from CSR
    input                                  start,                        // 启动脉冲,一拍

    input  [log2_P-1:0]                    Py,                           // 纵向 padding:上边补几行(CSR reg19)
    input  [log2_P-1:0]                    Px,                           // 横向 padding:左边补几列(CSR reg20)
    input  [log2_S-1:0]                    Sx,                           // 横向 stride(CSR reg21)
    input  [log2_S-1:0]                    Sy,                           // 纵向 stride(CSR reg22)
    input  [log2_K-1:0]                    Kx,                           // 核宽(CSR reg23)
    input  [log2_K-1:0]                    Ky,                           // 核高(CSR reg24)
    input  [log2_CH-LOG2_TIN-1:0]          CHin_div_Tin,                 // ceil(CHin/Tin)
    input  [log2_CH-LOG2_TOUT-1:0]         CHout_div_Tout,               // ceil(CHout/Tout)
    // reg14 硬件 CHout 拆分:本趟要遍历的输出通道组数 = CHout_div_Tout/split_times。
    //   reg14==0 时 conv_top 传入 == CHout_div_Tout(退化成不拆分,逐 bit 相同)。
    input  [log2_CH-LOG2_TOUT-1:0]         chout_per_split,              // 本趟要算的输出通道组数(reg14=0 时 = CHout_div_Tout)
    input  [log2_W-1:0]                    Wout,                         // 输出宽度,像素(CSR reg5)
    input  [(log2_W+log2_H-1):0]           Hout_x_Wout,                  // Wout*Hout
    input  [log2_H-1:0]                    Hout,                         // 输出高度,像素(CSR reg6),没有人读
    input  [(log2_W+log2_H-LOG2_TOUT-1):0] Hout_x_Wout_div_Tout,         // ceil(Wout*Hout/Tout) = 像素条条数

    // to CSR
    output                                 done,                         // 最后一步读请求握手的那一拍,一拍脉冲

    // to BUF for Backpressure
    output                                 CHinKyKx_max_now_comb,        // 当前这一步处在最后一个 tap(这次读会出一拍结果),组合

    // axis to BUF
    output                                 rd_feature_data_vld,          // 激活读请求 vld = 工作中(start 置位、done 清零)
    output [log2_H:0]                      rd_feature_hin,               // 读坐标:输入行号,多 1 位当符号位(负数是 padding)
    output [log2_W:0]                      rd_feature_win,               // 读坐标:输入列号,多 1 位当符号位(负数是 padding)
    output [log2_CH-1:0]                   rd_feature_chin,              // 读坐标:第几个 Tin 组
    output                                 rd_stripe_pix_loop_end_comb,  // 本条、本 tap 最后一个像素的读请求握手那拍,组合
    input                                  rd_feature_data_rdy,          // 就绪:BUF 能收这次激活读请求(与 rd_feature_data_vld 同拍为 1 才算发出)

    // data to CMAC
    output                                 CHinKyKx_max_now,             // 这一拍进 MAC 的数据属于最后一个 tap(已与 BUF2MAC_dat 对齐)
    output                                 stripe_pix_loop_start,        // 这一拍进 MAC 的是条内第一个像素(已与 BUF2MAC_dat 对齐)
    output                                 stripe_pix_loop_end,          // 这一拍进 MAC 的是条内最后一个像素(已与 BUF2MAC_dat 对齐)
    output                                 CHinKyKx_loop_end             // 这一拍是一个输出通道组最后一个 tap 的最后一个像素(已对齐)
`ifdef I8_PC_GRP_FROM_DAT
    // the output-group index of the data currently entering the MAC, delayed by the same
    //   TOTAL_BUF_RD_LATENCY as the control signals above -> aligned with dat_vld at conv_core_top.
    ,output [log2_CH-1:0]chout_grp_aligned  // 这一拍进 MAC 的数据属于第几个输出通道组(已与 BUF2MAC_dat 对齐)
`endif
);

//=== 1. 六层计数器 ================================================
wire [LOG2_TOUT-1:0] stripe_len_now;
reg  [LOG2_TOUT-1:0] stripe_pix_cnt;
wire                 stripe_pix_cnt_is_max_now = (stripe_pix_cnt == stripe_len_now);
wire                 stripe_pix_cnt_will_update_now = rd_feature_data_vld & rd_feature_data_rdy;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        stripe_pix_cnt <= 'd0;
    else
        if (stripe_pix_cnt_will_update_now)
        begin
            if (stripe_pix_cnt_is_max_now)
                stripe_pix_cnt <= 'd0;
            else
                stripe_pix_cnt <= stripe_pix_cnt + 'd1;
        end


reg  [log2_K-1:0] kx;
wire              kx_is_max_now = (kx == Kx - 1);
wire              kx_will_update_now = (stripe_pix_cnt_is_max_now & stripe_pix_cnt_will_update_now);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        kx <= 'd0;
    else
        if (kx_will_update_now)
        begin
            if (kx_is_max_now)
                kx <= 'd0;
            else
                kx <= kx + 'd1;
        end

reg  [log2_K-1:0] ky;
wire              ky_is_max_now = (ky == Ky - 1);
wire              ky_will_update_now = kx_is_max_now & kx_will_update_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        ky <= 'd0;
    else
        if (ky_will_update_now)
        begin
            if (ky_is_max_now)
                ky <= 'd0;
            else
                ky <= ky + 'd1;
        end


reg  [log2_CH-1:0] chin;  // index of group input channel
wire               chin_is_max_now = (chin == (CHin_div_Tin - 1));
wire               chin_will_update_now = (ky_will_update_now & ky_is_max_now);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        chin <= 'd0;
    else
        if (chin_will_update_now)
        begin
            if (chin_is_max_now)
                chin <= 'd0;
            else
                chin <= chin + 'd1;
        end

// chout(通道组)在 stripe_cnt(像素条)里面。
//   嵌套:... chin → chout → stripe_cnt。即每条像素条先把 chout=0 的全部 tap 跑完,
//   再跑 chout=1(同一批像素重新流)。
//   chout 在一个通道组的 tap 全部完成时推进;stripe_cnt 在所有 chout 组都完成时才推进。
//   下游的写回(u_activation_wdma)和残差读(u_resadd_rdma,都是公共 DMA)都是按这个顺序数的。
reg [log2_CH-1:0] chout;  // index of group output channel
// 上限改 chout_per_split-1(本趟只遍历子集);reg14==0 时 chout_per_split==CHout_div_Tout,等价原行为。
wire chout_is_max_now = (chout == (chout_per_split - 1));
wire chout_will_update_now = chin_is_max_now & chin_will_update_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        chout <= 'd0;
    else
        if (chout_will_update_now)
        begin
            if (chout_is_max_now)
                chout <= 'd0;
            else
                chout <= chout + 'd1;
        end

reg  [(log2_W+log2_H-LOG2_TOUT-1):0] stripe_cnt;  // Wout*Hout/Tout
wire                                 stripe_cnt_is_max_now = (stripe_cnt == (Hout_x_Wout_div_Tout - 1));
wire                                 stripe_cnt_will_update_now = chout_is_max_now & chout_will_update_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        stripe_cnt <= 'd0;
    else
        if (stripe_cnt_will_update_now)
        begin
            if (stripe_cnt_is_max_now)
                stripe_cnt <= 'd0;
            else
                stripe_cnt <= stripe_cnt + 'd1;
        end

assign stripe_len_now = stripe_cnt_is_max_now ? (Hout_x_Wout[LOG2_TOUT-1:0] - 1) : (TOUT - 1);

//=== 2. 输出像素坐标 ==============================================
reg [log2_W-1:0] wout_stripe_start;
reg [log2_H-1:0] hout_stripe_start;
reg [log2_W-1:0] wout;  //=cur_pixel%w_out;
reg [log2_H-1:0] hout;  //=cur_pixel/w_out;

reg [log2_W-1:0] wout_next;
reg [log2_H-1:0] hout_next;
always @(*)
begin
    if (wout == Wout - 1)
    begin
        wout_next = 'd0;
        hout_next = hout + 'd1;
    end
    else
    begin
        wout_next = wout + 'd1;
        hout_next = hout;
    end
end

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        wout_stripe_start <= 'd0;
        hout_stripe_start <= 'd0;
        wout <= 'd0;
        hout <= 'd0;
    end
    else
        if (stripe_pix_cnt_will_update_now)
        begin
            if (stripe_cnt_will_update_now)
            begin
                if (stripe_cnt_is_max_now)
                begin
                    wout_stripe_start <= 'd0;
                    hout_stripe_start <= 'd0;
                    wout <= 'd0;
                    hout <= 'd0;
                end
                else
                begin
                    wout <= wout_next;
                    hout <= hout_next;
                    wout_stripe_start <= wout_next;
                    hout_stripe_start <= hout_next;
                end
            end
            else
            begin
                if (stripe_pix_cnt_is_max_now)
                begin
                    wout <= wout_stripe_start;
                    hout <= hout_stripe_start;
                end
                else
                begin
                    wout <= wout_next;
                    hout <= hout_next;
                end
            end
        end


//=== 3. working、读坐标、组合标志 ==================================
reg dat_fsm_working;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dat_fsm_working <= 1'b0;
    else
        if (start)
            dat_fsm_working <= 1'b1;
        else
            if (done)
                dat_fsm_working <= 1'b0;

assign done = stripe_cnt_is_max_now & stripe_cnt_will_update_now;  // stripe_cnt 现在最外层,全部跑完 = stripe_cnt 绕回
assign rd_feature_data_vld = dat_fsm_working;

assign rd_feature_hin = hout * Sy - Py + ky; // signed
assign rd_feature_win = wout * Sx - Px + kx; // signed
assign rd_feature_chin = chin;

assign CHinKyKx_max_now_comb = kx_is_max_now & ky_is_max_now & chin_is_max_now;
assign rd_stripe_pix_loop_end_comb = (stripe_pix_cnt_is_max_now & stripe_pix_cnt_will_update_now);
wire CHinKyKx_loop_end_comb = chin_is_max_now & chin_will_update_now;
wire stripe_pix_loop_start_comb = ((stripe_pix_cnt == 0) & stripe_pix_cnt_will_update_now);

//=== 4. 控制位延迟线 ==============================================
`ifdef I8_PC_GRP_FROM_DAT
// chout rides the SAME delay line as the control signals, so it stays bit-for-bit in step with
//   them; the four original bits keep their exact positions, only parallel bits are added.
common_misc_vld_shift #
(
    .DATA_WIDTH (4 + log2_CH),
    .DEPTH      (TOTAL_BUF_RD_LATENCY)
)u_shift_reg
(
    .clk      (clk),
    .rst_n    (rst_n),
    .data_in  ({chout, CHinKyKx_max_now_comb, stripe_pix_loop_start_comb, rd_stripe_pix_loop_end_comb, CHinKyKx_loop_end_comb}),
    .data_out ({chout_grp_aligned, CHinKyKx_max_now, stripe_pix_loop_start, stripe_pix_loop_end, CHinKyKx_loop_end})
);
`else
common_misc_vld_shift #
(
    .DATA_WIDTH (4),
    .DEPTH      (TOTAL_BUF_RD_LATENCY)
)u_shift_reg
(
    .clk      (clk),
    .rst_n    (rst_n),
    .data_in  ({CHinKyKx_max_now_comb, stripe_pix_loop_start_comb, rd_stripe_pix_loop_end_comb, CHinKyKx_loop_end_comb}),
    .data_out ({CHinKyKx_max_now, stripe_pix_loop_start, stripe_pix_loop_end, CHinKyKx_loop_end})
);
`endif


endmodule
