`include "TOP_defines.vh"
`include "acc_dbg.vh"
//=================================================================
// axi_xbar_Nto1 —— 参数化数据互联(AXI4 N 主 → 1 从)。
//   像 Vivado AXI Interconnect 一样:改参数 N_MST 就生成对应数量的主口,
//   无需手写 S0/S1/S2... 加一个算子只要把 N_MST 加 1 + 重连。
//
// 例化者:平铺顶层 aivado_acc_flat.v / _fuse.v / _pc.v 的 u_data_xbar(各算子先经
//         axi_width_resizer 统一位宽再汇到这里);ops/convdw/convdw_shell.v 的 u_op_xbar(N_MST=2)。
// clk;rst_n 低有效异步复位。四个通道都是组合转发,0 拍延迟。
//
// 端口约定(flattened packed array,与 common_axi_lite_xbar_1ton 同款):
//   N 个主口(算子 M_AXI 侧,端口名 S_*)的同名信号打包成大向量,主口 i 占 [i*W +: W];
//   合并后的单口是 M_*。
//
//=== 写 ===
// 仲裁:固定优先级(主0 最高 … 主N-1 最低)。
//   候选 = S_AWVALID[k] & (S_WVALID[k] | AW_ONLY_GRANT[k])。
//   空闲(~wr_busy)、有候选、ID 队列未满时把候选的 AW 转发下去;AW 握手后锁定 wr_cur、置 wr_busy,
//   直到下游 W 的最后一拍握手才清。W 只在 wr_busy 期间从 wr_cur 转发
//   —— 主口的 W 不会在它的 AW 握手之前被收走。
//   ⇒ W 通道上同一时刻只有一笔突发;但 wr_busy 在 WLAST 就清,所以 B 可以多笔在途。
// B :不看 M_BID。AW 握手时把 {来源口号, 原始 AWID} 压进 16 深队列,B 握手弹出;
//     B 发给队头记的那个口,S_BID 还的是原始 ID。
//=== 读 ===
// 仲裁:按固定优先级选一个 S_ARVALID 的口;M_ARVALID 拉高而没有握手时锁住这个口直到握手;
//     M_ARVALID = 有请求 & ID 队列未满。
// R :不看 M_RID。同样按 16 深队列的队头路由,RLAST 握手弹出;RDATA / RRESP / RLAST 广播给
//     所有口,只有 RVALID 是选通的;S_RID 还的是原始 ID。
// ⚠ B / R 都按「发出顺序」路由,前提是下游按 AW / AR 发出的顺序回响应。下游看到的 ID 带来源
//   标签(不同口 ID 不同),允许跨 ID 乱序的从机会让响应发到错的口(未验证;读通道那段注释说
//   本平台的下游是保序的)。
//   前提成立时已证明:第 i 个 B / 第 i 笔读送给发第 i 个 AW / AR 的口,队列不会超过 16 项
//   (Xbar.lean 的 xw_b_route / xr_r_route)。监视器 lean_xbar_monitor.v 用影子队列在每个实例上核对,还核对每一笔读的拍数。
//=== 下游看到的 ID ===
// M_AWID / M_ARID = {来源口号(SEL_W 位), 原始 ID 的低 ID_WIDTH-SEL_W 位}。只给下游用,
//   本模块自己的响应路由不依赖它。要求 SEL_W < ID_WIDTH(相等时低位下标变成 [-1:0])。
//
// 参数:SEL_W 按 N_MST 阶梯取值:N_MST<=2 → 1,<=4 → 2,<=8 → 3,其余 → 4(N_MST > 16 不会报错);
//   AW_ONLY_GRANT 见参数注释;DATA_WIDTH 默认 `AXI_DAT_WIDTH,例化处都显式传。
// 宏:`ACC_DBG_PROBE(acc_dbg.vh,探针)、`XBAR_TRACE(仿真打印,默认不定义)。
//
// 目录:
//   1. 写通道:1.1 仲裁与 wr_busy 锁定  1.2 AW 转发  1.3 AW→B 的 ID 队列  1.4 W 转发
//              1.5 B 路由  1.6 探针
//   2. 读通道:2.1 仲裁与 AR 转发  2.2 AR→R 的 ID 队列  2.3 R 路由
//   3. 仿真打印(`ifdef XBAR_TRACE)
//=================================================================
module axi_xbar_Nto1 #
(
    parameter integer N_MST      = 3,               // 主口数(挂上来的算子数)
    parameter integer ID_WIDTH   = 4,               // S_* 与 M_* 的 ID 位宽,须 > SEL_W
    parameter integer DATA_WIDTH = 256,  // 数据位宽(位);例化处都显式传(默认值不起作用)
    parameter integer SEL_W      = (N_MST <= 1) ? 1 : (N_MST <= 2) ? 1 : (N_MST <= 4) ? 2 : (N_MST <= 8) ? 3 : 4,  // 来源口号位数,按 N_MST 取 1/2/3/4;也是下游 ID 高位标签宽
    // AW_ONLY_GRANT[i]=1:主口 i 只要 S_AWVALID 就可被授权写(不再要求 S_WVALID 同拍有效)。
    //   给挂在【变宽】axi_width_resizer 后面的主口用:升宽、降宽两个分支都要等 m_aw 握手后才给 m_wvalid,
    //   与下面「AW&W 同时有效才授权」互等 → 写死锁。默认全 0 = 所有主口都要求 AW&W 同时有效。
    parameter [N_MST-1:0] AW_ONLY_GRANT = {N_MST{1'b0}}  // 每主口 1 位,见上;平铺顶层默认给位宽 != ACC_TOP_DW 的口置 1
)
(
    input                             clk,        // 时钟
    input                             rst_n,      // 复位,低有效

    // ===== N 个算子 M_AXI(slave 侧, flattened)=====
    input  [N_MST*ID_WIDTH-1:0]       S_AWID,     // 原始 AWID;压进写 ID 队列,B 时原样还
    input  [N_MST*32-1:0]             S_AWADDR,   // 每口 32 位
    input  [N_MST*8-1:0]              S_AWLEN,    // 每口 8 位(AXI4 标准宽)
    input  [N_MST*3-1:0]              S_AWSIZE,   // 原样转发
    input  [N_MST*2-1:0]              S_AWBURST,  // 原样转发
    input  [N_MST-1:0]                S_AWLOCK,   // 原样转发
    input  [N_MST*4-1:0]              S_AWCACHE,  // 原样转发
    input  [N_MST*3-1:0]              S_AWPROT,   // 原样转发
    input  [N_MST*4-1:0]              S_AWQOS,    // 原样转发
    input  [N_MST-1:0]                S_AWVALID,  // 与 S_WVALID 同时有效(或 AW_ONLY_GRANT 置位)才参与写仲裁,主 0 优先
    output [N_MST-1:0]                S_AWREADY,  // 只给授权口:写空闲 & 下游 AWREADY
    input  [N_MST*DATA_WIDTH-1:0]     S_WDATA,    // 每口 DATA_WIDTH 位;只在 wr_busy 期间转发锁定口的
    input  [N_MST*(DATA_WIDTH/8)-1:0] S_WSTRB,    // 每口 DATA_WIDTH/8 位,原样转发
    input  [N_MST-1:0]                S_WLAST,    // 原样转发;下游 W 最后一拍握手时释放写锁定
    input  [N_MST-1:0]                S_WVALID,   // 也参与写授权判断(见 S_AWVALID)
    output [N_MST-1:0]                S_WREADY,   // 只给锁定口(AW 已握手);AW 握手前不收 W
    output [N_MST*ID_WIDTH-1:0]       S_BID,      // 各口都是写 ID 队列队头的原始 AWID
    output [N_MST*2-1:0]              S_BRESP,    // 广播 M_BRESP
    output [N_MST-1:0]                S_BVALID,   // 只给写 ID 队列队头记的那个口
    input  [N_MST-1:0]                S_BREADY,   // 队头那个口的送下游
    input  [N_MST*ID_WIDTH-1:0]       S_ARID,     // 原始 ARID;压进读 ID 队列,R 时原样还
    input  [N_MST*32-1:0]             S_ARADDR,   // 每口 32 位
    input  [N_MST*8-1:0]              S_ARLEN,    // 每口 8 位(AXI4 标准宽)
    input  [N_MST*3-1:0]              S_ARSIZE,   // 原样转发
    input  [N_MST*2-1:0]              S_ARBURST,  // 原样转发
    input  [N_MST-1:0]                S_ARLOCK,   // 原样转发
    input  [N_MST*4-1:0]              S_ARCACHE,  // 原样转发
    input  [N_MST*3-1:0]              S_ARPROT,   // 原样转发
    input  [N_MST*4-1:0]              S_ARQOS,    // 原样转发
    input  [N_MST-1:0]                S_ARVALID,  // 按固定优先级选一个,主 0 优先;下游 AR 没握手时锁住
    output [N_MST-1:0]                S_ARREADY,  // 只给被选口:下游 AR 握手那拍
    output [N_MST*ID_WIDTH-1:0]       S_RID,      // 各口都是读 ID 队列队头的原始 ARID
    output [N_MST*DATA_WIDTH-1:0]     S_RDATA,    // 广播 M_RDATA
    output [N_MST*2-1:0]              S_RRESP,    // 广播 M_RRESP
    output [N_MST-1:0]                S_RLAST,    // 广播 M_RLAST
    output [N_MST-1:0]                S_RVALID,   // 只给读 ID 队列队头记的那个口
    input  [N_MST-1:0]                S_RREADY,   // 队头那个口的送下游

    // ===== 合并后单 M_AXI(master 侧, 出 DRAM)=====
    output [ID_WIDTH-1:0]   M_AWID, output [31:0] M_AWADDR, output [7:0] M_AWLEN, output [2:0] M_AWSIZE,  // M_AWID = {来源口号 SEL_W 位, 原始 AWID 低 ID_WIDTH-SEL_W 位};其余取授权口
    output [1:0] M_AWBURST, output M_AWLOCK, output [3:0] M_AWCACHE, output [2:0] M_AWPROT, output [3:0] M_AWQOS,  // 原样取授权口
    output M_AWVALID, input M_AWREADY,  // M_AWVALID = 写空闲 & 有候选 & 写 ID 队列未满
    output [DATA_WIDTH-1:0] M_WDATA, output [DATA_WIDTH/8-1:0] M_WSTRB, output M_WLAST, output M_WVALID, input M_WREADY,  // 取锁定口;M_WVALID 只在 wr_busy 期间
    input  [ID_WIDTH-1:0] M_BID, input [1:0] M_BRESP, input M_BVALID, output M_BREADY,  // 不看 M_BID,按写 ID 队列队头路由;M_BRESP 广播
    output [ID_WIDTH-1:0]   M_ARID, output [31:0] M_ARADDR, output [7:0] M_ARLEN, output [2:0] M_ARSIZE,  // M_ARID = {来源口号 SEL_W 位, 原始 ARID 低 ID_WIDTH-SEL_W 位};其余取被选口
    output [1:0] M_ARBURST, output M_ARLOCK, output [3:0] M_ARCACHE, output [2:0] M_ARPROT, output [3:0] M_ARQOS,  // 原样取被选口
    output M_ARVALID, input M_ARREADY,  // M_ARVALID = 有请求 & 读 ID 队列未满
    input  [ID_WIDTH-1:0] M_RID, input [DATA_WIDTH-1:0] M_RDATA, input [1:0] M_RRESP, input M_RLAST, input M_RVALID, output M_RREADY  // 不看 M_RID,按读 ID 队列队头路由,RLAST 握手弹队头
);

    localparam integer STRB_W = DATA_WIDTH / 8;
    integer k;

    //=== 1. 写通道:固定优先级选主,锁定到 WLAST;B 按 ID 队列的队头回 ===
    //--- 1.1 仲裁与 wr_busy 锁定 ---
    reg [SEL_W-1:0] wr_cur;   // 当前被授权的写主
    reg             wr_busy;  // 写事务进行中(AW 已发,等 WLAST)

    // 固定优先级编码器:从主0 开始找第一个【AW 和 W 同时就绪】的写主。
    // 为什么要求 W 也就绪:只看 S_AWVALID 时,一个 AW 已发、W 还没就绪的主(它的 W 依赖读,读又被写锁堵着)
    //   会被单笔锁定为 wr_cur,W 永远不来 → 整条共享写 fabric 卡死,别的 AW&W 都就绪的主也饿死。
    //   要求 S_AWVALID&S_WVALID 后:已就绪的主先走完 → 释放 fabric → 卡住的主读完成、产出 W → 再被授权。
    //   AXI 合法(只延后 AW,不违反单主 AW→W 序);写源的 W FIFO 不等 AW 握手就填(mcif 的 DatFull=1 早于 AWREADY)
    //   → 不会"永不授权"。INT8 双拍(R3)时序会走到这个环,FP16(pair_mode=0)不会。
    reg [SEL_W-1:0] wr_grant_c;  // 这一拍按固定优先级算出的候选
    reg             wr_any_c;
    always @(*) begin
        wr_grant_c = {SEL_W{1'b0}};
        wr_any_c   = 1'b0;
        for (k = N_MST - 1; k >= 0; k = k - 1)
            // 变宽主口例外(AW_ONLY_GRANT,见参数注释)。它的 W 只在 AW 握手后才出现,
            //   要求 W 同时有效就永远授权不了。这类主口放宽为「有 AW 即授权」;其余主口要求 AW&W。
            if (S_AWVALID[k] & (S_WVALID[k] | AW_ONLY_GRANT[k])) begin wr_grant_c = k[SEL_W-1:0]; wr_any_c = 1'b1; end
    end
    // AW 在 VALID 拉高、还没握手时锁住被选的口(aw_hold),直到握手。每拍重算的话编号更小的口一来就换,
    //   AW 通道的内容在 VALID 期间会变(不满足 AXI 的保持要求;Xbar.lean 的 xb_grant_not_stable 给出了这种走法)。
    //   锁住期间被选口的 AWVALID 按 AXI 规定不会撤,所以 wr_any 保持为 1;ID 队列只会在握手时变满,锁住期间不会变满。
    reg              aw_hold;
    reg  [SEL_W-1:0] aw_hold_who;
    wire [SEL_W-1:0] wr_grant = aw_hold ? aw_hold_who : wr_grant_c;
    wire             wr_any = aw_hold | wr_any_c;
    wire [SEL_W-1:0] wr_who = wr_busy ? wr_cur : wr_grant;
    wire             wr_idle = ~wr_busy;  // 写通道空闲、允许发 AW(不是握手)

    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin aw_hold <= 1'b0; aw_hold_who <= {SEL_W{1'b0}}; end
        else if (M_AWVALID & ~M_AWREADY) begin aw_hold <= 1'b1; aw_hold_who <= wr_grant; end
        else aw_hold <= 1'b0;

    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin wr_busy <= 1'b0; wr_cur <= {SEL_W{1'b0}}; end
        else begin
            if (~wr_busy) begin
                // 必须等 AW 握手完成(M_AWVALID&M_AWREADY)才进 busy/锁定主,
                // 否则有 AW 请求就置 busy → 下一拍 wr_idle=0 → M_AWVALID 撤销 → 若 downsizer
                // 这拍没接 AW(单事务正忙)则 AW 永远握不上手 → W 永远发不出去 → 写死锁。
                if (wr_any & M_AWVALID & M_AWREADY) begin wr_cur <= wr_grant; wr_busy <= 1'b1; end
            end else begin
                if (M_WVALID & M_WREADY & M_WLAST) wr_busy <= 1'b0;  // 数据发完
            end
        end

    //--- 1.2 AW 转发 ---
    // AW:选中主的信号 mux(只在 ~wr_busy 那拍发)
    reg [31:0] aw_addr_m; reg [7:0] aw_len_m; reg [2:0] aw_size_m;
    reg [1:0] aw_burst_m; reg aw_lock_m; reg [3:0] aw_cache_m; reg [2:0] aw_prot_m; reg [3:0] aw_qos_m;
    reg aw_valid_m; reg [ID_WIDTH-1:0] aw_id_m;
    always @(*) begin
        aw_addr_m = 32'b0; aw_len_m = 8'b0; aw_size_m = 3'b0; aw_burst_m = 2'b0;
        aw_lock_m = 1'b0; aw_cache_m = 4'b0; aw_prot_m = 3'b0; aw_qos_m = 4'b0; aw_valid_m = 1'b0;
        aw_id_m = {ID_WIDTH{1'b0}};
        for (k = 0; k < N_MST; k = k + 1)
            if (wr_who == k[SEL_W-1:0]) begin
                aw_addr_m  = S_AWADDR[k*32 +: 32];
                aw_len_m   = S_AWLEN[k*8 +: 8];
                aw_size_m  = S_AWSIZE[k*3 +: 3];
                aw_burst_m = S_AWBURST[k*2 +: 2];
                aw_lock_m  = S_AWLOCK[k];
                aw_cache_m = S_AWCACHE[k*4 +: 4];
                aw_prot_m  = S_AWPROT[k*3 +: 3];
                aw_qos_m   = S_AWQOS[k*4 +: 4];
                aw_valid_m = S_AWVALID[k];
                aw_id_m    = S_AWID[k*ID_WIDTH +: ID_WIDTH];   // 取算子原始 AWID
            end
    end
    //   M_AWVALID / S_AWREADY 都必须带 wr_any,否则写死锁:
    //     wr_grant_c 的默认值是 0,所以 wr_any==0(被选中的主口那拍没有 W)时 wr_who 仍然=0,
    //     aw_valid_m = S_AWVALID[0] —— 主口 0 的 AW 会被【转发下去 + 回 AWREADY 吃掉】,
    //     而 wr_busy 的置位条件带 wr_any(=0)→ 永远不进 busy → S_WREADY 恒 0 → 那一笔写的 W
    //     再也发不出去,下游却已经收下 AW 在等 W。只有主口 0 会这样(其余口 wr_any==0 时
    //     wr_who=0≠k,ready 本就是 0);主口 0 = FP16 conv,交付 bit 里 DISABLE_CONV 把它的 AW/W 常量 tie 成 0,
    //     所以只有 conv/convres 的全 SoC 仿真台走得到。
    //   (awq_full 在下面 1.3 的 ID 队列处声明,这里先用到。)
    assign M_AWVALID = wr_idle & wr_any & aw_valid_m & ~awq_full;   // 写 id 队列满则反压(镜像读路 arq)
    assign M_AWADDR = aw_addr_m;  assign M_AWLEN  = aw_len_m;   assign M_AWSIZE = aw_size_m;
    assign M_AWBURST = aw_burst_m; assign M_AWLOCK = aw_lock_m;  assign M_AWCACHE = aw_cache_m;
    assign M_AWPROT = aw_prot_m;  assign M_AWQOS  = aw_qos_m;
    // ID:高 SEL_W 位=来源主口号(标签),低位=算子原始 ID 低位(N_MST=5 时只剩 1 位!)
    assign M_AWID = { wr_who, aw_id_m[ID_WIDTH-SEL_W-1:0] };
    //--- 1.3 AW→B 的 ID 队列 ---
    // 为什么是队列:wr_busy 在 WLAST 就清(见 1.1 的 always 块,不等 B)→ 下一条写的 AW
    //   可在上一条 B 未回时就发 → 多笔 B 在途。只用一个寄存器记 ID 会被后发的 AW 覆盖 → 先回的 B 贴到
    //   后发写的 ID 上、送错口。所以与读路 arq 一样用 in-order ID 队列:AW fire
    //   压 {wr_who, aw_id_m},B 握手弹出,b_who/S_BID 取队头。单笔在途时队列深 ≤ 1。
    localparam AWQ_DEPTH = 16;
    localparam AWQ_PTR_W = 4;  // log2(AWQ_DEPTH)
    localparam AWQ_DW    = SEL_W + ID_WIDTH;
    reg  [AWQ_DW-1:0]  awq_mem [0:AWQ_DEPTH-1];
    reg  [AWQ_PTR_W:0] awq_wr, awq_rd;
    wire               awq_full = (awq_wr[AWQ_PTR_W] != awq_rd[AWQ_PTR_W]) && (awq_wr[AWQ_PTR_W-1:0] == awq_rd[AWQ_PTR_W-1:0]);
    wire               awq_push = M_AWVALID & M_AWREADY;
    wire               awq_pop = M_BVALID  & M_BREADY;
    integer qwi;
    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            awq_wr <= {(AWQ_PTR_W+1){1'b0}}; awq_rd <= {(AWQ_PTR_W+1){1'b0}};
            for (qwi = 0; qwi < AWQ_DEPTH; qwi = qwi + 1) awq_mem[qwi] <= {AWQ_DW{1'b0}};
        end else begin
            if (awq_push) begin awq_mem[awq_wr[AWQ_PTR_W-1:0]] <= {wr_who, aw_id_m}; awq_wr <= awq_wr + 1'b1; end
            if (awq_pop) awq_rd <= awq_rd + 1'b1;
        end
    end
    wire [AWQ_DW-1:0]   awq_head = awq_mem[awq_rd[AWQ_PTR_W-1:0]];
    wire [SEL_W-1:0]    awq_head_who = awq_head[SEL_W+ID_WIDTH-1 -: SEL_W];
    wire [ID_WIDTH-1:0] awq_head_id = awq_head[ID_WIDTH-1:0];

    // 给上游的 S_AWREADY 必须和 M_AWVALID 一样带 ~awq_full(读侧的 S_ARREADY 带着 M_ARVALID,同理)。
    //   不带的话:写 ID 队列满(16 笔写的 W 都发完了、B 一个没回)、写通道空闲、下游 AWREADY = 1 的那一拍,被选中的口看到 AWREADY 以为握了手,
    //   下游的 AWVALID 却是 0 —— 这个 AW 被吃掉;wr_busy 的置位要 M_AWVALID,所以也不进锁定,它的 W 之后没有人收。
    //   不带时可达(formal/AivadoFormal/Xbar.lean 的 xw_lost_reachable;仿真复现见 formal/cosim/lean_xbar_monitor.v 的 X1:
    //   写响应推迟 4000 拍以上、下游允许 16 个以上的 B 在途时 LayerNorm / 逐元素 / 通道池化各丢一个 AW)。
    //   写响应在 1000 拍以内时队列最多 11 项,碰不到这个条件。带上之后不丢 AW 的证明:xw_fixed_no_lost。
    genvar gi;
    generate
        for (gi = 0; gi < N_MST; gi = gi + 1) begin : g_aw_ready
            assign S_AWREADY[gi] = wr_idle & wr_any & (wr_who == gi[SEL_W-1:0]) & M_AWREADY & ~awq_full;
        end
    endgenerate

    //--- 1.4 W 转发 ---
    // W:跟随当前写主(wr_busy 期间)
    reg [DATA_WIDTH-1:0] w_data_m; reg [STRB_W-1:0] w_strb_m; reg w_last_m, w_valid_m;
    always @(*) begin
        w_data_m = {DATA_WIDTH{1'b0}}; w_strb_m = {STRB_W{1'b0}}; w_last_m = 1'b0; w_valid_m = 1'b0;
        for (k = 0; k < N_MST; k = k + 1)
            if (wr_cur == k[SEL_W-1:0]) begin
                w_data_m  = S_WDATA[k*DATA_WIDTH +: DATA_WIDTH];
                w_strb_m  = S_WSTRB[k*STRB_W +: STRB_W];
                w_last_m  = S_WLAST[k];
                w_valid_m = S_WVALID[k];
            end
    end
    assign M_WVALID = wr_busy & w_valid_m;
    assign M_WDATA = w_data_m;
    assign M_WSTRB = w_strb_m;
    assign M_WLAST = w_last_m;
    generate
        for (gi = 0; gi < N_MST; gi = gi + 1) begin : g_w_ready
            assign S_WREADY[gi] = wr_busy & (wr_cur == gi[SEL_W-1:0]) & M_WREADY;
        end
    endgenerate

    //--- 1.5 B 路由 ---
    // B:按未完成写队头的来源标签路由回(不再靠 M_BID 高位 —— 单锁存被后发 AW 覆盖会误路由)
    wire [SEL_W-1:0] b_who = awq_head_who;
    reg              b_ready_m;
    always @(*) begin
        b_ready_m = 1'b0;
        for (k = 0; k < N_MST; k = k + 1)
            if (b_who == k[SEL_W-1:0]) b_ready_m = S_BREADY[k];
    end
    assign M_BREADY = b_ready_m;
    generate
        for (gi = 0; gi < N_MST; gi = gi + 1) begin : g_b
            assign S_BVALID[gi] = M_BVALID & (b_who == gi[SEL_W-1:0]);
            assign S_BRESP[gi*2 +: 2] = M_BRESP;
            // 归还未完成写队头的完整原始 BID(多笔在途保真:每条 outstanding 写各自记 id)
            assign S_BID[gi*ID_WIDTH +: ID_WIDTH] = awq_head_id;
        end
    endgenerate

    //--- 1.6 探针 ---
    // R3 第7层探针:xbar 写 FSM(定"wr_busy 锁死的写主"真凶)
    `ACC_DBG_PROBE wire             dbg_xbWrBusy = wr_busy;
    `ACC_DBG_PROBE wire [SEL_W-1:0]  dbg_xbWrCur  = wr_cur;    // 当前锁定的写主
    `ACC_DBG_PROBE wire [N_MST-1:0]  dbg_xbSAwv   = S_AWVALID;  // 哪些主想发 AW
    `ACC_DBG_PROBE wire [N_MST-1:0]  dbg_xbSWv    = S_WVALID;   // 哪些主有 W 数据
    `ACC_DBG_PROBE wire              dbg_xbMAwv   = M_AWVALID;
    `ACC_DBG_PROBE wire              dbg_xbMAwr   = M_AWREADY;
    `ACC_DBG_PROBE wire              dbg_xbMWv    = M_WVALID;
    `ACC_DBG_PROBE wire              dbg_xbMWr    = M_WREADY;
    `ACC_DBG_PROBE wire              dbg_xbMWlast = M_WLAST;
    `ACC_DBG_PROBE wire              dbg_xbMBv    = M_BVALID;
    `ACC_DBG_PROBE wire [SEL_W-1:0]  dbg_xbBwho   = b_who;

    //=== 2. 读通道:固定优先级选主;R 按 ID 队列的队头路由回 ===
    //--- 2.1 仲裁与 AR 转发 ---
    // AR 在 VALID 拉高、还没握手时锁住被选的口(ar_hold),直到握手(每拍重算的话内容会在 VALID 期间换掉)。
    // ⚠ 固定优先级:编号大的口在编号小的口持续请求时可能一直轮不到。
    reg [SEL_W-1:0] ar_grant_c;
    reg             ar_any_c;
    always @(*) begin
        ar_grant_c = {SEL_W{1'b0}};
        ar_any_c   = 1'b0;
        for (k = N_MST - 1; k >= 0; k = k - 1)
            if (S_ARVALID[k]) begin ar_grant_c = k[SEL_W-1:0]; ar_any_c = 1'b1; end
    end
    reg              ar_hold;
    reg  [SEL_W-1:0] ar_hold_who;
    wire [SEL_W-1:0] ar_grant = ar_hold ? ar_hold_who : ar_grant_c;
    wire             ar_any = ar_hold | ar_any_c;
    wire [SEL_W-1:0] ar_who = ar_grant;
    always @(posedge clk or negedge rst_n)
        if (~rst_n) begin ar_hold <= 1'b0; ar_hold_who <= {SEL_W{1'b0}}; end
        else if (M_ARVALID & ~M_ARREADY) begin ar_hold <= 1'b1; ar_hold_who <= ar_grant; end
        else ar_hold <= 1'b0;

    reg [31:0] ar_addr_m; reg [7:0] ar_len_m; reg [2:0] ar_size_m;
    reg [1:0] ar_burst_m; reg ar_lock_m; reg [3:0] ar_cache_m; reg [2:0] ar_prot_m; reg [3:0] ar_qos_m;
    reg [ID_WIDTH-1:0] ar_id_m;
    always @(*) begin
        ar_addr_m = 32'b0; ar_len_m = 8'b0; ar_size_m = 3'b0; ar_burst_m = 2'b0;
        ar_lock_m = 1'b0; ar_cache_m = 4'b0; ar_prot_m = 3'b0; ar_qos_m = 4'b0;
        ar_id_m = {ID_WIDTH{1'b0}};
        for (k = 0; k < N_MST; k = k + 1)
            if (ar_who == k[SEL_W-1:0]) begin
                ar_addr_m  = S_ARADDR[k*32 +: 32];
                ar_len_m   = S_ARLEN[k*8 +: 8];
                ar_size_m  = S_ARSIZE[k*3 +: 3];
                ar_burst_m = S_ARBURST[k*2 +: 2];
                ar_lock_m  = S_ARLOCK[k];
                ar_cache_m = S_ARCACHE[k*4 +: 4];
                ar_prot_m  = S_ARPROT[k*3 +: 3];
                ar_qos_m   = S_ARQOS[k*4 +: 4];
                ar_id_m    = S_ARID[k*ID_WIDTH +: ID_WIDTH];   // 取算子原始 ARID
            end
    end
    //   (arq_full 在下面 2.2 的 ID 队列处声明,这里先用到。)
    assign M_ARVALID = ar_any & ~arq_full;   // id 队列满则反压,防多笔在途溢出覆盖未弹出的 id
    assign M_ARADDR = ar_addr_m;  assign M_ARLEN  = ar_len_m;   assign M_ARSIZE = ar_size_m;
    assign M_ARBURST = ar_burst_m; assign M_ARLOCK = ar_lock_m;  assign M_ARCACHE = ar_cache_m;
    assign M_ARPROT = ar_prot_m;  assign M_ARQOS  = ar_qos_m;
    // ID:高 SEL_W 位=来源标签,低位=算子原始 ARID 低位(N_MST=5 时只剩 1 位!)
    assign M_ARID = { ar_who, ar_id_m[ID_WIDTH-SEL_W-1:0] };
    //--- 2.2 AR→R 的 ID 队列 ---
    // 为什么是队列:多读在途(delay-hiding)时,只用一个寄存器记"最后一条 AR"的 ID 会被后发 AR 覆盖 →
    //   先回的响应贴到后发 AR 的 ID 上,data/weight 互相送错口 → 读死锁。
    //   所以按未完成读的 in-order 队列(AR fire 压 {ar_who, ar_id_m},R 的 RLAST 弹出),
    //   响应路由(r_who)+ 归还 ID(S_RID)都取队头。本 fabric drain-before-switch → 响应严格
    //   顺序(同 ID AXI 保序 + 跨 target 串行),in-order 队列成立;单笔在途时队列深 ≤ 1。
    localparam ARQ_DEPTH = 16;
    localparam ARQ_PTR_W = 4;  // log2(ARQ_DEPTH)
    localparam ARQ_DW    = SEL_W + ID_WIDTH;
    reg [ARQ_DW-1:0]  arq_mem [0:ARQ_DEPTH-1];
    reg [ARQ_PTR_W:0] arq_wr, arq_rd;
    // 满判据(wr/rd 各多 1 位 MSB):同低位、异 MSB = 满。满时反压 M_ARVALID 防溢出腐化。
    wire arq_full = (arq_wr[ARQ_PTR_W] != arq_rd[ARQ_PTR_W]) && (arq_wr[ARQ_PTR_W-1:0] == arq_rd[ARQ_PTR_W-1:0]);
    wire arq_push = M_ARVALID & M_ARREADY;
    wire arq_pop = M_RVALID  & M_RREADY & M_RLAST;
    integer qi;
    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            arq_wr <= {(ARQ_PTR_W+1){1'b0}}; arq_rd <= {(ARQ_PTR_W+1){1'b0}};
            for (qi = 0; qi < ARQ_DEPTH; qi = qi + 1) arq_mem[qi] <= {ARQ_DW{1'b0}};
        end else begin
            if (arq_push) begin arq_mem[arq_wr[ARQ_PTR_W-1:0]] <= {ar_who, ar_id_m}; arq_wr <= arq_wr + 1'b1; end
            if (arq_pop) arq_rd <= arq_rd + 1'b1;
        end
    end
    wire [ARQ_DW-1:0]   arq_head = arq_mem[arq_rd[ARQ_PTR_W-1:0]];
    wire [SEL_W-1:0]    arq_head_who = arq_head[SEL_W+ID_WIDTH-1 -: SEL_W];
    wire [ID_WIDTH-1:0] arq_head_id = arq_head[ID_WIDTH-1:0];

    generate
        for (gi = 0; gi < N_MST; gi = gi + 1) begin : g_ar_ready
            assign S_ARREADY[gi] = (ar_who == gi[SEL_W-1:0]) & M_ARVALID & M_ARREADY;
        end
    endgenerate

    //--- 2.3 R 路由 ---
    // R:按未完成读队头的来源标签路由回对应主(不再靠 M_RID 高位 —— 外部 fabric 会丢/改 id)
    wire [SEL_W-1:0] r_who = arq_head_who;
    reg              r_ready_m;
    always @(*) begin
        r_ready_m = 1'b0;
        for (k = 0; k < N_MST; k = k + 1)
            if (r_who == k[SEL_W-1:0]) r_ready_m = S_RREADY[k];
    end
    assign M_RREADY = r_ready_m;
    generate
        for (gi = 0; gi < N_MST; gi = gi + 1) begin : g_r
            assign S_RVALID[gi] = M_RVALID & (r_who == gi[SEL_W-1:0]);
            assign S_RDATA[gi*DATA_WIDTH +: DATA_WIDTH] = M_RDATA;
            assign S_RRESP[gi*2 +: 2] = M_RRESP;
            assign S_RLAST[gi] = M_RLAST;
            // 归还未完成读队头的完整原始 RID(多笔在途保真:每条 outstanding 读各自记 id,
            //   不再被后发 AR 覆盖)。算子 MCIF 按 RID[0] 分发 data/weight 内部读口。
            //   (按 RID[0] 的是 mcif_rd_2r;mcif_rd_4r 用整个 RID 做精确比较,所以这里必须还原始 ID。)
            assign S_RID[gi*ID_WIDTH +: ID_WIDTH] = arq_head_id;
        end
    endgenerate


//=== 3. 仿真打印(`ifdef XBAR_TRACE,默认不编入)===
`ifdef XBAR_TRACE
// +XBAR_TRACE:m 侧四通道握手全记录(定位跨算子响应错路/饿死;仿真专用)
reg xt_en;
initial xt_en = $test$plusargs("XBAR_TRACE");
always @(posedge clk) if (xt_en) begin
    if (M_ARVALID & M_ARREADY) $display("[XT] AR who=%0d id=%0h addr=%h len=%0d t=%0t", ar_who, M_ARID, M_ARADDR, M_ARLEN, $time);
    if (M_RVALID & M_RREADY)   $display("[XT] R  rid=%0h last=%b t=%0t", M_RID, M_RLAST, $time);
    if (M_RVALID & ~M_RREADY)  ; // 饿死时 R 卡着:抓一次即可,避免刷屏
    if (M_AWVALID & M_AWREADY) $display("[XT] AW who=%0d id=%0h addr=%h len=%0d t=%0t", wr_who, M_AWID, M_AWADDR, M_AWLEN, $time);
    if (M_BVALID & M_BREADY)   $display("[XT] B  bid=%0h t=%0t", M_BID, $time);
end
reg xt_rstall_seen;
always @(posedge clk) if (xt_en) begin
    if (M_RVALID & ~M_RREADY & ~xt_rstall_seen) begin
        $display("[XT] ★R 无人认领: rid=%0h last=%b(路由高位=%0d) t=%0t", M_RID, M_RLAST, M_RID[ID_WIDTH-1 -: SEL_W], $time);
        xt_rstall_seen <= 1'b1;
    end
    if (M_RVALID & M_RREADY) xt_rstall_seen <= 1'b0;
end
initial xt_rstall_seen = 1'b0;
`endif

endmodule
