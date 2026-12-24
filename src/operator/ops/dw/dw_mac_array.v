`include "CONV_defines.vh"
//=================================================================
// dw_mac_array -- DEPTHWISE 专用 MAC 阵列(逐通道 K×K 加权和 + per-channel requant)。
//   DW_LANES 条互相独立的通路,每条:K×K 乘加(组合)→ 寄存 acc_q → requant(组合)→ 寄存 out。
//
// 谁例化它:dw_engine(u_mac)、tb/tb_dw_mac_array.v。
//   它例化 common_core_requant(每条通路一个 u_req,common/core,没有时钟端口)。
//
// 形状:一次吃 DW_LANES 个通道、每通道 K×K 个像素,一次吐 DW_LANES 个 INT8 输出。
//   win / wt 按通路主序、窗口内 k 递增排:第 c 条通路的第 k 个 tap 在 [(c*KK+k)*8 +: 8]。
//   窗口 / stride / padding / 取数都不在本模块,由上层 dw_engine 取好窗送进来。
//
// 数值:acc = Σ_k win[k]*wt[k](INT8×INT8,K²≤9 项,32 bit 累加器绰绰有余),
//   随后过 common_core_requant 的 pc_mode=1 —— 与 convint8 【同一个模块】,
//   所以逐位语义天然一致,不需要另写一套 requant 再对拍。
//
// 延迟:2 拍(MAC 树寄存 → requant 寄存)。in_vld 到 out_vld 固定 2 拍,无背压、不能停。
//   数据寄存器没有使能,每拍都在走;in_vld 只是跟着数据走的标记。
//   relu 与 mult_i / bias_i / shift_i 在内部各延迟 1 拍与 acc_q 对齐,调用方在 in_vld 那拍给对即可。
//
// 宏:DW_USE_DSP —— 给每条通路的 acc_q 加 (* use_dsp = "yes" *)。
// ⚠ DW_LANES 的默认值三处不同(这里 64、dw_engine 32、dw_shell = 总线宽/8);
//   实际值总由上层覆盖,别依赖这里的默认。shift 的位宽 5 是字面量,不是参数。
//
// 为什么要它:convint8 的 Tin 维是为【跨通道求和】造的,而 depthwise 恰恰没有这一步。
//   把权重摆成对角矩阵借用那个阵列时,1024 个乘法器只有 32 个干活(3%),
//   于是 depthwise 只占 MobileNetV2 6.9% 的计算量却吃掉约 70% 的阵列时间。
//   本模块把「通道」摊到 DW_LANES 条独立通路上,每条通路自己做 K×K 归约 —— 每个乘法器都干活
//   (K=3 时每条通路 9 个:32 条 288 个,64 条 576 个)。
//=================================================================
module dw_mac_array #
(
    parameter DW_LANES = 64,    // 并行通道数(build 旋钮,和 Tout 同性质)
    parameter K        = 3,     // 核边长;窗口 = K*K
    parameter DAT_DW   = 8,     // 一个像素的位宽(INT8)
    parameter WT_DW    = 8,     // 一个权重的位宽(INT8)
    parameter ACC_DW   = 32,    // 每通道 K*K 项和的累加器位宽,也是 requant 的输入宽
    parameter MULT_DW  = 18,    // per-channel requant 乘数位宽
    parameter BIAS_DW  = 16,    // per-channel requant 偏置位宽
    parameter KK       = K * K  // 窗口 tap 数,随 K 算出
)
(
    input                               clk,      // 时钟
    input                               rst_n,    // 复位,低有效

    input                               in_vld,   // 本拍 win / wt 有效;out_vld 固定晚 2 拍,不能停
    input      [DW_LANES*KK*DAT_DW-1:0] win,      // 每通道 K*K 个像素(lane-major, 窗口内 k 递增)
    input      [DW_LANES*KK*WT_DW-1:0]  wt,       // 每通道 K*K 个权重(同序)
    // per-channel requant(与 convint8 的 parambuf 同一套语义)
    input      [DW_LANES*MULT_DW-1:0]   mult_i,   // 每通道一个乘数,第 c 通道在 [c*MULT_DW +: MULT_DW],与 in_vld 同拍给
    input      [DW_LANES*BIAS_DW-1:0]   bias_i,   // 每通道一个偏置,第 c 通道在 [c*BIAS_DW +: BIAS_DW]
    input      [DW_LANES*5-1:0]         shift_i,  // 每通道 5 位右移量,第 c 通道在 [c*5 +: 5]
    input                               relu,     // 1 = 输出过 ReLU;与 in_vld 同拍给,内部延迟 1 拍对齐

    output reg                          out_vld,  // in_vld 晚 2 拍,本拍 out 有效
    output reg [DW_LANES*DAT_DW-1:0]    out       // DW_LANES 个 INT8 结果,第 c 通道在 [c*DAT_DW +: DAT_DW]
);

    wire signed [DAT_DW-1:0] q_lane [DW_LANES-1:0];  // 每通道 requant 后的 INT8

    // relu 也必须跟着数据延迟一拍。它是逐层的旋钮,层与层之间会变;不延迟的话,
    //   切层那一拍还在流水线里的那个窗口会吃到【下一层】的 relu(tb 在中途翻转 relu 覆盖这一点)。
    reg relu_q;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) relu_q <= 1'b0; else relu_q <= relu;

    // ---- 每通道一条独立通路:K*K 乘加树 → 寄存 → requant → 寄存 ----
    genvar c, k;
    generate
        for (c = 0; c < DW_LANES; c = c + 1) begin : lane
            // 乘积项(有符号 8×8 → 16 bit,符号扩展到 ACC_DW 再求和)
            wire signed [ACC_DW-1:0] prod [KK-1:0];
            for (k = 0; k < KK; k = k + 1) begin : tap
                wire signed [DAT_DW-1:0] d = win[(c*KK + k)*DAT_DW +: DAT_DW];
                wire signed [WT_DW-1:0]  w = wt [(c*KK + k)*WT_DW  +: WT_DW ];
                assign prod[k] = $signed(d) * $signed(w);
            end

            // 求和(K*K ≤ 9 项,组合树;综合器会自己平衡)
            // DW_USE_DSP:32 lane × 9 tap = 288 个 8×8 乘法,默认全落在 LUT 里(OOC 综合
            //   逻辑 LUT 38.7k)。片上 DSP 还剩一千多颗,定义这个宏就挪过去;宏控便于两种对比。
`ifdef DW_USE_DSP
            (* use_dsp = "yes" *)
`endif
            reg signed [ACC_DW-1:0] acc_q;
            integer kk_;
            reg signed [ACC_DW-1:0] acc_c;
            always @(*) begin
                acc_c = {ACC_DW{1'b0}};
                for (kk_ = 0; kk_ < KK; kk_ = kk_ + 1)
                    acc_c = acc_c + prod[kk_];
            end
            always @(posedge clk or negedge rst_n)
                if (~rst_n) acc_q <= {ACC_DW{1'b0}};
                else        acc_q <= acc_c;

            // requant 的 per-channel 参数要跟着数据一起延迟一拍,否则和 acc_q 错位
            reg [MULT_DW-1:0] mult_q;
            reg [BIAS_DW-1:0] bias_q;
            reg [4:0]         shift_q;
            always @(posedge clk) begin
                mult_q  <= mult_i [c*MULT_DW +: MULT_DW];
                bias_q  <= bias_i [c*BIAS_DW +: BIAS_DW];
                shift_q <= shift_i[c*5       +: 5      ];
            end

            // 复用 convint8 那颗已板验的 requant,pc_mode 恒 1
            common_core_requant #(.IN_DW(ACC_DW), .OUT_DW(DAT_DW),
                               .MULT_DW(MULT_DW), .BIAS_DW(BIAS_DW)) u_req (
                .acc_i   (acc_q),
                .shift   (shift_q),
                .relu    (relu_q),
                .pc_mode (1'b1),
                .mult    (mult_q),
                .bias    (bias_q),
                .q_o     (q_lane[c])
            );
        end
    endgenerate

    // out 由【单个】always 统一寄存:generate 里每条通路各写一片会造成多驱动。
    integer oi_;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) out <= {(DW_LANES*DAT_DW){1'b0}};
        else for (oi_ = 0; oi_ < DW_LANES; oi_ = oi_ + 1)
            out[oi_*DAT_DW +: DAT_DW] <= q_lane[oi_];

    // in_vld 到 out_vld 固定 2 拍(acc 寄存 + out 寄存)
    reg vld_d1;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin vld_d1 <= 1'b0; out_vld <= 1'b0; end
        else        begin vld_d1 <= in_vld; out_vld <= vld_d1; end

endmodule
