`include "TOP_defines.vh"
//=================================================================
// mcif_wr_1w —— 写侧 MCIF:1 个「写请求包」口 → 一路 AXI4 主口的 AW / W / B。
//   只有 1 个写口,没有仲裁;AWID 固定 0。
//
// 例化者:各算子的 MCIF 外壳(convfp_mcif / convi8_mcif / elem_mcif /
//         matrix_mcif)、dw_shell、convdw_shell;ops/pool 的 pool_shell。
// 例化:common_misc_hs_fifo ×2(命令 FIFO、数据 FIFO,默认各深 4)、common_misc_fifo_dff ×1(u_wlen_noposted_fifo,深 8)。
// 时钟 clk;rst_n 低有效异步复位。下文 L = LOG2_BURST_LEN(默认 `log2_AXI_BURST_LEN),DW = M_AXI_DATA_WIDTH。
//
//=== 请求口:wr_req_vld0 / wr_req_rdy0 / wr_req_pkt0(宽 2+L+32+DW)===
// 同一个口分时送两种包,最高位区分:
//   命令包(MSB=1):[31:0]       偏移地址(字节)
//                   [L+31:32]    AWLEN(拍数 - 1)
//                   [L+32]       nonposted 标志:=1 表示这一笔写完要回 wr_rsp_complete0
//                   [L+64:L+33]  基地址(字节);AWADDR = 基地址 + 偏移
//                   其余位不看(使用方补 0)
//   数据包(MSB=0):[DW-1:0]     一拍写数据
// wr_req_rdy0 组合依赖于包的最高位:MSB=1 时 = 命令 FIFO 未满,MSB=0 时 = 数据 FIFO 未满。
// 请求握手后下一拍才出现在 FIFO 出口(common_misc_hs_fifo 无旁路)→ 请求到 AW / W 至少 1 拍。
//
//=== AXI 侧 ===
// AW:AWVALID = 命令 FIFO 非空 且 wlen FIFO 未满;INCR;AWLEN 只有 L 位。
//     AW 握手那拍把 {nonposted, AWLEN} 压进 wlen FIFO —— W 通道靠它知道当前突发多长、
//     要不要回完成脉冲;最后一拍 W 握手时弹出。
// W :WVALID = 数据 FIFO 非空,【不等 AW】;WSTRB 全 1;
//     WLAST = WVALID & (wlen_cnt == 当前突发长度)。当前突发长度取 wlen FIFO 队头;
//     wlen FIFO 空时取当拍正在发的 AWLEN(当拍没有 AWVALID 则取 0)。
// B :看到 BVALID 的下一拍 BREADY 拉一拍;BRESP / BID 不看,B 响应收下即丢。
// wr_rsp_complete0:nonposted 那笔突发【最后一拍 W 握手】当拍的单拍脉冲(组合输出)。
//     它不是 B 响应 —— 脉冲出现时这笔写的 B 还没有回来。
//
// ⚠ 对下游的隐含要求(本模块自己不保证):下游不能在某一笔 AW 握手之前就收走它的 W。
//   否则 WLAST 与 wlen FIFO 的配对会错:wlen FIFO 空且当拍没有 AWVALID 时长度按 0 算
//   (第一拍就 WLAST),而且会在 wlen FIFO 空的时候弹它(common_misc_fifo_dff 不做空保护)。
//   现在接在后面的两种模块都满足:axi_width_resizer 的降宽 / 升宽分支收到 AW 之后才给
//   s_wready_o,axi_xbar_Nto1 的 S_WREADY 要 wr_busy(AW 已握手)。resizer 直通分支
//   则取决于再下一级。
//   两条前提 —— (U) 使用方「一条命令、它的 len+1 拍数据、再下一条命令」,(D) 下游不在 AW 握手之前收 W ——
//     成立时已证明:WLAST 永远落在每一笔的最后一拍(formal/AivadoFormal/Mcif.lean 的 wl_wlast_ok),wlen FIFO 里最多 5 项(mw_safe),
//     也不会在空的时候被弹。(D) 不成立时会错(wl_bad_without_D 是一条具体的次序)。
//     监视器 formal/cosim/lean_mcif_monitor.v 用 bind 挂在每一个实例上,核对 (U)、(D) 和 WLAST / 完成脉冲。
//     「wlen FIFO 空时取当拍 AW 的长度」那条路要下游在 AW 握手的同一拍就收 W 才走得到 —— 现有的下游和默认的 DRAM 模型都不这样做;
//     DRAM 模型加 +wsame=1 时走得到(覆盖这条路的仿真用法)。
//
// 宏:`log2_AXI_BURST_LEN(TOP_defines.vh)只是 LOG2_BURST_LEN 的默认值;`AXI_DAT_WIDTH 只是参数默认值,
//     所有例化处都显式传 M_AXI_DATA_WIDTH。
//
// 参数(只有池化传非默认值;其它例化者用默认值):
//   LOG2_BURST_LEN   包里 AWLEN 字段和 AWLEN 端口的宽度。池化的突发最多 16 拍,传 4。
//   CMD_FIFO_DEPTH / DAT_FIFO_DEPTH(及各自的 LOG2_)   命令 / 数据 FIFO 深度。池化都传 8。
//   命令 FIFO 只在 AW 真握手时弹出,见 wr_cmd_fifo_0_data_out_rdy 那里。
//=================================================================
module mcif_wr_1w #
(
    parameter M_AXI_ID_WIDTH      = 4,                    // ID 位宽(AWID / BID),默认 4,封装往下传
    parameter M_AXI_DATA_WIDTH    = 256,     // 数据位宽 DW = 算子的 AXI 位宽;例化处都显式传(默认值不起作用)
    parameter LOG2_BURST_LEN      = `log2_AXI_BURST_LEN,  // L:包里 AWLEN 字段和 AWLEN 端口的宽度
    parameter CMD_FIFO_DEPTH      = 4,                    // 命令 FIFO 深度
    parameter LOG2_CMD_FIFO_DEPTH = 2,                    // 命令 FIFO 指针宽度
    parameter DAT_FIFO_DEPTH      = 4,                    // 数据 FIFO 深度
    parameter LOG2_DAT_FIFO_DEPTH = 2                    // 数据 FIFO 指针宽度
)
(
    input                            clk,                                // 时钟
    input                            rst_n,                              // 复位,低有效

    input                            wr_req_vld0,                        // 写请求有效;命令包和数据包分时走这一个口
    output                           wr_req_rdy0,                        // 组合:pkt 最高位=1 看命令 FIFO 未满,=0 看数据 FIFO 未满
    input  [2+LOG2_BURST_LEN+32+M_AXI_DATA_WIDTH-1:0] wr_req_pkt0,  // 最高位=1 命令包 {1, 补0, [L+64:L+33] 基址, [L+32] nonposted, [L+31:32] AWLEN, [31:0] 偏移};=0 数据包 {0, 补0, [DW-1:0] 一拍数据}
    output                           wr_rsp_complete0,                   // 单拍脉冲:nonposted 那笔最后一拍 W 握手当拍(不是 B 响应)

    // AW channel
    output [M_AXI_ID_WIDTH-1:0]      M_AXI_AWID,                         // 恒 0(只有一个写口)
    output [32-1:0]                  M_AXI_AWADDR,                       // = 命令包基址 + 偏移,32 位相加;命令 FIFO 空时为 0
    output [LOG2_BURST_LEN-1:0]      M_AXI_AWLEN,                        // = 命令包 [L+31:32],只有 L 位;命令 FIFO 空时为 0
    output [2:0]                     M_AXI_AWSIZE,                       // = $clog2(DW/8-1),DW=16 时算错,见文件末 ⚠
    output [1:0]                     M_AXI_AWBURST,                      // 恒 INCR
    output                           M_AXI_AWLOCK,                       // 恒 0
    output [3:0]                     M_AXI_AWCACHE,                      // 恒 4'b0010
    output [2:0]                     M_AXI_AWPROT,                       // 恒 0
    output [3:0]                     M_AXI_AWQOS,                        // 恒 0
    output                           M_AXI_AWVALID,                      // = 命令 FIFO 非空 且 wlen FIFO 未满
    input                            M_AXI_AWREADY,                      // 命令 FIFO 在 AW 真握手(AWVALID & AWREADY)时弹出

    // Wr channel
    output [M_AXI_DATA_WIDTH-1:0]    M_AXI_WDATA,                        // = 数据 FIFO 队头
    output [M_AXI_DATA_WIDTH/8-1:0]  M_AXI_WSTRB,                        // 恒全 1
    output                           M_AXI_WLAST,                        // = WVALID & 本笔拍数数满(长度取 wlen FIFO 队头)
    output                           M_AXI_WVALID,                       // = 数据 FIFO 非空,不等 AW(见文件头 (D))
    input                            M_AXI_WREADY,                       // 直接当数据 FIFO 的弹出
    input  [M_AXI_ID_WIDTH-1:0]      M_AXI_BID,                          // 不用
    input  [1:0]                     M_AXI_BRESP,                        // 不用,写错误不上报
    input                            M_AXI_BVALID,                       // 写响应通道:有效
    output                           M_AXI_BREADY                        // 看到 BVALID 的下一拍拉高一拍,B 收下即丢
);

wire                                   wr_cmd_fifo_0_data_in_rdy;
wire                                   wr_dat_fifo_0_data_in_rdy;
wire                                   wr_cmd_fifo_0_data_out_vld;
wire                                   wr_cmd_fifo_0_data_out_rdy;
wire [LOG2_BURST_LEN+32+32+1-1:0]      wr_cmd_fifo_0_data_out;
wire                                   wr_dat_fifo_0_data_out_vld;
wire                                   wr_dat_fifo_0_data_out_rdy;
wire [M_AXI_DATA_WIDTH-1:0]            wr_dat_fifo_0_data_out;

// 写请求 ready 按包的最高位二选一:MSB=1(命令包)看 cmd fifo,MSB=0(数据包)看 dat fifo
assign wr_req_rdy0 = wr_req_pkt0[2+LOG2_BURST_LEN+32+M_AXI_DATA_WIDTH-1] ?
                     wr_cmd_fifo_0_data_in_rdy : wr_dat_fifo_0_data_in_rdy;

common_misc_hs_fifo #(.DATA_WIDTH(LOG2_BURST_LEN + 32 + 32 + 1), .FIFO_DEPTH(CMD_FIFO_DEPTH), .log2_FIFO_DEPTH(LOG2_CMD_FIFO_DEPTH)) u_wr_cmd_fifo_0
(
    .clk   (clk),
    .rst_n (rst_n),
    .data_in_vld  (wr_req_vld0 & wr_req_pkt0[2+LOG2_BURST_LEN+32+M_AXI_DATA_WIDTH-1]),
    .data_in      (wr_req_pkt0[LOG2_BURST_LEN+32+32+1-1:0]),
    .data_in_rdy  (wr_cmd_fifo_0_data_in_rdy),
    .data_out_vld (wr_cmd_fifo_0_data_out_vld),
    .data_out     (wr_cmd_fifo_0_data_out),
    .data_out_rdy (wr_cmd_fifo_0_data_out_rdy)
);

common_misc_hs_fifo #(.DATA_WIDTH(M_AXI_DATA_WIDTH), .FIFO_DEPTH(DAT_FIFO_DEPTH), .log2_FIFO_DEPTH(LOG2_DAT_FIFO_DEPTH)) u_wr_dat_fifo_0
(
    .clk   (clk),
    .rst_n (rst_n),
    .data_in_vld  (wr_req_vld0 & (~wr_req_pkt0[2+LOG2_BURST_LEN+32+M_AXI_DATA_WIDTH-1])),
    .data_in      (wr_req_pkt0[M_AXI_DATA_WIDTH-1:0]),
    .data_in_rdy  (wr_dat_fifo_0_data_in_rdy),
    .data_out_vld (wr_dat_fifo_0_data_out_vld),
    .data_out     (wr_dat_fifo_0_data_out),
    .data_out_rdy (wr_dat_fifo_0_data_out_rdy)
);

// 单口:有 cmd 就想发 AW(无需仲裁);真正的 AWVALID 还要 wlen fifo 未满,见下面 //AW 段
wire wr_cmd_vld = wr_cmd_fifo_0_data_out_vld;
// 命令 FIFO 的弹出 = AW 真握手(AWVALID & AWREADY,AWVALID 里含 wlen FIFO 未满)。
//   不能只看 AWREADY:wlen FIFO 满(8 笔 AW 已握手、W 都还没发完)且下游 AWREADY = 1 的那拍,
//   命令会被弹掉而 AW 并没有握手 —— 这一笔写丢失(RTL 可疑之处清单 S26)。
//   在文件头的 (U)、(D) 两条前提下走不到(wlen FIFO 最多 5 项,mw_safe);wlen FIFO 只有 2 深时会丢 2~7 条命令,
//   使用方不守 (U) 时 8 深也会丢(mw_lost_without_discipline)。
//   带上 AWVALID 后:前提成立时与只看 AWREADY 逐拍相同(弹出那拍 wlen FIFO 一定未满),前提不成立时也不丢命令。
localparam WL_W = LOG2_BURST_LEN + 1;  // wlen FIFO 每项 {nonposted, AWLEN}
wire             wlen_nonposted_fifo_full;
wire             wlen_nonposted_fifo_empty;
wire [WL_W-1:0]  wlen_nonposted_fifo_data_out;
wire [WL_W-1:0]  wlen_nonposted_fifo_data_in;

// nonposted fifo:记 {nonposted标志, AWLEN},对齐 W 与 AW(单口无需记 wid)。
//   AW 握手压入,最后一拍 W 握手弹出;common_misc_fifo_dff 满了再压会覆盖、空了再弹指针照走。
wire nonposted_aw_ch = wr_cmd_vld ? wr_cmd_fifo_0_data_out[LOG2_BURST_LEN+32] : 1'b0;

common_misc_fifo_dff #(.DATA_WIDTH(WL_W), .FIFO_DEPTH(8), .log2_FIFO_DEPTH(3)) u_wlen_noposted_fifo
(
    .clk   (clk),
    .rst_n (rst_n),
    .push     (M_AXI_AWVALID & M_AXI_AWREADY),
    .data_in  (wlen_nonposted_fifo_data_in),
    .full     (wlen_nonposted_fifo_full),
    .pop      (M_AXI_WLAST & M_AXI_WVALID & M_AXI_WREADY),
    .data_out (wlen_nonposted_fifo_data_out),
    .empty    (wlen_nonposted_fifo_empty)
);

wire nonposted_data_ch = wlen_nonposted_fifo_empty ? (M_AXI_AWVALID ? nonposted_aw_ch : 1'b0)
                                                     : wlen_nonposted_fifo_data_out[LOG2_BURST_LEN];
wire [LOG2_BURST_LEN-1:0] cur_burst_len_data_ch = wlen_nonposted_fifo_empty ?
        (M_AXI_AWVALID ? M_AXI_AWLEN : 0) : wlen_nonposted_fifo_data_out[LOG2_BURST_LEN-1:0];

wire [31:0]               base_awaddr = wr_cmd_fifo_0_data_out[LOG2_BURST_LEN+64+1-1:LOG2_BURST_LEN+32+1];
wire [31:0]               awaddr = wr_cmd_vld ? (wr_cmd_fifo_0_data_out[31:0] + base_awaddr) : 32'd0;
wire [LOG2_BURST_LEN-1:0] awlen = wr_cmd_vld ? wr_cmd_fifo_0_data_out[LOG2_BURST_LEN+32-1:32] : 0;

// 完成脉冲 = nonposted 突发的最后一拍 W 握手(不是 B 响应;B 在下面 axi_bready 那里收下即丢)
assign wr_rsp_complete0 = nonposted_data_ch & (M_AXI_WLAST & M_AXI_WVALID & M_AXI_WREADY);

reg [LOG2_BURST_LEN-1:0] wlen_cnt;
always @(posedge clk or negedge rst_n)
    if (~rst_n) wlen_cnt <= 0;
    else if (M_AXI_WVALID & M_AXI_WREADY) wlen_cnt <= M_AXI_WLAST ? 0 : wlen_cnt + 1;

reg axi_bready;
always @(posedge clk or negedge rst_n)
    if (~rst_n) axi_bready <= 1'b0;
    else if (M_AXI_BVALID && ~axi_bready) axi_bready <= 1'b1;
         else if (axi_bready) axi_bready <= 1'b0;

// AW
assign M_AXI_AWADDR = awaddr;
assign M_AXI_AWLEN = awlen;
assign M_AXI_AWVALID = wr_cmd_vld & (~wlen_nonposted_fifo_full);

assign wlen_nonposted_fifo_data_in = {nonposted_aw_ch, M_AXI_AWLEN};
assign wr_cmd_fifo_0_data_out_rdy = M_AXI_AWVALID & M_AXI_AWREADY;  // AW 真握手才弹(见 wr_cmd_vld 下方)
assign wr_dat_fifo_0_data_out_rdy = M_AXI_WREADY;
assign M_AXI_AWID = {M_AXI_ID_WIDTH{1'b0}};
assign M_AXI_WVALID = wr_dat_fifo_0_data_out_vld;
assign M_AXI_WDATA = wr_dat_fifo_0_data_out;

// W
assign M_AXI_WSTRB = {(M_AXI_DATA_WIDTH/8){1'b1}};
assign M_AXI_WLAST = M_AXI_WVALID & (wlen_cnt == cur_burst_len_data_ch);
assign M_AXI_BREADY = axi_bready;

// ⚠ 公式是 $clog2(字节数-1),不是 $clog2(字节数):DW=8 和 DW>=32 的 2 的幂结果相同,
//   DW=16 时得 0(应为 1)。现有档位 DW 都 >= 32,所以没有暴露。
assign M_AXI_AWSIZE = $clog2((M_AXI_DATA_WIDTH / 8) - 1);
assign M_AXI_AWBURST = 2'b01;
assign M_AXI_AWLOCK = 1'b0;
assign M_AXI_AWCACHE = 4'b0010;
assign M_AXI_AWPROT = 3'h0;
assign M_AXI_AWQOS = 4'h0;

endmodule
