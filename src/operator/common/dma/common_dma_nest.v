//=================================================================
// common_dma_nest —— 公共 DMA 的地址循环:NLVL 层计数器(第 0 层在最内),每发完一条命令前进一步。
//   谁例化它:common_dma_rd(读命令)、common_dma_wr(写命令)。不例化别的模块。
//
//   每一层有一个计数 cnt(0 .. 本层的次数 - 1)和一个偏移 bias(= cnt · 本层步长,用加法累出来,不用乘法)。
//   step 那拍最内层 +1;一层到了最后一次再 step 就回 0,同时让外面一层 +1(进位);所有层都在最后一次时 step = 整个循环走完,
//   全部回 0。clr(接运算的 start)把各层清 0:正常结束时它们本来就是 0,清这一下只是让一次被打断的运算不影响下一次。
//   命令的偏移 ofs = 各层 bias 之和;nonposted / done 用的「最后一条」= last_all。
//
//   突发层(BLVL):沿一行切突发的那一层。它的「次数」不从端口直接给,端口给的是这一行的拍数 W(lvl_n 里那一段),
//     次数 = ⌈W / BURST_LEN⌉,步长 = BURST_LEN · PIX_BYTES(固定,端口上的步长不看);
//     最后一个突发的拍数 - 1 = (W - 1) mod BURST_LEN(btail),其余突发 BURST_LEN 拍。
//     BURST_LEN 是 2 的幂,可以小于包的最大拍数 2^LEN_W(卷积写回按 TOUT 个像素一条:BURST_LEN = TOUT,LEN_W = 7)。
//     BLVL < 0 表示没有突发层(每条命令的拍数由使用者自己给,blast 恒 1)。
//
//   比较、进位、回 0 的写法是 cnt == 次数 - 1;「哪几层、什么次序、步长是谁」由各算子通过端口和参数给。
//   次数为 0 不合法:n − 1 是 CW 位的减法,0 − 1 = 2^CW − 1,这一层会走 2^CW 次(突发层 2^(CW − log2 BURST_LEN) 条)才结束,
//   地址一路往后加、越过缓冲区(DmaNest.rtl_radix_zero;run_dma_nest.sh)。各算子的起跑检查拒绝直接进这里的维度为 0。
//=================================================================
module common_dma_nest #(
    parameter NLVL       = 3,                  // 层数(1 .. 4);第 0 层在最内
    parameter BLVL       = 0,                  // 突发层的层号;< 0 = 没有突发层
    parameter CW         = 16,                 // 每层计数器(和 lvl_n 每一段)的位宽
    parameter LEN_W      = 7,                  // 命令包 len 字段的位宽
    parameter BURST_LEN  = 1 << LEN_W,         // 突发层一条命令最多几拍(2 的幂,≤ 2^LEN_W)
    parameter LOG2_BURST = $clog2(BURST_LEN),  // log2(BURST_LEN)(派生,不要覆盖)
    parameter PIX_BYTES  = 32                  // 一拍的字节数(突发层的步长 = BURST_LEN · PIX_BYTES)
) (
    input                    clk,          // 时钟
    input                    rst_n,        // 复位,低有效
    input                    clr,          // 一拍:运算开始(start),各层清 0
    input                    step,         // 一拍:一条命令发完(读:命令握手;写:命令的最后一拍数据握手)
    input  [NLVL*CW-1:0]     lvl_n,        // 第 i 层在 [i*CW +: CW]:该层的次数;突发层给这一行的拍数 W
    input  [NLVL*32-1:0]     lvl_stride,   // 第 i 层在 [i*32 +: 32]:该层每走一步偏移加多少字节;突发层不看
    output [31:0]            ofs,          // 当前这条命令的偏移 = 各层 bias 之和
    output                   last_all,     // 当前这条是整个循环的最后一条
    output                   blast,        // 当前这条是一行里的最后一个突发(没有突发层时恒 1)
    output [LEN_W-1:0]       btail         // 一行最后一个突发的拍数 - 1 = (W - 1) mod BURST_LEN(没有突发层时为 0)
);

wire [NLVL-1:0]    last;    // 第 i 层:cnt 已是最后一次
wire [NLVL:0]      carry;   // carry[i] = 第 i 层这一拍要走一步;carry[0] = step
wire [NLVL*32-1:0] bias;    // 第 i 层的 bias

assign carry[0] = step;

genvar i;
generate
    for (i = 0; i < NLVL; i = i + 1)
    begin: lvl
        wire [CW-1:0] n_i      = lvl_n[i*CW +: CW];
        wire [CW-1:0] last_cnt = (i == BLVL) ? ((n_i - 1'b1) >> LOG2_BURST) : (n_i - 1'b1);  // 最后一次的计数值
        wire [31:0]   stride_i = (i == BLVL) ? BURST_LEN * PIX_BYTES : lvl_stride[i*32 +: 32];

        reg [CW-1:0] cnt;
        reg [31:0]   b;
        assign last[i]     = (cnt == last_cnt);
        assign carry[i+1]  = carry[i] & last[i];
        assign bias[i*32 +: 32] = b;

        always @(posedge clk or negedge rst_n)
            if (~rst_n) begin
                cnt <= {CW{1'b0}};
                b   <= 32'd0;
            end else if (clr) begin
                cnt <= {CW{1'b0}};
                b   <= 32'd0;
            end else if (carry[i]) begin
                if (last[i]) begin
                    cnt <= {CW{1'b0}};
                    b   <= 32'd0;
                end else begin
                    cnt <= cnt + 1'b1;
                    b   <= b + stride_i;
                end
            end
    end
endgenerate

// 偏移:各层 bias 之和
reg [31:0] sum;
integer k;
always @(*) begin
    sum = 32'd0;
    for (k = 0; k < NLVL; k = k + 1)
        sum = sum + bias[k*32 +: 32];
end
assign ofs      = sum;
assign last_all = &last;

generate
    if (BLVL >= 0 && BLVL < NLVL) begin: g_burst
        wire [CW-1:0] w_minus1 = lvl_n[BLVL*CW +: CW] - 1'b1;
        assign blast = last[BLVL];
        wire [CW-1:0] w_tail   = w_minus1 & (BURST_LEN - 1);  // (W - 1) mod BURST_LEN
        assign btail = w_tail[LEN_W-1:0];
    end else begin: g_noburst
        assign blast = 1'b1;
        assign btail = {LEN_W{1'b0}};
    end
endgenerate

endmodule
