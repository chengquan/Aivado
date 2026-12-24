`include "ELEM_defines.vh"
//=================================================================
// elem_dat2buf.v —— 逐元素子功能的「收数 + 运算」:收 MCIF 读回的 A / B 两路数据,配对,每 lane 运算,
//   把结果一拍一拍送出去(下游是 elem_ctrl_top 里的 u_fifo_cal_in)。
//
//   谁例化它:elem_ctrl_top(实例 u_dat2buf)。
//   它例化:  common_misc_hs_fifo u_hs_fifo(A 突发暂存,深 AXI_BURST_LEN)、elem_silu_shim u_silu_shim(mode 3 的 A 路查表)、
//            每 lane 一个 common_fp_appx_fp16addfp16_out_fp16 u_add 和 common_fp_appx_fp16multfp16_out_fp16 u_mul;
//            ELEM_VLA 时每 lane 再多 u_1ps / u_1psv / u_cmul / u_m7 / u_cadd。
//
//   数据怎么来:读命令(elem_ctrl_top 的 u_rdma)对每个突发先发 A 的读命令再发 B 的,所以读响应是「一整个 A 突发,
//   接着一整个 B 突发」,不是逐拍交替。ab_phase = 0 表示正在收 A 突发,1 表示正在收 B 突发,每收完一个突发翻转。
//     A 突发:经查表垫片 u_silu_shim 整段进 fifo。不看 fifo 的 data_in_rdy —— 靠「一个突发 ≤ AXI_BURST_LEN 拍
//             = fifo 深度,且上一个 B 突发已把 fifo 取空」保证不溢出。握手条件:working;mode 3 时还要垫片收得下
//             (shim_in_rdy,Tout 16 每 2 周期一拍)。别的 mode 垫片是组合直通,A 拍当拍进 fifo。
//     B 突发:每握手一拍,就从 fifo 取走队首的一拍 A 与它配对。握手条件:working、credit 不为 0;
//             mode 3 时还要 fifo 不空(A 拍查表要 PHASES + 3 个周期才进 fifo,B 突发开头可能要等最后几拍)。
//   本模块自己数拍数(突发内拍 → A/B 相位 → 行内突发 → 行 → 通道片),数完 n_groups × rows 行即结束。
//
//   每 lane 的运算(lane i = 数据的 [16*i +: 16]):见 elem_ctrl_top.v 文件头的 mode 表。
//     u_add 算 a + b(mode 1 时把 b 的符号位取反 = 减),u_mul 算 a × b,输出各有一级寄存器;
//     out_dat 是在这些寄存器输出之间做的组合选择。
//
//   延迟(B 拍握手 → out_dat_vld):
//     mode 0..3、以及 ELEM_VLA 的 mode 6    1 拍
//     ELEM_VLA 的 mode 4 / 5 / 7            2 拍(乘法器 1 拍 + 加法器或第二个乘法器 1 拍;vld 多延一拍)
//
//   反压:输出没有 rdy。本模块用 credit 限流 —— 复位值 Elementwise_credit_cnt(= 下游 FIFO 深度),
//         每收一拍 B 减 1,下游 FIFO 被取走一拍(credit_vld)加 1,为 0 时不再收 B。
//
//   宏:ELEM_VLA  多两个输入 bc_s / bc_t,out_dat 由 reg 变 wire,多出 mode 4..7;
//       ELEM_GELU mode 3 输出查表结果本身,不乘 b;
//       M7_PROBE  两条仿真用的 $display,引用了 ELEM_VLA 才有的信号,必须和 ELEM_VLA 一起开。
//
//   目录:
//     1. credit
//     2. 计数器(突发内拍、A/B 相位、行内突发、行、通道片)与 working
//     3. A 路(查表垫片 + fifo)与 B 路
//     4. 每 lane 的运算与输出选择
//     5. 输出 vld
//=================================================================

module elem_dat2buf
#(
    parameter TOUT                   = 16,                     // 每拍 AXI 数据里的 FP16 个数(2 的幂;transformer bit 为 16)
    parameter LOG2_TOUT              = $clog2(TOUT),              // log2(TOUT);除以 TOUT 都写成右移它
    parameter AXI_DW                 = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN          = `AXI_BURST_LEN,            // 一个满突发的拍数;上层没传,取宏 `AXI_BURST_LEN;也是 A 突发 FIFO 的深度
    parameter Elementwise_credit_cnt = `Elementwise_credit_cnt,   // credit 上限 = 下游 u_fifo_cal_in 的深度(3)
    parameter MAX_DAT_DW             = `MAX_DAT_DW,               // 一个数据元素的位宽(FP16 = 16)
    parameter Tb                     = `Tb,                       // 恒 1(宏 `Tb),只出现在位宽式子里
    parameter log2_AXI_BURST_LEN     = `log2_AXI_BURST_LEN,       // 突发长度的 log2,也是包里「拍数-1」字段的位宽
    parameter log2_CH                = `log2_CH,                  // 通道计数的位宽(16)
    parameter log2_H                 = `log2_H,                   // 行计数的位宽(16)
    parameter log2_W                 = `log2_W                    // 每行像素计数的位宽(16)
)
(
    input                               clk,                       // 时钟
    input                               rst_n,                     // 复位,低有效
    input                               start,                     // 1 拍脉冲,置 working(计数器、credit 不清零)

    // from CSR
    input      [log2_W-1:0]             t,                       // 每行像素数 = 每行拍数,按 AXI_BURST_LEN 切突发
    input      [log2_H-1:0]             rows,                       // 行数
    input      [log2_CH-1:0]            n_groups,             // 通道片数 = 通道数 / TOUT(16 位,见 elem_ctrl_top.v)
    input      [2:0]                    elem_mode,              // 扩到 3 位(原 2 位已用满 0..3)
`ifdef ELEM_VLA
    // VLA 扩展 mode 4/5 的【广播】参数:每 lane 一个 FP16,整个 op 期间准静态。
    //   AdaLN 的 scale/shift、门控残差的 gate 都是 per-channel 向量,按 token 广播,
    //   不是逐元素的第二操作数 —— 所以走 CSR 而不是 B 路 DMA。
    input      [MAX_DAT_DW*TOUT*Tb-1:0] bc_s,                      // mode4: scale   mode5: gate
    input      [MAX_DAT_DW*TOUT*Tb-1:0] bc_t,                      // mode4: shift   (mode5 不用)
`endif
    input                               credit_vld,                // 下游 u_fifo_cal_in 被取走一拍,归还 1 个 credit

    // MCIF 读响应(A 突发与 B 突发先后到达)
    input                               mcif2elem_rd_resp_vld,  // MCIF 读响应(数据):有效
    input      [AXI_DW-1:0]             mcif2elem_rd_resp_pkt,  // 一拍 = TOUT 个 FP16,lane i 在 [16i+:16]
    output                              mcif2elem_rd_resp_rdy,  // A 突发 = working(mode 3 再等 shim_in_rdy);B 突发 = working 且 credit 不为 0(mode 3 再等 fifo 不空)
    output                              elem2mcif_rd_fifo_pop,  // 读响应握手那拍为 1,MCIF 据此归还 1 个读 credit(A、B 都算)

    output reg                          out_dat_vld,       // B 拍握手后 1 拍的单拍脉冲(ELEM_VLA 的 mode 4/5/7 为 2 拍)
`ifdef ELEM_VLA
    output     [MAX_DAT_DW*TOUT*Tb-1:0] out_dat            // TOUT 个 FP16 结果,lane i 在 [16i+:16];组合输出,vld 那拍有效
`else
    output reg [MAX_DAT_DW*TOUT*Tb-1:0] out_dat            // TOUT 个 FP16 结果,lane i 在 [16i+:16];组合输出,vld 那拍有效
`endif
);
assign elem2mcif_rd_fifo_pop = mcif2elem_rd_resp_vld & mcif2elem_rd_resp_rdy;

//=== 1. credit =================================================================
reg  [1:0]                      ab_phase;  // 0 = 正在收 A 突发,1 = 正在收 B 突发(声明了 2 位,只用到 0 / 1)
reg  [Elementwise_credit_cnt:0] credit_cnt;
wire                            FSM_go = credit_cnt != 0;
wire                            credit_cnt_decrease = FSM_go & mcif2elem_rd_resp_vld & mcif2elem_rd_resp_rdy & (ab_phase == 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        credit_cnt <= Elementwise_credit_cnt;
    else
        case ({credit_cnt_decrease, credit_vld})
        2'b01: begin if (credit_cnt != Elementwise_credit_cnt) credit_cnt <= credit_cnt + 1; end
        2'b10: credit_cnt <= credit_cnt - 1;
        endcase


//=== 2. 计数器(突发内拍、A/B 相位、行内突发、行、通道片)与 working ============
// len_cnt = 突发内第几拍;cmd_length = 本突发拍数 - 1(行内最后一个突发取 t-1 的低位,其余是满突发);
// k = 行内第几个突发;hin = 第几行;chin = 第几个通道片。与读写 DMA(elem_ctrl_top 的 u_rdma / u_wdma)的循环同构。
wire [log2_W-1:0]             Win_minus1 = t - 1;
wire [log2_AXI_BURST_LEN-1:0] cmd_length;
reg  [log2_AXI_BURST_LEN-1:0] len_cnt;
wire                          len_cnt_will_update_now = mcif2elem_rd_resp_vld & mcif2elem_rd_resp_rdy;
wire                          len_cnt_is_max_now = (len_cnt == cmd_length);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        len_cnt <= 0;
    else
        if (len_cnt_will_update_now)
        begin
            if (len_cnt_is_max_now)
                len_cnt <= 0;
            else
                len_cnt <= len_cnt + 1;
        end

wire ab_phase_will_update_now = len_cnt_will_update_now & len_cnt_is_max_now;
wire ab_phase_is_max_now = (ab_phase == 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        ab_phase <= 0;
    else
        if (ab_phase_will_update_now)
        begin
            if (ab_phase_is_max_now)
                ab_phase <= 0;
            else
                ab_phase <= ab_phase + 1;
        end


reg  [log2_W-log2_AXI_BURST_LEN-1:0] k;
wire                                 k_will_update_now = ab_phase_will_update_now & ab_phase_is_max_now;
wire                                 k_is_max_now = (k == (Win_minus1 >> log2_AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        k <= 0;
    end
    else
    begin
        if (k_will_update_now)
        begin
            if (k_is_max_now)
            begin
                k <= 0;
            end
            else
            begin
                k <= k + 1;
            end
        end
    end

assign cmd_length = (k_is_max_now ? (Win_minus1[log2_AXI_BURST_LEN-1:0]) : (AXI_BURST_LEN - 1));

reg  [log2_H-1:0] hin;
wire              hin_will_update_now = k_will_update_now & k_is_max_now;
wire              hin_is_max_now = (hin == rows - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        hin <= 0;
    end
    else
    begin
        if (hin_will_update_now)
        begin
            if (hin_is_max_now)
            begin
                hin <= 0;
            end
            else
            begin
                hin <= hin + 1;
            end
        end
    end


reg  [log2_CH-1:0] chin;
wire               chin_will_update_now;
wire               chin_is_max_now;
assign chin_will_update_now = hin_will_update_now & hin_is_max_now;
assign chin_is_max_now = (chin == n_groups - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        chin <= 0;
    end
    else
    begin
        if (chin_will_update_now)
        begin
            if (chin_is_max_now)
            begin
                chin <= 0;
            end
            else
            begin
                chin <= chin + 1;
            end
        end
    end

reg  working;
wire dat_rx_done = chin_will_update_now & chin_is_max_now;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (dat_rx_done)
                working <= 1'b0;

//=== 3. A 路(查表垫片 + fifo)与 B 路 =========================================
// A 拍:MCIF 读响应 → u_silu_shim(mode 3 查表,别的 mode 组合直通)→ u_hs_fifo。
// B 拍握手那拍弹出 fifo 队首(b_hs),与这一拍 B 配对。fifo_data_in_rdy 接着 fifo 的 data_in_rdy,但没有逻辑看它(理由见文件头)。
wire lut_en = (elem_mode == 3'd3);  // mode 3:A 路查表(SiLU 表;ELEM_GELU 时是 GELU 表)

wire              shim_in_rdy;
wire              fifo_data_in_vld;
wire [AXI_DW-1:0] fifo_data_in_dat;
wire              fifo_data_in_rdy;
wire              fifo_data_out_vld;
wire [AXI_DW-1:0] fifo_data_out_dat;

assign mcif2elem_rd_resp_rdy = ab_phase == 0 ? (working & shim_in_rdy)
                                                : (working & FSM_go & (lut_en ? fifo_data_out_vld : 1'b1));

wire b_hs = (ab_phase == 1) & mcif2elem_rd_resp_vld & mcif2elem_rd_resp_rdy;  // 一拍 B 握手 = 用掉 fifo 队首的一拍 A

elem_silu_shim #
(
    .AXI_DW (AXI_DW)
)u_silu_shim
(
    .clk     (clk),
    .rst_n   (rst_n),
    .en      (lut_en),
    .in_vld  ((ab_phase == 0) & working & mcif2elem_rd_resp_vld),
    .in_rdy  (shim_in_rdy),
    .in_pkt  (mcif2elem_rd_resp_pkt),
    .out_vld (fifo_data_in_vld),
    .out_pkt (fifo_data_in_dat)
);

common_misc_hs_fifo #
(
    .DATA_WIDTH      (AXI_DW),
    .FIFO_DEPTH      (AXI_BURST_LEN),
    .log2_FIFO_DEPTH (log2_AXI_BURST_LEN)
)u_hs_fifo
(
    .clk          (clk),
    .rst_n        (rst_n),

    .data_in_vld  (fifo_data_in_vld),
    .data_in      (fifo_data_in_dat),
    .data_in_rdy  (fifo_data_in_rdy),

    .data_out_vld (fifo_data_out_vld),
    .data_out     (fifo_data_out_dat),
    .data_out_rdy (b_hs)
);

wire [AXI_DW-1:0] A_dat = fifo_data_out_dat;
wire [AXI_DW-1:0] B_dat = ab_phase == 1 ? mcif2elem_rd_resp_pkt : 0;

`ifdef ELEM_GELU
// mode 3 = gelu(A),不乘 B:A 路查的是 gelu_lut.hex,fifo 队首 A_dat 已经是 gelu(A)。
//   打一拍与 1 拍的 u_add / u_mul 对齐,直接作输出。
reg [AXI_DW-1:0] A_dat_d1;
always @(posedge clk) A_dat_d1 <= A_dat;
`endif

`ifdef M7_PROBE
// 探针:mode7 到底收到什么(只在需要时开,不进正常构建)。
//   lane[0].chain_mul_a / chain_mul_b 是 ELEM_VLA 分支里的信号,所以 M7_PROBE 必须和 ELEM_VLA 一起定义。
//   $display 格式串里的 cnt / tp1 / tp2 / cm_a / cm_b 只是打印标签,对应的实参是 ab_phase / a_lane / b_lane /
//   chain_mul_a / chain_mul_b。
always @(posedge clk)
  if (rst_n && mcif2elem_rd_resp_vld && mcif2elem_rd_resp_rdy)
    $display("  [m7] mode=%0d cnt=%0d A=%h B=%h tp1=%h tp2=%h",
             elem_mode, ab_phase, A_dat[15:0], B_dat[15:0], a_lane[0], b_lane[0]);
always @(posedge clk)
  if (rst_n && out_dat_vld)
    $display("  [m7-out] out=%h cm_a=%h cm_b=%h", out_dat[15:0],
             lane[0].chain_mul_a, lane[0].chain_mul_b);
`endif
//=== 4. 每 lane 的运算与输出选择 ===============================================
`ifdef ELEM_VLA
reg  [MAX_DAT_DW*TOUT*Tb-1:0] out_dat_comb;  // 组合结果,再由外层决定是否打拍
`endif
reg  [MAX_DAT_DW-1:0]         a_lane[TOUT*Tb-1:0];
reg  [MAX_DAT_DW-1:0]         b_lane[TOUT*Tb-1:0];
reg  [MAX_DAT_DW-1:0]         b_lane_addend[TOUT*Tb-1:0];
wire [MAX_DAT_DW-1:0]         mul_out[TOUT*Tb-1:0];
wire [MAX_DAT_DW-1:0]         add_out[TOUT*Tb-1:0];
genvar i;
generate
    for (i = 0; i < TOUT * Tb; i = i + 1)
    begin:lane
        always @(*)
        begin
            a_lane[i] = A_dat[MAX_DAT_DW*i+:MAX_DAT_DW];
            b_lane[i] = B_dat[MAX_DAT_DW*i+:MAX_DAT_DW];
            b_lane_addend[i] = elem_mode == 1 ? {~b_lane[i][MAX_DAT_DW-1], b_lane[i][MAX_DAT_DW-2:0]} : b_lane[i];
        end

        common_fp_appx_fp16addfp16_out_fp16 u_add
        (
            .clk (clk),
            .A   (a_lane[i]),
            .B   (b_lane_addend[i]),
            .out (add_out[i])
        );

        common_fp_appx_fp16multfp16_out_fp16 u_mul
        (
            .clk (clk),
            .A   (a_lane[i]),
            .B   (b_lane[i]),
            .out (mul_out[i])
        );

`ifdef ELEM_VLA
        // mode 4/5 需要 mul 与 add 【串联】(现有 add/mul 是并联二选一)。
        //   mode4 AdaLN 调制: out = a*(1+s) + t   —— a 来自 A 路(已归一化), s/t 广播
        //   mode5 门控残差  : out = a + b*g       —— a 来自 A 路, b 来自 B 路, g 广播
        //   两者都是"一次乘 + 一次加",故共用一条支路,只换操作数。
        wire [MAX_DAT_DW-1:0] bc_s_lane = bc_s[MAX_DAT_DW*i+:MAX_DAT_DW];
        wire [MAX_DAT_DW-1:0] bc_t_lane = bc_t[MAX_DAT_DW*i+:MAX_DAT_DW];
        // 时序:out_dat 是组合输出,数据不能靠打拍去对齐,只能让 out_dat_vld 跟着链路的拍数走。
        //   vld 的延迟必须和链路的真实拍数一致,多算一拍就采到别的拍的组合值(错位数据)。
        //
        //   拍数(以 common/fp 里的源码为准):
        //     common_fp_appx_fp16addfp16_out_fp16  的 out 在 posedge clk 赋值 -> 【1 拍】
        //     common_fp_appx_fp16multfp16_out_fp16 的 out 在 posedge clk 赋值 -> 【1 拍】
        //     (纯组合的是同文件里带 _comb 后缀的模块,这里没有用。)
        //   所以 mode0-3 = 1 拍(u_add / u_mul 并联,各 1 拍)。
        //   本支路:u_cmul(1 拍)-> u_cadd(1 拍)= 【2 拍】,由 5. 段的 mode_is_2cyc 把 vld 多延一拍来对齐。
        //   u_1ps 算的 1+s 两个输入都是准静态的,运算开始前早已稳定,它那一级寄存器不占延迟。
        wire [MAX_DAT_DW-1:0] one_plus_s, chain_mul, chain_out;
        common_fp_appx_fp16addfp16_out_fp16 u_1ps (.clk(clk), .A(16'h3C00), .B(bc_s_lane), .out(one_plus_s));
        // mode7 = per-channel AdaLN 的 scale 那一半:out = a*(1+s[c])(完整的 AdaLN 是 a*(1+s[c]) + t[c])
        //   s 不再是标量广播,而是从 B 路 DMA 流进来的向量。
        //   真实 DiT 的 AdaLN scale/shift 是 1536 维 per-channel,标量版用不了。
        //   B 路按通道走,lane i 天然对应通道 i -> 无需跨 lane 重排。
        //   代价:一次 op 只能施加 scale;shift 由紧随的 mode0(加法)完成。
        reg [MAX_DAT_DW-1:0] a_lane_d1;
        always @(posedge clk)
            if (mcif2elem_rd_resp_vld && mcif2elem_rd_resp_rdy)
                a_lane_d1 <= a_lane[i];
        wire [MAX_DAT_DW-1:0] one_plus_b;
        common_fp_appx_fp16addfp16_out_fp16 u_1psv (.clk(clk), .A(16'h3C00), .B(b_lane[i]), .out(one_plus_b));
        //   mode7 用与 mode5 相同的配对:乘法器吃【当拍 B】,
        //     与之相乘/相加的 A 侧一律用【延迟一拍的 a_lane_d1】(理由见下面 chain_add_b 处的 ①②)。
        wire [MAX_DAT_DW-1:0] chain_mul_a = (elem_mode == 3'd4) ? a_lane[i] : b_lane[i];
        wire [MAX_DAT_DW-1:0] chain_mul_b = (elem_mode == 3'd4) ? one_plus_s : bc_s_lane;
        common_fp_appx_fp16multfp16_out_fp16 u_cmul (.clk(clk), .A(chain_mul_a), .B(chain_mul_b), .out(chain_mul));
        // mode7: out = a_lane_d1 × one_plus_b。两个操作数都是「握手拍的值晚一拍」(one_plus_b 是 u_1psv 的寄存输出),
        //   u_m7 再 1 拍 -> 握手后 2 拍出结果,与 mode4/5 同样要多延一拍 vld。
        wire [MAX_DAT_DW-1:0] mode7_out;
        common_fp_appx_fp16multfp16_out_fp16 u_m7 (.clk(clk), .A(a_lane_d1), .B(one_plus_b), .out(mode7_out));
        // 加法侧操作数的对齐由两个事实决定:
        //   ① ab_phase 只在【整个 burst 结束】时翻,A 突发已整段进了 fifo,B 突发期间每握手一拍出队一拍 ->
        //      A/B 是"前半 burst 全 A、后半 burst 全 B"配对,不是每拍交替。
        //   ② appx_FP16mult 有【一级 posedge】-> chain_mul 比 chain_mul_a/chain_mul_b 晚一拍。
        //   所以加法侧必须取【上一个握手拍】的 a_lane,才能与 chain_mul 对齐。
        //   mode4 的加数是常数 bc_t_lane,不受②影响。
        //   mode7 只做乘(shift 交给后续 mode0),故加数为 0
        wire [MAX_DAT_DW-1:0] chain_add_b = (elem_mode == 3'd4) ? bc_t_lane
                                   : (elem_mode == 3'd7) ? {MAX_DAT_DW{1'b0}} : a_lane_d1;
        common_fp_appx_fp16addfp16_out_fp16 u_cadd (.clk(clk), .A(chain_mul), .B(chain_add_b), .out(chain_out));
        // ReLU:与 mode0-3 的乘法器同为 1 拍(无条件打拍,与 mul_out 同步)
        reg [MAX_DAT_DW-1:0] relu_out;
        always @(posedge clk) relu_out <= a_lane[i][MAX_DAT_DW-1] ? {MAX_DAT_DW{1'b0}} : a_lane[i];
`endif

        always @(*)
`ifdef ELEM_VLA
            // mode 0..3 与不定义 ELEM_VLA 时【逐位一致】(ELEM_VLA 只加 4/5/6/7 四档)
            case (elem_mode)
              3'd4, 3'd5: out_dat_comb[MAX_DAT_DW*i+:MAX_DAT_DW] = chain_out;
              3'd7:       out_dat_comb[MAX_DAT_DW*i+:MAX_DAT_DW] = mode7_out;
              3'd6:       out_dat_comb[MAX_DAT_DW*i+:MAX_DAT_DW] = relu_out;
  `ifdef ELEM_GELU
              3'd3:       out_dat_comb[MAX_DAT_DW*i+:MAX_DAT_DW] = A_dat_d1[MAX_DAT_DW*i+:MAX_DAT_DW];
  `endif
              default:    out_dat_comb[MAX_DAT_DW*i+:MAX_DAT_DW] = elem_mode[1] ? mul_out[i] : add_out[i];
            endcase
`elsif ELEM_GELU
            out_dat[MAX_DAT_DW*i+:MAX_DAT_DW] = (elem_mode == 3'd3) ? A_dat_d1[MAX_DAT_DW*i+:MAX_DAT_DW] : (elem_mode[1] ? mul_out[i] : add_out[i]);  // mode 3 = gelu(A)
`else
            out_dat[MAX_DAT_DW*i+:MAX_DAT_DW] = elem_mode[1] ? mul_out[i] : add_out[i];  // mode 2/3 选乘(3=silu(a)*b)
`endif
    end

endgenerate

//=== 5. 输出 vld ===============================================================
// ELEM_VLA 的 mode4/5/7 链路比 mode0-3 多【一拍】:
//   mode0-3: u_add / u_mul(1拍) -> out_vld 在握手后一拍,正好。
//   mode4/5: u_cmul(1拍) + u_cadd(1拍,加法侧用 a_lane_d1 对齐) -> 结果要再晚一拍才稳。
//   mode7  : u_1psv(1拍) + u_m7(1拍) -> 同样晚一拍。
//   mode6(ReLU)无乘法器,relu_out 只 1 拍,与 mode0-3 同步 -> 【不延】。
//   不延 vld 的话第 0 个结果会丢在流水线里(OUT[0] 采到的是上一拍的残留)。
`ifdef ELEM_VLA
// mode4/5 的链路比 mode0-3 多一拍(u_cmul 1拍 + u_cadd 1拍)。
//   关键:out_dat 是【组合】输出 —— 只延 vld 不延数据,
//     采到的会是下一拍的组合值,且延后正好落在 ab_phase 已翻回 0 的拍,
//     多吐一个无效输出(m=4 时 ab_phase=0 的拍也会出 OUT)。
//   三种组合在 standalone tb(t=8)里的结果:只延 vld、数据不打拍 -> 对齐;
//     打数据 + 延 vld -> mode4/5 偏移 1 个;打数据、vld 不延 -> 偏移 2 个。
//   所以数据一律【不打拍】;mode4/5/7 只延 vld 一拍,mode6 不延。
reg b_hs_d1;  // b_hs 晚一拍(mode 4/5/7 的 vld)
// mode7 也在此列:它走的是 u_1psv -> u_m7 两级寄存器(不经过 u_cmul / u_cadd),握手后 2 拍出结果。
// ⚠ mode4/5/7 的对齐这里只按结构数过拍数;ELEM_VLA 不在常规的 lint / 回归配置里,改动后要单独带宏验证。
wire mode_is_2cyc = (elem_mode == 3'd4) || (elem_mode == 3'd5) || (elem_mode == 3'd7);
always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        b_hs_d1             <= 1'b0;
        out_dat_vld <= 1'b0;
    end else begin
        b_hs_d1             <= b_hs;
        out_dat_vld <= mode_is_2cyc ? b_hs_d1 : b_hs;  // mode4/5/7 延一拍,其余不延
    end
assign out_dat = out_dat_comb;   // 数据不打拍(打了反而偏移2)
`else
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        out_dat_vld <= 1'b0;
    else
        out_dat_vld <= b_hs;
`endif


endmodule
