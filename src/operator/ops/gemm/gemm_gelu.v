//-----------------------------------------------------------------
// gemm_gelu.v —— MVM 核输出侧的 post-fusion 单元(FP16):可选的 per-channel bias 加 + 可选的 GELU。
//   本文件两个模块:
//     gemm_gelu       时序版,进综合设计。上级 gemm_top(u_gelu),夹在阵列输出与输出 FIFO 之间。
//     gemm_gelu_comb  纯组合版,只算 GELU、没有 bias。不在综合设计里,只被 tb/tb_gelu.v 当参考模型对拍。
//
//   gemm_gelu 的接口:纯前馈、没有反压。in_vld / in_dat 进,固定 5 拍后 out_vld / out_dat 出
//     (定义 GELU_PIPE7 时 7 拍);每拍 TOUT 个 FP16 lane 并行、互不相干。
//     en=0      不做 GELU,数据仍走完整条流水(延迟不变)。
//     bias_en=1 进 GELU / 直通之前每个 lane 先加 bias_dat 的对应 16 位;=0 时绕过加法器,逐位等于输入。
//     en 随数据逐级打拍;bias_en / bias_dat 在入口与 in_dat 同拍寄存一次。
//     主要参数:TOUT(lane 数)。下级:每个 lane 一组 appx_FP16addFP16 / appx_FP16multFP16 组合件。
//
//   流水(寄存器名 ← 这一级之前的组合逻辑):
//     ① in_dat_s0 / bias_dat_s0 / bias_en_s0   入口寄存
//     ② xb_s0b                                 bias 加(1 个 FP16 加法 + 旁路 mux)
//     ③ x_s1 / zsign_s1 / u2_s1                z = x/√2 → |z| → clip → u = t+β → u2 = u·u
//     ④ x_s2 / g0_s2                           au2 = α·u2 → Lp = au2+1 → L = sgn(z)·Lp → g0 = 1+L
//     ⑤ out_dat                                g = 0.5·g0 → y = x·g;en_s2 ? y : x
//     GELU_PIPE7:③ 中间(clip 之后)加一级 x_s1a / t_s1a / zsign_s1a,④ 中间(Lp 之后)加一级
//                 x_s2a / Lp_s2a / zsign_s2a,共 7 级;valid / en 链跟着多两拍。
//   ⚠ FP_DW 是参数,但模块体里到处写死 16(`+: 16`、[15:0]),实际不可调。
//
//   算法:整数/近似 GELU 二阶多项式(照 TCAS-I 2023 "An Integer-Only and
//   Group-Vector Systolic Accelerator for ViT" 第 5294 页公式 8-9,与本加速器同源):
//
//     GELU(x) ≈ x · 0.5 · [1 + L(x/√2)]
//     L(z)    = sgn(z) · [ α·(clip(|z|, max=−β) + β)² + 1 ]      α=−0.2888, β=−1.769
//
//   这个式子适合放在输出流上逐元素算:不依赖别的元素(不像 softmax / LN 要先扫 max / mean),
//     只用 FP16 乘 / 加(appx_FP16*_comb),没有 exp / tanh / 查表。论文给的平均误差 0.0082(86.7% 零误差)。
//
//   逐步(两个模块相同):
//     z   = x · (1/√2)                        [FP16 mult]
//     |z| = z 清符号位
//     t   = min(|z|, −β=1.769)                [FP16 比较选择:正数比 [14:0] 位模式]
//     u   = t + β  (β<0 → t−1.769)            [FP16 add]
//     u2  = u · u                             [FP16 mult]
//     Lp  = α·u2 + 1                          [FP16 mult, add]   (|z|<−β 区的正幅值)
//     L   = sgn(z) ? −Lp : +Lp                (翻符号位;z≥0 → +Lp)
//     g   = 0.5·(1 + L)                       [FP16 add, mult]
//     out = x · g                             [FP16 mult]
//
//   文件结构:
//     1. gemm_gelu_comb(参考模型)
//     2. gemm_gelu:2.1 常数与流水寄存器声明  2.2 逐 lane 数据通路(stage0b → stage3)  2.3 valid / en 流水
//-----------------------------------------------------------------
// ============================================================================
// 1. gemm_gelu_comb —— 纯组合 GELU(无 clk / valid、无 bias)。en=0 时旁路直通。
//   只被 tb/tb_gelu.v 例化,当 gemm_gelu 的参考模型;不在综合设计里。
//   综合设计用的是下面的流水版;这个组合版逐 lane 算法相同,当独立的参考实现。
// ============================================================================
module gemm_gelu_comb #(
    parameter TOUT  = 8,  // lane 数,例化时 = TOUT
    parameter FP_DW = 16  // 每个 lane 的位宽,只能是 16(模块体写死 16)
)(
    input                   en,      // 0 = 直通,1 = 做 GELU
    input  [TOUT*FP_DW-1:0] in_dat,  // TOUT 个 FP16,第 i 个 lane 在 [16i +: 16]
    output [TOUT*FP_DW-1:0] out_dat  // 逐 lane:en ? GELU(x) : x,组合
);
    localparam [15:0] C_RSQRT2 = 16'h39A8, C_ALPHA = 16'hB49F, C_BETA = 16'hBF13,
                      C_NBETA  = 16'h3F13, C_ONE   = 16'h3C00, C_HALF = 16'h3800;
    genvar i;
    generate
        for (i = 0; i < TOUT; i = i + 1) begin : LANE
            wire [15:0] x = in_dat[i*FP_DW +: 16];
            wire [15:0] z, u, u2, au2, Lp, g0, g, y;
            wire        d0, d1, d2, d3, d4, d5, d6, d7, d8, d9, d10, d11, d12, d13;
            common_fp_appx_fp16multfp16_out_fp16_comb u_mz (
                .A         (x),
                .B         (C_RSQRT2),
                .out       (z),
                .overflow  (d0),
                .underflow (d1)
            );
            wire        z_sign = z[15];
            wire [15:0] z_abs = {1'b0, z[14:0]};
            wire [15:0] t = (z_abs[14:0] > C_NBETA[14:0]) ? C_NBETA : z_abs;
            common_fp_appx_fp16addfp16_out_fp16_comb u_au (
                .A         (t),
                .B         (C_BETA),
                .out       (u),
                .overflow  (d2),
                .underflow (d3)
            );
            common_fp_appx_fp16multfp16_out_fp16_comb u_mu2 (
                .A         (u),
                .B         (u),
                .out       (u2),
                .overflow  (d4),
                .underflow (d5)
            );
            common_fp_appx_fp16multfp16_out_fp16_comb u_mau2 (
                .A         (C_ALPHA),
                .B         (u2),
                .out       (au2),
                .overflow  (d6),
                .underflow (d7)
            );
            common_fp_appx_fp16addfp16_out_fp16_comb u_alp (
                .A         (au2),
                .B         (C_ONE),
                .out       (Lp),
                .overflow  (d8),
                .underflow (d9)
            );
            wire [15:0] L = {z_sign ^ Lp[15], Lp[14:0]};
            common_fp_appx_fp16addfp16_out_fp16_comb u_ag0 (
                .A         (C_ONE),
                .B         (L),
                .out       (g0),
                .overflow  (d10),
                .underflow (d11)
            );
            common_fp_appx_fp16multfp16_out_fp16_comb u_mg (
                .A         (C_HALF),
                .B         (g0),
                .out       (g),
                .overflow  (d12),
                .underflow (d13)
            );
            wire dy0, dy1;
            common_fp_appx_fp16multfp16_out_fp16_comb u_my (
                .A         (x),
                .B         (g),
                .out       (y),
                .overflow  (dy0),
                .underflow (dy1)
            );
            assign out_dat[i*FP_DW +: 16] = en ? y : x;
        end
    endgenerate
endmodule

// ============================================================================
// 2. gemm_gelu —— 时序版(接口、延迟、各级内容见文件头)。
//
//   放在阵列输出与输出 FIFO 的入口之间(见 gemm_top),不在写回 DMA 里,所以写回 DMA(u_activation_wdma)的
//     dat_in_vld / rdy 握手不受影响。
//
//   为什么是这些级:
//     · GELU 本体 8 个 FP16 乘 / 加串起来是一条约 45 ns 的组合路径,分三段:
//       stage1 z→u→u2(3 个)| stage2 au2→Lp→g0(3 个)| stage3 g→y(2 个),每段在 50 MHz、Tout 16 下能收敛。
//     · stage0 入口寄存:bias_en 来自远处的 CSR 寄存器、扇出到 TOUT 个 lane,布线就占十几 ns;
//       在入口打一拍后,后面的加法和选择都由本地寄存器驱动。bias_en / bias_dat 在一次 批 内不变,打一拍不影响功能。
//     · stage0b bias 加法单独一级,stage1 只剩 z→u→u2。
//     · GELU_PIPE7:100 MHz 下 stage1、stage2 仍是最差路径,各再切一刀。
//   x 要一路打拍到最后一级(y = x·g 用的是原始 x)。
// ============================================================================
module gemm_gelu #(
    parameter TOUT  = 8,  // lane 数,例化时 = TOUT
    parameter FP_DW = 16  // 每个 lane 的位宽,只能是 16(模块体写死 16)
)(
    input                       clk,       // 时钟
    input                       rst_n,     // 复位,低有效
    input                       en,        // 0=旁路(直通),1=做 GELU(CSR gelu_en 驱动)
    input                       bias_en,   // 1 = 在 GELU / 直通之前每个 lane 先加 bias_dat 的对应 16 位
    input      [TOUT*FP_DW-1:0] bias_dat,  // TOUT 个 FP16:这一组输出通道的 bias,lane 与 in_dat 对齐
    input                       in_vld,    // in_dat 有效;没有反压
    input      [TOUT*FP_DW-1:0] in_dat,    // Tout 个 FP16
    output reg                  out_vld,   // = in_vld 晚 5 拍(定义 GELU_PIPE7 时 7 拍)
    output reg [TOUT*FP_DW-1:0] out_dat    // 逐 lane:x = bias_en ? in+bias : in,输出 en ? GELU(x) : x
);
    //=== 2.1 常数与流水寄存器声明 ===========================================
    // FP16 常数
    localparam [15:0] C_RSQRT2 = 16'h39A8;  // 1/√2   = 0.70711
    localparam [15:0] C_ALPHA  = 16'hB49F;  // α      = −0.2888
    localparam [15:0] C_BETA   = 16'hBF13;  // β      = −1.769
    localparam [15:0] C_NBETA  = 16'h3F13;  // −β     = +1.769  (clip 上限)
    localparam [15:0] C_ONE    = 16'h3C00;  // 1.0
    localparam [15:0] C_HALF   = 16'h3800;  // 0.5

    // stage0 入口寄存(为什么单独一级见本模块开头)
    reg [TOUT*FP_DW-1:0] in_dat_s0;
    reg [TOUT*FP_DW-1:0] bias_dat_s0;
    reg                  bias_en_s0;
    // stage0b bias 加法:xb = bias_en ? in + bias : in
    reg [TOUT*FP_DW-1:0] xb_s0b;
    // en_s0 / en_s0b 在 2.3 的 valid 流水里声明
    // 流水寄存器 s1(stage1→2):bias 加完的 x、z 符号位、u2=u²
    reg [TOUT*FP_DW-1:0] x_s1;
    reg [TOUT-1:0]       zsign_s1;
    reg [TOUT*FP_DW-1:0] u2_s1;
    reg                  en_s1;

`ifdef GELU_PIPE7
    // GELU_PIPE7:stage1 / stage2 各再切一刀,5 级变 7 级。100 MHz 下这两段(各 3 个 FP16 算子、三十多级组合逻辑)
    //   都是最差路径,只切一段没用;实现侧的手段(时序驱动布局布线、retiming)都不如切 RTL。不定义时下面这些寄存器不存在。
    reg [TOUT*FP_DW-1:0] x_s1a;  // stage1a: z->t 之后打一拍
    reg [TOUT*FP_DW-1:0] t_s1a;
    reg [TOUT-1:0]       zsign_s1a;
    reg [TOUT*FP_DW-1:0] x_s2a;  // stage2a: au2->Lp 之后打一拍
    reg [TOUT*FP_DW-1:0] Lp_s2a;
    reg [TOUT-1:0]       zsign_s2a;
    reg                  en_s1a, en_s2a;
`endif
    // 流水寄存器 s2(stage2→3):x 原值、g0=1+L
    reg [TOUT*FP_DW-1:0] x_s2;
    reg [TOUT*FP_DW-1:0] g0_s2;
    reg                  en_s2;

    //=== 2.2 逐 lane 数据通路 ===============================================
    // 入口寄存 bias_en/bias_dat/in_dat(共用,不进 per-lane generate)
    always @(posedge clk) begin
        in_dat_s0   <= in_dat;
        bias_dat_s0 <= bias_dat;
        bias_en_s0  <= bias_en;
    end

    genvar i;
    generate
        for (i = 0; i < TOUT; i = i + 1) begin : LANE
            //================ stage0b(组合,吃入口寄存器):per-channel bias 加 → 打拍 ================
            // bias_en 时 x = in + bias;为 0 时直接选 x_raw,不经过加法器(近似加法器算 A + 0 不保证逐位等于 A,
            //   非规格数的末位可能变),所以 bias 关时输出逐位等于输入。
            wire [15:0] x_raw = in_dat_s0[i*FP_DW +: 16];
            wire [15:0] x_sum;    wire xb_ov, xb_uf;
            common_fp_appx_fp16addfp16_out_fp16_comb u_xbias (
                .A         (x_raw),
                .B         (bias_dat_s0[i*FP_DW +: 16]),
                .out       (x_sum),
                .overflow  (xb_ov),
                .underflow (xb_uf)
            );
            wire [15:0] x_b = bias_en_s0 ? x_sum : x_raw;  // bias 关时旁路
            always @(posedge clk) xb_s0b[i*FP_DW +: 16] <= x_b;

            //================ stage1(组合,吃 stage0b 寄存器):z→u→u2(3op)================
            wire [15:0] x = xb_s0b[i*FP_DW +: 16];

            // z = x · (1/√2)
            wire [15:0] z;    wire z_ov, z_uf;
            common_fp_appx_fp16multfp16_out_fp16_comb u_mz (
                .A         (x),
                .B         (C_RSQRT2),
                .out       (z),
                .overflow  (z_ov),
                .underflow (z_uf)
            );

            wire        z_sign = z[15];
            wire [15:0] z_abs = {1'b0, z[14:0]};

            // t = min(|z|, 1.769):FP16 正数单调,直接无符号比 [14:0] 位模式
            wire        clip_hit = (z_abs[14:0] > C_NBETA[14:0]);
            wire [15:0] t = clip_hit ? C_NBETA : z_abs;

            // u = t + β  (β<0)
`ifdef GELU_PIPE7
            // ---- stage1a 切点:z->|z|->t 之后打一拍(1 个 mult + 1 个比较选择)----
            always @(posedge clk) begin
                x_s1a    [i*FP_DW +: 16] <= x;
                t_s1a    [i*FP_DW +: 16] <= t;
                zsign_s1a[i]             <= z_sign;
            end
            wire [15:0] t_q = t_s1a[i*FP_DW +: 16];  // stage1b 吃寄存器版
            wire [15:0] x_q1 = x_s1a[i*FP_DW +: 16];
`else
            wire [15:0] t_q = t;                     // 5 级时直接用组合结果
            wire [15:0] x_q1 = x;
`endif

            wire [15:0] u;    wire u_ov, u_uf;
            common_fp_appx_fp16addfp16_out_fp16_comb u_au (
                .A         (t_q),
                .B         (C_BETA),
                .out       (u),
                .overflow  (u_ov),
                .underflow (u_uf)
            );

            // u2 = u·u
            wire [15:0] u2;   wire u2_ov, u2_uf;
            common_fp_appx_fp16multfp16_out_fp16_comb u_mu2 (
                .A         (u),
                .B         (u),
                .out       (u2),
                .overflow  (u2_ov),
                .underflow (u2_uf)
            );

            //================ 打拍 stage1→stage2 ================
            always @(posedge clk) begin
`ifdef GELU_PIPE7
                x_s1  [i*FP_DW +: 16] <= x_q1;            // 已过 stage1a,保持与 u2 同拍
                zsign_s1[i]           <= zsign_s1a[i];
`else
                x_s1  [i*FP_DW +: 16] <= x;
                zsign_s1[i]           <= z_sign;
`endif
                u2_s1 [i*FP_DW +: 16] <= u2;
            end

            //================ stage2(组合,吃 stage1 寄存器)================
            wire [15:0] x_r = x_s1[i*FP_DW +: 16];
            wire        zsign_r = zsign_s1[i];
            wire [15:0] u2_r = u2_s1[i*FP_DW +: 16];

            // au2 = α·u2
            wire [15:0] au2;  wire au2_ov, au2_uf;
            common_fp_appx_fp16multfp16_out_fp16_comb u_mau2 (
                .A         (C_ALPHA),
                .B         (u2_r),
                .out       (au2),
                .overflow  (au2_ov),
                .underflow (au2_uf)
            );

            // Lp = au2 + 1  (正幅值)
            wire [15:0] Lp;   wire Lp_ov, Lp_uf;
            common_fp_appx_fp16addfp16_out_fp16_comb u_alp (
                .A         (au2),
                .B         (C_ONE),
                .out       (Lp),
                .overflow  (Lp_ov),
                .underflow (Lp_uf)
            );

            // L = sgn(z)·Lp:z≥0 → +Lp;z<0 → −Lp(翻符号位)
`ifdef GELU_PIPE7
            // ---- stage2a 切点:au2->Lp 之后打一拍(1 个 mult + 1 个 add)----
            always @(posedge clk) begin
                x_s2a    [i*FP_DW +: 16] <= x_r;
                Lp_s2a   [i*FP_DW +: 16] <= Lp;
                zsign_s2a[i]             <= zsign_r;
            end
            wire [15:0] Lp_q = Lp_s2a[i*FP_DW +: 16];  // stage2b 吃寄存器版
            wire [15:0] x_q2 = x_s2a[i*FP_DW +: 16];
            wire        zsign_q = zsign_s2a[i];
`else
            wire [15:0] Lp_q = Lp;
            wire [15:0] x_q2 = x_r;
            wire        zsign_q = zsign_r;
`endif
            wire [15:0] L = {zsign_q ^ Lp_q[15], Lp_q[14:0]};

            // g0 = 1 + L
            wire [15:0] g0;   wire g0_ov, g0_uf;
            common_fp_appx_fp16addfp16_out_fp16_comb u_ag0 (
                .A         (C_ONE),
                .B         (L),
                .out       (g0),
                .overflow  (g0_ov),
                .underflow (g0_uf)
            );

            //================ 打拍 stage2→stage3 ================
            always @(posedge clk) begin
                x_s2 [i*FP_DW +: 16] <= x_q2;   // PIPE7 时已过 stage2a,与 g0 同拍
                g0_s2[i*FP_DW +: 16] <= g0;
            end

            //================ stage3(组合,吃 stage2 寄存器)================
            wire [15:0] x_r2 = x_s2 [i*FP_DW +: 16];
            wire [15:0] g0_r = g0_s2[i*FP_DW +: 16];

            // g = 0.5·g0
            wire [15:0] g;    wire g_ov, g_uf;
            common_fp_appx_fp16multfp16_out_fp16_comb u_mg (
                .A         (C_HALF),
                .B         (g0_r),
                .out       (g),
                .overflow  (g_ov),
                .underflow (g_uf)
            );

            // out = x·g(用打拍后的原始 x)
            wire [15:0] y;    wire y_ov, y_uf;
            common_fp_appx_fp16multfp16_out_fp16_comb u_my (
                .A         (x_r2),
                .B         (g),
                .out       (y),
                .overflow  (y_ov),
                .underflow (y_uf)
            );

            // en=0 旁路直通(x_r2 与 y 同拍,对齐);这是最后一级寄存(第 5 拍,GELU_PIPE7 时第 7 拍)
            always @(posedge clk) begin
                out_dat[i*FP_DW +: 16] <= en_s2 ? y : x_r2;
            end
        end
    endgenerate

    //=== 2.3 valid / en 流水 ================================================
    // valid + en 随数据一起打 5 拍(数据是 5 级流水:入口寄存 | bias加 | z→u→u2 | au2→Lp→g0 | g→y。
    // valid 必须同 5 拍延迟,否则 out_vld 早 → out_dat 尚未成形就被下游采走,写错)。
    reg en_s0, en_s0b, vld_s0, vld_s0b, vld_s1, vld_s2;
`ifdef GELU_PIPE7
    reg vld_s1a, vld_s2a;
`endif
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            en_s0   <= 1'b0; en_s0b <= 1'b0; en_s1 <= 1'b0; en_s2 <= 1'b0;
`ifdef GELU_PIPE7
            en_s1a <= 1'b0; en_s2a <= 1'b0; vld_s1a <= 1'b0; vld_s2a <= 1'b0;
`endif
            vld_s0  <= 1'b0; vld_s0b <= 1'b0; vld_s1 <= 1'b0; vld_s2 <= 1'b0;
            out_vld <= 1'b0;
        end else begin
`ifdef GELU_PIPE7
            // PIPE7:数据多了 stage1a / stage2a 两级 -> valid 链同样多两拍(共 7 拍)
            en_s0   <= en;       en_s0b  <= en_s0;
            en_s1a  <= en_s0b;   // stage1a(与 t_s1a 同拍)
            en_s1   <= en_s1a;   // stage1b(与 u2_s1 同拍)
            en_s2a  <= en_s1;    // stage2a(与 Lp_s2a 同拍)
            en_s2   <= en_s2a;   // stage2b(与 g0_s2 同拍)
            vld_s0  <= in_vld;   vld_s0b <= vld_s0;
            vld_s1a <= vld_s0b;  vld_s1  <= vld_s1a;
            vld_s2a <= vld_s1;   vld_s2  <= vld_s2a;
            out_vld <= vld_s2;   // 第 7 拍,与 out_dat 对齐
`else
            en_s0   <= en;       // 入口寄存级(与 in_dat_s0 同拍)
            en_s0b  <= en_s0;    // bias 加级(与 xb_s0b 同拍)
            en_s1   <= en_s0b;   // stage1→2(与 x_s1/u2_s1 同拍)
            en_s2   <= en_s1;    // stage2→3(与 x_s2/g0_s2 同拍)
            vld_s0  <= in_vld;   // 第 1 拍(入口寄存)
            vld_s0b <= vld_s0;   // 第 2 拍(bias 加)
            vld_s1  <= vld_s0b;  // 第 3 拍
            vld_s2  <= vld_s1;   // 第 4 拍
            out_vld <= vld_s2;   // 第 5 拍,与 out_dat 对齐
`endif
        end
    end
endmodule
