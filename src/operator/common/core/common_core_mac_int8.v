//=================================================================
// common_core_mac_int8 —— INT8×INT8 纯整数乘加核:TIN 对(激活, 权重)相乘后求和,给出一个部分和。
//   不 include 任何算子的宏头:参数默认值是字面量,例化处把数据 / 权重 / 累加位宽和 TIN 都显式传进来。
//
//   接口与 FP 版的 common_fp_fpcint_mac_top 相同(为了能在 conv_core_col_pair 里原位替换),内容是独立的整数实现。
//   谁例化:ops/conv/core/conv_core_col_pair.v(conv_core_col_pair)里两个(u0 / u1),传 A_SLOT / B_SLOT / MAC_DW / TIN /
//           TARGET_DELAY;pc 与非 pc 两棵树共用。
//           那里 vld_i 恒接 1'b1、vld_o 不接 —— vld 这条延迟线目前没有使用者。本模块不例化别的模块。
//
//   a_i  : TIN 个激活,每个占 A_SLOT 位,取低 MAC_DW 位当有符号数
//   b_i  : TIN 个权重,每个占 B_SLOT 位,取低 MAC_DW 位当有符号数
//          (默认 A_SLOT = B_SLOT = MAC_DW = 8:槽宽就是数据宽,没有多余的高位)
//   out_o: 部分和 = Σ a[i]*b[i],有符号,OUT_DW = 2*MAC_DW + clog2(TIN) 位(TIN=16 → 20,32 → 21)
//   没有握手:每拍都在算,vld_i → vld_o 只是一条同样长度的延迟线。
//
//   流水(从 a_i/b_i 到 out_o 的寄存器级数):
//     输入寄存 1 + 乘法寄存 1 + 加法树 TREE_LV = clog2(TIN) 级(每级一拍) + 输出补拍 OUT_PAD
//     = CORE_DELAY + OUT_PAD = TARGET_DELAY(OUT_PAD >= 0 时)。
//     TARGET_DELAY 由例化处给(conv_core_col_pair 传 6 + clog2(`base_Tin)):上层(Systolic 阵列 / 累加)按固定拍数对齐控制信号,
//     这个总延迟不能随便动。
//   限制:TIN 必须是 2 的幂(加法树每级两两相加,元素数 TIN>>lv)。
//=================================================================
module common_core_mac_int8 #(
    parameter A_SLOT  = 8,                 // 激活槽宽(默认 8 = MAC_DW)
    parameter B_SLOT  = 8,                 // 权重槽宽(默认 8 = MAC_DW)
    parameter B_DW    = 8,                 // 权重的实际位宽(≤ MAC_DW):INT4 权重档 4,取槽的低 B_DW 位、符号扩展到 MAC_DW;默认 8 = 整个 INT8 槽
    parameter MAC_DW  = 8,                 // 实际参与乘法的位宽(默认 8)
    parameter TIN     = 16,                // 一次求和的乘积个数(例化处传 per-op 的 TIN)
    parameter MUL_DW  = 2 * MAC_DW,        // 乘积位宽(有符号)
    parameter TREE_LV = $clog2(TIN),       // 加法树级数
    parameter OUT_DW  = MUL_DW + TREE_LV,  // 部分和位宽
    // 延迟对齐:本核必须与被替换的 FP16 MAC(common_fp_fpcint_mac_top)latency 完全相等,
    // 否则 systolic/累加用 MAC_LATENCY 打拍的控制信号会和数据错位 → 输出全错。
    // FP16 MAC TOTAL_DELAY = 1+2+clog2(base_Tin)+1+2(Mode_C_delay2;base_Tin=16 时 = 10)。
    // 本核原生 = 1(输入reg)+1(乘)+TREE_LV(加法树),差的拍数在输出端补(OUT_PAD 级)。
    // ⚠ TARGET_DELAY 由例化处按全局宏 `base_Tin 算好传进来,CORE_DELAY 用的是参数 TIN。两者相等时 OUT_PAD = 4;
    //   per-op 的 TIN 比 `base_Tin 大到 OUT_PAD < 0 时,数据不补拍(走 g_no_pad),但 vld 延迟线的长度
    //   TOTAL_DELAY = TARGET_DELAY 变得比数据通路短 → vld 与数据错位。现有配置到不了;没有验证过。
    parameter TARGET_DELAY = 1 + 2 + 4 + 1 + 2,                  // 本核必须凑满的总延迟;默认按 base_Tin = 16,例化处显式传
    parameter CORE_DELAY   = 1 + 1 + TREE_LV,                    // 输入寄存 + 乘法 + 加法树
    parameter OUT_PAD      = TARGET_DELAY - CORE_DELAY           // 输出补拍级数
)(
    input                          clk,    // 时钟
    input                          rst_n,  // 复位,低有效
    input                          vld_i,  // 与 a_i / b_i 同拍的有效位,只进延迟线、不门控计算(例化处恒接 1)
    input         [A_SLOT*TIN-1:0] a_i,    // 激活 ×TIN(每个占 A_SLOT 位,取低 MAC_DW 位)
    input         [B_SLOT*TIN-1:0] b_i,    // 权重 ×TIN(每个占 B_SLOT 位,取低 MAC_DW 位)
    output                         vld_o,  // vld_i 打 TARGET_DELAY 拍,OUT_PAD>=0 时与 out_o 同拍;例化处不接
    output signed [OUT_DW-1:0]     out_o   // 部分和(有符号整数)
);
    localparam TOTAL_DELAY = CORE_DELAY + OUT_PAD;  // = TARGET_DELAY;只用来定 vld 延迟线的长度

    integer k;
    genvar  gi;

    // ---- 0) 输入寄存(各自槽宽)----
    reg [A_SLOT*TIN-1:0] a_q;
    reg [B_SLOT*TIN-1:0] b_q;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin a_q <= 0; b_q <= 0; end
        else        begin a_q <= a_i; b_q <= b_i; end

    // ---- 1) TIN 个有符号乘法(各取槽的低 MAC_DW 位),结果寄存一拍 ----
    (* use_dsp = "yes" *) reg signed [MUL_DW-1 : 0] mul_q [TIN-1 : 0];
    generate
        for (gi = 0; gi < TIN; gi = gi + 1) begin : g_mul
            wire signed [MAC_DW-1:0] av = a_q[gi*A_SLOT +: MAC_DW];  // 激活 INT8
            wire signed [B_DW-1:0]   bw = b_q[gi*B_SLOT +: B_DW];    // 权重:INT8,或 INT4 权重档的 4 位
            wire signed [MAC_DW-1:0] bv = bw;                        // 有符号赋值 = 符号扩展(B_DW = MAC_DW 时就是原值)
            always @(posedge clk or negedge rst_n)
                if (~rst_n) mul_q[gi] <= 0;
                else        mul_q[gi] <= av * bv;     // 有符号 INT8 乘
        end
    endgenerate

    // ---- 2) 整数加法树(TREE_LV 级,逐级两两相加,逐级打拍)----
    // 用 generate 展开各级(避免 always 里对数组循环延迟赋值,Verilator 不支持)。
    // tree_lv0 = 乘积符号扩展;之后每级 cnt 减半。全部用 OUT_DW 位承载(高位符号扩展)。
    wire signed [OUT_DW-1:0] tree_lv0 [TIN-1:0];
    generate
        for (gi = 0; gi < TIN; gi = gi + 1) begin : g_lv0
            assign tree_lv0[gi] = $signed(mul_q[gi]);  // 乘积扩到 OUT_DW
        end
    endgenerate

    // 逐级:g_tree[lv] 生成第 lv 级寄存器(元素数 TIN>>lv),从上一级两两相加。
    // 每级一个 reg 数组 node[],下一级按层次名 g_tree[lv-1].node[..] 读它;级数 TREE_LV 随 TIN 参数化。
    genvar lv, idx;
    generate
        // 第 1..TREE_LV 级
        for (lv = 1; lv <= TREE_LV; lv = lv + 1) begin : g_tree
            localparam CNT = TIN >> lv;  // 本级元素数
            reg signed [OUT_DW-1:0] node [CNT-1:0];
            for (idx = 0; idx < CNT; idx = idx + 1) begin : g_node
                // 上一级:lv==1 读 tree_lv0(wire);lv>1 读 g_tree[lv-1].node(reg)
                if (lv == 1) begin : from_lv0
                    always @(posedge clk or negedge rst_n)
                        if (~rst_n) node[idx] <= 0;
                        else node[idx] <= tree_lv0[2*idx] + tree_lv0[2*idx+1];
                end else begin : from_prev
                    always @(posedge clk or negedge rst_n)
                        if (~rst_n) node[idx] <= 0;
                        else node[idx] <= g_tree[lv-1].node[2*idx] + g_tree[lv-1].node[2*idx+1];
                end
            end
        end
    endgenerate

    wire signed [OUT_DW-1:0] tree_out = g_tree[TREE_LV].node[0];  // 加法树末级部分和

    // ---- 3) 输出补拍:补 OUT_PAD 级,使本核总延迟 == TARGET_DELAY ----
    generate
        if (OUT_PAD <= 0) begin : g_no_pad
            assign out_o = tree_out;
        end else begin : g_pad
            reg signed [OUT_DW-1:0] out_pad [OUT_PAD-1:0];
            always @(posedge clk or negedge rst_n)
                if (~rst_n) begin
                    for (k = 0; k < OUT_PAD; k = k + 1) out_pad[k] <= 0;
                end else begin
                    out_pad[0] <= tree_out;
                    for (k = 0; k < OUT_PAD - 1; k = k + 1) out_pad[k+1] <= out_pad[k];
                end
            assign out_o = out_pad[OUT_PAD-1];
        end
    endgenerate

    // ---- 4) vld 延迟线:TOTAL_DELAY 位移位寄存器(唯一的例化点不用它,见文件头)----
    reg [TOTAL_DELAY-1:0] vld_sr;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) vld_sr <= 0;
        else begin
            vld_sr[0] <= vld_i;
            for (k = 0; k < TOTAL_DELAY - 1; k = k + 1) vld_sr[k+1] <= vld_sr[k];
        end
    assign vld_o = vld_sr[TOTAL_DELAY-1];

endmodule
