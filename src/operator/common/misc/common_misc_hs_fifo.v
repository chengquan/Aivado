//=================================================================
// common_misc_hs_fifo —— 同步 FIFO,两侧都是 vld / rdy 握手。MCIF 和各算子里到处在用。
//   (push / pop 接口、不带保护的同款是 common_misc_fifo_dff。)
//
// 写侧:data_in_vld / data_in / data_in_rdy,   data_in_rdy  = 未满;
// 读侧:data_out_vld / data_out / data_out_rdy,data_out_vld = 非空。
//   data_out 是存储的【组合读出】(队头直出,不用先给 rdy);握手当拍沿弹出。
//   写入的数据下一拍才能在读侧看到(没有旁路)→ 最小延迟 1 拍。
//   rdy 只看当前状态:满的时候即使同拍在读也不收。
// 参数:FIFO_DEPTH 与 log2_FIFO_DEPTH 是两个独立参数,要自己保证一致(不一致不会报错)。
//   FIFO_DEPTH 个位置全部可用;指针到 FIFO_DEPTH-1 回 0,所以深度不必是 2 的幂。
// clk;rst_n 低有效异步复位,只复位指针,存储不复位。
// 满 / 空:读写指针相等时,看各自的「绕圈位」w_wrap / r_wrap(指针每回 0 翻转一次)——
//   相同 = 空,不同 = 满。
//=================================================================
module common_misc_hs_fifo #
(
    parameter DATA_WIDTH      = 256,  // 每项位宽(位)
    parameter FIFO_DEPTH      = 8,    // 深度(项),全部可用,不必是 2 的幂
    parameter log2_FIFO_DEPTH = 3     // 指针位宽,须能装下 FIFO_DEPTH-1,不自动检查
)
(
    input                   clk,           // 时钟
    input                   rst_n,         // 复位,低有效

    input                   data_in_vld,   // 有效:data_in 这一拍要压入
    input  [DATA_WIDTH-1:0] data_in,       // 压入的数据,data_in_vld 与 data_in_rdy 同为 1 时收下
    output                  data_in_rdy,   // = 未满;满时即使同拍在读也不收

    output                  data_out_vld,  // = 非空
    output [DATA_WIDTH-1:0] data_out,      // 队头,组合读出(不用先给 rdy);写入的项下一拍才可见
    input                   data_out_rdy   // 与 data_out_vld 同拍为 1 时那拍沿弹出
);

reg [DATA_WIDTH-1:0] mem[FIFO_DEPTH-1:0];
(* MAX_FANOUT=128 *)reg [log2_FIFO_DEPTH-1:0]w_pointer;
(* MAX_FANOUT=128 *)reg w_wrap;
(* MAX_FANOUT=128 *)reg [log2_FIFO_DEPTH-1:0]r_pointer;
(* MAX_FANOUT=128 *)reg r_wrap;

wire wr_en = data_in_vld & data_in_rdy;
wire rd_en = data_out_vld & data_out_rdy;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        w_wrap <= 1'b0;
        w_pointer <= 0;
    end
    else
        if (wr_en)
        begin
            if ( w_pointer == FIFO_DEPTH - 1)
            begin
                w_pointer <= 'd0;
                w_wrap <= ~w_wrap;
            end
            else
                w_pointer <= w_pointer + 'd1;
        end

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        r_pointer <= 0;
        r_wrap <= 1'b0;
    end
    else
        if (rd_en)
        begin
            if ( r_pointer == FIFO_DEPTH - 1)
            begin
                r_pointer <= 'd0;
                    r_wrap <= ~r_wrap;
            end
            else
                r_pointer <= r_pointer + 'd1;
        end

always @(posedge clk)
    if (wr_en)
        mem[w_pointer] <= data_in;

wire [DATA_WIDTH-1:0] data_out_c = mem[r_pointer];

assign data_out = data_out_c;
wire empty = (w_pointer == r_pointer) && (w_wrap ^~ r_wrap);
wire full = (w_pointer == r_pointer) && (w_wrap ^ r_wrap);
assign data_out_vld = ~empty;
assign data_in_rdy = ~full;

endmodule
