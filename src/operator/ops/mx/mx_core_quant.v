//=================================================================
// mx_core_quant —— 激活量化:一个一个 token 收 FP16 激活,每 32 个一块按 OCP MX v1.0 量化成 MXINT8,
//   元素写激活缓存(mx_buf_act 第 act_slot 行的 4 个 1/4 行),块的共享指数(E8M0)写同一行的缩放表。
//   上级:mx_shell(实例 u_core_quant)。
//   下级:mx_core_quant_lval u_lval0 / u_lval1(32 个元素各自的 floor(log2 |x|)),mx_core_quant_elem u_elem(16 路量化)。
//   参数:RW(行号位宽,跟 mx_buf_act 一样)。算术与 models/mx/mx_gemv_ref.py 的 act_quant 逐位一致。
//
//   一块(2 拍,每拍 16 个 FP16)的步骤,状态 aq_st:
//     COL  收 2 拍进 slot0 / slot1(只有这个状态 act_rdy = 1)
//     M1   寄存 32 个偏置后的 floor(log2 |x|)(lbv)
//     M1B  每 8 个取大,32 → 4(lb4)
//     M2   4 → 1 取大得块最大值 L,共享指数 X = L - 64(全零块 X = -127),E8M0 字节 sa = X + 127(全零块 0)
//     Q0   量化 slot0 的 16 个
//     Q1   量化 slot1 的 16 个;缩放写缩放表;块号 + 1(这个 token 的最后一块时 act_done)
//   每块 6 拍,激活阶段不追求吞吐(一次调用只有 K/16 拍)。比较树分两拍做:一拍里串 16 级比较时布线后 WNS -2.26 ns。
//   量化结果先寄存一拍再写缓存(量化本身是一段移位 + 舍入的组合逻辑,不和 BRAM 写口串在一拍里)。
//     最后一块的第二次写比 Q1 晚一拍,那一拍可能已经收下第一个权重拍 —— 但每行都以缩放拍开头,
//     第一个要读激活缓存的数据拍至少再晚一拍,所以读不到旧值。
//   缓存的摆法:第 k 个激活在行 k/64、第 (k/16)%4 个 1/4 行的第 k%16 个;一块 = 半行,
//     量化第 h 拍(h = 0 / 1)写 1/4 行 {块号[0], h} 的行 块号/2。缩放表的地址就是块号(0..255)。
//   写哪一行(组内第几个 token)由 mx_fsm 的 act_slot 给:它在 act_done 那拍之后才变,
//     所以 Q1 那拍的缩放写(组合)和晚一拍的元素写(寄存时带上 act_slot)都落在这个 token 的那一行。
//
//   文件结构:1. 收拍与量化的状态机  2. 偏置指数与取大  3. 量化与写缓存
//=================================================================
module mx_core_quant
#(
    parameter RW        = 1,             // 行号位宽
    parameter KMAX_LOG2 = 13,            // K 的上限 2^KMAX_LOG2(mx_shell 传下来)
    parameter BW        = KMAX_LOG2 - 4, // nblk 的位数(派生)
    parameter SAW       = KMAX_LOG2 - 5, // 块号的位数(派生;K = 8192 时 8)
    parameter ABW       = KMAX_LOG2 - 6  // 激活缓存行号的位数(派生;K = 8192 时 7)
)
(
    input               clk,       // 算子时钟
    input               rst_n,     // 异步复位,低有效
    input               go,        // 一拍:本次调用开始,从第 0 块收起
    input               tok_next,  // 一拍:下一个 token 的激活要来了,从第 0 块收起(mx_fsm)
    input      [BW-1:0] nblk,      // 一个 token 的块数 K/32
    input      [RW-1:0] act_slot,  // 这个 token 写激活缓存的哪一行(mx_fsm)

    // ---- 激活拍(读响应)----
    output              act_rdy,   // 正在收激活拍(给 mx_dma_rd 的 rd_resp_rdy)
    input               act_hs,    // 收下一拍激活
    input      [255:0]  act_beat,  // 一拍 16 个 FP16,第 i 个在 [16i+15:16i]
    output              act_done,  // 一拍:这个 token 的最后一块量化完(mx_fsm 转去收权重)

    // ---- 写激活缓存(mx_buf_act)----
    output reg          ab_we,     // 写一个 1/4 行
    output reg [RW-1:0] ab_wslot,  // 写哪一行
    output reg [ABW-1:0] ab_waddr, // 行号
    output reg [1:0]    ab_wq,     // 第几个 1/4 行
    output reg [127:0]  ab_wdata,  // 16 个 MXINT8,第 i 个在 [8i+7:8i]

    // ---- 写缩放表(mx_buf_act)----
    output              sa_we,     // 写一块的缩放
    output     [RW-1:0] sa_wslot,  // 写哪一行
    output     [SAW-1:0] sa_waddr, // 块号
    output     [7:0]    sa_wdata   // 块的 E8M0 缩放
);

//=== 1. 收拍与量化的状态机 ==================================================
localparam AQ_COL = 3'd0, AQ_M1 = 3'd1, AQ_M1B = 3'd5, AQ_M2 = 3'd2, AQ_Q0 = 3'd3, AQ_Q1 = 3'd4;
reg        [2:0]      aq_st;
reg                   act_half;  // 块内第几拍(0 / 1)
reg        [SAW-1:0]  ablk;      // 正在量化的块号
reg        [255:0]    slot0;     // 块的第 0 拍
reg        [255:0]    slot1;     // 块的第 1 拍
reg        [32*7-1:0] lbv;       // M1:32 个偏置指数(0 = 零元素)
reg        [4*7-1:0]  lb4;       // M1B:每 8 个的最大值
reg signed [7:0]      xq;        // 块的共享指数 X
reg        [7:0]      sa_q;      // 块的 E8M0 缩放

wire [16*7-1:0] lb0_c;      // slot0 的 16 个偏置指数
wire [16*7-1:0] lb1_c;      // slot1 的 16 个偏置指数
wire [6:0]      m8c [0:3];  // lbv 每 8 个的最大值(M1B 寄存进 lb4)
wire [6:0]      am1c;       // lb4 的最大值 = 块的最大偏置指数(M2 用)

assign act_rdy  = (aq_st == AQ_COL);
assign act_done = (aq_st == AQ_Q1) & (ablk == nblk[SAW-1:0] - 1'b1);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        aq_st    <= AQ_COL;
        act_half <= 0;
        ablk     <= 0;
        slot0    <= 0;
        slot1    <= 0;
        lbv      <= 0;
        lb4      <= 0;
        xq       <= 0;
        sa_q     <= 0;
    end
    else if (go)
    begin
        aq_st    <= AQ_COL;
        act_half <= 1'b0;
        ablk     <= {SAW{1'b0}};
    end
    else
    begin
        case (aq_st)
            AQ_COL:
                if (act_hs)
                begin
                    if (~act_half)
                        slot0 <= act_beat;
                    else
                        slot1 <= act_beat;
                    act_half <= ~act_half;
                    if (act_half)
                        aq_st <= AQ_M1;
                end
            AQ_M1:
            begin
                lbv   <= {lb1_c, lb0_c};
                aq_st <= AQ_M1B;
            end
            AQ_M1B:
            begin
                lb4   <= {m8c[3], m8c[2], m8c[1], m8c[0]};
                aq_st <= AQ_M2;
            end
            AQ_M2:
            begin
                // X = 最大偏置指数 - 64;全零块 X = -127(E8M0 字节 0)
                if (am1c == 7'd0)
                begin
                    xq   <= -8'sd127;
                    sa_q <= 8'd0;
                end
                else
                begin
                    xq   <= $signed({1'b0, am1c}) - 8'sd64;
                    sa_q <= {1'b0, am1c} + 8'd63;
                end
                aq_st <= AQ_Q0;
            end
            AQ_Q0:
                aq_st <= AQ_Q1;
            AQ_Q1:
            begin
                aq_st <= AQ_COL;
                ablk  <= ablk + 1'b1;
            end
            default:
                aq_st <= AQ_COL;
        endcase
        if (tok_next)
        begin
            ablk     <= {SAW{1'b0}};
            act_half <= 1'b0;
        end
    end

//=== 2. 偏置指数与取大 ======================================================
mx_core_quant_lval u_lval0
(
    .h  (slot0),
    .lb (lb0_c)
);

mx_core_quant_lval u_lval1
(
    .h  (slot1),
    .lb (lb1_c)
);

function [6:0] max7;
    input [6:0] a;  // 一个偏置指数
    input [6:0] b;  // 另一个偏置指数
    max7 = (a > b) ? a : b;
endfunction

genvar g;
generate
    for (g = 0; g < 4; g = g + 1)
    begin: grp8
        assign m8c[g] = max7(max7(max7(lbv[7*(8*g+0) +: 7], lbv[7*(8*g+1) +: 7]), max7(lbv[7*(8*g+2) +: 7], lbv[7*(8*g+3) +: 7])),
                             max7(max7(lbv[7*(8*g+4) +: 7], lbv[7*(8*g+5) +: 7]), max7(lbv[7*(8*g+6) +: 7], lbv[7*(8*g+7) +: 7])));
    end
endgenerate

assign am1c = max7(max7(lb4[0 +: 7], lb4[7 +: 7]), max7(lb4[14 +: 7], lb4[21 +: 7]));

//=== 3. 量化与写缓存 ========================================================
wire [127:0] qv;  // 这一拍量化出的 16 个 MXINT8(Q0:slot0,Q1:slot1)

mx_core_quant_elem u_elem
(
    .h (aq_st == AQ_Q1 ? slot1 : slot0),
    .x (xq),
    .q (qv)
);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        ab_we    <= 1'b0;
        ab_wslot <= {RW{1'b0}};
        ab_waddr <= {ABW{1'b0}};
        ab_wq    <= 2'd0;
        ab_wdata <= 128'b0;
    end
    else
    begin
        ab_we    <= (aq_st == AQ_Q0) | (aq_st == AQ_Q1);
        ab_wslot <= act_slot;
        ab_waddr <= ablk[SAW-1:1];
        ab_wq    <= {ablk[0], (aq_st == AQ_Q1)};
        ab_wdata <= qv;
    end

assign sa_we    = (aq_st == AQ_Q1);
assign sa_wslot = act_slot;
assign sa_waddr = ablk;
assign sa_wdata = sa_q;

endmodule
