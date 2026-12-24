`include "POOL_defines.vh"

//=================================================================
// pool_1d_fsm —— 1D 读地址发生器:把 1D ping-pong 缓冲里的一行输入,按「输出列 × 窗口内的列」的顺序读出来,
//                 交给 pool_1d_calculation 归约。本模块只出读地址和读使能,不碰数据。
//
//   谁例化它:pool_1d_top(实例 u_1d_fsm)。本模块不例化别的模块。
//
//   顺序(由内到外;每次读握手推进最内层):
//     kx_cnt               窗口内第几列(0..Kx_now−1)
//     out_w_per_split_cnt  当前宽度 tile 内第几个输出列(0..out_width_now−1)
//     h_ky_cnt             高度 tile 内第几行      split_w_cnt / split_h_cnt  宽度 / 高度 tile      ch_cnt  通道组
//   start 置起 pool_1D_fsm_working,全部数完(done)后清零。
//
//   读地址:rd_addr = out_w_per_split_cnt·Sx + kx_cnt;在第一个宽度 tile 里、除整幅图最左的那个输出列之外,再减 P_left。
//   窗口长度 Kx_now:整幅图最左的输出列 = Kx−P_left,最右的输出列 = Kx−P_right,其余 = Kx
//     —— padding 的列不读,靠缩短窗口实现(padding 的取值在 pool_1d_calculation 里处理)。
//   rd_addr_max:这一行总共要读多少次(不是最大地址),按宽度 tile 在 first / middle / last_1D_rd_addr_max 里选;
//     缓冲被读满这么多次后转回写模式。
//   pingpong_rd_sel:0 读缓冲 0,1 读缓冲 1;每读完一行翻转一次。
//
//   握手:buf_rd_dat_vld0/1 = working & pool_1D_dat_in_rdy & 被选中的缓冲的 rdy(= 该缓冲处于读模式)。
//         pool_1D_dat_in_rdy 是 pool_1d_calculation 输入 FIFO 的「不满」。数据在读握手的下一拍从缓冲出来。
//
//   名字:first_split_wout_region / last_split_wout_region = 正处在第一个 / 最后一个宽度 tile;
//         first_wout_region / last_wout_region = 当前输出列是整幅图最左 / 最右的那一列。
//=================================================================
module pool_1d_fsm
#(
    parameter LOG2_TOUT = `POOL_log2Tout  // log2(TOUT),定通道组计数的位宽
)
(
    input                                          clk,                    // 时钟
    input                                          rst_n,                  // 复位,低有效
    input                                          start,                  // pool_start 脉冲(宽 1 拍),置起本级的 working

    // from CSR
    input      [`POOL_log2_K-1:0]                    Kx,                     // 宽度方向窗口长度(列),CSR reg 19
    input      [`POOL_log2_S-1:0]                    Sx,                     // 宽度方向步长(列),CSR reg 21
    input      [`POOL_log2_P-1:0]                    P_left,                 // 左 padding 列数,CSR reg 26
    input      [`POOL_log2_P-1:0]                    P_right,                // 右 padding 列数,CSR reg 24
    input      [`POOL_log2_W-1:0]                    split_w_num,            // 宽度方向 tile 数,CSR reg 12
    input      [`POOL_log2_CH-LOG2_TOUT-1:0]         CH_in_div_Tout,         // ceil(ch_in/Tout)

    input      [`POOL_log2_W-1:0]                    first_width_out,        // 第一个宽度 tile 的输出列数,CSR reg 16
    input      [`POOL_log2_W-1:0]                    middle_width_out,       // 中间宽度 tile 的输出列数,CSR reg 17
    input      [`POOL_log2_W-1:0]                    last_width_out,         // 最后一个宽度 tile 的输出列数,CSR reg 18
    input      [`POOL_log2_1D_DAT_IN_DEP:0]     first_1D_rd_addr_max,   // 第一个宽度 tile 每行从 1D 缓冲读几次(次数),CSR reg 37
    input      [`POOL_log2_1D_DAT_IN_DEP:0]     middle_1D_rd_addr_max,  // 中间宽度 tile 每行从 1D 缓冲读几次(次数),CSR reg 38
    input      [`POOL_log2_1D_DAT_IN_DEP:0]     last_1D_rd_addr_max,    // 最后一个宽度 tile 每行从 1D 缓冲读几次(次数),CSR reg 39

    input      [`POOL_log2_H-1:0]                    split_h_num,            // 高度方向 tile 数,CSR reg 31;须等于 h_out
    input      [`POOL_log2_H-1:0]                    first_height_in,        // 第一个高度 tile 的输入行数,CSR reg 32
    input      [`POOL_log2_H-1:0]                    middle_height_in,       // 中间高度 tile 的输入行数,CSR reg 33
    input      [`POOL_log2_H-1:0]                    last_height_in,         // 最后一个高度 tile 的输入行数,CSR reg 34

    // 读地址 / 读使能 → u_1d_buf
    input                                          buf_rd_dat_rdy0,        // = 1D 缓冲 0 处于读模式
    input                                          buf_rd_dat_rdy1,        // = 1D 缓冲 1 处于读模式
    output                                         buf_rd_dat_vld0,        // 读缓冲 0:working & 下游 FIFO 不满 & rdy0 & 选中缓冲 0
    output                                         buf_rd_dat_vld1,        // 读缓冲 1:working & 下游 FIFO 不满 & rdy1 & 选中缓冲 1
    output     [`POOL_log2_1D_DAT_IN_DEP-1:0]   rd_addr,                // 输出列·Sx + kx_cnt;第一个宽度 tile 里非最左列再减 P_left
    output reg [(`POOL_log2_1D_DAT_IN_DEP+2):0] rd_addr_max,            // 这一行要读几次(次数),按宽度 tile 三选一

    // pool_1d_calculation 输入 FIFO 的 rdy(不满)
    input                                          pool_1D_dat_in_rdy      // = pool_1d_calculation 输入 FIFO 不满
);

wire buf_rd_dat_vld;

reg  [`POOL_log2_K-1:0] kx_cnt;
wire [`POOL_log2_K-1:0] Kx_now;

wire kx_cnt_will_update_now = (buf_rd_dat_vld0 & buf_rd_dat_rdy0) | (buf_rd_dat_vld1 & buf_rd_dat_rdy1);
wire kx_cnt_is_max_now = (kx_cnt == Kx_now - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        kx_cnt <= 'd0;
    else
        if (kx_cnt_will_update_now)
        begin
            if (kx_cnt_is_max_now)
                kx_cnt <= 'd0;
            else
                kx_cnt <= kx_cnt + 'd1;
        end

reg [`POOL_log2_W-1:0] out_w_per_split_cnt;
reg [`POOL_log2_W-1:0] split_w_cnt;
reg [`POOL_log2_W-1:0] out_width_now;
always @(*)
begin
    case (split_w_cnt)
                0: out_width_now = first_width_out;
    split_w_num - 1: out_width_now = last_width_out;
          default: out_width_now = middle_width_out;
    endcase
end


wire out_w_per_split_cnt_will_update_now = kx_cnt_will_update_now & kx_cnt_is_max_now;
wire out_w_per_split_cnt_is_max_now = (out_w_per_split_cnt == out_width_now - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        out_w_per_split_cnt <= 'd0;
    else
        if (out_w_per_split_cnt_will_update_now)
        begin
            if (out_w_per_split_cnt_is_max_now)
                out_w_per_split_cnt <= 'd0;
            else
                out_w_per_split_cnt <= out_w_per_split_cnt + 'd1;
        end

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


wire h_ky_cnt_will_update_now = out_w_per_split_cnt_will_update_now & out_w_per_split_cnt_is_max_now;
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

reg  [`POOL_log2_CH-LOG2_TOUT-1:0] ch_cnt;
wire                             ch_cnt_will_update_now = split_h_cnt_will_update_now & split_h_cnt_is_max_now;
wire                             ch_cnt_is_max_now = (ch_cnt == CH_in_div_Tout - 1);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        ch_cnt <= 0;
    else
        if (ch_cnt_will_update_now)
        begin
            if (ch_cnt_is_max_now)
                ch_cnt <= 0;
            else
                ch_cnt <= ch_cnt + 1;
        end
end

reg  pool_1D_fsm_working;
wire done;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pool_1D_fsm_working <= 1'b0;
    else
        if (start)
            pool_1D_fsm_working <= 1'b1;
        else
            if (done)
                pool_1D_fsm_working <= 1'b0;

// ⚠ 发读只看下游 FIFO「这一拍不满」,而读出的数据下一拍才进 FIFO:FIFO 只剩 1 个空位、上一拍发的读还在路上时,
//   这一拍仍会再发一个读,它到达时 FIFO 已满(common_misc_hs_fifo 满时不写入)。
//   模型和定理在 formal/AivadoFormal/Pool.lean 第 5 节(rf_drop_reachable:会丢;rf_fix_safe:留一个空位之后不丢)。
//   仿真(formal/cosim/run_pool.sh):若下游不留空位,写数据通道被反压到各级 FIFO 都装满时这里丢数(默认那两组连着停 96 拍时;
//   2D 那一级的同一处连着停 32~48 拍)。
//   所以防护放在下游:pool_1d_calculation 给出的 pool_1D_dat_in_rdy 留一个空位,这里只看 rdy 即可。
assign buf_rd_dat_vld = pool_1D_fsm_working & pool_1D_dat_in_rdy;
assign done = ch_cnt_will_update_now & ch_cnt_is_max_now;

wire first_split_wout_region;
assign first_split_wout_region = (split_w_cnt == 0) & pool_1D_fsm_working;
wire last_split_wout_region;
assign last_split_wout_region = (split_w_cnt == split_w_num - 1) & pool_1D_fsm_working;

wire first_wout_region;
assign first_wout_region = (out_w_per_split_cnt == 0) & first_split_wout_region;
wire last_wout_region;
assign last_wout_region = (out_w_per_split_cnt == out_width_now - 1) & last_split_wout_region;
assign Kx_now = first_wout_region ? (Kx - P_left) : ( last_wout_region ? (Kx - P_right) : Kx );

assign rd_addr = (first_split_wout_region & (!first_wout_region)) ? (out_w_per_split_cnt * Sx - P_left + kx_cnt) : (out_w_per_split_cnt * Sx + kx_cnt);

always @(*)
begin
    case (split_w_cnt)
                0: rd_addr_max = first_1D_rd_addr_max;
    split_w_num - 1: rd_addr_max = last_1D_rd_addr_max;
          default: rd_addr_max = middle_1D_rd_addr_max;
    endcase
end


reg pingpong_rd_sel;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        pingpong_rd_sel <= 1'd0;
    else
        if (h_ky_cnt_will_update_now)
            pingpong_rd_sel <= ~pingpong_rd_sel;

assign buf_rd_dat_vld0 = (buf_rd_dat_vld & buf_rd_dat_rdy0 & (~pingpong_rd_sel));
assign buf_rd_dat_vld1 = (buf_rd_dat_vld & buf_rd_dat_rdy1 & pingpong_rd_sel);

endmodule
