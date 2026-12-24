`include "TOP_defines.vh"
//-----------------------------------------------------------------
// common_axi_lite_xbar_1ton.v —— 参数化控制互联(AXI4-Lite 1 主 → N 从)。
//   像 Vivado AXI Interconnect 一样:改参数 N_SLV 就生成对应数量的从口,
//   无需手写 M0/M1/M2... 加一个算子只要把 N_SLV 加 1 + 重连。
//
//   端口约定(flattened packed array,Verilog-2001 友好,verilator 可综合):
//     N 个从口的同名信号打包成一个大向量,从口 i 占 [i*W +: W]。
//     例:M_AWADDR_flat[i*32 +: 32] 是第 i 个从口的 AWADDR。
//
//   选路:用 S_AWADDR / S_ARADDR 的 [SEL_LO +: SEL_W] 当从口号(0..N_SLV-1);
//     传给从口的地址只留低 SEL_LO 位(高位清 0)。
//     默认 SEL_LO=18;SEL_W 按 N_SLV 阶梯取值:N_SLV<=2 → 1,<=4 → 2,<=8 → 3,其余 → 4
//     (N_SLV > 16 不会报错)。
//     N_SLV=3 时 SEL_W=2 → 用 addr[19:18]:
//       窗口 0→从0, 1→从1, 2→从2(addr[19:18]==3 越界 → 默认归 0)。
//
//   时序:全部组合路由,0 拍延迟;读、写各自只支持 1 笔在途。
//     AW / W / AR 的 valid 和 ready 按【当拍】的地址路由(aw_sel / ar_sel);
//     B / R 按【锁存】的目标路由:AW(AR)握手时锁 b_sel(r_sel)并置 busy,B(R)握手清 busy。
//
//   例化者:平铺顶层 aivado_acc_flat.v / _fuse.v / _pc.v 的 u_ctrl_xbar(都传 SEL_LO=18;
//     后两份由 top/gen_acc_top.py 生成)。上行口接 CPU 侧的 CSR 总线,下行每个从口接一个算子的
//     AXI-Lite CSR 前端。clk;rst_n 低有效异步复位。本文件不使用 TOP_defines.vh 里的任何宏。
//
//   对从口(算子 CSR 前端)的【隐含约定】——写新算子的人必读:
//     地址握手和响应握手【不能在同一拍】,即
//         ARREADY 与 RVALID 不可同拍拉高;AWREADY 与 BVALID 不可同拍拉高。
//     原因在下面 r_busy/b_busy 的锁存逻辑:ar_hs 与 r_hs 同拍时 r_hs 会被吃掉,
//     r_busy 从此卡在 1、r_sel 停在上一个窗口 → 【换窗口后的第一次读永远等不到 R】,
//     CPU 卡死在一条 load 上。同拍在 AXI 规范里完全合法,所以这纯粹是本互联的约定。
//     所有算子的寄存器文件都由 scripts/gen_csr.py 生成,地址握手与响应固定错开一拍;
//     手写的从口(如 common_axi_lite_stub)也要照这个约定。
//     ⚠ 算子级 tb 直接驱动算子的 AXI-Lite、中间没有这个互联,所以【仿真验不出来】。
//-----------------------------------------------------------------
module common_axi_lite_xbar_1ton #
(
    parameter integer N_SLV  = 3,   // 从口(算子)个数
    parameter integer SEL_LO = 18,  // 选路字段最低位(低 SEL_LO 位透传给算子)
    parameter integer SEL_W  = (N_SLV <= 1) ? 1 : (N_SLV <= 2) ? 1 : (N_SLV <= 4) ? 2 : (N_SLV <= 8) ? 3 : 4  // 从口号位数,按 N_SLV 取 1/2/3/4
)
(
    input                      clk,        // 时钟
    input                      rst_n,      // 复位,低有效

    // ===== 上行:CPU 侧 AXI4-Lite slave =====
    input wire                 S_AWVALID,  // 写地址通道:有效
    output wire                S_AWREADY,  // = 当拍 aw_sel 那个从口的 AWREADY;不看 b_busy
    input wire  [31:0]         S_AWADDR,   // [SEL_LO +: SEL_W] 选从口(越界归 0),低 SEL_LO 位透传
    input wire  [31:0]         S_WDATA,    // 广播给所有从口
    input wire                 S_WVALID,   // 按当拍 S_AWADDR 选从口
    output wire                S_WREADY,   // = 当拍 aw_sel 那个从口的 WREADY
    input wire  [3:0]          S_WSTRB,    // 广播给所有从口
    output wire [1:0]          S_BRESP,    // 取锁存目标 b_sel_eff 的
    output wire                S_BVALID,   // 取锁存目标 b_sel_eff 的
    input wire                 S_BREADY,   // 只送锁存目标
    input wire                 S_ARVALID,  // 读地址通道:有效
    output wire                S_ARREADY,  // = 当拍 ar_sel 那个从口的 ARREADY
    input wire  [31:0]         S_ARADDR,   // [SEL_LO +: SEL_W] 选从口(越界归 0),低 SEL_LO 位透传
    output wire [31:0]         S_RDATA,    // 取锁存目标 r_sel_eff 的
    output wire [1:0]          S_RRESP,    // 取锁存目标 r_sel_eff 的
    output wire                S_RVALID,   // 取锁存目标 r_sel_eff 的
    input wire                 S_RREADY,   // 只送锁存目标

    // ===== 下行:N 个算子 S_AXI master(flattened)=====
    output wire [N_SLV-1:0]    M_AWVALID,  // 每从口 1 位,只有 aw_sel 选中的那位跟 S_AWVALID
    input wire  [N_SLV-1:0]    M_AWREADY,  // 写地址通道:就绪
    output wire [N_SLV*32-1:0] M_AWADDR,   // 每从口 32 位,都是 S_AWADDR 的低 SEL_LO 位,高位清 0
    output wire [N_SLV*32-1:0] M_WDATA,    // 每从口 32 位,都是 S_WDATA
    output wire [N_SLV-1:0]    M_WVALID,   // 只有当拍 aw_sel 选中的那位跟 S_WVALID
    input wire  [N_SLV-1:0]    M_WREADY,   // 写数据通道:就绪
    output wire [N_SLV*4-1:0]  M_WSTRB,    // 每从口 4 位,都是 S_WSTRB
    input wire  [N_SLV*2-1:0]  M_BRESP,    // 写响应通道:响应码
    input wire  [N_SLV-1:0]    M_BVALID,   // 写响应通道:有效
    output wire [N_SLV-1:0]    M_BREADY,   // 只有锁存目标那位跟 S_BREADY
    output wire [N_SLV-1:0]    M_ARVALID,  // 只有 ar_sel 选中的那位跟 S_ARVALID
    input wire  [N_SLV-1:0]    M_ARREADY,  // 读地址通道:就绪
    output wire [N_SLV*32-1:0] M_ARADDR,   // 每从口 32 位,都是 S_ARADDR 的低 SEL_LO 位,高位清 0
    input wire  [N_SLV*32-1:0] M_RDATA,    // 每从口 32 位,取锁存目标的回 CPU
    input wire  [N_SLV*2-1:0]  M_RRESP,    // 读数据通道:响应码
    input wire  [N_SLV-1:0]    M_RVALID,   // 读数据通道:有效
    output wire [N_SLV-1:0]    M_RREADY    // 只有锁存目标那位跟 S_RREADY
);

    // ---- 选路字段:把 addr[SEL_LO +: SEL_W] 取出,越界(>=N_SLV)归 0 ----
    wire [SEL_W-1:0] aw_field = S_AWADDR[SEL_LO +: SEL_W];
    wire [SEL_W-1:0] ar_field = S_ARADDR[SEL_LO +: SEL_W];
    wire [SEL_W-1:0] aw_sel = (aw_field < N_SLV[SEL_W-1:0] || N_SLV >= (1 << SEL_W)) ? aw_field : {SEL_W{1'b0}};
    wire [SEL_W-1:0] ar_sel = (ar_field < N_SLV[SEL_W-1:0] || N_SLV >= (1 << SEL_W)) ? ar_field : {SEL_W{1'b0}};

    // 低 SEL_LO 位透传给算子(高位段已用于选目标),其余补 0
    wire [31:0] aw_addr_pass = {{(32-SEL_LO){1'b0}}, S_AWADDR[SEL_LO-1:0]};
    wire [31:0] ar_addr_pass = {{(32-SEL_LO){1'b0}}, S_ARADDR[SEL_LO-1:0]};

    // ---- 写事务目标从口锁存(B 通道路由用,不依赖瞬时 aw_sel)----
    // B 路由 / BREADY 不能用组合的 aw_sel(跟随 S_AWADDR):CPU 的 AXI-Lite master 在 AW 握手后
    // 会撤 AWADDR(或拉低 AWVALID 后 AWADDR 不定),B 响应到达时 aw_sel 已变 → 非 0 窗口的
    // BVALID/BREADY 路由错位 → CPU 等不到 B → 死锁(AWADDR 撤成 0 时窗口 0 碰巧不受影响)。
    // 所以 AW 握手时锁存目标从口 b_sel,B 握手完成才释放;B 阶段一律用 b_sel。
    reg              b_busy;
    reg  [SEL_W-1:0] b_sel;
    wire             aw_hs = S_AWVALID & S_AWREADY;  // CPU↔xbar 的 AW 握手
    wire             b_hs = S_BVALID  & S_BREADY;    // CPU↔xbar 的 B  握手
    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin b_busy <= 1'b0; b_sel <= {SEL_W{1'b0}}; end
        else begin
            if (~b_busy) begin
                if (aw_hs) begin b_sel <= aw_sel; b_busy <= 1'b1; end
            end else if (b_hs) b_busy <= 1'b0;
        end
    wire [SEL_W-1:0] b_sel_eff = b_busy ? b_sel : aw_sel;  // B 路由用锁存目标

    // ---- 读事务目标从口锁存(R 通道路由用,同 B 通道:AR 撤回后 R 仍正确路由)----
    // 理由同 B:CPU 读 CSR(如轮询 done)后撤 ARADDR → ar_sel 变 → 不锁存的话非 0 窗口的
    // RVALID/RREADY 路由错位 → CPU 读不到响应 → 上游(axi_tap)读 pending 不归 0 → 阻塞后续读/DMA。
    reg              r_busy;
    reg  [SEL_W-1:0] r_sel;
    wire             ar_hs = S_ARVALID & S_ARREADY;  // CPU↔xbar 的 AR 握手
    wire             r_hs = S_RVALID  & S_RREADY;    // CPU↔xbar 的 R  握手
    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin r_busy <= 1'b0; r_sel <= {SEL_W{1'b0}}; end
        else begin
            if (~r_busy) begin
                if (ar_hs) begin r_sel <= ar_sel; r_busy <= 1'b1; end
            end else if (r_hs) r_busy <= 1'b0;
        end
    wire [SEL_W-1:0] r_sel_eff = r_busy ? r_sel : ar_sel;  // R 路由用锁存目标

    genvar i;
    generate
        for (i = 0; i < N_SLV; i = i + 1) begin : g_slv
            wire sel_aw = (aw_sel == i[SEL_W-1:0]);
            wire sel_ar = (ar_sel == i[SEL_W-1:0]);
            wire sel_b = (b_sel_eff == i[SEL_W-1:0]);  // B 通道:用锁存的目标从口

            // 写通道:AW+W 一起按 aw_sel 路由;BREADY 按锁存的 b_sel_eff 路由
            // ⚠ W 也是按【当拍】的 S_AWADDR 路由的(未验证是否会出问题):主机如果在 AW 握手之后
            //   撤掉地址、W 又晚到,W 会被送到错的从口 —— 和上面 B 通道要锁存的理由是同一类。
            //   另外 b_busy 期间并不挡第二笔 AW(S_AWREADY 不看 b_busy),第二笔的目标不会被锁存。
            //   只有主机保证 AW、W 同拍且一次一笔时才没有问题。
            assign M_AWVALID[i] = S_AWVALID & sel_aw;
            assign M_AWADDR[i*32 +: 32] = aw_addr_pass;
            assign M_WVALID[i] = S_WVALID  & sel_aw;
            assign M_WDATA[i*32 +: 32] = S_WDATA;
            assign M_WSTRB[i*4 +: 4] = S_WSTRB;
            assign M_BREADY[i] = S_BREADY  & sel_b;

            // 读通道:AR 按 ar_sel 路由;RREADY 按锁存的 r_sel_eff 路由
            wire sel_r = (r_sel_eff == i[SEL_W-1:0]);
            assign M_ARVALID[i] = S_ARVALID & sel_ar;
            assign M_ARADDR[i*32 +: 32] = ar_addr_pass;
            assign M_RREADY[i] = S_RREADY  & sel_r;
        end
    endgenerate

    // ---- 上行回路:把选中从口的 ready / 响应 mux 回 CPU ----
    //   AWREADY、WREADY 按当拍的 aw_sel,ARREADY 按当拍的 ar_sel;
    //   B(BVALID / BRESP)按锁存的 b_sel_eff,R(RVALID / RRESP / RDATA)按锁存的 r_sel_eff。
    //   s_*_mux 是 always @(*) 里的组合多路器,不是寄存器。
    reg        s_awready_mux, s_wready_mux, s_bvalid_mux, s_arready_mux, s_rvalid_mux;
    reg [1:0]  s_bresp_mux, s_rresp_mux;
    reg [31:0] s_rdata_mux;
    integer j;
    always @(*) begin
        s_awready_mux = 1'b0; s_wready_mux = 1'b0;
        s_bvalid_mux  = 1'b0; s_bresp_mux  = 2'b0;
        s_arready_mux = 1'b0;
        s_rvalid_mux  = 1'b0; s_rresp_mux  = 2'b0; s_rdata_mux = 32'b0;
        for (j = 0; j < N_SLV; j = j + 1) begin
            if (aw_sel == j[SEL_W-1:0]) begin
                s_awready_mux = M_AWREADY[j];
                s_wready_mux  = M_WREADY[j];
            end
            // B 响应:用锁存的目标从口 b_sel_eff(AW 撤回后仍正确路由 B)
            if (b_sel_eff == j[SEL_W-1:0]) begin
                s_bvalid_mux  = M_BVALID[j];
                s_bresp_mux   = M_BRESP[j*2 +: 2];
            end
            if (ar_sel == j[SEL_W-1:0]) begin
                s_arready_mux = M_ARREADY[j];
            end
            // R 响应:用锁存的目标从口 r_sel_eff(AR 撤回后仍正确路由 R)
            if (r_sel_eff == j[SEL_W-1:0]) begin
                s_rvalid_mux  = M_RVALID[j];
                s_rresp_mux   = M_RRESP[j*2 +: 2];
                s_rdata_mux   = M_RDATA[j*32 +: 32];
            end
        end
    end

    assign S_AWREADY = s_awready_mux;
    assign S_WREADY = s_wready_mux;
    assign S_BVALID = s_bvalid_mux;
    assign S_BRESP = s_bresp_mux;
    assign S_ARREADY = s_arready_mux;
    assign S_RVALID = s_rvalid_mux;
    assign S_RRESP = s_rresp_mux;
    assign S_RDATA = s_rdata_mux;

endmodule
