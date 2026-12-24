// common_fp_fp16_to_fp20_comb —— FP16 → FP20 的精确转换(纯组合):指数 +16(偏置 15 → 31),尾数左移 3 位。
//   · 零(指数域和尾数都是 0)→ 20'd0,符号丢掉(−0 变成 +0)。
//   · 次正规数(指数域 0、尾数非 0)→ 先规格化:最高的 1 在尾数 bit(9−n) 时,尾数左移 n+1 位,FP20 指数取 16−n。
//   · 指数域全 1 当普通数转。
//   被 ops/ln/stage2/ln_calculation.v 例化 3 份,都是位置关联 —— 端口顺序不能动。
//   ⚠ 拼接里的 tp_FP20_o_e-1 … tp_FP20_o_e-9 带不定宽的常数,靠赋给 19 位左值时的截断才得到对的结果;
//     iverilog 对这种写法直接报 error(tb/tb_acc_csrdrop/run.sh 里记着这件事)。

module common_fp_fp16_to_fp20_comb (
    input      [16-1:0] FP16_i,  // FP16 {s[15], e[14:10] 偏置 15, m[9:0]}
    output reg [20-1:0] FP20_o   // FP20 {s[19], e[18:13] 偏置 31, m[12:0]},精确;±0 都给 +0
);
    reg [20-1:0] tp_FP20_o;

    wire          FP16_i_s = FP16_i[15];
    wire [5-1:0]  FP16_i_e = FP16_i[14:10];
    wire [10-1:0] FP16_i_f = FP16_i[9:0];

    wire          tp_FP20_o_s = FP16_i_s;
    wire [6-1:0]  tp_FP20_o_e = FP16_i_e + 16;
    wire [13-1:0] tp_FP20_o_f = {FP16_i_f, 3'd0};

    always @(*) begin
        if (FP16_i_e == 0) begin
            if (FP16_i_f == 0) tp_FP20_o = 0;
            else begin
                case (1'b1)
                    FP16_i_f[9]: begin
                        tp_FP20_o[19] = tp_FP20_o_s;
                        tp_FP20_o[18:0] = {tp_FP20_o_e, tp_FP20_o_f << 1};
                    end
                    FP16_i_f[8]: begin
                        tp_FP20_o[19] = tp_FP20_o_s;
                        tp_FP20_o[18:0] = {tp_FP20_o_e - 1, tp_FP20_o_f << 2};
                    end
                    FP16_i_f[7]: begin
                        tp_FP20_o[19] = tp_FP20_o_s;
                        tp_FP20_o[18:0] = {tp_FP20_o_e - 2, tp_FP20_o_f << 3};
                    end
                    FP16_i_f[6]: begin
                        tp_FP20_o[19] = tp_FP20_o_s;
                        tp_FP20_o[18:0] = {tp_FP20_o_e - 3, tp_FP20_o_f << 4};
                    end
                    FP16_i_f[5]: begin
                        tp_FP20_o[19] = tp_FP20_o_s;
                        tp_FP20_o[18:0] = {tp_FP20_o_e - 4, tp_FP20_o_f << 5};
                    end
                    FP16_i_f[4]: begin
                        tp_FP20_o[19] = tp_FP20_o_s;
                        tp_FP20_o[18:0] = {tp_FP20_o_e - 5, tp_FP20_o_f << 6};
                    end
                    FP16_i_f[3]: begin
                        tp_FP20_o[19] = tp_FP20_o_s;
                        tp_FP20_o[18:0] = {tp_FP20_o_e - 6, tp_FP20_o_f << 7};
                    end
                    FP16_i_f[2]: begin
                        tp_FP20_o[19] = tp_FP20_o_s;
                        tp_FP20_o[18:0] = {tp_FP20_o_e - 7, tp_FP20_o_f << 8};
                    end
                    FP16_i_f[1]: begin
                        tp_FP20_o[19] = tp_FP20_o_s;
                        tp_FP20_o[18:0] = {tp_FP20_o_e - 8, tp_FP20_o_f << 9};
                    end
                    FP16_i_f[0]: begin
                        tp_FP20_o[19] = tp_FP20_o_s;
                        tp_FP20_o[18:0] = {tp_FP20_o_e - 9, tp_FP20_o_f << 10};
                    end
                    default: tp_FP20_o = 0;
                endcase
            end
        end
        else tp_FP20_o = {tp_FP20_o_s, tp_FP20_o_e, tp_FP20_o_f};
    end

    always @(*)
        FP20_o = tp_FP20_o;
endmodule
