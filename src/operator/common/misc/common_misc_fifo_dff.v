//=================================================================
// common_misc_fifo_dff —— 同步 FIFO,push / pop 接口,【不做任何保护】。
//   存储和指针逻辑与 common_misc_hs_fifo 相同,只是接口不同。例化者:只有 mcif_wr_1w(u_wlen_noposted_fifo)。
//
// push 那拍沿写入 data_in;pop 那拍沿读指针前进。full / empty 是当前状态的组合输出。
//   满时 push 会覆盖最老的数据、空时 pop 读指针照走(越过写指针)—— 由使用方保证不发生。
//   data_out 是队头的【组合读出】;写入的数据下一拍才能读到(没有旁路)。
// 参数:FIFO_DEPTH 与 log2_FIFO_DEPTH 是两个独立参数,要自己保证一致。
// clk;rst_n 低有效异步复位,只复位指针,存储不复位。
//=================================================================
module common_misc_fifo_dff #
(
    parameter DATA_WIDTH      = 256,  // 每项位宽(位)
    parameter FIFO_DEPTH      = 8,    // 深度(项),全部可用,不必是 2 的幂
    parameter log2_FIFO_DEPTH = 3     // 指针位宽,须能装下 FIFO_DEPTH-1,不自动检查
)
(
    input                   clk,       // 时钟
    input                   rst_n,     // 复位,低有效

    input                   push,      // 高一拍压一项;满时压会覆盖最老的一项,不保护
    input  [DATA_WIDTH-1:0] data_in,   // 压入的数据,push 那拍有效
    output                  full,      // 组合,当前已满

    input                   pop,       // 高一拍弹一项;空时弹指针照走,不保护
    output [DATA_WIDTH-1:0] data_out,  // 队头,组合读出;写入的项下一拍才可见
    output                  empty      // 组合,当前为空
);


reg [DATA_WIDTH-1:0] mem[FIFO_DEPTH-1:0];
reg [log2_FIFO_DEPTH-1:0]w_pointer; reg w_wrap;
reg [log2_FIFO_DEPTH-1:0]r_pointer; reg r_wrap;

wire wr_en = push;
wire rd_en = pop;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        w_wrap <= 1'b0;
        w_pointer <= 0;
    end
    else
        if (wr_en)
        begin
            if (w_pointer == FIFO_DEPTH - 1)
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
            if (r_pointer == FIFO_DEPTH - 1)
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
assign empty = (w_pointer == r_pointer) && (w_wrap ^~ r_wrap);
assign full = (w_pointer == r_pointer) && (w_wrap ^ r_wrap);

endmodule
