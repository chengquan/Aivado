//=================================================================
// common_dma_rd —— 公共读 DMA 的命令侧:按 NLVL 层循环发读命令给 MCIF 读口。
//   谁例化它:各算子的读命令(elem、filter、gemm 激活、softmax、ln、chpool、pool、conv 的 BN / 残差)。
//   它例化:common_dma_nest u_nest(地址循环)。
//   读响应不经过这里:各算子按自己的方式收(收进缓存、配对、FIFO),每收下一拍回 MCIF 一拍 pop;
//   响应进算子之前要换格式时,在收的那一侧放 common_dma_codec(DMA 边界上的格式插口)。
//
//   一次运算:start 之后 busy = 1,rd_req_vld = busy(读命令不等响应,MCIF 的 credit 管在途量);
//   每握手一次 u_nest 前进一步,最后一条命令握手的那拍 done = 1,busy 清。
//     命令包 {len, base[31:0], ofs[31:0]},MCIF 发 ARADDR = base + ofs;
//     len = 拍数 - 1:有突发层时一行最后一个突发是 btail、其余 BURST_LEN - 1;没有突发层时是 len_fix。
//   命令在 start 的下一拍开始发,一拍一条。
//=================================================================
module common_dma_rd #(
    parameter LEN_W     = 7,                 // 命令包 len 字段的位宽
    parameter BURST_LEN = 1 << LEN_W,        // 突发层一条命令最多几拍(2 的幂,≤ 2^LEN_W)
    parameter PIX_BYTES = 32,                // 一拍的字节数
    parameter NLVL      = 3,                 // 地址循环的层数,第 0 层在最内
    parameter BLVL      = 0,                 // 突发层的层号;< 0 = 没有突发层,每条命令 len_fix + 1 拍
    parameter CW        = 16,                // 每层计数器的位宽
    parameter PKT_W     = LEN_W + 64         // 读请求包位宽(派生,不要覆盖)
) (
    input                  clk,              // 时钟
    input                  rst_n,            // 复位,低有效
    input                  start,            // 一拍:开始发这一次运算的读命令
    output reg             busy,             // start 置、done 清;也就是 rd_req_vld
    input  [31:0]          base,             // 读基址(命令包的 base 字段)
    input  [NLVL*CW-1:0]   lvl_n,            // 各层次数;突发层给一行的拍数(见 common_dma_nest)
    input  [NLVL*32-1:0]   lvl_stride,       // 各层步长(字节);突发层不看
    input  [LEN_W-1:0]     len_fix,          // 没有突发层时每条命令的拍数 - 1;有突发层时不看
    output                 rd_req_vld,       // 读命令有效 = busy
    input                  rd_req_rdy,       // 读命令就绪
    output [PKT_W-1:0]     rd_req_pkt,       // {len, base, ofs}
    output                 done              // 一拍:最后一条命令握手
);

wire [31:0]      ofs;
wire             last_all, blast;
wire [LEN_W-1:0] btail;
wire             cmd_go = rd_req_vld & rd_req_rdy;

common_dma_nest #(
    .NLVL      (NLVL),
    .BLVL      (BLVL),
    .CW        (CW),
    .LEN_W     (LEN_W),
    .BURST_LEN (BURST_LEN),
    .PIX_BYTES (PIX_BYTES)
) u_nest (
    .clk        (clk),
    .rst_n      (rst_n),
    .clr        (start),
    .step       (cmd_go),
    .lvl_n      (lvl_n),
    .lvl_stride (lvl_stride),
    .ofs        (ofs),
    .last_all   (last_all),
    .blast      (blast),
    .btail      (btail)
);

assign done = cmd_go & last_all;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        busy <= 1'b0;
    else if (start)
        busy <= 1'b1;
    else if (done)
        busy <= 1'b0;

wire [LEN_W-1:0] cmd_len = (BLVL < 0) ? len_fix : (blast ? btail : BURST_LEN - 1);

assign rd_req_vld = busy;
assign rd_req_pkt = {cmd_len, base, ofs};

endmodule
