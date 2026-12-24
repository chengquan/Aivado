//-----------------------------------------------------------------
// dummy_core.v —— Dummy 算子核【占位/教学】。
//   真算子在此写数据通路(读 M_AXI → 运算 → 写 M_AXI)。样例壳 dummy_shell 用 tie-off,
//   没例化本核;保留此文件是为了让 src_dir(09_Dummy)非空、演示目录结构。
//   写真算子时:壳里例化 dummy_core,把 M_AXI 读/写通道 + CSR 参数接进来。
//-----------------------------------------------------------------
module dummy_core #(
    parameter DATA_WIDTH = 128
)(
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    start,     // CSR reg0 bit0
    output wire                    done,      // 算完拉高
    // 数据接口(样例:留空,真算子接 SRAM/流水)
    input  wire [DATA_WIDTH-1:0]   din,
    input  wire                    din_valid,
    output wire [DATA_WIDTH-1:0]   dout,
    output wire                    dout_valid
);
    // 占位:passthrough(输入直接给输出),done = start(教学示意)。
    assign dout       = din;
    assign dout_valid = din_valid;
    assign done       = start;
endmodule
