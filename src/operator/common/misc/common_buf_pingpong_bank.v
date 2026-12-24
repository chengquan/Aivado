//=================================================================
// common_buf_pingpong_bank —— ping-pong 缓冲的一半:一块存储 + 一位读 / 写模式。
//   谁例化它:common_buf_pingpong(两份,u_pingpong_buf0 / u_pingpong_buf1)。不例化别的模块。
//   池化 1D / 2D 两级只差 raddr_max / raddr_cnt 的位宽(1D 是 log2_MEM_DEPTH+3 位,
//     2D 是 log2_MEM_DEPTH+`POOL_log2_K+1 位),由参数 RCNT_W 给出。
//
//   模式:复位后是写模式。写到地址 waddr_max−1 的那次写握手之后转成读模式;
//         读握手累计满 raddr_max 次(raddr_cnt 数到 raddr_max−1 的那一次)之后转回写模式。
//         wr_rdy = 写模式,rd_rdy = 读模式,二者互斥。
//   waddr_max / raddr_max 不是最大地址,是「总次数」。转读看的是【写地址】等于 waddr_max−1,而不是写了多少次,
//     所以写侧必须以最高地址收尾;读的次数可以多于写的个数(同一地址被读多次),由 raddr_max 定。
//   读:同步读 —— 读握手的下一拍 rdata 与 rd_dat_out_vld 有效;没有输出反压。
//
// ⚠ 存储体 mem 写在带异步复位的 always 里,复位分支只清 mem[waddr] 这一个地址。
//   这种写法会被综合成 RAM 还是触发器阵列,没有核对过综合结果。
//   (cosim 监视器 formal/cosim/lean_pool_monitor.v 按层次路径读 wr_mode / raddr_cnt / raddr_max,改名要一起改。)
//=================================================================
module common_buf_pingpong_bank #
(
    parameter DAT_WIDTH      = 256,                 // 每项位宽(位),例化处覆盖
    parameter MEM_DEPTH      = 16,                  // 深度(项数),例化处覆盖
    parameter log2_MEM_DEPTH = 4,                   // log2(MEM_DEPTH),即地址位宽
    parameter RCNT_W         = log2_MEM_DEPTH + 3   // raddr_max / raddr_cnt 的位宽(池化 1D 级 log2+3,2D 级 log2+5)
)
(
    input                           clk,            // 时钟
    input                           rst_n,          // 复位,低有效

    input                           wr_vld,         // 写使能;只在写模式下写入
    input      [log2_MEM_DEPTH-1:0] waddr,          // 写地址
    input      [DAT_WIDTH-1:0]      wdata,          // 写入的一项
    input      [log2_MEM_DEPTH:0]   waddr_max,      // 这一轮要写的个数(不是最大地址);写到地址 waddr_max−1 后转读模式
    output                          wr_rdy,         // = 写模式

    input                           rd_vld,         // 读使能;只在读模式下读
    output                          rd_rdy,         // = 读模式
    input      [log2_MEM_DEPTH-1:0] raddr,          // 读地址
    output reg [DAT_WIDTH-1:0]      rdata,          // 读出的一项,读握手的下一拍有效(同步读)
    input      [RCNT_W-1:0]         raddr_max,      // 这一轮要读的次数(不是最大地址);读满后转回写模式
    output reg                      rd_dat_out_vld  // 读握手的下一拍高一拍,与 rdata 同拍
);

reg [DAT_WIDTH-1:0] mem[MEM_DEPTH-1:0];

reg                wr_mode;
wire               rd_mode = !wr_mode;
reg  [RCNT_W-1:0]  raddr_cnt;
wire               rd_last = ((raddr_cnt == raddr_max - 1)) & (rd_vld & rd_rdy);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_mode <= 1;
    else
        if (rd_last)
            wr_mode <= 1;
        else
            if ((waddr == waddr_max - 1) & (wr_vld & wr_rdy))
                wr_mode <= 0;


always @(posedge clk or negedge rst_n)
    if (~rst_n)
        raddr_cnt <= 0;
    else
    begin
        if (wr_mode)
            raddr_cnt <= 0;
        else
            if (rd_vld & rd_rdy)
                raddr_cnt <= raddr_cnt + 1;
    end

assign rd_rdy = rd_mode;
assign wr_rdy = wr_mode;


always @(posedge clk or negedge rst_n)
    if (~rst_n)
        mem[waddr] <= 'b0;  // ⚠ 只清当前 waddr 这一个地址(见文件头)
    else
        if (wr_mode & wr_vld & wr_rdy)
           mem[waddr] <= wdata;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rdata <= 'b0;
    else
        if (rd_mode & rd_vld & rd_rdy)
        begin
            rdata <= mem[raddr[log2_MEM_DEPTH-1:0]];
        end

wire rd_fire = rd_mode & rd_vld & rd_rdy;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rd_dat_out_vld <= 'b0;
    else
        rd_dat_out_vld <= rd_fire;

endmodule
