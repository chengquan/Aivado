//=================================================================
// common_dma_wr_frame —— 公共写 DMA 的「命令 / 数据交替」部分:把一条条写命令和它们的数据拍拼成 MCIF 写口的包。
//   谁例化它:common_dma_wr(地址由 common_dma_nest 给);地址循环形状特殊的算子直接例化它、自己给命令字段
//   (pool:宽度方向按 tile 切、每个 tile 宽度不同)。它例化:common_dma_codec u_codec(格式插口,现在是直通)。
//
//   start 之后 busy = 1。先发一条命令(cmd_en),握手后收这条命令 cmd_len + 1 拍数据(dat_en),收满回到发命令;
//   cmd_last 那条命令的最后一拍数据握手的那拍 done = 1,busy 清。cmd_step = 每条命令最后一拍数据握手的那一拍,
//   地址发生器用它前进(命令字段在下一拍换成下一条的)。
//     命令包 {1, 0…, cmd_base[31:0], cmd_last, cmd_len, cmd_ofs[31:0]}(格式见 common/mcif/common_mcif_share.v 文件头),
//     MCIF 发 AWADDR = cmd_base + cmd_ofs;nonposted = cmd_last,所以 MCIF 只在整次写完时给一次 wr_rsp_complete。
//     数据包 {0…, dat}。dat_in_rdy = dat_en & wr_req_rdy。
//   wr_req_vld = (dat_en & dat_in_vld) | (busy & cmd_en):vld 不看 rdy(AXI 的规矩)。
//     MCIF 写口的 rdy 只看包的类型、不看 vld,所以 vld 里带不带 dat_in_rdy 握手的拍都一样。
//=================================================================
module common_dma_wr_frame #(
    parameter AXI_DW  = 256,                     // 一拍数据的位宽
    parameter LEN_W   = 7,                       // 命令包 len 字段的位宽
    parameter FMT_MEM = 2,                       // DRAM 里的格式编号(common_dma_codec)
    parameter FMT_ENG = 2,                       // 引擎给的格式编号
    parameter PKT_W   = 2 + LEN_W + 32 + AXI_DW  // 写请求包位宽(派生,不要覆盖)
) (
    input                  clk,                  // 时钟
    input                  rst_n,                // 复位,低有效
    input                  start,                // 一拍:开始一次运算的写回
    output reg             busy,                 // start 置、done 清
    // 当前这条命令(地址发生器给,cmd_step 之后换成下一条)
    input  [31:0]          cmd_base,             // 命令包的 base 字段
    input  [31:0]          cmd_ofs,              // 命令包的偏移字段
    input  [LEN_W-1:0]     cmd_len,              // 拍数 - 1
    input                  cmd_last,             // 这是最后一条(nonposted)
    output                 cmd_step,             // 一拍:当前这条命令的最后一拍数据握手
    // 结果流
    input                  dat_in_vld,           // 一拍结果有效
    output                 dat_in_rdy,           // = dat_en & wr_req_rdy
    input  [AXI_DW-1:0]    dat_in_dat,           // 一拍结果
    // 到 MCIF 写口
    output                 wr_req_vld,           // 写请求(命令 / 数据)有效
    input                  wr_req_rdy,           // 写请求就绪
    output [PKT_W-1:0]     wr_req_pkt,           // 最高位 1 = 命令,0 = 数据
    output                 done                  // 一拍:最后一条命令的最后一拍数据握手
);

reg cmd_en, dat_en;                              // 正在发命令 / 正在收数据(复位在发命令)

// 一条命令里的拍计数
reg  [LEN_W-1:0] beat;
wire beat_go   = dat_in_vld & dat_in_rdy;
wire beat_last = (beat == cmd_len);

assign cmd_step = beat_go & beat_last;
assign done     = cmd_step & cmd_last;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        beat <= {LEN_W{1'b0}};
    else if (beat_go)
        beat <= beat_last ? {LEN_W{1'b0}} : beat + 1'b1;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        busy <= 1'b0;
    else if (start)
        busy <= 1'b1;
    else if (done)
        busy <= 1'b0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        {cmd_en, dat_en} <= 2'b10;
    else if (cmd_en & wr_req_vld & wr_req_rdy)
        {cmd_en, dat_en} <= 2'b01;
    else if (cmd_step)
        {cmd_en, dat_en} <= 2'b10;

wire [AXI_DW-1:0] dat_mem;                       // 换成 DRAM 格式之后的一拍
common_dma_codec #(.DW(AXI_DW), .FMT_MEM(FMT_MEM), .FMT_ENG(FMT_ENG)) u_codec (.in(dat_in_dat), .out(dat_mem));

wire [PKT_W-1:0] cmd_pkt = {1'b1, {(AXI_DW-32){1'b0}}, cmd_base, cmd_last, cmd_len, cmd_ofs};
wire [PKT_W-1:0] dat_pkt = {{(2+LEN_W+32){1'b0}}, dat_mem};

assign dat_in_rdy = dat_en & wr_req_rdy;
assign wr_req_vld = (dat_en & dat_in_vld) | (busy & cmd_en);
assign wr_req_pkt = cmd_en ? cmd_pkt : dat_pkt;

endmodule
