//=================================================================
// common_dma_wr —— 公共写 DMA:把算子的结果流按 NLVL 层循环切成写命令,和数据拍一起交给 MCIF 写口。
//   谁例化它:elem、filter(S1 / S2)、gemm、softmax、ln、chpool、conv 的写回。
//   它例化:common_dma_nest u_nest(地址循环)、common_dma_wr_frame u_frame(命令 / 数据交替、拼包、格式插口)。
//
//   一次运算:start 之后 busy = 1;每条命令的最后一拍数据握手时 u_nest 前进一步,最后一条命令的最后一拍数据握手
//   那拍 done = 1、busy 清。命令包 base 字段 = base,偏移 = 各层偏移之和,nonposted 只在最后一条上
//   (MCIF 只在整次写完时给一次 wr_rsp_complete,要等写响应的算子接它)。
//   len = 拍数 - 1:有突发层时一行最后一个突发是 btail、其余 BURST_LEN - 1;没有突发层时是 len_fix。
//
//   所有算子的写 DMA 共用这一套状态机、拍计数、各层计数器和包的拼法;
//   命令包里 base 字段放 base、各层偏移(含突发偏移)都放进偏移,MCIF 发 AWADDR = base + 偏移。
//=================================================================
module common_dma_wr #(
    parameter AXI_DW    = 256,               // 一拍数据的位宽
    parameter LEN_W     = 7,                 // 命令包 len 字段的位宽
    parameter BURST_LEN = 1 << LEN_W,        // 突发层一条命令最多几拍(2 的幂,≤ 2^LEN_W)
    parameter PIX_BYTES = AXI_DW / 8,        // 一拍的字节数
    parameter NLVL      = 3,                 // 地址循环的层数,第 0 层在最内
    parameter BLVL      = 0,                 // 突发层的层号;< 0 = 没有突发层,每条命令 len_fix + 1 拍
    parameter CW        = 16,                // 每层计数器的位宽
    parameter FMT_MEM   = 2,                 // DRAM 里的格式编号(common_dma_codec)
    parameter FMT_ENG   = 2,                 // 引擎给的格式编号
    parameter PKT_W     = 2 + LEN_W + 32 + AXI_DW  // 写请求包位宽(派生,不要覆盖)
) (
    input                  clk,              // 时钟
    input                  rst_n,            // 复位,低有效
    input                  start,            // 一拍:开始一次运算的写回
    output                 busy,             // start 置、done 清
    input  [31:0]          base,             // 写回基址(命令包的 base 字段)
    input  [NLVL*CW-1:0]   lvl_n,            // 各层次数;突发层给一行的拍数(见 common_dma_nest)
    input  [NLVL*32-1:0]   lvl_stride,       // 各层步长(字节);突发层不看
    input  [LEN_W-1:0]     len_fix,          // 没有突发层时每条命令的拍数 - 1;有突发层时不看
    // 结果流
    input                  dat_in_vld,       // 一拍结果有效
    output                 dat_in_rdy,       // = dat_en & wr_req_rdy
    input  [AXI_DW-1:0]    dat_in_dat,       // 一拍结果
    // 到 MCIF 写口
    output                 wr_req_vld,       // 写请求(命令 / 数据)有效
    input                  wr_req_rdy,       // 写请求就绪
    output [PKT_W-1:0]     wr_req_pkt,       // 最高位 1 = 命令,0 = 数据
    output                 done              // 一拍:最后一条命令的最后一拍数据握手
);

wire [31:0]      ofs;
wire             last_all, blast;
wire [LEN_W-1:0] btail;
wire             cmd_step;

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
    .step       (cmd_step),
    .lvl_n      (lvl_n),
    .lvl_stride (lvl_stride),
    .ofs        (ofs),
    .last_all   (last_all),
    .blast      (blast),
    .btail      (btail)
);

wire [LEN_W-1:0] cmd_len = (BLVL < 0) ? len_fix : (blast ? btail : BURST_LEN - 1);

common_dma_wr_frame #(
    .AXI_DW  (AXI_DW),
    .LEN_W   (LEN_W),
    .FMT_MEM (FMT_MEM),
    .FMT_ENG (FMT_ENG)
) u_frame (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (start),
    .busy       (busy),
    .cmd_base   (base),
    .cmd_ofs    (ofs),
    .cmd_len    (cmd_len),
    .cmd_last   (last_all),
    .cmd_step   (cmd_step),
    .dat_in_vld (dat_in_vld),
    .dat_in_rdy (dat_in_rdy),
    .dat_in_dat (dat_in_dat),
    .wr_req_vld (wr_req_vld),
    .wr_req_rdy (wr_req_rdy),
    .wr_req_pkt (wr_req_pkt),
    .done       (done)
);

endmodule
