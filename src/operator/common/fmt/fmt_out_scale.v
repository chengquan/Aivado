//=================================================================
// fmt_out_scale -- 行累加值乘输出缩放(FP32):NVFP4 的张量缩放 s2、FP8 的行缩放(按通道或按张量)。
//   上级:fmt_row_acc(掩码里有 NVFP4 或 FP8 时例化)。下级:无。参数:无。固定延迟 3 拍。
//   与 models/mx/mx_mac_ref.py 的 row_output 逐位一致。
//
// use_osc = 1 时:
//   ① |ACC| 与符号;缩放拆成符号 ss、24 位有效数 ms(次正规不补隐含位)、最低位指数 es
//   ② |ACC| 保留最高 26 位,丢掉的位 OR 进最低位(round to odd);移掉的位数 sh 记进指数
//   ③ 26 × 24 位乘法(DSP),out_acc = ±乘积,out_e2 = e2 + sh + es;之后由 fmt_acc_to_fp16 一次舍入到 FP16
//   特殊结果(out_sp = {是特殊值, 是 Inf},out_spn = 是 -Inf),优先级从上到下:
//     行旗标 nan、pinf 且 ninf、缩放 NaN                    → NaN
//     行旗标 pinf 或 ninf:缩放为 0 → NaN;否则 Inf,符号 = (pinf ? + : -) × sign(缩放)
//     缩放 ±Inf:ACC = 0 → NaN;否则 Inf,符号 = sign(ACC) × sign(缩放)
//   这条路上行旗标已经用掉,out_flg 给 0。
// use_osc = 0 时:acc / e2 / flg 原样延迟 3 拍,out_sp = 0。
//=================================================================
module fmt_out_scale
(
    input                     clk,      // 算子时钟
    input                     rst_n,    // 异步复位,低有效
    input                     in_vld,   // 一行的累加值有效
    input                     use_osc,  // 这种格式要乘输出缩放
    input  signed      [63:0] acc,      // 行累加值
    input  signed      [11:0] e2,       // 行值 = acc × 2^e2
    input              [2:0]  flg,      // 行旗标 {nan, pinf, ninf}
    input              [31:0] osc,      // 输出缩放(FP32 位型)
    output                    out_vld,  // in_vld 延迟 3 拍
    output reg signed  [63:0] out_acc,  // 缩放后的累加值
    output reg signed  [11:0] out_e2,   // 缩放后的指数
    output reg         [1:0]  out_sp,   // {结果是特殊值, 特殊值是 Inf(否则 NaN)}
    output reg                out_spn,  // 特殊值是 -Inf
    output reg         [2:0]  out_flg   // 留给下游判断的行旗标(use_osc 时为 0)
);
    localparam KEEP = 26;  // 乘法前 |ACC| 保留的位数

    // ---- 缩放字段 ----
    wire               ss   = osc[31];
    wire        [7:0]  ex   = osc[30:23];
    wire               snan = (ex == 8'hFF) & (osc[22:0] != 23'd0);
    wire               sinf = (ex == 8'hFF) & (osc[22:0] == 23'd0);
    wire        [23:0] ms   = (ex == 8'hFF) ? 24'd0 : (ex == 8'd0) ? {1'b0, osc[22:0]} : {1'b1, osc[22:0]};
    wire signed [11:0] es   = $signed({4'b0, (ex == 8'd0) ? 8'd1 : ex}) - 12'sd150;  // 指数 - 127 - 23

    // ---- 特殊结果(只看输入,① 就定下来)----
    wire       nan_in = flg[2] | (flg[1] & flg[0]);
    wire       inf_in = flg[1] | flg[0];
    reg  [1:0] sp_c;
    reg        spn_c;
    always @(*) begin
        sp_c  = 2'b00;
        spn_c = 1'b0;
        if (use_osc) begin
            if (nan_in | snan) begin
                sp_c = 2'b10;
            end else if (inf_in) begin
                if ((ms == 24'd0) & ~sinf) begin
                    sp_c = 2'b10;
                end else begin
                    sp_c  = 2'b11;
                    spn_c = ~(flg[1] ^ ss);
                end
            end else if (sinf) begin
                if (acc == 64'sd0) begin
                    sp_c = 2'b10;
                end else begin
                    sp_c  = 2'b11;
                    spn_c = ~((~acc[63]) ^ ss);
                end
            end
        end
    end

    //---------------------------------------------------------------
    // ① 绝对值
    //---------------------------------------------------------------
    reg        [62:0] m1;
    reg               neg1;
    reg               use1;
    reg signed [11:0] e1;
    reg        [23:0] ms1;
    reg signed [11:0] es1;
    reg        [1:0]  sp1;
    reg               spn1;
    reg        [2:0]  f1;
    reg signed [63:0] acc1;
    always @(posedge clk) begin
        m1   <= acc[63] ? (~acc[62:0] + 63'd1) : acc[62:0];
        neg1 <= acc[63] ^ ss;
        use1 <= use_osc;
        e1   <= e2;
        ms1  <= ms;
        es1  <= es;
        sp1  <= sp_c;
        spn1 <= spn_c;
        f1   <= use_osc ? 3'd0 : flg;
        acc1 <= acc;
    end

    //---------------------------------------------------------------
    // ② 保留最高 KEEP 位(round to odd)
    //---------------------------------------------------------------
    reg [5:0] nb_c;  // |ACC| 的位数
    integer k;
    always @(*) begin
        nb_c = 6'd0;
        for (k = 0; k < 63; k = k + 1)
            if (m1[k]) nb_c = k[5:0] + 6'd1;
    end
    wire [5:0]  sh_c   = (nb_c > KEEP) ? (nb_c - KEEP) : 6'd0;
    wire [62:0] lost_c = m1 & ~({63{1'b1}} << sh_c);  // 移掉的位
    wire [62:0] kept_c = m1 >> sh_c;                   // 留下的位(<= KEEP 位)
    reg        [KEEP-1:0] m2;
    reg        [5:0]      sh2;
    reg                   neg2;
    reg                   use2;
    reg signed [11:0]     e2r;
    reg        [23:0]     ms2;
    reg signed [11:0]     es2;
    reg        [1:0]      sp2;
    reg                   spn2;
    reg        [2:0]      f2;
    reg signed [63:0]     acc2;
    always @(posedge clk) begin
        m2   <= kept_c[KEEP-1:0] | {{(KEEP-1){1'b0}}, |lost_c};
        sh2  <= sh_c;
        neg2 <= neg1;
        use2 <= use1;
        e2r  <= e1;
        ms2  <= ms1;
        es2  <= es1;
        sp2  <= sp1;
        spn2 <= spn1;
        f2   <= f1;
        acc2 <= acc1;
    end

    //---------------------------------------------------------------
    // ③ 乘法
    //---------------------------------------------------------------
    (* use_dsp = "yes" *) wire [49:0] prod = m2 * ms2;
    always @(posedge clk) begin
        if (use2) begin
            out_acc <= neg2 ? -$signed({14'd0, prod}) : $signed({14'd0, prod});
            out_e2  <= e2r + $signed({6'd0, sh2}) + es2;
        end else begin
            out_acc <= acc2;
            out_e2  <= e2r;
        end
        out_sp  <= sp2;
        out_spn <= spn2;
        out_flg <= f2;
    end

    reg [2:0] vld_sr;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) vld_sr <= 3'd0;
        else        vld_sr <= {vld_sr[1:0], in_vld};
    assign out_vld = vld_sr[2];
endmodule
