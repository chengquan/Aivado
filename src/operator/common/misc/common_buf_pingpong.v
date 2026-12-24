//=================================================================
// common_buf_pingpong —— 两个 ping-pong 缓冲(common_buf_pingpong_bank ×2:u_pingpong_buf0 / u_pingpong_buf1)+ 读出二选一。
//   谁例化它:pool_1d_top(u_1d_buf,一行输入)、pool_2d_top(u_2d_buf,一个宽度 tile 的 1D 结果)。
//   1D / 2D 两级只差位宽,由参数给出。
//     池化的取值:1D 级 DAT_WIDTH = TOUT*8、MEM_DEPTH = 16、RCNT_W = log2+3;2D 级 DAT_WIDTH = TOUT*12、MEM_DEPTH = 32、RCNT_W = log2+5。
//
//   写口:wr_addr / wr_dat 两个缓冲共用,wr_dat_vld0 / wr_dat_vld1 是各自的写使能(无效的那一路地址和数据送 0);
//         wr_dat_rdy0/1 = 该缓冲处于写模式;wr_addr_max0/1 = 这一轮要写多少个(不是最大地址)。
//   读口:rd_addr / rd_addr_max 共用,rd_dat_vld0 / rd_dat_vld1 是各自的读使能;rd_dat_rdy0/1 = 该缓冲处于读模式。
//   输出:dat_out_vld / dat_out 在读握手的下一拍有效(缓冲是同步读);没有反压口,下游必须收得下。
//     两路同时有效时缓冲 0 优先;都无效时 dat_out 为 0。
//=================================================================
module common_buf_pingpong #
(
    parameter DAT_WIDTH      = 256,                 // 每项位宽(位)
    parameter MEM_DEPTH      = 16,                  // 每个缓冲的深度(项数)
    parameter log2_MEM_DEPTH = 4,                   // log2(MEM_DEPTH),即地址位宽
    parameter RCNT_W         = log2_MEM_DEPTH + 3   // rd_addr_max 的位宽(读次数可以多于写的个数)
)
(
    input                       clk,           // 时钟
    input                       rst_n,         // 复位,低有效

    // Wr Port
    input                       wr_dat_vld0,   // 缓冲 0 的写使能
    input  [log2_MEM_DEPTH:0]   wr_addr_max0,  // 缓冲 0 这一轮要写的个数(不是最大地址)
    input                       wr_dat_vld1,   // 缓冲 1 的写使能
    input  [log2_MEM_DEPTH:0]   wr_addr_max1,  // 缓冲 1 这一轮要写的个数(不是最大地址)
    input  [log2_MEM_DEPTH-1:0] wr_addr,       // 写地址,两个缓冲共用
    input  [DAT_WIDTH-1:0]      wr_dat,        // 写入的一项,两个缓冲共用
    output                      wr_dat_rdy0,   // = 缓冲 0 处于写模式
    output                      wr_dat_rdy1,   // = 缓冲 1 处于写模式

    // Rd Port
    input                       rd_dat_vld0,   // 缓冲 0 的读使能
    input                       rd_dat_vld1,   // 缓冲 1 的读使能
    input  [log2_MEM_DEPTH-1:0] rd_addr,       // 读地址,两个缓冲共用
    input  [RCNT_W-1:0]         rd_addr_max,   // 这一轮要读的次数(不是最大地址),两个缓冲共用
    output                      rd_dat_rdy0,   // = 缓冲 0 处于读模式
    output                      rd_dat_rdy1,   // = 缓冲 1 处于读模式

    output                      dat_out_vld,   // 读握手的下一拍高一拍;没有反压
    output [DAT_WIDTH-1:0]      dat_out        // 读出的一项,缓冲 0 优先二选一;无效时为 0
);

wire [log2_MEM_DEPTH-1:0] wr_addr0 = wr_dat_vld0 ? wr_addr : 0;
wire [log2_MEM_DEPTH-1:0] wr_addr1 = wr_dat_vld1 ? wr_addr : 0;
wire [DAT_WIDTH-1:0]      wr_dat0 = wr_dat_vld0 ? wr_dat : 0;
wire [DAT_WIDTH-1:0]      wr_dat1 = wr_dat_vld1 ? wr_dat : 0;

wire [log2_MEM_DEPTH-1:0] rd_addr0 = rd_dat_vld0 ? rd_addr : 0;
wire [log2_MEM_DEPTH-1:0] rd_addr1 = rd_dat_vld1 ? rd_addr : 0;

wire [DAT_WIDTH-1:0] dat_out0;
wire [DAT_WIDTH-1:0] dat_out1;
wire                 dat_out_vld0;
wire                 dat_out_vld1;
assign dat_out = dat_out_vld0 ? dat_out0 : (dat_out_vld1 ? dat_out1 : 0);
assign dat_out_vld = (dat_out_vld0 | dat_out_vld1);


common_buf_pingpong_bank #
(
    .DAT_WIDTH      (DAT_WIDTH),
    .MEM_DEPTH      (MEM_DEPTH),
    .log2_MEM_DEPTH (log2_MEM_DEPTH),
    .RCNT_W         (RCNT_W)
)u_pingpong_buf0
(
    .clk            (clk),
    .rst_n          (rst_n),

    .wr_vld         (wr_dat_vld0),
    .waddr          (wr_addr0),
    .wdata          (wr_dat0),
    .waddr_max      (wr_addr_max0),
    .wr_rdy         (wr_dat_rdy0),

    .rd_vld         (rd_dat_vld0),
    .rd_rdy         (rd_dat_rdy0),
    .raddr          (rd_addr0),
    .rdata          (dat_out0),
    .raddr_max      (rd_addr_max),
    .rd_dat_out_vld (dat_out_vld0)
);


common_buf_pingpong_bank #
(
    .DAT_WIDTH      (DAT_WIDTH),
    .MEM_DEPTH      (MEM_DEPTH),
    .log2_MEM_DEPTH (log2_MEM_DEPTH),
    .RCNT_W         (RCNT_W)
)u_pingpong_buf1
(
    .clk            (clk),
    .rst_n          (rst_n),

    .wr_vld         (wr_dat_vld1),
    .waddr          (wr_addr1),
    .wdata          (wr_dat1),
    .waddr_max      (wr_addr_max1),
    .wr_rdy         (wr_dat_rdy1),

    .rd_vld         (rd_dat_vld1),
    .rd_rdy         (rd_dat_rdy1),
    .raddr          (rd_addr1),
    .rdata          (dat_out1),
    .raddr_max      (rd_addr_max),
    .rd_dat_out_vld (dat_out_vld1)
);

endmodule
