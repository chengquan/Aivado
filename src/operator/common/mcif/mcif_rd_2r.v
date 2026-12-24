`include "TOP_defines.vh"
`include "acc_dbg.vh"
//=================================================================
// mcif_rd_2r —— 读侧 MCIF:2 个「读请求包 / 读响应」口 → 一路 AXI4 主口的 AR / R。
//
// 例化者:group/matrix/matrix_mcif.v(口分配:0=Matrix dat,1=MatrixWt)。
// 例化:common_misc_hs_fifo ×2(每口一个命令 FIFO,深 4)、common_mcif_rr_arb4(复用 4 路轮转仲裁,高 2 路请求接 0)。
// 同族:mcif_rd_1r / mcif_rd_4r —— 请求包格式、credit 机制、AR 通道与 mcif_rd_4r 完全一样,
//       完整说明在 mcif_rd_4r.v 文件头,这里只记要点和不同之处。
// 时钟 clk;rst_n 低有效异步复位。L = `log2_AXI_BURST_LEN,N = 口号 0..1。
//
// 请求:rd_req_vldN / rd_req_rdyN / rd_req_pktN(宽 L+64)=
//       { [L+63:64] 突发长度-1(ARLEN), [63:32] 基地址, [31:0] 偏移 },ARADDR = 基地址 + 偏移。
//       rd_req_rdyN = 命令 FIFO 未满;请求到 AR 至少 1 拍。
// credit:portN_rd_credit_cnt 复位 = 上限 `MCIF_RD_CREDIT_NUM;len < credit 才发 AR;
//       AR 握手 -(len+1);rd_fifo_popN 每拍 +1(到上限饱和)。
//       rd_fifo_popN 是「归还 1 个 credit」(使用方消化掉 1 拍读数据),本模块里没有 rd fifo。
// AR  :ARID = 被授权的口号(0 / 1);ARVALID 未握手期间授权口不变。
// 响应:R 通道组合直通,0 拍。rd_resp_pktN = M_AXI_RDATA;
//       与 mcif_rd_4r 不同:只看 RID 最低位 —— rd_resp_vldN = RVALID & (RID[0] == N),
//         M_AXI_RREADY = RID[0] 选中那个口的 rd_resp_rdyN(原因见下面 §9.11)。
//       一个口不收数据整条 R 通道就停;RRESP 不用,RLAST 只有调试计数在用。
//
// 文件后半(「ILA probes」起)是调试探针和只为探针存在的计数器,由 `ACC_DBG_PROBE
// (acc_dbg.vh)统一开关,不参与功能。
//=================================================================
module mcif_rd_2r #
(
    parameter M_AXI_ID_WIDTH   = 4,              // ID 位宽(ARID / RID),默认 4,封装往下传
    parameter M_AXI_DATA_WIDTH = 256  // 数据位宽 DW = 算子的 AXI 位宽;例化处都显式传(默认值不起作用)
)
(
    input clk,    // 时钟
    input rst_n,  // 复位,低有效

    input rd_req_vld0, output rd_req_rdy0, input [`log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt0,  // 口 0 读请求:pkt = {[L+63:64] 拍数-1, [63:32] 基址, [31:0] 偏移};rdy = 命令 FIFO 未满
    output rd_resp_vld0, input rd_resp_rdy0, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt0, input rd_fifo_pop0,  // 口 0 读响应:pkt = M_AXI_RDATA,vld = RVALID & (RID[0]==0);pop 每拍还 1 个 credit

    input rd_req_vld1, output rd_req_rdy1, input [`log2_AXI_BURST_LEN+32+32-1:0]rd_req_pkt1,  // 口 1 读请求:pkt = {[L+63:64] 拍数-1, [63:32] 基址, [31:0] 偏移};rdy = 命令 FIFO 未满
    output rd_resp_vld1, input rd_resp_rdy1, output [M_AXI_DATA_WIDTH-1:0]rd_resp_pkt1, input rd_fifo_pop1,  // 口 1 读响应:pkt = M_AXI_RDATA,vld = RVALID & (RID[0]==1);pop 每拍还 1 个 credit

    // AR channel
    output [M_AXI_ID_WIDTH-1:0]      M_AXI_ARID,     // = 被授权的口号 0 / 1;R 回来只看最低位分口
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
    input  [M_AXI_ID_WIDTH-1:0]      M_AXI_RID,      // 只看 RID[0] 分口(容忍上层加的高位标签)
    input  [M_AXI_DATA_WIDTH-1:0]    M_AXI_RDATA,    // 广播给各口的 rd_resp_pkt
    input  [1:0]                     M_AXI_RRESP,    // 不用,读错误不上报
    input                            M_AXI_RLAST,    // 只有调试计数 dbg_mcifOut 用
    input                            M_AXI_RVALID,   // 读数据通道:有效
    output                           M_AXI_RREADY    // = RID[0] 选中那个口的 rd_resp_rdy,组合
);

reg [`log2_MCIF_CREDIT_NUM:0] port0_rd_credit_cnt;
// ★MCIF_WT_CREDIT_4X(multi-hp 分支,2026-12-04,默认不定义):只把口 1(矩阵的权重口)的 credit 提到 4 个突发,
//   让权重读最多 4 笔在途(配 R_MAXOUT_VAL=4)。口 0(激活,后面接转置缓冲)不动。不定义时与原来逐字相同。
`ifdef MCIF_WT_CREDIT_4X
localparam integer WT1_CREDIT = 4 * `AXI_BURST_LEN;
reg [`log2_AXI_BURST_LEN+2:0] port1_rd_credit_cnt;
`else
reg [`log2_MCIF_CREDIT_NUM:0] port1_rd_credit_cnt;
`endif

wire rd_cmd_fifo_0_dout_vld; wire [`log2_AXI_BURST_LEN+32+32-1:0]rd_cmd_fifo_0_dout; wire rd_cmd_fifo_0_dout_rdy;
wire rd_cmd_fifo_1_dout_vld; wire [`log2_AXI_BURST_LEN+32+32-1:0]rd_cmd_fifo_1_dout; wire rd_cmd_fifo_1_dout_rdy;

wire rd_arb_req_0 = rd_cmd_fifo_0_dout_vld & (rd_cmd_fifo_0_dout[`log2_AXI_BURST_LEN+64-1:64] < port0_rd_credit_cnt);
wire rd_arb_req_1 = rd_cmd_fifo_1_dout_vld & (rd_cmd_fifo_1_dout[`log2_AXI_BURST_LEN+64-1:64] < port1_rd_credit_cnt);

wire [3:0] arb_gnt_4;
// 复用 4 路 round-robin 仲裁,高 2 路 req 接 0(永不 grant)
common_mcif_rr_arb4 u_rd_rr_arb
(
    .clk       (clk),
    .rst_n     (rst_n),
    .gnt_valid (M_AXI_ARVALID),
    .gnt_ready (M_AXI_ARREADY),
    .arb_req   ({2'b00, rd_arb_req_1, rd_arb_req_0}),
    .arb_gnt   (arb_gnt_4)
);
wire rd_arb_gnt_0 = arb_gnt_4[0];
wire rd_arb_gnt_1 = arb_gnt_4[1];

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

assign rd_cmd_fifo_0_dout_rdy = rd_arb_gnt_0 & M_AXI_ARREADY;
assign rd_cmd_fifo_1_dout_rdy = rd_arb_gnt_1 & M_AXI_ARREADY;

always @(posedge clk or negedge rst_n)
    if (~rst_n) port0_rd_credit_cnt <= `MCIF_RD_CREDIT_NUM;
    else case ({rd_fifo_pop0, (rd_cmd_fifo_0_dout_vld & rd_cmd_fifo_0_dout_rdy)})
        2'b01: port0_rd_credit_cnt <= port0_rd_credit_cnt - rd_cmd_fifo_0_dout[`log2_AXI_BURST_LEN+64-1:64] - 1;
        2'b10: if (port0_rd_credit_cnt != `MCIF_RD_CREDIT_NUM) port0_rd_credit_cnt <= port0_rd_credit_cnt + 1;
        2'b11: port0_rd_credit_cnt <= port0_rd_credit_cnt - rd_cmd_fifo_0_dout[`log2_AXI_BURST_LEN+64-1:64];
    endcase
`ifdef MCIF_WT_CREDIT_4X
always @(posedge clk or negedge rst_n)
    if (~rst_n) port1_rd_credit_cnt <= WT1_CREDIT;
    else case ({rd_fifo_pop1, (rd_cmd_fifo_1_dout_vld & rd_cmd_fifo_1_dout_rdy)})
        2'b01: port1_rd_credit_cnt <= port1_rd_credit_cnt - rd_cmd_fifo_1_dout[`log2_AXI_BURST_LEN+64-1:64] - 1;
        2'b10: if (port1_rd_credit_cnt != WT1_CREDIT) port1_rd_credit_cnt <= port1_rd_credit_cnt + 1;
        2'b11: port1_rd_credit_cnt <= port1_rd_credit_cnt - rd_cmd_fifo_1_dout[`log2_AXI_BURST_LEN+64-1:64];
    endcase
`else
always @(posedge clk or negedge rst_n)
    if (~rst_n) port1_rd_credit_cnt <= `MCIF_RD_CREDIT_NUM;
    else case ({rd_fifo_pop1, (rd_cmd_fifo_1_dout_vld & rd_cmd_fifo_1_dout_rdy)})
        2'b01: port1_rd_credit_cnt <= port1_rd_credit_cnt - rd_cmd_fifo_1_dout[`log2_AXI_BURST_LEN+64-1:64] - 1;
        2'b10: if (port1_rd_credit_cnt != `MCIF_RD_CREDIT_NUM) port1_rd_credit_cnt <= port1_rd_credit_cnt + 1;
        2'b11: port1_rd_credit_cnt <= port1_rd_credit_cnt - rd_cmd_fifo_1_dout[`log2_AXI_BURST_LEN+64-1:64];
    endcase
`endif

wire [M_AXI_ID_WIDTH-1:0]      arid_0 = rd_arb_gnt_0 ? 0 : 0;
wire [M_AXI_ID_WIDTH-1:0]      arid_1 = rd_arb_gnt_1 ? 1 : 0;
wire [`log2_AXI_BURST_LEN-1:0] arlen_0 = rd_arb_gnt_0 ? rd_cmd_fifo_0_dout[`log2_AXI_BURST_LEN+64-1:64] : 0;
wire [`log2_AXI_BURST_LEN-1:0] arlen_1 = rd_arb_gnt_1 ? rd_cmd_fifo_1_dout[`log2_AXI_BURST_LEN+64-1:64] : 0;
wire [31:0]                    cmd_araddr_0 = (rd_cmd_fifo_0_dout[63:32]) + (rd_cmd_fifo_0_dout[31:0]);
wire [31:0]                    cmd_araddr_1 = (rd_cmd_fifo_1_dout[63:32]) + (rd_cmd_fifo_1_dout[31:0]);
wire [31:0]                    araddr_0 = rd_arb_gnt_0 ? cmd_araddr_0 : 32'd0;
wire [31:0]                    araddr_1 = rd_arb_gnt_1 ? cmd_araddr_1 : 32'd0;

assign M_AXI_ARVALID = rd_arb_gnt_0 | rd_arb_gnt_1;
assign M_AXI_ARID = arid_0 | arid_1;
assign M_AXI_ARLEN = arlen_0 | arlen_1;
assign M_AXI_ARADDR = araddr_0 | araddr_1;

// 按 RID 低位译码,不用精确 ==0/==1(踩坑总账 §9.11):
//   发出 ARID=0(数据/port0,偶)/1(权重/port1,奇);响应可能经上层 ID 扩展带 tag 回来(如 0xc/0xd),
//   低位保留(0xc=偶=数据,0xd=奇=权重)。精确 == 在带 tag 时失配 → 无人认领的响应 → RREADY 恒 0、R 通道挂死。
//   RID ∈ {0,1} 时两种译码等价。
assign rd_resp_vld0 = (M_AXI_RID[0] == 1'b0) & M_AXI_RVALID;
assign rd_resp_vld1 = (M_AXI_RID[0] == 1'b1) & M_AXI_RVALID;
assign rd_resp_pkt0 = M_AXI_RDATA;
assign rd_resp_pkt1 = M_AXI_RDATA;
assign M_AXI_RREADY = (M_AXI_RID[0] == 1'b0) ? rd_resp_rdy0 : rd_resp_rdy1 ;

// ILA probes: mcif 读响应路由(看带 tag 的响应是否按 RID[0] 送对口)
`ACC_DBG_PROBE wire [M_AXI_ID_WIDTH-1:0] dbg_mcifRid    = M_AXI_RID;
`ACC_DBG_PROBE wire                      dbg_mcifRvalid = M_AXI_RVALID;
`ACC_DBG_PROBE wire                      dbg_mcifRready = M_AXI_RREADY;
`ACC_DBG_PROBE wire                      dbg_mcifVld0   = rd_resp_vld0;
`ACC_DBG_PROBE wire                      dbg_mcifVld1   = rd_resp_vld1;
`ACC_DBG_PROBE wire                      dbg_mcifRdy0   = rd_resp_rdy0;
`ACC_DBG_PROBE wire                      dbg_mcifRdy1   = rd_resp_rdy1;
// 判别探针:各口 reserved beats(发AR时按len预留)vs 实际收到 beats(按RID分)。
//   若 R0Cnt>Res0 = 权重响应被误路由成 data(RID误)；若相等则是 over-issue/计数错。
reg  [15:0] c_res0, c_res1, c_r0, c_r1;
wire        ar0_fire_dbg = M_AXI_ARVALID & M_AXI_ARREADY & rd_arb_gnt_0;
wire        ar1_fire_dbg = M_AXI_ARVALID & M_AXI_ARREADY & rd_arb_gnt_1;
wire        r_beat_dbg = M_AXI_RVALID & M_AXI_RREADY;
always @(posedge clk or negedge rst_n) if (~rst_n) begin c_res0 <= 0; c_res1 <= 0; c_r0 <= 0; c_r1 <= 0; end
else begin
  if (ar0_fire_dbg) c_res0 <= c_res0 + arlen_0 + 1;
  if (ar1_fire_dbg) c_res1 <= c_res1 + arlen_1 + 1;
  if (r_beat_dbg & (M_AXI_RID[0] == 1'b0)) c_r0 <= c_r0 + 1;
  if (r_beat_dbg & (M_AXI_RID[0] == 1'b1)) c_r1 <= c_r1 + 1;
end
`ACC_DBG_PROBE wire [15:0] dbg_mcifRes0 = c_res0;  // 数据口 reserved beats
`ACC_DBG_PROBE wire [15:0] dbg_mcifRes1 = c_res1;  // 权重口 reserved beats
`ACC_DBG_PROBE wire [15:0] dbg_mcifR0Cnt = c_r0;   // RID0(data) 收到 beats
`ACC_DBG_PROBE wire [15:0] dbg_mcifR1Cnt = c_r1;   // RID1(weight) 收到 beats
// AR 发射诊断:为何只有 1 笔在途(credit/fabric/resizer 都支持 2)
`ACC_DBG_PROBE wire dbg_mcifARV  = M_AXI_ARVALID;   // mcif 发 AR
`ACC_DBG_PROBE wire dbg_mcifARR  = M_AXI_ARREADY;   // 下游收 AR(低=u_rsz_out/fabric 背压)
`ACC_DBG_PROBE wire dbg_mcifReq0 = rd_arb_req_0;    // 数据口想发(cmd+credit 都有)
`ACC_DBG_PROBE wire dbg_mcifReq1 = rd_arb_req_1;    // 权重口想发
wire [15:0] dbg_mcifCdt1_pad = port1_rd_credit_cnt;  // 零扩展(计数器宽度随配置变,直接切[8:0]窄档会越界炸 Vivado)
`ACC_DBG_PROBE wire [8:0] dbg_mcifCdt1 = dbg_mcifCdt1_pad[8:0];  // 权重口 credit 余量
// mcif M_AXI 处在途 AR 计数(发-完成):=2 则 mcif 发得出 2 笔;=1 则 mcif 只发 1
`ACC_DBG_PROBE reg [3:0] dbg_mcifOut;
always @(posedge clk or negedge rst_n)
    if (~rst_n) dbg_mcifOut <= 4'd0;
    else dbg_mcifOut <= dbg_mcifOut + {3'd0, (M_AXI_ARVALID & M_AXI_ARREADY)} - {3'd0, (M_AXI_RVALID & M_AXI_RREADY & M_AXI_RLAST)};
wire dbg_mcifOutp = |dbg_mcifOut;  // dummy keep

// ⚠ 公式是 $clog2(字节数-1),不是 $clog2(字节数):DW=8 和 DW>=32 的 2 的幂结果相同,
//   DW=16 时得 0(应为 1)。现有档位 DW 都 >= 32,所以没有暴露。
assign M_AXI_ARSIZE = $clog2((M_AXI_DATA_WIDTH / 8) - 1);
assign M_AXI_ARBURST = 2'b01;
assign M_AXI_ARLOCK = 1'b0;
assign M_AXI_ARCACHE = 4'b0010;
assign M_AXI_ARPROT = 3'h0;
assign M_AXI_ARQOS = 4'h0;

endmodule
