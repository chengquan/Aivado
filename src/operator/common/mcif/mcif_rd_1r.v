`include "TOP_defines.vh"
//=================================================================
// mcif_rd_1r —— 读侧 MCIF:1 个「读请求包 / 读响应」口 → 一路 AXI4 主口的 AR / R。
//   只有 1 个读口,没有仲裁;ARID 固定 0。
//
// 例化者:group/elem/elem_mcif.v、ops/dw/dw_shell.v、
//         ops/convdw/convdw_shell.v、ops/pool/pool_shell.v。
// 例化:common_misc_hs_fifo ×1(命令 FIFO,默认深 4)。
// 同族:mcif_rd_2r / mcif_rd_4r(多口 + 轮转仲裁);请求包格式和 credit 机制三者相同,
//       完整说明在 mcif_rd_4r.v 文件头。
// 时钟 clk;rst_n 低有效异步复位。L = LOG2_BURST_LEN(默认 `log2_AXI_BURST_LEN)。
//
// 请求:rd_req_vld0 / rd_req_rdy0 / rd_req_pkt0(宽 L+64)=
//       { [L+63:64] 突发长度-1(ARLEN), [63:32] 基地址, [31:0] 偏移 },ARADDR = 基地址 + 偏移。
//       rd_req_rdy0 = 命令 FIFO 未满;握手后下一拍才到 FIFO 出口 → 请求到 AR 至少 1 拍。
//       len 原样送 ARLEN,本模块不拆突发(4KB 边界由发请求的一方自己保证)。
// credit:port0_rd_credit_cnt 复位 = 上限 `MCIF_RD_CREDIT_NUM;
//       ARVALID = 命令 FIFO 出口有效 且 len < credit;AR 握手 credit -= len+1;
//       rd_fifo_pop0 每拉高一拍 credit += 1(到上限饱和);同拍 credit -= len。
//       rd_fifo_pop0 是「归还 1 个 credit」(使用方已消化掉 1 拍读数据),本模块里没有 rd fifo。
// 响应:R 通道组合直通,0 拍:rd_resp_vld0 = RVALID,rd_resp_pkt0 = RDATA,RREADY = rd_resp_rdy0。
//       RID、RLAST、RRESP 都不看:使用方自己数拍,读错误不会上报。
//
// 参数(只有池化传非默认值;其它例化者用默认值):
//   LOG2_BURST_LEN  包里「拍数-1」字段和 ARLEN 的宽度。池化的突发最多 16 拍,传 4。
//   CREDIT_NUM / CREDIT_W   credit 上限(复位值)和计数器宽度。池化传 16 / 5。
//   CMD_FIFO_DEPTH / LOG2_CMD_FIFO_DEPTH   命令 FIFO 深度。池化传 8 / 3。
//=================================================================
module mcif_rd_1r #
(
    parameter M_AXI_ID_WIDTH      = 4,                          // ID 位宽(ARID / RID),默认 4,封装往下传
    parameter M_AXI_DATA_WIDTH    = 256,             // 数据位宽 DW = 算子的 AXI 位宽;例化处都显式传(默认值不起作用)
    parameter LOG2_BURST_LEN      = `log2_AXI_BURST_LEN,        // L:包里拍数字段和 ARLEN 的宽度
    parameter CREDIT_NUM          = `MCIF_RD_CREDIT_NUM,        // credit 上限 = 复位值
    parameter CREDIT_W            = `log2_MCIF_CREDIT_NUM + 1,  // credit 计数器宽度
    parameter CMD_FIFO_DEPTH      = 4,                          // 命令 FIFO 深度
    parameter LOG2_CMD_FIFO_DEPTH = 2                          // 命令 FIFO 指针宽度,要放得下 CMD_FIFO_DEPTH-1
)
(
    input clk,    // 时钟
    input rst_n,  // 复位,低有效

    input rd_req_vld0, output rd_req_rdy0, input [LOG2_BURST_LEN+32+32-1:0]rd_req_pkt0,  // 口 0 读请求:pkt = {[L+63:64] 拍数-1, [63:32] 基址, [31:0] 偏移};rdy = 命令 FIFO 未满
    output rd_resp_vld0, input rd_resp_rdy0, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt0, input rd_fifo_pop0,  // 口 0 读响应:pkt = M_AXI_RDATA,vld = RVALID(不看 RID);pop 每拍还 1 个 credit

    // AR channel
    output [M_AXI_ID_WIDTH-1:0]      M_AXI_ARID,     // 恒 0(只有一个口)
    output [32-1:0]                  M_AXI_ARADDR,   // = 队头包的基址 + 偏移,32 位相加,溢出回绕
    output [LOG2_BURST_LEN-1:0]      M_AXI_ARLEN,    // = 队头包的 len,只有 L 位
    output [2:0]                     M_AXI_ARSIZE,   // = $clog2(DW/8-1),DW=16 时算错,见文件末 ⚠
    output [1:0]                     M_AXI_ARBURST,  // 恒 INCR
    output                           M_AXI_ARLOCK,   // 恒 0
    output [3:0]                     M_AXI_ARCACHE,  // 恒 4'b0010
    output [2:0]                     M_AXI_ARPROT,   // 恒 0
    output [3:0]                     M_AXI_ARQOS,    // 恒 0
    output                           M_AXI_ARVALID,  // = 命令 FIFO 非空 且 len < credit
    input                            M_AXI_ARREADY,  // 读地址通道:就绪

    // Rd channel
    input  [M_AXI_ID_WIDTH-1:0]      M_AXI_RID,      // 不用
    input  [M_AXI_DATA_WIDTH-1:0]    M_AXI_RDATA,    // = rd_resp_pkt0
    input  [1:0]                     M_AXI_RRESP,    // 不用,读错误不上报
    input                            M_AXI_RLAST,    // 不用,使用方自己数拍
    input                            M_AXI_RVALID,   // 读数据通道:有效
    output                           M_AXI_RREADY    // = rd_resp_rdy0,组合
);

reg [CREDIT_W-1:0] port0_rd_credit_cnt;

wire rd_cmd_fifo_0_dout_vld; wire [LOG2_BURST_LEN+32+32-1:0]rd_cmd_fifo_0_dout; wire rd_cmd_fifo_0_dout_rdy;

wire rd_arb_req_0 = rd_cmd_fifo_0_dout_vld & (rd_cmd_fifo_0_dout[LOG2_BURST_LEN+64-1:64] < port0_rd_credit_cnt);

common_misc_hs_fifo #(.DATA_WIDTH(LOG2_BURST_LEN + 32 + 32), .FIFO_DEPTH(CMD_FIFO_DEPTH), .log2_FIFO_DEPTH(LOG2_CMD_FIFO_DEPTH)) u_rd_cmd_fifo_0
(
    .clk          (clk),
    .rst_n        (rst_n),
    .data_in_vld  (rd_req_vld0),
    .data_in      (rd_req_pkt0),
    .data_in_rdy  (rd_req_rdy0),
    .data_out_vld (rd_cmd_fifo_0_dout_vld),
    .data_out     (rd_cmd_fifo_0_dout),
    .data_out_rdy (rd_cmd_fifo_0_dout_rdy));

// 单口:有命令且 credit 够即发 AR,无需仲裁
assign M_AXI_ARVALID = rd_arb_req_0;
assign rd_cmd_fifo_0_dout_rdy = rd_arb_req_0 & M_AXI_ARREADY;

always @(posedge clk or negedge rst_n)
    if (~rst_n) port0_rd_credit_cnt <= CREDIT_NUM;
    else case ({rd_fifo_pop0, (rd_cmd_fifo_0_dout_vld & rd_cmd_fifo_0_dout_rdy)})
        2'b01: port0_rd_credit_cnt <= port0_rd_credit_cnt - rd_cmd_fifo_0_dout[LOG2_BURST_LEN+64-1:64] - 1;
        2'b10: if (port0_rd_credit_cnt != CREDIT_NUM) port0_rd_credit_cnt <= port0_rd_credit_cnt + 1;
        2'b11: port0_rd_credit_cnt <= port0_rd_credit_cnt - rd_cmd_fifo_0_dout[LOG2_BURST_LEN+64-1:64];
    endcase

assign rd_resp_pkt0 = M_AXI_RDATA;
assign M_AXI_ARID = {M_AXI_ID_WIDTH{1'b0}};
assign M_AXI_ARADDR = (rd_cmd_fifo_0_dout[63:32]) + (rd_cmd_fifo_0_dout[31:0]);
assign M_AXI_ARLEN = rd_cmd_fifo_0_dout[LOG2_BURST_LEN+64-1:64];
assign rd_resp_vld0 = M_AXI_RVALID;
assign M_AXI_RREADY = rd_resp_rdy0;

// ⚠ 公式是 $clog2(字节数-1),不是 $clog2(字节数):DW=8 和 DW>=32 的 2 的幂结果相同,
//   DW=16 时得 0(应为 1)。现有档位 DW 都 >= 32,所以没有暴露。
assign M_AXI_ARSIZE = $clog2((M_AXI_DATA_WIDTH / 8) - 1);
assign M_AXI_ARBURST = 2'b01;
assign M_AXI_ARLOCK = 1'b0;
assign M_AXI_ARCACHE = 4'b0010;
assign M_AXI_ARPROT = 3'h0;
assign M_AXI_ARQOS = 4'h0;

endmodule
