// common_fp_add —— 加法树的一个节点:两个 DW 位有符号数相加,结果 DW+1 位(多一位,不会溢出)。纯组合。
//   由各子库的加法树(*_adder_tree)逐层例化。
//   六个子库共用这一份。
module common_fp_add
#(
    parameter DW = 10)  // 加数的位宽(补码,含符号位)
(
    input signed  [DW-1:0]   A,  // 加数,DW 位补码
    input signed  [DW-1:0]   B,  // 加数,DW 位补码
    output signed [DW-1+1:0] C   // A + B,DW+1 位补码,不会溢出
);

assign C = A + B;

endmodule
