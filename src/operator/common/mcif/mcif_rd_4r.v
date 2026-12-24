`include "TOP_defines.vh"
//=================================================================
// mcif_rd_4r —— 读侧 MCIF:4 个「读请求包 / 读响应」口 → 一路 AXI4 主口的 AR / R。
//
// 例化者:ops/conv/convfp_mcif.v、04_CONV_INT8/convi8_mcif.v 这两个封装(经它们用到本模块的外壳有四个:
//         convfp_shell、convi8pc_shell、convdw_shell)。
//         约定的口分配:0=dat,1=wt,2=ResAdd,3=BN。
// 例化:common_misc_hs_fifo ×4(每口一个命令 FIFO,深 4)、common_mcif_rr_arb4(4 路轮转仲裁)。
// 同族:mcif_rd_1r(1 口,无仲裁)、mcif_rd_2r(2 口)—— 每口的逻辑相同,只是口数不同;
//       三个文件里 R 通道按 RID 分发的写法不一样(见各自文件头)。
// 时钟 clk;rst_n 低有效异步复位。下文 L = `log2_AXI_BURST_LEN,N = 口号 0..3。
//
//=== 每口的接口 ===
// 请求:rd_req_vldN / rd_req_rdyN / rd_req_pktN(宽 L+64)
//     [31:0]     偏移地址(字节)
//     [63:32]    基地址(字节);ARADDR = 基地址 + 偏移(地址宽 32,位段位置是字面量)
//     [L+63:64]  突发长度 - 1,直接当 ARLEN
//   rd_req_rdyN = 该口命令 FIFO 未满(MCIF 可以反压请求方)。
//   握手后下一拍才到 FIFO 出口(common_misc_hs_fifo 无旁路)→ 请求到 AR 至少 1 拍。
// 响应:rd_resp_vldN / rd_resp_rdyN / rd_resp_pktN —— R 通道的组合直通,0 拍延迟:
//   rd_resp_pktN = M_AXI_RDATA(四个口接同一根);rd_resp_vldN = RVALID & (RID == N);
//   M_AXI_RREADY = RID 指到的那个口的 rd_resp_rdyN。
//   任何一个口的使用方不收数据,整条 R 通道就停(队头阻塞)。
//   RLAST、RRESP 没有被用:使用方得自己数拍,读错误不会上报。
// credit 归还:rd_fifo_popN(输入,每拉高一拍 = 归还 1 个 credit)
//   名字说的是使用方那一侧的实现(弹它自己的 FIFO);本模块里没有叫「rd fifo」的东西。
//     对本模块来说它只有一个含义:归还 1 个 credit。什么时候归还由使用方决定(见下)。
//
//=== credit 机制(不让读回来的数据超过使用方缓冲的空位)===
// 每口一个计数器 portN_rd_credit_cnt,复位值 = 上限(`MCIF_RD_CREDIT_NUM;1 号口见下面
// 的 WT_CREDIT)。
//   发 AR 的条件:命令 FIFO 出口有效 且 len < credit(即 len+1 <= credit);
//   AR 握手那拍 credit -= len+1;rd_fifo_popN 那拍 credit += 1(到上限不再加);
//   两者同拍 credit -= len。
// credit 实际限的是什么,取决于使用方把 rd_fifo_popN 接到哪里:
//   · 多数使用方接「读响应握手成功」(收到一拍就还,如 convfp_dat2buf / convfp_wt2buf / convfp_bn_buf):
//     这时 credit 限的是「AR 已发、数据还没被使用方收下」的在途拍数,不是使用方缓冲的空位。
//   · convfp_activation_resadd_top 接的是它自己下游 FIFO 的弹出:只有这种接法下,
//     credit 才等于「使用方缓冲里还没被在途读预订掉的空位数」。
//   已证明:使用方只归还借走的拍数时,credit + 在途拍数 = 上限,每一拍都保持(Mcif.lean 的 mr_inv)。
//     多还一个:计数器在上限时被「到上限不再加」吃掉;还有在途时多还,就能把使用方的缓冲订超一拍(mr_extra_pop)—— 硬件分不出这两种。
//     监视器 lean_mcif_monitor.v 在各个台的每个口上核对这条等式,也数「在上限时还来归还」的次数(应为 0)。
//
//=== AR 通道 ===
// 四口的请求(有命令且 credit 够)进 common_mcif_rr_arb4,授权是独热或全 0;ARVALID = 有口被授权。
// ARVALID 拉起而 ARREADY 没来时授权口保持不变,握手后下一拍重新轮转。
// ARID = 被授权的口号(0..3);ARADDR / ARLEN 取被授权的口;INCR;ARLEN 只有 L 位。
// 命令 FIFO 在「被授权 且 ARREADY」那拍弹出。
//
// 宏:`log2_AXI_BURST_LEN、`MCIF_RD_CREDIT_NUM、`log2_MCIF_CREDIT_NUM(TOP_defines.vh);
//     `MCIF_WT_DBUF(只在本文件用,见下)。`AXI_DAT_WIDTH 只是参数默认值,两个例化处都显式传参。
//=================================================================
module mcif_rd_4r #
(
    parameter M_AXI_ID_WIDTH   = 4,              // ID 位宽(ARID / RID),默认 4,封装往下传
    parameter M_AXI_DATA_WIDTH = 256  // 数据位宽 DW = 算子的 AXI 位宽;例化处都显式传(默认值不起作用)
)
(
    input clk,    // 时钟
    input rst_n,  // 复位,低有效

    input rd_req_vld0, output rd_req_rdy0, input [`log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt0,  // 口 0 读请求:pkt = {[L+63:64] 拍数-1, [63:32] 基址, [31:0] 偏移};rdy = 命令 FIFO 未满
    output rd_resp_vld0, input rd_resp_rdy0, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt0, input rd_fifo_pop0,  // 口 0 读响应:pkt = M_AXI_RDATA,vld = RVALID & (RID==0);pop 每拍还 1 个 credit

    input rd_req_vld1, output rd_req_rdy1, input [`log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt1,  // 口 1 读请求:pkt = {[L+63:64] 拍数-1, [63:32] 基址, [31:0] 偏移};rdy = 命令 FIFO 未满
    output rd_resp_vld1, input rd_resp_rdy1, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt1, input rd_fifo_pop1,  // 口 1 读响应:pkt = M_AXI_RDATA,vld = RVALID & (RID==1);pop 每拍还 1 个 credit

    input rd_req_vld2, output rd_req_rdy2, input [`log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt2,  // 口 2 读请求:pkt = {[L+63:64] 拍数-1, [63:32] 基址, [31:0] 偏移};rdy = 命令 FIFO 未满
    output rd_resp_vld2, input rd_resp_rdy2, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt2, input rd_fifo_pop2,  // 口 2 读响应:pkt = M_AXI_RDATA,vld = RVALID & (RID==2);pop 每拍还 1 个 credit

    input rd_req_vld3, output rd_req_rdy3, input [`log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt3,  // 口 3 读请求:pkt = {[L+63:64] 拍数-1, [63:32] 基址, [31:0] 偏移};rdy = 命令 FIFO 未满
    output rd_resp_vld3, input rd_resp_rdy3, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt3, input rd_fifo_pop3,  // 口 3 读响应:pkt = M_AXI_RDATA,vld = RVALID & (RID==3);pop 每拍还 1 个 credit

    // AR channel
    output [M_AXI_ID_WIDTH-1:0]      M_AXI_ARID,     // = 被授权的口号 0..3;R 回来按它分口
    output [32-1:0]                  M_AXI_ARADDR,   // = 队头包的基址 + 偏移,32 位相加,溢出回绕
    output [`log2_AXI_BURST_LEN-1:0] M_AXI_ARLEN,    // = 队头包的 len,只有 L 位(L = `log2_AXI_BURST_LEN)
    output [2:0]                     M_AXI_ARSIZE,   // = $clog2(DW/8-1),DW=16 时算错,见文件末 ⚠
    output [1:0]                     M_AXI_ARBURST,  // 恒 INCR
    output                           M_AXI_ARLOCK,   // 恒 0
    output [3:0]                     M_AXI_ARCACHE,  // 恒 4'b0010
    output [2:0]                     M_AXI_ARPROT,   // 恒 0
    output [3:0]                     M_AXI_ARQOS,    // 恒 0
    output                           M_AXI_ARVALID,  // = 有口被授权(有命令且 credit 够)
    input                            M_AXI_ARREADY,  // 读地址通道:就绪

    // Rd channel
    input  [M_AXI_ID_WIDTH-1:0]      M_AXI_RID,      // 整个 ID 精确比较 0..3 分口;其它值会让 R 通道挂死
    input  [M_AXI_DATA_WIDTH-1:0]    M_AXI_RDATA,    // 广播给各口的 rd_resp_pkt
    input  [1:0]                     M_AXI_RRESP,    // 不用,读错误不上报
    input                            M_AXI_RLAST,    // 不用,使用方自己数拍
    input                            M_AXI_RVALID,   // 读数据通道:有效
    output                           M_AXI_RREADY    // = RID 指到那个口的 rd_resp_rdy,组合
);

// 权重口(port1)双缓冲:credit 从 1 个 burst(128)提到 2 个(256),配合 arb/split 多笔在途,
//   让加速器在前一笔权重 R 未回时就发下一笔 AR → 盖住 AR→R 往返 L。仅 port1(权重)开;
//   convfp_wt2buf 逐拍 pop 直写 256KB BRAM、无固定深 FIFO,且 AXI 反压无损 → credit 提高只增在途、不溢出。
//   port0(激活)有 convfp_tp_dat_mem 转置buf(=128 深)不能超发,保持单缓冲。gated,默认关。
//   (仓库里的构建脚本都不定义 MCIF_WT_DBUF,所以现在生效的是 `else 分支。)
`ifdef MCIF_WT_DBUF
localparam WT_CREDIT = 2 * `MCIF_RD_CREDIT_NUM;
localparam WT_CW     = `log2_MCIF_CREDIT_NUM + 1;
`else
localparam WT_CREDIT = `MCIF_RD_CREDIT_NUM;
localparam WT_CW     = `log2_MCIF_CREDIT_NUM;
`endif

reg [`log2_MCIF_CREDIT_NUM:0] port0_rd_credit_cnt;
reg [WT_CW:0]                 port1_rd_credit_cnt;
reg [`log2_MCIF_CREDIT_NUM:0] port2_rd_credit_cnt;
reg [`log2_MCIF_CREDIT_NUM:0] port3_rd_credit_cnt;

wire rd_cmd_fifo_0_dout_vld; wire [`log2_AXI_BURST_LEN+32+32-1:0]rd_cmd_fifo_0_dout; wire rd_cmd_fifo_0_dout_rdy;
wire rd_cmd_fifo_1_dout_vld; wire [`log2_AXI_BURST_LEN+32+32-1:0]rd_cmd_fifo_1_dout; wire rd_cmd_fifo_1_dout_rdy;
wire rd_cmd_fifo_2_dout_vld; wire [`log2_AXI_BURST_LEN+32+32-1:0]rd_cmd_fifo_2_dout; wire rd_cmd_fifo_2_dout_rdy;
wire rd_cmd_fifo_3_dout_vld; wire [`log2_AXI_BURST_LEN+32+32-1:0]rd_cmd_fifo_3_dout; wire rd_cmd_fifo_3_dout_rdy;

wire rd_arb_req_0 = rd_cmd_fifo_0_dout_vld & (rd_cmd_fifo_0_dout[`log2_AXI_BURST_LEN+64-1:64] < port0_rd_credit_cnt);
wire rd_arb_req_1 = rd_cmd_fifo_1_dout_vld & (rd_cmd_fifo_1_dout[`log2_AXI_BURST_LEN+64-1:64] < port1_rd_credit_cnt);
wire rd_arb_req_2 = rd_cmd_fifo_2_dout_vld & (rd_cmd_fifo_2_dout[`log2_AXI_BURST_LEN+64-1:64] < port2_rd_credit_cnt);
wire rd_arb_req_3 = rd_cmd_fifo_3_dout_vld & (rd_cmd_fifo_3_dout[`log2_AXI_BURST_LEN+64-1:64] < port3_rd_credit_cnt);

wire rd_arb_gnt_0, rd_arb_gnt_1, rd_arb_gnt_2, rd_arb_gnt_3;

common_mcif_rr_arb4 u_rd_rr_arb4
(
    .clk       (clk),
    .rst_n     (rst_n),
    .gnt_valid (M_AXI_ARVALID),
    .gnt_ready (M_AXI_ARREADY),
    .arb_req   ({rd_arb_req_3, rd_arb_req_2, rd_arb_req_1, rd_arb_req_0}),
    .arb_gnt   ({rd_arb_gnt_3, rd_arb_gnt_2, rd_arb_gnt_1, rd_arb_gnt_0})
);

// 命令 FIFO(深4)×4
common_misc_hs_fifo #(.DATA_WIDTH(`log2_AXI_BURST_LEN + 32 + 32), .FIFO_DEPTH(4), .log2_FIFO_DEPTH(2)) u_rd_cmd_fifo_0
(
    .clk          (clk),
    .rst_n        (rst_n),
    .data_in_vld  (rd_req_vld0),
    .data_in      (rd_req_pkt0),
    .data_in_rdy  (rd_req_rdy0),
    .data_out_vld (rd_cmd_fifo_0_dout_vld),
    .data_out     (rd_cmd_fifo_0_dout),
    .data_out_rdy (rd_cmd_fifo_0_dout_rdy));
common_misc_hs_fifo #(.DATA_WIDTH(`log2_AXI_BURST_LEN + 32 + 32), .FIFO_DEPTH(4), .log2_FIFO_DEPTH(2)) u_rd_cmd_fifo_1
(
    .clk          (clk),
    .rst_n        (rst_n),
    .data_in_vld  (rd_req_vld1),
    .data_in      (rd_req_pkt1),
    .data_in_rdy  (rd_req_rdy1),
    .data_out_vld (rd_cmd_fifo_1_dout_vld),
    .data_out     (rd_cmd_fifo_1_dout),
    .data_out_rdy (rd_cmd_fifo_1_dout_rdy));
common_misc_hs_fifo #(.DATA_WIDTH(`log2_AXI_BURST_LEN + 32 + 32), .FIFO_DEPTH(4), .log2_FIFO_DEPTH(2)) u_rd_cmd_fifo_2
(
    .clk          (clk),
    .rst_n        (rst_n),
    .data_in_vld  (rd_req_vld2),
    .data_in      (rd_req_pkt2),
    .data_in_rdy  (rd_req_rdy2),
    .data_out_vld (rd_cmd_fifo_2_dout_vld),
    .data_out     (rd_cmd_fifo_2_dout),
    .data_out_rdy (rd_cmd_fifo_2_dout_rdy));
common_misc_hs_fifo #(.DATA_WIDTH(`log2_AXI_BURST_LEN + 32 + 32), .FIFO_DEPTH(4), .log2_FIFO_DEPTH(2)) u_rd_cmd_fifo_3
(
    .clk          (clk),
    .rst_n        (rst_n),
    .data_in_vld  (rd_req_vld3),
    .data_in      (rd_req_pkt3),
    .data_in_rdy  (rd_req_rdy3),
    .data_out_vld (rd_cmd_fifo_3_dout_vld),
    .data_out     (rd_cmd_fifo_3_dout),
    .data_out_rdy (rd_cmd_fifo_3_dout_rdy));

// FIFO pop = 被仲裁选中且 ARREADY
assign rd_cmd_fifo_0_dout_rdy = rd_arb_gnt_0 & M_AXI_ARREADY;
assign rd_cmd_fifo_1_dout_rdy = rd_arb_gnt_1 & M_AXI_ARREADY;
assign rd_cmd_fifo_2_dout_rdy = rd_arb_gnt_2 & M_AXI_ARREADY;
assign rd_cmd_fifo_3_dout_rdy = rd_arb_gnt_3 & M_AXI_ARREADY;

// credit 计数器:使用方归还(rd_fifo_popN)→ +1,到上限饱和;AR 握手 → -(len+1);同拍 → -len
always @(posedge clk or negedge rst_n)
    if (~rst_n) port0_rd_credit_cnt <= `MCIF_RD_CREDIT_NUM;
    else case ({rd_fifo_pop0, (rd_cmd_fifo_0_dout_vld & rd_cmd_fifo_0_dout_rdy)})
        2'b01: port0_rd_credit_cnt <= port0_rd_credit_cnt - rd_cmd_fifo_0_dout[`log2_AXI_BURST_LEN+64-1:64] - 1;
        2'b10: if (port0_rd_credit_cnt != `MCIF_RD_CREDIT_NUM) port0_rd_credit_cnt <= port0_rd_credit_cnt + 1;
        2'b11: port0_rd_credit_cnt <= port0_rd_credit_cnt - rd_cmd_fifo_0_dout[`log2_AXI_BURST_LEN+64-1:64];
    endcase
always @(posedge clk or negedge rst_n)
    if (~rst_n) port1_rd_credit_cnt <= WT_CREDIT;
    else case ({rd_fifo_pop1, (rd_cmd_fifo_1_dout_vld & rd_cmd_fifo_1_dout_rdy)})
        2'b01: port1_rd_credit_cnt <= port1_rd_credit_cnt - rd_cmd_fifo_1_dout[`log2_AXI_BURST_LEN+64-1:64] - 1;
        2'b10: if (port1_rd_credit_cnt != WT_CREDIT) port1_rd_credit_cnt <= port1_rd_credit_cnt + 1;
        2'b11: port1_rd_credit_cnt <= port1_rd_credit_cnt - rd_cmd_fifo_1_dout[`log2_AXI_BURST_LEN+64-1:64];
    endcase
always @(posedge clk or negedge rst_n)
    if (~rst_n) port2_rd_credit_cnt <= `MCIF_RD_CREDIT_NUM;
    else case ({rd_fifo_pop2, (rd_cmd_fifo_2_dout_vld & rd_cmd_fifo_2_dout_rdy)})
        2'b01: port2_rd_credit_cnt <= port2_rd_credit_cnt - rd_cmd_fifo_2_dout[`log2_AXI_BURST_LEN+64-1:64] - 1;
        2'b10: if (port2_rd_credit_cnt != `MCIF_RD_CREDIT_NUM) port2_rd_credit_cnt <= port2_rd_credit_cnt + 1;
        2'b11: port2_rd_credit_cnt <= port2_rd_credit_cnt - rd_cmd_fifo_2_dout[`log2_AXI_BURST_LEN+64-1:64];
    endcase
always @(posedge clk or negedge rst_n)
    if (~rst_n) port3_rd_credit_cnt <= `MCIF_RD_CREDIT_NUM;
    else case ({rd_fifo_pop3, (rd_cmd_fifo_3_dout_vld & rd_cmd_fifo_3_dout_rdy)})
        2'b01: port3_rd_credit_cnt <= port3_rd_credit_cnt - rd_cmd_fifo_3_dout[`log2_AXI_BURST_LEN+64-1:64] - 1;
        2'b10: if (port3_rd_credit_cnt != `MCIF_RD_CREDIT_NUM) port3_rd_credit_cnt <= port3_rd_credit_cnt + 1;
        2'b11: port3_rd_credit_cnt <= port3_rd_credit_cnt - rd_cmd_fifo_3_dout[`log2_AXI_BURST_LEN+64-1:64];
    endcase

// ARID = 赢的口号;ARADDR = base+offset;ARLEN = burst len
wire [M_AXI_ID_WIDTH-1:0] arid_0 = rd_arb_gnt_0 ? 0 : 0;
wire [M_AXI_ID_WIDTH-1:0] arid_1 = rd_arb_gnt_1 ? 1 : 0;
wire [M_AXI_ID_WIDTH-1:0] arid_2 = rd_arb_gnt_2 ? 2 : 0;
wire [M_AXI_ID_WIDTH-1:0] arid_3 = rd_arb_gnt_3 ? 3 : 0;

wire [`log2_AXI_BURST_LEN-1:0] arlen_0 = rd_arb_gnt_0 ? rd_cmd_fifo_0_dout[`log2_AXI_BURST_LEN+64-1:64] : 0;
wire [`log2_AXI_BURST_LEN-1:0] arlen_1 = rd_arb_gnt_1 ? rd_cmd_fifo_1_dout[`log2_AXI_BURST_LEN+64-1:64] : 0;
wire [`log2_AXI_BURST_LEN-1:0] arlen_2 = rd_arb_gnt_2 ? rd_cmd_fifo_2_dout[`log2_AXI_BURST_LEN+64-1:64] : 0;
wire [`log2_AXI_BURST_LEN-1:0] arlen_3 = rd_arb_gnt_3 ? rd_cmd_fifo_3_dout[`log2_AXI_BURST_LEN+64-1:64] : 0;

wire [31:0] cmd_araddr_0 = (rd_cmd_fifo_0_dout[63:32]) + (rd_cmd_fifo_0_dout[31:0]);
wire [31:0] cmd_araddr_1 = (rd_cmd_fifo_1_dout[63:32]) + (rd_cmd_fifo_1_dout[31:0]);
wire [31:0] cmd_araddr_2 = (rd_cmd_fifo_2_dout[63:32]) + (rd_cmd_fifo_2_dout[31:0]);
wire [31:0] cmd_araddr_3 = (rd_cmd_fifo_3_dout[63:32]) + (rd_cmd_fifo_3_dout[31:0]);

wire [31:0] araddr_0 = rd_arb_gnt_0 ? cmd_araddr_0 : 32'd0;
wire [31:0] araddr_1 = rd_arb_gnt_1 ? cmd_araddr_1 : 32'd0;
wire [31:0] araddr_2 = rd_arb_gnt_2 ? cmd_araddr_2 : 32'd0;
wire [31:0] araddr_3 = rd_arb_gnt_3 ? cmd_araddr_3 : 32'd0;

assign M_AXI_ARVALID = rd_arb_gnt_0 | rd_arb_gnt_1 | rd_arb_gnt_2 | rd_arb_gnt_3;
assign M_AXI_ARID = arid_0 | arid_1 | arid_2 | arid_3;
assign M_AXI_ARLEN = arlen_0 | arlen_1 | arlen_2 | arlen_3;
assign M_AXI_ARADDR = araddr_0 | araddr_1 | araddr_2 | araddr_3;

// R 按 RID 路由回各口
// ⚠ 这里用整个 RID 做精确比较(==0..3);mcif_rd_2r 只看 RID[0],容得下上层给 RID 加的标签。
//   RID 不在 0..3 时四个 vld 都是 0、RREADY 也是 0,R 通道挂死。axi_xbar_Nto1 还给各口的是原始 ID,
//   所以接在它后面时 RID 在 0..3 内(未验证)。
assign rd_resp_vld0 = (M_AXI_RID == 0) & M_AXI_RVALID;
assign rd_resp_vld1 = (M_AXI_RID == 1) & M_AXI_RVALID;
assign rd_resp_vld2 = (M_AXI_RID == 2) & M_AXI_RVALID;
assign rd_resp_vld3 = (M_AXI_RID == 3) & M_AXI_RVALID;

assign rd_resp_pkt0 = M_AXI_RDATA;
assign rd_resp_pkt1 = M_AXI_RDATA;
assign rd_resp_pkt2 = M_AXI_RDATA;
assign rd_resp_pkt3 = M_AXI_RDATA;

assign M_AXI_RREADY = ((M_AXI_RID == 0) ? rd_resp_rdy0 : 1'b0) |
                      ((M_AXI_RID == 1) ? rd_resp_rdy1 : 1'b0) |
                      ((M_AXI_RID == 2) ? rd_resp_rdy2 : 1'b0) |
                      ((M_AXI_RID == 3) ? rd_resp_rdy3 : 1'b0) ;

// ⚠ 公式是 $clog2(字节数-1),不是 $clog2(字节数):DW=8 和 DW>=32 的 2 的幂结果相同,
//   DW=16 时得 0(应为 1)。现有档位 DW 都 >= 32,所以没有暴露。
assign M_AXI_ARSIZE = $clog2((M_AXI_DATA_WIDTH / 8) - 1);
assign M_AXI_ARBURST = 2'b01;
assign M_AXI_ARLOCK = 1'b0;
assign M_AXI_ARCACHE = 4'b0010;
assign M_AXI_ARPROT = 3'h0;
assign M_AXI_ARQOS = 4'h0;

endmodule
