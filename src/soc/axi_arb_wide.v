//-----------------------------------------------------------------
// axi_arb_wide.v —— 参数化宽位仲裁器(2 master → 1 DRAM,DATA_WIDTH 可配)
//-----------------------------------------------------------------
// 用途:DRAM 做宽(DRAM_DW∈{32,64,128,256})后,把两条"已是 DRAM_DW 宽"的
//   master 合流到唯一的宽 DRAM 口:
//     inport0 = CPU 侧(jtag+I$+D$ 经原 32-bit axi4_arb 合流,再经 up-sizer 升到 DRAM_DW)
//     inport1 = 加速器 DMA(算子 resizer 直接输出 DRAM_DW 宽)
//
// 设计与既有 axi4_arb 一致的纪律:
//   - 单笔在途(single-outstanding):一笔读/写在 outport 上完成前不发第二笔。
//   - 读写各自独立的 round-robin(轮到谁先发谁),用 hold 锁住未被 outport 接收的请求。
//   - 响应回路由:B/R 用 grant 锁存的 owner 直接送回对应 inport(不靠 ID 位,简单可靠)。
//   读突发锁:授权锁到该 master 的整笔 R 突发结束(rlast),避免两 master 的 R beat 在
//   共享 DRAM 上交错(交错会让 softmax 这类整突发消费者读到别人的数据),这里从结构上排除。
//
// 假设 INCR 突发;AXI4。inport/outport 命名沿用 *_i/*_o 习惯。
//
// 写通道「等 B 回来才放下一笔」是上游两处的前提,改它之前要知道:
//   · 加速器顶层的 axi_xbar_Nto1:它给上游的 AWREADY 不看自己的写 ID 队列满(16 笔写的 B 都没回时会吃掉一个 AW)。
//     本模块给 AWREADY 的那一拍没有任何写在途,所以那个队列最多 1 项(formal/AivadoFormal/Arb.lean 的 arbw_awready_idle、
//     xw_single_outstanding_safe);若改成「WLAST 之后就放下一笔」,写响应晚到(如 4000 拍)时 xbar 会丢 AW。
//   · ops/pool 的 mcif_wr_2w(POOL_LEGACY=1 时使用;默认是 mcif_wr_1w):单拍写突发被压时记长度的 FIFO 不够深,只能接在一次只收一笔 AW 的下游后面。
//   已证明:DRAM 口上 AW 握手数 − B 握手数 只会是 0 或 1(arbw_one_outstanding);上游的 W 只在它的 AW 握手之后才被收下
//   (arbw_wready_after_aw);读通道换 owner 的时候没有读在途(arbr_switch_drained)。监视器 formal/cosim/lean_arb_monitor.v 挂在每个实例上。
//-----------------------------------------------------------------
`timescale 1ns/1ps
module axi_arb_wide
#(
     parameter integer ID_WIDTH   = 4
    ,parameter integer DATA_WIDTH = 128
)
(
     input                      clk_i          // 时钟
    ,input                      rst_i          // 复位,高有效
    // ---- inport0 (CPU 侧, 已升宽到 DATA_WIDTH) ----
    ,input                      in0_awvalid_i  // 写地址通道:有效
    ,input  [31:0]              in0_awaddr_i   // 写地址通道:首拍地址
    ,input  [ID_WIDTH-1:0]      in0_awid_i     // 写地址通道:事务 ID
    ,input  [7:0]               in0_awlen_i    // 写地址通道:突发拍数 - 1
    ,input  [1:0]               in0_awburst_i  // 写地址通道:突发类型
    ,output                     in0_awready_o  // 写地址通道:就绪
    ,input                      in0_wvalid_i   // 写数据通道:有效
    ,input  [DATA_WIDTH-1:0]    in0_wdata_i    // 写数据通道:数据
    ,input  [DATA_WIDTH/8-1:0]  in0_wstrb_i    // 写数据通道:字节选通
    ,input                      in0_wlast_i    // 写数据通道:突发的最后一拍
    ,output                     in0_wready_o   // 写数据通道:就绪
    ,output                     in0_bvalid_o   // 写响应通道:有效
    ,output [1:0]               in0_bresp_o    // 写响应通道:响应码
    ,output [ID_WIDTH-1:0]      in0_bid_o      // 写响应通道:事务 ID
    ,input                      in0_bready_i   // 写响应通道:就绪
    ,input                      in0_arvalid_i  // 读地址通道:有效
    ,input  [31:0]              in0_araddr_i   // 读地址通道:首拍地址
    ,input  [ID_WIDTH-1:0]      in0_arid_i     // 读地址通道:事务 ID
    ,input  [7:0]               in0_arlen_i    // 读地址通道:突发拍数 - 1
    ,input  [1:0]               in0_arburst_i  // 读地址通道:突发类型
    ,output                     in0_arready_o  // 读地址通道:就绪
    ,output                     in0_rvalid_o   // 读数据通道:有效
    ,output [DATA_WIDTH-1:0]    in0_rdata_o    // 读数据通道:数据
    ,output [1:0]               in0_rresp_o    // 读数据通道:响应码
    ,output [ID_WIDTH-1:0]      in0_rid_o      // 读数据通道:事务 ID
    ,output                     in0_rlast_o    // 读数据通道:突发的最后一拍
    ,input                      in0_rready_i   // 读数据通道:就绪
    // ---- inport1 (加速器 DMA, DATA_WIDTH 宽) ----
    ,input                      in1_awvalid_i  // 写地址通道:有效
    ,input  [31:0]              in1_awaddr_i   // 写地址通道:首拍地址
    ,input  [ID_WIDTH-1:0]      in1_awid_i     // 写地址通道:事务 ID
    ,input  [7:0]               in1_awlen_i    // 写地址通道:突发拍数 - 1
    ,input  [1:0]               in1_awburst_i  // 写地址通道:突发类型
    ,output                     in1_awready_o  // 写地址通道:就绪
    ,input                      in1_wvalid_i   // 写数据通道:有效
    ,input  [DATA_WIDTH-1:0]    in1_wdata_i    // 写数据通道:数据
    ,input  [DATA_WIDTH/8-1:0]  in1_wstrb_i    // 写数据通道:字节选通
    ,input                      in1_wlast_i    // 写数据通道:突发的最后一拍
    ,output                     in1_wready_o   // 写数据通道:就绪
    ,output                     in1_bvalid_o   // 写响应通道:有效
    ,output [1:0]               in1_bresp_o    // 写响应通道:响应码
    ,output [ID_WIDTH-1:0]      in1_bid_o      // 写响应通道:事务 ID
    ,input                      in1_bready_i   // 写响应通道:就绪
    ,input                      in1_arvalid_i  // 读地址通道:有效
    ,input  [31:0]              in1_araddr_i   // 读地址通道:首拍地址
    ,input  [ID_WIDTH-1:0]      in1_arid_i     // 读地址通道:事务 ID
    ,input  [7:0]               in1_arlen_i    // 读地址通道:突发拍数 - 1
    ,input  [1:0]               in1_arburst_i  // 读地址通道:突发类型
    ,output                     in1_arready_o  // 读地址通道:就绪
    ,output                     in1_rvalid_o   // 读数据通道:有效
    ,output [DATA_WIDTH-1:0]    in1_rdata_o    // 读数据通道:数据
    ,output [1:0]               in1_rresp_o    // 读数据通道:响应码
    ,output [ID_WIDTH-1:0]      in1_rid_o      // 读数据通道:事务 ID
    ,output                     in1_rlast_o    // 读数据通道:突发的最后一拍
    ,input                      in1_rready_i   // 读数据通道:就绪
    // ---- outport (→ 宽 DRAM) ----
    ,output                     out_awvalid_o  // 写地址通道:有效
    ,output [31:0]              out_awaddr_o   // 写地址通道:首拍地址
    ,output [ID_WIDTH-1:0]      out_awid_o     // 写地址通道:事务 ID
    ,output [7:0]               out_awlen_o    // 写地址通道:突发拍数 - 1
    ,output [1:0]               out_awburst_o  // 写地址通道:突发类型
    ,input                      out_awready_i  // 写地址通道:就绪
    ,output                     out_wvalid_o   // 写数据通道:有效
    ,output [DATA_WIDTH-1:0]    out_wdata_o    // 写数据通道:数据
    ,output [DATA_WIDTH/8-1:0]  out_wstrb_o    // 写数据通道:字节选通
    ,output                     out_wlast_o    // 写数据通道:突发的最后一拍
    ,input                      out_wready_i   // 写数据通道:就绪
    ,input                      out_bvalid_i   // 写响应通道:有效
    ,input  [1:0]               out_bresp_i    // 写响应通道:响应码
    ,input  [ID_WIDTH-1:0]      out_bid_i      // 写响应通道:事务 ID
    ,output                     out_bready_o   // 写响应通道:就绪
    ,output                     out_arvalid_o  // 读地址通道:有效
    ,output [31:0]              out_araddr_o   // 读地址通道:首拍地址
    ,output [ID_WIDTH-1:0]      out_arid_o     // 读地址通道:事务 ID
    ,output [7:0]               out_arlen_o    // 读地址通道:突发拍数 - 1
    ,output [1:0]               out_arburst_o  // 读地址通道:突发类型
    ,input                      out_arready_i  // 读地址通道:就绪
    ,input                      out_rvalid_i   // 读数据通道:有效
    ,input  [DATA_WIDTH-1:0]    out_rdata_i    // 读数据通道:数据
    ,input  [1:0]               out_rresp_i    // 读数据通道:响应码
    ,input  [ID_WIDTH-1:0]      out_rid_i      // 读数据通道:事务 ID
    ,input                      out_rlast_i    // 读数据通道:突发的最后一拍
    ,output                     out_rready_o   // 读数据通道:就绪
);

//=================================================================
// WRITE 通道:单笔在途。状态机锁定一个 owner,把它的 AW/W/B 全程接到 outport,
//   收到 B 才释放,轮到另一个 master。round-robin:上次给谁,这次优先另一个。
//=================================================================
localparam W_IDLE=2'd0, W_RUN=2'd1, W_RESP=2'd2;
reg  [1:0] wst;
reg        w_owner;          // 0=in0, 1=in1
reg        w_last_owner;     // round-robin 记忆

wire w0_awreq = in0_awvalid_i;
wire w1_awreq = in1_awvalid_i;
// 选择:优先非上次 owner(简单 RR)
wire w_pick   = (w0_awreq && w1_awreq) ? ~w_last_owner
              : w1_awreq ? 1'b1 : 1'b0;
wire w_any    = w0_awreq || w1_awreq;

always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    wst<=W_IDLE; w_owner<=1'b0; w_last_owner<=1'b0;
end else case(wst)
    W_IDLE: if (w_any) begin w_owner<=w_pick; w_last_owner<=w_pick; wst<=W_RUN; end
    W_RUN:  if (out_wvalid_o && out_wready_i && out_wlast_o) wst<=W_RESP;
    W_RESP: if (out_bvalid_i && out_bready_o) wst<=W_IDLE;
    default: wst<=W_IDLE;
endcase

wire w_run0 = (wst!=W_IDLE) && (w_owner==1'b0);
wire w_run1 = (wst!=W_IDLE) && (w_owner==1'b1);

// AW:在 W_RUN 期间把 owner 的 AW 接到 outport,被 outport 收下后撤(单笔)
reg aw_sent;
always @(posedge clk_i or posedge rst_i)
if (rst_i) aw_sent<=1'b0;
else if (wst==W_IDLE) aw_sent<=1'b0;
else if (out_awvalid_o && out_awready_i) aw_sent<=1'b1;

assign out_awvalid_o = (wst==W_RUN) && !aw_sent && (w_run0 ? in0_awvalid_i : in1_awvalid_i);
assign out_awaddr_o  = w_run1 ? in1_awaddr_i  : in0_awaddr_i;
assign out_awid_o    = w_run1 ? in1_awid_i    : in0_awid_i;
assign out_awlen_o   = w_run1 ? in1_awlen_i   : in0_awlen_i;
assign out_awburst_o = w_run1 ? in1_awburst_i : in0_awburst_i;
assign in0_awready_o = w_run0 && !aw_sent && out_awready_i;
assign in1_awready_o = w_run1 && !aw_sent && out_awready_i;

// W:owner 的 W 直接接到 outport
assign out_wvalid_o = (wst==W_RUN) && aw_sent && (w_run0 ? in0_wvalid_i : in1_wvalid_i);
assign out_wdata_o  = w_run1 ? in1_wdata_i : in0_wdata_i;
assign out_wstrb_o  = w_run1 ? in1_wstrb_i : in0_wstrb_i;
assign out_wlast_o  = w_run1 ? in1_wlast_i : in0_wlast_i;
assign in0_wready_o = w_run0 && aw_sent && out_wready_i;
assign in1_wready_o = w_run1 && aw_sent && out_wready_i;

// B:回送给 owner
assign out_bready_o = (wst==W_RESP) && (w_run0 ? in0_bready_i : in1_bready_i);
assign in0_bvalid_o = (wst==W_RESP) && w_run0 && out_bvalid_i;
assign in1_bvalid_o = (wst==W_RESP) && w_run1 && out_bvalid_i;
assign in0_bresp_o  = out_bresp_i;  assign in1_bresp_o = out_bresp_i;
assign in0_bid_o    = out_bid_i;    assign in1_bid_o   = out_bid_i;

//=================================================================
// READ 通道:同样单笔在途 + 读突发锁(授权锁到 rlast)。
//=================================================================
localparam R_IDLE=1'd0, R_RUN=1'd1;
reg  r_st;
reg  r_owner;
reg  r_last_owner;

wire r0_arreq = in0_arvalid_i;
wire r1_arreq = in1_arvalid_i;
wire r_pick   = (r0_arreq && r1_arreq) ? ~r_last_owner
              : r1_arreq ? 1'b1 : 1'b0;
wire r_any    = r0_arreq || r1_arreq;

wire r_run0 = (r_st==R_RUN) && (r_owner==1'b0);
wire r_run1 = (r_st==R_RUN) && (r_owner==1'b1);

`ifdef ARB_MULTI_OUTSTANDING
//=================================================================
// 多笔在途读通道(LLM 构建用),含状态机 + 全部输出赋值;与板级交付的 r3 bit 逐字相同。
//   GPT-2 上 5.53 tok/s(单笔约 4.89 tok/s),golden 20/20 byte-exact。
//   关键在 r_maxout 那行:多笔【只给加速器 owner】,CPU 保持单笔(依据见 docs/from-src-fabric性能缺口-定位与修复.md §4)。
//   ⚠CNN 必须走下面的 `else 单笔分支:CNN 构建接在本分支上会挂死(见 commit aef444b)。
//   ⚠本分支自带 owner_arvalid(用 r_owner);`else 分支的 owner_arvalid 用 r_run1。
//=================================================================
`ifndef R_MAXOUT_VAL
  `define R_MAXOUT_VAL 2
`endif
localparam [2:0] R_MAXOUT = `R_MAXOUT_VAL;
// 在途上限:加速器 owner 的读(数据 + 权重)最多 R_MAXOUT 笔在途,CPU 恒为单笔。
//   前提:数据消费者有响应 skid-FIFO(s_dat2buf.working 提前清掉时晚到的数据响应不会成孤儿),
//   router3 按 target(数据 PL-DDR / 权重 PS-DDR)把 R 序列化、不交错。
//   只给权重读多笔时,mcif 两口轮流发的数据 / 权重流会被打回单笔(仿真:交替 2.33 vs 纯权重 1.41,同上 §4)。
reg [2:0] r_outst;
reg       r_id0_q;   // 在途读的 ID 低位(0=数据/偶,1=权重/奇)
wire new_arid0 = r_owner ? in1_arid_i[0] : in0_arid_i[0];
wire [2:0] r_maxout = r_owner ? R_MAXOUT : 3'd1;   // 加速器 owner 的所有读(数据 + 权重)都可多笔在途;CPU 单笔(见上)
wire owner_arvalid = r_owner ? in1_arvalid_i : in0_arvalid_i;
wire owner_rready  = r_owner ? in1_rready_i  : in0_rready_i;
wire r_ar_fire = out_arvalid_o && out_arready_i;
wire r_r_done  = out_rvalid_i && out_rready_o && out_rlast_i;
wire [2:0] r_outst_nxt = r_outst + (r_ar_fire?3'd1:3'd0) - (r_r_done?3'd1:3'd0);
always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    r_st<=R_IDLE; r_owner<=1'b0; r_last_owner<=1'b0; r_outst<=3'd0; r_id0_q<=1'b0;
end else case(r_st)
    R_IDLE: if (r_any) begin r_owner<=r_pick; r_last_owner<=r_pick; r_outst<=3'd0; r_st<=R_RUN; end
    R_RUN: begin
        r_outst <= r_outst_nxt;
        if (r_ar_fire && r_outst==3'd0) r_id0_q <= new_arid0;    // 锁存第一笔在途的 ID 低位(端口)
        if (r_outst_nxt==3'd0 && !owner_arvalid) r_st<=R_IDLE;   // 排空+无新AR → 释放重仲裁
    end
endcase


assign out_arvalid_o = (r_st==R_RUN) && (r_outst<r_maxout) && (r_run0 ? in0_arvalid_i : in1_arvalid_i);
assign out_araddr_o  = r_run1 ? in1_araddr_i  : in0_araddr_i;
assign out_arid_o    = r_run1 ? in1_arid_i    : in0_arid_i;
assign out_arlen_o   = r_run1 ? in1_arlen_i   : in0_arlen_i;
assign out_arburst_o = r_run1 ? in1_arburst_i : in0_arburst_i;
assign in0_arready_o = r_run0 && (r_outst<r_maxout) && out_arready_i;
assign in1_arready_o = r_run1 && (r_outst<r_maxout) && out_arready_i;

// R:回送给 owner(多笔在途:有在途(r_outst>0)才收 R,防无在途时误收致下溢;R 顺序回同一 owner)
assign out_rready_o = (r_st==R_RUN) && (r_outst!=3'd0) && owner_rready;
assign in0_rvalid_o = r_run0 && out_rvalid_i;
assign in1_rvalid_o = r_run1 && out_rvalid_i;
assign in0_rdata_o  = out_rdata_i;  assign in1_rdata_o = out_rdata_i;
assign in0_rresp_o  = out_rresp_i;  assign in1_rresp_o = out_rresp_i;
assign in0_rid_o    = out_rid_i;    assign in1_rid_o   = out_rid_i;
assign in0_rlast_o  = out_rlast_i;  assign in1_rlast_o = out_rlast_i;

// ILA probes: 仲裁器 R 通道内部状态(定位孤儿读响应用)
(* mark_debug="true" *) wire dbg_arbRst       = r_st;      // 0=R_IDLE 1=R_RUN
(* mark_debug="true" *) wire dbg_arbOwner     = r_owner;   // 0=CPU 1=加速器
(* mark_debug="true" *) wire [2:0] dbg_arbOutst = r_outst;
(* mark_debug="true" *) wire dbg_arbOutRvalid = out_rvalid_i;
(* mark_debug="true" *) wire dbg_arbOutRready = out_rready_o;
(* mark_debug="true" *) wire dbg_arbOutRlast  = out_rlast_i;
(* mark_debug="true" *) wire dbg_arbIn0Rvalid = in0_rvalid_o;
(* mark_debug="true" *) wire dbg_arbIn1Rvalid = in1_rvalid_o;
(* mark_debug="true" *) wire dbg_arbIn0Rready = in0_rready_i;
(* mark_debug="true" *) wire dbg_arbIn1Rready = in1_rready_i;
(* mark_debug="true" *) wire dbg_arbOutArvalid= out_arvalid_o;
(* mark_debug="true" *) wire dbg_arbOutArready= out_arready_i;
// AR 接受侧 + port-aware 多笔在途诊断:为何加速器权重读只出 1 笔在途
(* mark_debug="true" *) wire [2:0] dbg_arbRMax  = r_maxout;    // 当前允许的最大在途(2=权重流水,1=单笔)
(* mark_debug="true" *) wire       dbg_arbId0q  = r_id0_q;     // 在途首笔 ID 低位(0=数据/偶,1=权重/奇)
(* mark_debug="true" *) wire       dbg_arbNArid0= new_arid0;   // 当前 AR 的 ID 低位
(* mark_debug="true" *) wire       dbg_arbIn1Arv= in1_arvalid_i; // 加速器想发 AR
(* mark_debug="true" *) wire       dbg_arbIn1Arr= in1_arready_o; // arb 收加速器 AR(低=arb 卡加速器)
// R3 第5层探针:WRITE 通道(诊断 ELEM 输出写不出去的 DRAM 写侧根因)
(* mark_debug="true" *) wire [1:0] dbg_arbWst      = wst;         // 0=W_IDLE 1=W_RUN 2=W_RESP
(* mark_debug="true" *) wire       dbg_arbWowner   = w_owner;     // 0=CPU 1=加速器
(* mark_debug="true" *) wire       dbg_arbOutAwv   = out_awvalid_o;
(* mark_debug="true" *) wire       dbg_arbOutAwr   = out_awready_i;
(* mark_debug="true" *) wire       dbg_arbOutWv    = out_wvalid_o;
(* mark_debug="true" *) wire       dbg_arbOutWr    = out_wready_i;
(* mark_debug="true" *) wire       dbg_arbOutWlast = out_wlast_o;
(* mark_debug="true" *) wire       dbg_arbOutBv    = out_bvalid_i;
(* mark_debug="true" *) wire       dbg_arbOutBr    = out_bready_o;
(* mark_debug="true" *) wire       dbg_arbIn0Awv   = in0_awvalid_i;  // CPU 想写(占着写通道?)
(* mark_debug="true" *) wire       dbg_arbIn1Awv   = in1_awvalid_i;  // 加速器想写
(* mark_debug="true" *) wire       dbg_arbIn1Wv    = in1_wvalid_i;
(* mark_debug="true" *) wire       dbg_arbIn1Awr   = in1_awready_o;
(* mark_debug="true" *) wire       dbg_arbAwSent   = aw_sent;

`else
// ↓ 单笔分支专用(多笔分支自带同名量)
wire owner_arvalid = r_run1 ? in1_arvalid_i : in0_arvalid_i;
//=================================================================
// (原单笔在途 + 读突发锁:授权锁到 rlast)
//=================================================================
reg ar_sent;
always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    r_st<=R_IDLE; r_owner<=1'b0; r_last_owner<=1'b0; ar_sent<=1'b0;
end else case(r_st)
    R_IDLE: if (r_any) begin r_owner<=r_pick; r_last_owner<=r_pick; ar_sent<=1'b0; r_st<=R_RUN; end
    R_RUN: begin
        if (out_arvalid_o && out_arready_i) ar_sent<=1'b1;
        if (out_rvalid_i && out_rready_o && out_rlast_i) begin ar_sent<=1'b0; r_st<=R_IDLE; end
    end
endcase

assign out_arvalid_o = (r_st==R_RUN) && !ar_sent && owner_arvalid;
assign in0_arready_o = r_run0 && !ar_sent && out_arready_i;
assign in1_arready_o = r_run1 && !ar_sent && out_arready_i;
assign out_rready_o  = (r_st==R_RUN) && ar_sent && (r_run1 ? in1_rready_i : in0_rready_i);
assign in0_rvalid_o  = r_run0 && ar_sent && out_rvalid_i;
assign in1_rvalid_o  = r_run1 && ar_sent && out_rvalid_i;
`endif

assign out_araddr_o  = r_run1 ? in1_araddr_i  : in0_araddr_i;
assign out_arid_o    = r_run1 ? in1_arid_i    : in0_arid_i;
assign out_arlen_o   = r_run1 ? in1_arlen_i   : in0_arlen_i;
assign out_arburst_o = r_run1 ? in1_arburst_i : in0_arburst_i;
assign in0_rdata_o  = out_rdata_i;  assign in1_rdata_o = out_rdata_i;
assign in0_rresp_o  = out_rresp_i;  assign in1_rresp_o = out_rresp_i;
assign in0_rid_o    = out_rid_i;    assign in1_rid_o   = out_rid_i;
assign in0_rlast_o  = out_rlast_i;  assign in1_rlast_o = out_rlast_i;

endmodule
