`include "POOL_defines.vh"

//=================================================================
// pool_1d_dat2buf —— mcif 读数据 → 1D ping-pong 缓冲的写侧。纯数据驱动,没有 start / working 标志。
//
//   谁例化它:pool_1d_top(实例 u_1d_dat2buf)。本模块不例化别的模块。
//
//   做什么:每收下一拍读数据(一个像素),打一拍后写进当前选中的缓冲:
//     wr_dat / wr_addr 是寄存器;握手的下一拍,被选中的那个缓冲的 wr_dat_vld0 / wr_dat_vld1 高一拍。
//     wr_addr       = 这一拍在本行里的列号(col_burst_cnt×16 + col_dat_cnt)。
//     wr_addr_max0/1 = 当前行的列数 in_width_now(不是最大地址;缓冲写到地址 wr_addr_max−1 就转成读模式)。
//     pingpong_wr_sel:0 写缓冲 0,1 写缓冲 1;每收完一行翻转一次 —— 一个缓冲存一行输入。
//   读数据到了第几拍由本模块自己数(顺序与 pool_rdma 发命令的顺序相同,两边各数各的):
//     col_dat_cnt(burst 内第几拍)→ col_burst_cnt(行内第几个 burst)→ h_ky_cnt(高度 tile 内第几行)
//     → split_w_cnt(宽度 tile)→ split_h_cnt(高度 tile)。
//     cmd_length 是「正在接收的这个读 burst 的拍数−1」—— 本模块并不发命令。
//
//   握手:mcif2pool_rd_resp_rdy = 两个缓冲 wr_rdy 的「或」(见下面的 ⚠);
//         pool_rd_fifo_pop = vld & rdy,回给 mcif 读口归还一个 credit(本算子的 mcif 里读数据并没有 FIFO)。
//=================================================================
module pool_1d_dat2buf
#(
    parameter TOUT = `POOL_Tout  // 每拍并行通道数(= 一个像素的字节数),由 pool_top 逐级传下
)
(
    input                                        clk,                    // 时钟
    input                                        rst_n,                  // 复位,低有效

    // from CSR
    input      [`POOL_log2_W-1:0]                  split_w_num,            // 宽度方向 tile 数,CSR reg 12
    input      [`POOL_log2_W-1:0]                  first_width_in,         // 第一个宽度 tile 的输入列数,CSR reg 13
    input      [`POOL_log2_W-1:0]                  middle_width_in,        // 中间宽度 tile 的输入列数,CSR reg 14
    input      [`POOL_log2_W-1:0]                  last_width_in,          // 最后一个宽度 tile 的输入列数,CSR reg 15

    input      [`POOL_log2_H-1:0]                  split_h_num,            // 高度方向 tile 数,CSR reg 31;须等于 h_out
    input      [`POOL_log2_H-1:0]                  first_height_in,        // 第一个高度 tile 的输入行数,CSR reg 32
    input      [`POOL_log2_H-1:0]                  middle_height_in,       // 中间高度 tile 的输入行数,CSR reg 33
    input      [`POOL_log2_H-1:0]                  last_height_in,         // 最后一个高度 tile 的输入行数,CSR reg 34

    // 读数据(来自 mcif 读口)
    input                                        mcif2pool_rd_resp_vld,  // 读数据有效(mcif 读口 1,RID==1)
    input      [TOUT*`POOL_MAX_DAT_DW-1:0]         mcif2pool_rd_resp_pd,   // 读数据,一拍一个像素(TOUT 个 INT8)
    output                                       mcif2pool_rd_resp_rdy,  // = 两个 1D 缓冲 wr_rdy 的「或」
    output                                       pool_rd_fifo_pop,       // 收下一拍读数据的脉冲(vld & rdy),还 mcif 一个 credit

    // dat to buf
    input                                        wr_dat_rdy0,            // = 1D 缓冲 0 处于写模式
    input                                        wr_dat_rdy1,            // = 1D 缓冲 1 处于写模式
    output reg                                   wr_dat_vld0,            // 缓冲 0 的写使能:握手且选中缓冲 0 的下一拍高一拍
    output reg [`POOL_log2_1D_DAT_IN_DEP:0]   wr_addr_max0,           // = 当前行的输入列数 in_width_now(个数,不是地址)
    output reg                                   wr_dat_vld1,            // 缓冲 1 的写使能:握手且选中缓冲 1 的下一拍高一拍
    output reg [`POOL_log2_1D_DAT_IN_DEP:0]   wr_addr_max1,           // = 当前行的输入列数 in_width_now(个数,不是地址)
    output reg [`POOL_log2_1D_DAT_IN_DEP-1:0] wr_addr,                // 行内列号 col_burst_cnt·16 + col_dat_cnt,打过一拍
    output reg [TOUT*`POOL_MAX_DAT_DW-1:0]         wr_dat                  // 收下的像素,打过一拍

);

// 对上游的 ready 只看【被选中】的那个缓冲的 ready(assign 在下面 pingpong_wr_sel 的声明之后),因为真正写入要求被选中的缓冲 ready
//   (见下面 wr_dat_vld0/1 的条件)。不能用两个缓冲 ready 的「或」:
//   一行的最后一拍被收下之后的那一拍,pingpong_wr_sel 已经翻到另一个缓冲,而刚写完的缓冲还要再过一拍才离开写模式
//   (它的写使能在这里打了一拍)。这一拍如果另一个缓冲还在读模式、上游又正好有数据,这拍数据会被握手、计数器前进,
//   但两个 wr_dat_vld 都不置位 —— 它不会写进任何一个缓冲。
//   证明(formal/AivadoFormal/Pool.lean):用「或」时丢数只有这一种情形(pp_drop_iff),上游不在那一拍给数据就不丢(pp_safe);
//   只看被选中那个缓冲的 ready 时任何时序都不丢(pp_fix_no_drop / pp_fix_inv)。
//   仿真(formal/cosim/run_pool.sh):用「或」时,RGAP=0(DRAM 把下一个读 burst 一拍不空地接在上一个后面)下
//   行宽不是 16 的 tile 会丢数 —— 输出错、算子照常结束、不超时;行宽正好 16 时读口的 credit 让下一个 AR
//   要等这一行收完才发,出不了这种时序;SoC 仲裁器 src/soc/axi_arb_wide.v 一次一笔读的档(CNN 的 bit)也出不了,
//   允许多笔读在途的档(ARB_MULTI_OUTSTANDING)会出。现在的写法在各组(含上面这些时序)下都不丢。
assign pool_rd_fifo_pop = mcif2pool_rd_resp_vld & mcif2pool_rd_resp_rdy;

reg [`POOL_log2_W-1:0] split_w_cnt;
reg [`POOL_log2_W-1:0] in_width_now;
always @(*)
begin
    case (split_w_cnt)
                0: in_width_now = first_width_in;
    split_w_num - 1: in_width_now = last_width_in;
          default: in_width_now = middle_width_in;
    endcase
end



wire [`POOL_log2AXI_BURST_LEN:0] cmd_length;  // 正在接收的读 burst 的拍数−1
reg  [`POOL_log2AXI_BURST_LEN:0] col_dat_cnt;
wire                           col_dat_cnt_will_update_now = mcif2pool_rd_resp_vld & mcif2pool_rd_resp_rdy;
wire                           col_dat_cnt_is_max_now = (col_dat_cnt == cmd_length);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        col_dat_cnt <= 0;
    else
        if (col_dat_cnt_will_update_now)
        begin
            if (col_dat_cnt_is_max_now)
                col_dat_cnt <= 0;
            else
                col_dat_cnt <= col_dat_cnt + 1;
        end

reg  [`POOL_log2_W-`POOL_log2AXI_BURST_LEN-1:0] col_burst_cnt;
wire                                        col_burst_cnt_will_update_now = col_dat_cnt_will_update_now & col_dat_cnt_is_max_now;
wire                                        col_burst_cnt_is_max_now = (col_burst_cnt == ((in_width_now - 1) >> `POOL_log2AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        col_burst_cnt <= 0;
    else
        if (col_burst_cnt_will_update_now)
        begin
            if (col_burst_cnt_is_max_now)
                col_burst_cnt <= 0;
            else
                col_burst_cnt <= col_burst_cnt + 1;
        end

wire [`POOL_log2_W-1:0] in_width_now_minus_1 = in_width_now - 1;
assign cmd_length = (col_burst_cnt_is_max_now ? (in_width_now_minus_1[`POOL_log2AXI_BURST_LEN-1:0]) : (`POOL_AXI_BURST_LEN - 1));

reg [`POOL_log2_H-1:0] split_h_cnt;
reg [`POOL_log2_K-1:0] h_ky_cnt;
reg [`POOL_log2_H-1:0] in_height_now;
always @(*)
begin
    case (split_h_cnt)
                0: in_height_now = first_height_in;
    split_h_num - 1: in_height_now = last_height_in;
          default: in_height_now = middle_height_in;
    endcase
end


wire h_ky_cnt_will_update_now = col_burst_cnt_will_update_now & col_burst_cnt_is_max_now;
wire h_ky_cnt_is_max_now = (h_ky_cnt == in_height_now - 1);

always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        h_ky_cnt <= 0;
    else
        if (h_ky_cnt_will_update_now)
        begin
            if (h_ky_cnt_is_max_now)
                h_ky_cnt <= 0;
            else
                h_ky_cnt <= h_ky_cnt + 1;

        end
end

wire split_w_cnt_will_update_now = h_ky_cnt_will_update_now & h_ky_cnt_is_max_now;
wire split_w_cnt_is_max_now = (split_w_cnt == split_w_num - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        split_w_cnt <= 'd0;
    else
        if (split_w_cnt_will_update_now)
        begin
            if (split_w_cnt_is_max_now)
                split_w_cnt <= 'd0;
            else
                split_w_cnt <= split_w_cnt + 'd1;
        end

wire split_h_cnt_will_update_now = split_w_cnt_will_update_now & split_w_cnt_is_max_now;
wire split_h_cnt_is_max_now = (split_h_cnt == (split_h_num - 1));
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        split_h_cnt <= 0;
    else
        if (split_h_cnt_will_update_now)
        begin
            if (split_h_cnt_is_max_now)
                split_h_cnt <= 0;
            else
                split_h_cnt <= split_h_cnt + 1;
        end
end


reg pingpong_wr_sel;
assign mcif2pool_rd_resp_rdy = pingpong_wr_sel ? wr_dat_rdy1 : wr_dat_rdy0;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pingpong_wr_sel <= 1'd0;
    else
        if (h_ky_cnt_will_update_now)
            pingpong_wr_sel <= ~pingpong_wr_sel;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_dat_vld0 <= 'd0;
    else
        if (mcif2pool_rd_resp_vld & mcif2pool_rd_resp_rdy & wr_dat_rdy0 & (~pingpong_wr_sel))
            wr_dat_vld0 <= 1;
        else
            wr_dat_vld0 <= 0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_addr_max0 <= 'd0;
    else
        if (mcif2pool_rd_resp_vld & mcif2pool_rd_resp_rdy & wr_dat_rdy0 & (~pingpong_wr_sel))
            wr_addr_max0 <= in_width_now;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_dat_vld1 <= 'd0;
    else
        if (mcif2pool_rd_resp_vld & mcif2pool_rd_resp_rdy & wr_dat_rdy1 & pingpong_wr_sel)
            wr_dat_vld1 <= 1;
        else
            wr_dat_vld1 <= 0;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_addr_max1 <= 'd0;
    else
        if (mcif2pool_rd_resp_vld & mcif2pool_rd_resp_rdy & wr_dat_rdy1 & pingpong_wr_sel)
            wr_addr_max1 <= in_width_now;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_addr <= 'd0;
    else
        if (mcif2pool_rd_resp_vld & mcif2pool_rd_resp_rdy)
            wr_addr <= col_burst_cnt * `POOL_AXI_BURST_LEN + col_dat_cnt;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        wr_dat <= 'd0;
    else
        if (mcif2pool_rd_resp_vld & mcif2pool_rd_resp_rdy)
            wr_dat <= mcif2pool_rd_resp_pd;


endmodule
