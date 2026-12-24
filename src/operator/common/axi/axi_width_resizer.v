`include "acc_dbg.vh"
//=================================================================
// axi_width_resizer —— 参数化 AXI4 数据位宽转换器(互联里每条主口前放一个)。
//
// slave 侧(s_*,接算子)位宽 S_DW;master 侧(m_*,接总线)位宽 M_DW。按两者关系 generate 三选一:
//   g_pass  S_DW == M_DW:全部直连,零逻辑,完全透明。
//   g_down  S_DW >  M_DW:降宽,RATIO = S_DW/M_DW。写:每个宽拍从低位起拆成 RATIO 个窄拍;
//                         读:RATIO 个窄拍拼回一个宽拍。
//   g_up    S_DW <  M_DW:升宽,RATIO = M_DW/S_DW。写:窄拍按子格攒成宽拍,不满的宽拍靠 wstrb 选通;
//                         读:锁一个宽拍,按子格逐拍吐窄拍。
//
// 例化者:平铺顶层 aivado_acc_flat*.v(每个算子一个 u_rsz_N,另有 u_rsz_out、u_dma_wide)、
//         src/soc/biriscv_soc.v(u_cpu_upsizer,32 → DRAM_DW)。
// 时钟 clk_i;复位 rst_i 是【高有效】异步复位(本目录其它积木用的是低有效的 rst_n)。
//
//=== 握手与在途笔数(g_down / g_up)===
// 写:一次只处理一笔。s_awready_o 只在空闲态(WA)给;收下 AW 之后才给 s_wready_o
//     —— 上游的 W 不会在它的 AW 之前被收走(mcif_wr_1w 依赖这一点,见 g_down 写通道处的说明);
//     下游 AW 握手之后才出 m_wvalid_o;等下游 B 回来并被上游收下(m_bready_o = WB & s_bready_i,
//     BRESP 透传)才回到 WA 收下一笔 AW。
// 读,RD_PIPE=0:一次一笔。收一笔 AR → 发一笔下游 AR → 整笔收完才收下一笔 AR。
// 读,RD_PIPE=1(只有降宽分支有):4 深 AR 队列,s_arready_o = 队列未满,下游可以同时挂多笔读;
//     下游一律用同一个 ID(按次序、不交错地回),上游的 ID 存在队列里按次序还回去;
//     数据仍按顺序拼。
// 读,升宽:宽拍用完的同一拍收下一个(窄侧满速);UP_RD_PIPE=1 时最多 4 笔同 ID 的读在途,
//     UP_RD_PIPE=0 时一次一笔。
// 读数据不是组合直通:降宽经过 1 深输出寄存器,升宽经过宽拍锁存。
// 地址向下对齐到宽拍边界;下游突发固定 INCR、size = clog2(M_DW/8);上游的 AxSIZE / AxBURST 不看。
//
// 读响应 RRESP 不丢下游的读错误:降宽取并成一拍的几拍里最严重的,升宽每拍带所在宽拍的。
// ⚠ 降宽后的窄侧长度 (len+1)*RATIO-1 只取低 8 位,超过 256 拍会被截断;只有仿真里的 $display 报警
//   (见 2.2 处的 说明)。
//
// 宏:`ACC_DBG_PROBE(acc_dbg.vh);`RSZ_AUDIT、`RSZ_RDBG(仿真探针,默认不定义)。
//
// 目录:
//   0. 公共:M_AXSIZE、`ifdef RSZ_AUDIT 仿真审计
//   1. g_pass 直通
//   2. g_down 降宽:2.1 写  2.2 长度溢出报警(仿真)  2.3 读,RD_PIPE=0(g_rd1,含 DBG_PROBE 探针)
//                   2.4 读,RD_PIPE=1(g_rd2)
//   3. g_up 升宽:3.1 写  3.2 读(含 `ifdef RSZ_RDBG 仿真探针)
//
//--- 各分支的典型用途 ---
//   S_DW == M_DW : 直通(passthrough,零开销;Tout<=8 走这条)
//   S_DW >  M_DW : down-size(Tout=16 算子 256 → 总线 128 走这条)
//   S_DW <  M_DW : up-size(CPU 32-bit 流接宽 DRAM:u_cpu_upsizer 32→DRAM_DW;pool Tout=8(64bit)接 128 总线等)
//
// 目标:GUI 生成动态 interconnect 时,对每条算子 master 例化一个本模块(S_DW=该算子位宽,
//   M_DW=总线位宽),即可"按算子自动适配位宽"——类似 Vivado AXI SmartConnect 的 sizer。
// 假设 INCR 突发;读写独立。写一次一笔;读在 RD_PIPE=0 时一次一笔,RD_PIPE=1 时最多 4 笔在途。
//=================================================================
`timescale 1ns/1ps
module axi_width_resizer
#(
     parameter integer ID_WIDTH = 4  // ID 位宽,两侧相同
    ,parameter integer S_DW     = 256   // slave(算子)位宽
    ,parameter integer M_DW     = 128   // master(总线)位宽
    // FORCE_ID_HI:置 1 时,master 侧 AW/AR 的 ID 高 2 位强制为 2'b11
    //   (低位仍透传 id[1:0]),即 m_*id = {2'b11, id[1:0]}。仅 down-size 分支生效。
    //   用途:接 BiRISC-V 32-bit axi4_arb inport3 时,
    //   arb 按 rid[3:2] 把读响应/写响应路由回发起 inport;DMA 走 inport3,故 ID 高 2 位必须=11。
    //   默认 0 = 纯透传(宽路 / CPU 升宽 / per-op 仲裁前都用默认)。
    //   (仓库里现在没有任何例化处传这个参数,它恒为 0。置 1 的写法隐含要求 ID_WIDTH >= 4。)
    ,parameter integer FORCE_ID_HI = 0  // 默认 0;没有例化处传
    // DBG_PROBE:置1时在 down-size 读通道挂 mark_debug 探针(只给 u_dma_wide 用,其余默认0不动)
    //   (探针只在 RD_PIPE=0 的 g_rd1 分支里有。)
    ,parameter integer DBG_PROBE = 0  // 只有 _pc / _fuse 的 u_dma_wide 传 1
    // RD_PIPE:置 1 时读通道用多深流水(AR 收/发与数据装配解耦,下游同时挂多笔读)→ 取数往返
    //   重叠(delay-hiding)。默认 0 = 严格单笔在途(CPU / 写回等用默认)。仅 down-size 读路生效。
    //   不开时 LLM 取权重被 AR→R 往返串行化(GPT-2 解码慢约 15%)。
    //   传它的只有 aivado_acc_flat.v 的 u_rsz_out,值是 `RSZ_OUT_RD_PIPE;_fuse / _pc 两份顶层不传。
    ,parameter integer RD_PIPE = 0  // 只有 aivado_acc_flat.v 的 u_rsz_out 传(`RSZ_OUT_RD_PIPE)
    // UP_RD_PIPE:置 1 时升宽读路最多 4 笔【同 ID】的读在途(见 3.2)。默认 0 = 一次一笔。
    //   仅 up-size 读路生效。传它的:aivado_acc_flat*.v 的 u_dma_wide(矩阵口 128 位 < DRAM 256 位那一档)。
    ,parameter integer UP_RD_PIPE = 0
)
(
     input clk_i  // 时钟
    ,input                   rst_i  // 高有效异步复位(别的积木是低有效 rst_n);直通时不用
    // ---- slave(算子 M_AXI_*,S_DW)----
    ,input  [ID_WIDTH-1:0]   s_awid_i  // 带到下游并锁存,B 时原样还;降宽且 FORCE_ID_HI=1 时下游高 2 位改 11
    ,input  [31:0]           s_awaddr_i  // 变宽时向下对齐到宽侧一拍的字节边界
    ,input  [7:0]            s_awlen_i  // 拍数-1;变宽时按 RATIO 折算成下游拍数(降宽只留 8 位)
    ,input  [2:0]            s_awsize_i  // 只有直通时用,变宽分支不看
    ,input  [1:0]            s_awburst_i  // 只有直通时用,变宽分支不看
    ,input                   s_awvalid_i  // 写地址通道:有效
    ,output                  s_awready_o  // 变宽时只在空闲态 WA 给,一次一笔写
    ,input  [S_DW-1:0]       s_wdata_i  // 降宽:每拍从低位起拆成 RATIO 个窄拍;升宽:按地址子格攒进宽拍
    ,input  [S_DW/8-1:0]     s_wstrb_i  // 随数据一起拆 / 攒
    ,input                   s_wlast_i  // 变宽时标出本笔最后一拍,吐完后进 WB 等 B
    ,input                   s_wvalid_i   // 写数据通道:有效
    ,output                  s_wready_o  // 变宽时收下 AW 之后才给(WLATCH / WACC 态)
    ,output [ID_WIDTH-1:0]   s_bid_o  // 变宽时是锁存的 s_awid_i
    ,output [1:0]            s_bresp_o  // = m_bresp_i 透传
    ,output                  s_bvalid_o   // 写响应通道:有效
    ,input                   s_bready_i   // 写响应通道:就绪
    ,input  [ID_WIDTH-1:0]   s_arid_i  // 变宽时锁存;RD_PIPE=1 时存进 AR 队列
    ,input  [31:0]           s_araddr_i  // 变宽时向下对齐到宽侧一拍的字节边界
    ,input  [7:0]            s_arlen_i  // 拍数-1;变宽时按 RATIO 折算成下游拍数(降宽只留 8 位)
    ,input  [2:0]            s_arsize_i  // 只有直通时用,变宽分支不看
    ,input  [1:0]            s_arburst_i  // 只有直通时用,变宽分支不看
    ,input                   s_arvalid_i  // 读地址通道:有效
    ,output                  s_arready_o  // 变宽:空闲才收,一次一笔(降宽还要输出寄存器空);降宽 RD_PIPE=1:AR 队列未满
    ,output [ID_WIDTH-1:0]   s_rid_o  // 锁存的 s_arid_i;降宽 RD_PIPE=1 时是 AR 队列里这一笔的 ID
    ,output [S_DW-1:0]       s_rdata_o  // 降宽:RATIO 个窄拍拼成一拍,先到的在低位;升宽:锁存宽拍的当前子格
    ,output [1:0]            s_rresp_o  // 降宽:并成一拍的几拍里最严重的;升宽:所在宽拍的;直通时透传
    ,output                  s_rlast_o  // 降宽:取最后一个窄拍的 m_rlast_i;升宽:按窄拍计数自己出
    ,output                  s_rvalid_o   // 读数据通道:有效
    ,input                   s_rready_i   // 读数据通道:就绪
    // ---- master(总线,M_DW)----
    ,output [ID_WIDTH-1:0]   m_awid_o  // = 上游 AWID;降宽且 FORCE_ID_HI=1 时为 {2'b11, id[1:0]}
    ,output [31:0]           m_awaddr_o  // 变宽时是对齐后的锁存地址
    ,output [7:0]            m_awlen_o  // 变宽时是折算后的拍数-1(8 位)
    ,output [2:0]            m_awsize_o  // 变宽时恒 $clog2(M_DW/8)
    ,output [1:0]            m_awburst_o  // 变宽时恒 INCR
    ,output                  m_awvalid_o  // 变宽时收下上游 AW 之后才发
    ,input                   m_awready_i  // 写地址通道:就绪
    ,output [M_DW-1:0]       m_wdata_o  // 降宽:锁存宽拍的第 w_sub 段;升宽:攒好的宽拍
    ,output [M_DW/8-1:0]     m_wstrb_o  // 升宽时不满的宽拍靠它选通
    ,output                  m_wlast_o  // 变宽时按拍数自己出
    ,output                  m_wvalid_o  // 变宽时下游 AW 握手之后才拉
    ,input                   m_wready_i   // 写数据通道:就绪
    ,input  [ID_WIDTH-1:0]   m_bid_i  // 变宽时不看(s_bid_o 用锁存的 ID)
    ,input  [1:0]            m_bresp_i  // 透传给 s_bresp_o
    ,input                   m_bvalid_i   // 写响应通道:有效
    ,output                  m_bready_o  // 变宽时只在 WB 态拉
    ,output [ID_WIDTH-1:0]   m_arid_o  // = 上游 ARID;降宽且 FORCE_ID_HI=1 时为 {2'b11, id[1:0]}
    ,output [31:0]           m_araddr_o  // 变宽时是对齐后的锁存地址
    ,output [7:0]            m_arlen_o  // 变宽时是折算后的拍数-1(8 位)
    ,output [2:0]            m_arsize_o  // 变宽时恒 $clog2(M_DW/8)
    ,output [1:0]            m_arburst_o  // 变宽时恒 INCR
    ,output                  m_arvalid_o  // 变宽时收下上游 AR 之后才发;RD_PIPE=1 时队列里有未发的就发
    ,input                   m_arready_i  // 读地址通道:就绪
    ,input  [ID_WIDTH-1:0]   m_rid_i  // 变宽分支都不看(降宽 RD_PIPE=1 下游一律同一个 ID,按次序回)
    ,input  [M_DW-1:0]       m_rdata_i    // 读数据通道:数据
    ,input  [1:0]            m_rresp_i  // 读响应(变宽时按上面的规则带给上游)
    ,input                   m_rlast_i  // 降宽时随最后一个宽拍给 s_rlast_o;升宽不用
    ,input                   m_rvalid_i   // 读数据通道:有效
    ,output                  m_rready_o  // 降宽:最后一个窄拍要等输出寄存器能接;升宽:锁存空才收
);

//=== 0. 公共:下游的 AxSIZE、仿真审计 ===
// M_AXSIZE 是 localparam(不是端口),同时驱动 m_awsize_o 和 m_arsize_o。
localparam integer M_AXSIZE = $clog2(M_DW / 8);

`ifdef RSZ_AUDIT
// +RSZ_AUDIT:本级 slave 侧"申报 AWLEN vs 实发 W 拍数"审计(仿真专用,综合不可见)。
// 用法:仿真加 plusarg +RSZ_AUDIT;哪一级先打"申报≠实发",错位就是其上游引入的。
reg rsz_aud_en;
initial    rsz_aud_en = $test$plusargs("RSZ_AUDIT");
reg [15:0] rsz_aud_beats;
reg [7:0]  rsz_aud_awlen;
reg        rsz_aud_have_aw;
always @(posedge clk_i or posedge rst_i) begin
    if (rst_i) begin rsz_aud_beats <= 16'd0; rsz_aud_awlen <= 8'd0; rsz_aud_have_aw <= 1'b0; end
    else if (rsz_aud_en) begin
        if (s_awvalid_i && s_awready_o) begin
            rsz_aud_awlen <= s_awlen_i; rsz_aud_have_aw <= 1'b1; rsz_aud_beats <= 16'd0;
        end
        if (s_wvalid_i && s_wready_o) begin
            rsz_aud_beats <= rsz_aud_beats + 16'd1;
            if (s_wlast_i) begin
                if (rsz_aud_have_aw && (rsz_aud_beats != {8'd0, rsz_aud_awlen}))
                    $display("[RSZ_AUDIT] %m S%0d->M%0d ★申报AWLEN=%0d 实发%0d拍 t=%0t",
                             S_DW, M_DW, rsz_aud_awlen, rsz_aud_beats + 16'd1, $time);
                rsz_aud_have_aw <= 1'b0;
            end
        end
    end
end
`endif

generate
if (S_DW == M_DW) begin : g_pass
    //=== 1. g_pass 直通(等宽,零开销;clk_i / rst_i 在这个分支不用)===
    assign m_awid_o = s_awid_i; assign m_awaddr_o = s_awaddr_i; assign m_awlen_o = s_awlen_i;
    assign m_awsize_o = s_awsize_i; assign m_awburst_o = s_awburst_i; assign m_awvalid_o = s_awvalid_i;
    assign s_awready_o = m_awready_i;
    assign m_wdata_o = s_wdata_i; assign m_wstrb_o = s_wstrb_i; assign m_wlast_o = s_wlast_i;
    assign m_wvalid_o = s_wvalid_i; assign s_wready_o = m_wready_i;
    assign s_bid_o = m_bid_i; assign s_bresp_o = m_bresp_i; assign s_bvalid_o = m_bvalid_i; assign m_bready_o = s_bready_i;
    assign m_arid_o = s_arid_i; assign m_araddr_o = s_araddr_i; assign m_arlen_o = s_arlen_i;
    assign m_arsize_o = s_arsize_i; assign m_arburst_o = s_arburst_i; assign m_arvalid_o = s_arvalid_i;
    assign s_arready_o = m_arready_i;
    assign s_rid_o = m_rid_i; assign s_rdata_o = m_rdata_i; assign s_rresp_o = m_rresp_i;
    assign s_rlast_o = m_rlast_i; assign s_rvalid_o = m_rvalid_i; assign m_rready_o = s_rready_i;
end else if (S_DW > M_DW) begin : g_down
    //=== 2. g_down 降宽(S_DW > M_DW)===
    localparam integer RATIO      = S_DW / M_DW;
    localparam integer SUB_W      = (RATIO < 2) ? 1 : $clog2(RATIO);
    localparam integer M_BYTES    = M_DW / 8;
    localparam integer ALIGN_BITS = $clog2(S_DW / 8);

    //--- 2.1 写:WA(收 AW)→ WLATCH(收一个宽拍)→ WEMIT(吐 RATIO 个窄拍)→ WLATCH 或 WB(等 B)→ WA ---
    // ---- WRITE(严格 per-burst,W 与 AW 同步推进)----
    // 上游(MCIF)像对真 DRAM:AW 与 W 各自从自己的 FIFO 出,W 可能比 AW 早一两拍。
    // 关键:本平台每笔写【单笔在途】(MCIF nonposted FIFO 靠 AW-push/WLAST-pop 配对,
    //   若 W 抢跑导致 WLAST 先于 AW → MCIF 内 cur_burst_len 读成 0 → 提前 WLAST → 配对错乱)。
    // 故 resizer 必须把 W 的接收【钉在当前已锁存 AW 的这一笔】上:没拿到 AW 就不收 W,
    //   一笔 AW 对应的宽 W 全部拆完吐下、收到 B,才接下一笔 AW。这样 MCIF 的 AW/WLAST 严格 1:1。
    // ---- 突发拆分(2026-12-09,tracker 27)----
    //   窄侧总拍数 (len+1)*RATIO 可能超过 256(AXI 的 AxLEN 只有 8 位)。以前直接截低 8 位 → 上下游长度对不上、静默挂死;
    //   现在拆成每段 ≤ 256 拍的几笔:每段一笔 AW(地址顺延 256 拍)、段尾自己出 WLAST、中间段的 B 在这里收掉(响应取最严重的),
    //   最后一段的 B 才给上游。RATIO 是 2 的幂、256 是它的倍数,所以段界正好落在宽拍的边界上。总拍数 ≤ 256 时只有一段,和以前一样。
    //   (Lean:formal/AivadoFormal/Resizer.lean 的 rzdSplit / rzd_split_*)
    localparam integer SEG_BEATS = 256;
    localparam [1:0] WA = 2'd0, WLATCH = 2'd1, WEMIT = 2'd2, WB = 2'd3;
    reg [1:0]          wr_state;
    reg [ID_WIDTH-1:0] w_id;
    reg [SUB_W-1:0]    w_sub;
    reg [S_DW-1:0]     w_data;
    reg [S_DW/8-1:0]   w_strb;
    reg                w_last_wide;
    reg  [31:0]         w_addr_base_q; reg w_aw_done;
    reg  [16:0]         w_rem;        // 本段起还剩的窄拍数(含本段)
    reg  [8:0]          w_cnt;        // 本段已发的窄拍数
    reg  [1:0]          w_bresp_acc;  // 已收的中间段 B 里最严重的
    wire [16:0] w_tot   = ({9'd0, s_awlen_i} + 17'd1) * RATIO;
    wire [8:0]  w_cur   = (w_rem > SEG_BEATS) ? 9'd256 : w_rem[8:0];
    wire        w_final = (w_rem <= SEG_BEATS);
    wire        w_seg_last = (w_cnt == w_cur - 9'd1);
    wire        w_b_hs  = m_bvalid_i && m_bready_o;

    always @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            wr_state <= WA; w_sub <= 0; w_last_wide <= 1'b0; w_id <= 0; w_data <= 0; w_strb <= 0;
            w_addr_base_q <= 0; w_aw_done <= 1'b0; w_rem <= 0; w_cnt <= 0; w_bresp_acc <= 2'b00;
        end else begin
            if (wr_state == WA || (wr_state == WB && w_b_hs && !w_final)) w_aw_done <= 1'b0;   // 新的一笔 / 下一段要重发 AW
            else if (m_awvalid_o && m_awready_i) w_aw_done <= 1'b1;
            case (wr_state)
            WA: if (s_awvalid_i && s_awready_o) begin
                    w_id <= s_awid_i; w_sub <= 0; w_cnt <= 0; w_bresp_acc <= 2'b00;
                    w_addr_base_q <= s_awaddr_i & ~((32'd1 << ALIGN_BITS) - 32'd1);
                    w_rem <= w_tot; wr_state <= WLATCH;
                end
            WLATCH: if (s_wvalid_i && s_wready_o) begin
                    w_data <= s_wdata_i; w_strb <= s_wstrb_i; w_last_wide <= s_wlast_i; w_sub <= 0; wr_state <= WEMIT;
                end
            WEMIT: if (m_wvalid_o && m_wready_i) begin
                    if (w_seg_last) begin w_sub <= 0; w_cnt <= 0; wr_state <= WB; end      // 段尾(也是宽拍尾)
                    else begin
                        w_cnt <= w_cnt + 1'b1;
                        if (w_sub == RATIO - 1) begin w_sub <= 0; wr_state <= WLATCH; end
                        else w_sub <= w_sub + 1'b1;
                    end
                end
            WB: if (w_b_hs) begin
                    if (w_final) wr_state <= WA;
                    else begin                                                               // 中间段:收掉 B,接着下一段
                        if (m_bresp_i > w_bresp_acc) w_bresp_acc <= m_bresp_i;
                        w_rem <= w_rem - SEG_BEATS;
                        w_addr_base_q <= w_addr_base_q + SEG_BEATS * M_BYTES;
                        wr_state <= WLATCH;
                    end
                end
            endcase
        end
    end
    assign s_awready_o = (wr_state == WA);
    assign s_wready_o = (wr_state == WLATCH);
    assign s_bid_o = w_id; assign s_bresp_o = (m_bresp_i > w_bresp_acc) ? m_bresp_i : w_bresp_acc;
    assign s_bvalid_o = (wr_state == WB) && w_final && m_bvalid_i;
    // FORCE_ID_HI:m_awid = {2'b11, w_id[1:0]}(arb 按 [3:2] 路由)。
    //   高位补 0 占满 ID_WIDTH:对 ID_WIDTH=4 即 {2'b11,w_id[1:0]}。默认透传 w_id。
    wire [ID_WIDTH-1:0] m_awid_w = (FORCE_ID_HI != 0)
        ? {{(ID_WIDTH-4){1'b0}}, 2'b11, w_id[1:0]} : w_id;
    assign m_awid_o = m_awid_w; assign m_awaddr_o = w_addr_base_q; assign m_awlen_o = w_cur[7:0] - 8'd1;
    assign m_awsize_o = M_AXSIZE[2:0]; assign m_awburst_o = 2'b01;
    assign m_awvalid_o = (wr_state == WLATCH || wr_state == WEMIT) && !w_aw_done;
    assign m_wdata_o = w_data[w_sub*M_DW +: M_DW];
    assign m_wstrb_o = w_strb[w_sub*M_BYTES +: M_BYTES];
    assign m_wvalid_o = (wr_state == WEMIT) && w_aw_done;
    // m_bready_o:最后一段跟上游走(WB & s_bready_i,与 g_pass 同语义),上游没 READY 时下游 B 保持,WB 态不退;中间段的 B 在这里收。
    //   不能在最后一段无条件收 B:上游若「看到 BVALID 的下一拍才给 BREADY」(mcif_wr_1w 就是这样,AXI 允许),
    //   s_bvalid_o 只亮一拍就会丢 B;数据 xbar 的写 ID 队列(16 深)靠 B 弹出 → 第 17 笔写永远发不出去 = 挂死。
    //   DRAM_DW=32 的导出工程(u_dma_wide 128→32 走本分支)跑 filter / chpool 会碰到;DRAM_DW=256 时 u_dma_wide 等宽直通,不经过这里。
    assign m_wlast_o = w_seg_last; assign m_bready_o = (wr_state == WB) && (!w_final || s_bready_i);

    // ---- READ(gather)----
    wire [16:0] r_tot = ({9'd0, s_arlen_i} + 17'd1) * RATIO;   // 窄侧总拍数,超过 256 时拆段(见写那边的说明)
    //--- 2.2 拆段提示(只有 $display,综合不出逻辑):以前这里报「长度截断 = 静默死锁」,现在拆成几段,只说一声 ---
    reg rsz_split_said_r = 1'b0;
    reg rsz_split_said_w = 1'b0;
    always @(posedge clk_i) begin
        if (s_arvalid_i && s_arready_o && r_tot > SEG_BEATS && !rsz_split_said_r) begin
            rsz_split_said_r <= 1'b1;
            $display("[RSZ] %m S%0d->M%0d(RATIO=%0d): 读 ARLEN=%0d 折成窄侧 %0d 拍 > 256,拆成 %0d 笔(每笔 ≤ 256 拍)",
                     S_DW, M_DW, RATIO, s_arlen_i, r_tot, (r_tot + 16'd255) / 16'd256);
        end
        if (s_awvalid_i && s_awready_o && w_tot > SEG_BEATS && !rsz_split_said_w) begin
            rsz_split_said_w <= 1'b1;
            $display("[RSZ] %m S%0d->M%0d(RATIO=%0d): 写 AWLEN=%0d 折成窄侧 %0d 拍 > 256,拆成 %0d 笔(每笔 ≤ 256 拍)",
                     S_DW, M_DW, RATIO, s_awlen_i, w_tot, (w_tot + 16'd255) / 16'd256);
        end
    end
    if (RD_PIPE == 0) begin : g_rd1
    //--- 2.3 读,RD_PIPE=0(g_rd1)---
    // ===== 严格单笔在途(1 深 skid):RA 收 1 笔 → RD 发+收全部 beat → 最后一段的 RLAST 回 RA =====
    //   拆段:一段的 RLAST 到了、后面还有 → 地址顺延 256 拍、再发一笔 AR;上游的 RLAST 只在最后一段的 RLAST 上给。
    localparam [0:0] RA = 1'd0, RD = 1'd1;
    reg                 rd_state;
    reg [ID_WIDTH-1:0]  r_id;
    reg [SUB_W-1:0]     r_sub;
    reg [S_DW-M_DW-1:0] r_lo;
    reg [31:0] r_araddr_q; reg r_ar_done;
    reg  [16:0]         r_rem;       // 本段起还剩的窄拍数(含本段)
    reg  [S_DW-1:0]     rout_data;
    reg  [ID_WIDTH-1:0] rout_id;
    reg  [1:0]          rout_resp;   // 这一拍宽响应的 RRESP = 拼它的几拍窄响应里最严重的
    reg  [1:0]          r_resp_acc;  // 已收的前几拍窄响应里最严重的
    reg                 rout_last;
    reg                 rout_vld;
    wire                r_final = (r_rem <= SEG_BEATS);
    wire                rd_take = m_rvalid_i && m_rready_o;
    wire                wide_complete = rd_take && (r_sub == RATIO - 1);
    wire                rout_drain = s_rvalid_o && s_rready_i;
    wire                rout_loadable = !rout_vld || rout_drain;
    assign m_rready_o = (rd_state == RD) && (r_sub != RATIO - 1 || rout_loadable);
    always @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            rd_state <= RA; r_sub <= 0; r_id <= 0; r_lo <= 0;
            r_ar_done <= 1'b0; r_araddr_q <= 0; r_rem <= 0;
            rout_data <= 0; rout_id <= 0; rout_last <= 1'b0; rout_vld <= 1'b0; rout_resp <= 2'b00; r_resp_acc <= 2'b00;
        end else begin
            if (rout_drain && !(wide_complete && rout_loadable)) rout_vld <= 1'b0;
            case (rd_state)
            RA: if (s_arvalid_i && s_arready_o) begin
                    r_id <= s_arid_i; r_araddr_q <= s_araddr_i & ~((32'd1 << ALIGN_BITS) - 32'd1);
                    r_rem <= r_tot; r_sub <= 0; r_ar_done <= 1'b0; rd_state <= RD;
                end
            RD: begin
                    if (m_arvalid_o && m_arready_i) r_ar_done <= 1'b1;
                    if (rd_take) begin
                        if (r_sub != RATIO - 1) begin r_lo[r_sub*M_DW +: M_DW] <= m_rdata_i; r_sub <= r_sub + 1'b1;
                            if (m_rresp_i > r_resp_acc) r_resp_acc <= m_rresp_i; end
                        else begin
                            rout_data <= {m_rdata_i, r_lo}; rout_id <= r_id; rout_last <= m_rlast_i && r_final;
                            rout_resp <= (m_rresp_i > r_resp_acc) ? m_rresp_i : r_resp_acc; r_resp_acc <= 2'b00;
                            rout_vld <= 1'b1; r_sub <= 0;
                            if (m_rlast_i) begin
                                if (r_final) rd_state <= RA;
                                else begin                                                     // 中间段收完:发下一段
                                    r_rem <= r_rem - SEG_BEATS;
                                    r_araddr_q <= r_araddr_q + SEG_BEATS * M_BYTES;
                                    r_ar_done <= 1'b0;
                                end
                            end
                        end
                    end
                end
            endcase
        end
    end
    assign s_arready_o = (rd_state == RA) && !rout_vld;
    // FORCE_ID_HI:m_arid = {2'b11, r_id[1:0]}(读 ID 高 2 位强制 11)。
    wire [ID_WIDTH-1:0] m_arid_w = (FORCE_ID_HI != 0)
        ? {{(ID_WIDTH-4){1'b0}}, 2'b11, r_id[1:0]} : r_id;
    wire [8:0] r_cur = (r_rem > SEG_BEATS) ? 9'd256 : r_rem[8:0];
    assign m_arid_o = m_arid_w; assign m_araddr_o = r_araddr_q; assign m_arlen_o = r_cur[7:0] - 8'd1;
    assign m_arsize_o = M_AXSIZE[2:0]; assign m_arburst_o = 2'b01;
    assign m_arvalid_o = (rd_state == RD) && !r_ar_done;
    // s_rresp_o = 拼这一拍的几拍窄响应里最严重的(下游的读错误不丢)。
    assign s_rid_o = rout_id; assign s_rdata_o = rout_data; assign s_rresp_o = rout_resp;
    assign s_rlast_o = rout_last; assign s_rvalid_o = rout_vld;

    // DBG_PROBE:u_dma_wide 下采读通道状态(是否卡在 RD 抓着响应不放)
    if (DBG_PROBE != 0) begin : g_dbg
        `ACC_DBG_PROBE wire        dbg_rsz_rdstate  = rd_state;   // 0=RA(空闲收AR) 1=RD(抓burst)
        `ACC_DBG_PROBE wire        dbg_rsz_routvld  = rout_vld;    // 输出skid有响应挂着
        `ACC_DBG_PROBE wire        dbg_rsz_ardone   = r_ar_done;   // 本笔 AR 已发给DDR
        `ACC_DBG_PROBE wire        dbg_rsz_sarready = s_arready_o;  // 还能不能收新AR(=0则挡住上游)
        `ACC_DBG_PROBE wire [ID_WIDTH-1:0] dbg_rsz_mrid = m_rid_i;  // DDR回来的RID
        `ACC_DBG_PROBE wire        dbg_rsz_mrvalid  = m_rvalid_i;
        `ACC_DBG_PROBE wire        dbg_rsz_mrready  = m_rready_o;
    end

    end else begin : g_rd2
    //--- 2.4 读,RD_PIPE=1(g_rd2)---
    //   三个指针:arp_wr(已收)、arp_issue(已发给下游)、arp_rd(已收完数据),都多 1 位用来判满。
    // ===== 多深流水(ARP_DEPTH):AR 收/发与数据装配解耦 → 下游同时挂多笔 → 取数往返重叠 =====
    //   拆段:队列里存窄侧总拍数;发的那一侧一笔可以分几段发(iss_off = 这一笔已经发出去的窄拍数),全部发完才挪 arp_issue;
    //   收的那一侧按拍数数(rd_cnt),一笔的拍数收够才算完成、才给上游 RLAST(下游每段各回一个 RLAST,不再看它)。
    localparam ARP_DEPTH = 4, ARP_PTR_W = 2;  // 4deep_auton:2→4 深读流水(u_rsz_out 随 RD_PIPE=1 生效)
    reg  [31:0]          arp_addr [0:ARP_DEPTH-1];
    reg  [16:0]          arp_tot  [0:ARP_DEPTH-1];   // 这一笔的窄侧总拍数
    reg  [ID_WIDTH-1:0]  arp_id   [0:ARP_DEPTH-1];
    reg  [ARP_PTR_W:0]   arp_wr, arp_issue, arp_rd;
    reg  [16:0]          iss_off;                    // arp_issue 那一笔已经发出去的窄拍数
    reg  [16:0]          rd_cnt;                     // arp_rd 那一笔已经收到的窄拍数
    wire                 arp_full = (arp_wr[ARP_PTR_W] != arp_rd[ARP_PTR_W]) && (arp_wr[ARP_PTR_W-1:0] == arp_rd[ARP_PTR_W-1:0]);
    wire                 arp_push = s_arvalid_i && s_arready_o;
    wire                 arp_unissued = (arp_issue != arp_wr);      // 有已收未发完的 AR
    wire                 arp_inflight = (arp_rd  != arp_issue) || (iss_off != 17'd0);   // 有已发未完成的读(期待数据)
    wire [16:0]          iss_left = arp_tot[arp_issue[ARP_PTR_W-1:0]] - iss_off;
    wire [8:0]           iss_cur  = (iss_left > SEG_BEATS) ? 9'd256 : iss_left[8:0];
    reg  [SUB_W-1:0]     r_sub;
    reg  [S_DW-M_DW-1:0] r_lo;
    reg  [S_DW-1:0]      rout_data;
    reg  [ID_WIDTH-1:0]  rout_id;
    reg  [1:0]           rout_resp;                                 // 同上一支
    reg  [1:0]           r_resp_acc;
    reg                  rout_last;
    reg                  rout_vld;
    wire                 rd_take = m_rvalid_i && m_rready_o;
    wire                 wide_complete = rd_take && (r_sub == RATIO - 1);
    wire                 rd_last_beat = (rd_cnt == arp_tot[arp_rd[ARP_PTR_W-1:0]] - 17'd1);
    wire                 rd_complete = wide_complete && rd_last_beat;  // 该读最后一窄拍被取走
    wire                 rout_drain = s_rvalid_o && s_rready_i;
    wire                 rout_loadable = !rout_vld || rout_drain;
    assign m_rready_o = arp_inflight && (r_sub != RATIO - 1 || rout_loadable);
    always @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            arp_wr <= 0; arp_issue <= 0; arp_rd <= 0; iss_off <= 0; rd_cnt <= 0;
            r_sub <= 0; r_lo <= 0; rout_data <= 0; rout_id <= 0; rout_last <= 1'b0; rout_vld <= 1'b0; rout_resp <= 2'b00; r_resp_acc <= 2'b00;
        end else begin
            if (arp_push) begin
                arp_addr[arp_wr[ARP_PTR_W-1:0]] <= s_araddr_i & ~((32'd1 << ALIGN_BITS) - 32'd1);
                arp_tot [arp_wr[ARP_PTR_W-1:0]] <= r_tot;
                arp_id  [arp_wr[ARP_PTR_W-1:0]] <= s_arid_i;
                arp_wr <= arp_wr + 1'b1;
            end
            if (arp_unissued && m_arready_i) begin                         // 发下游 AR(一段)
                if (iss_left <= SEG_BEATS) begin arp_issue <= arp_issue + 1'b1; iss_off <= 17'd0; end
                else iss_off <= iss_off + SEG_BEATS;
            end
            if (rout_drain && !(wide_complete && rout_loadable)) rout_vld <= 1'b0;
            if (rd_take) begin
                rd_cnt <= rd_last_beat ? 17'd0 : rd_cnt + 1'b1;
                if (r_sub != RATIO - 1) begin r_lo[r_sub*M_DW +: M_DW] <= m_rdata_i; r_sub <= r_sub + 1'b1;
                            if (m_rresp_i > r_resp_acc) r_resp_acc <= m_rresp_i; end
                else begin
                    // 还给上游的 RID 取 AR 队列里这一笔自己的 ID(下游一律用同一个 ID,见下面 m_arid_w)
                    rout_data <= {m_rdata_i, r_lo}; rout_id <= arp_id[arp_rd[ARP_PTR_W-1:0]]; rout_last <= rd_last_beat;
                    rout_resp <= (m_rresp_i > r_resp_acc) ? m_rresp_i : r_resp_acc; r_resp_acc <= 2'b00;
                    rout_vld <= 1'b1; r_sub <= 0;
                end
            end
            if (rd_complete) arp_rd <= arp_rd + 1'b1;   // 读完成,释放 FIFO 槽
        end
    end
    assign s_arready_o = !arp_full;
    // 下游的读一律用同一个 ID(Lean chunks_interleave_mix):宽拍是按「下游回来的次序」
    //   一个 r_sub / r_lo 拼的,完成也按次序数 arp_rd;下游若把不同 ID 的读数据交错回来(AXI4 允许),两笔读的窄拍
    //   就拼进同一个宽拍。同一个 ID 的读,AXI 要求按发出次序、不交错地回,于是拼装和 arp_rd 的假设都成立;
    //   上游的 ID 存在 AR 队列里,按 arp_rd 还回去。代价是下游不能再按 ID 乱序调度这几笔读(交付 bit 的 DDR 侧本来也按序回)。
    wire [ID_WIDTH-1:0] m_arid_w = (FORCE_ID_HI != 0)
        ? {{(ID_WIDTH-4){1'b0}}, 2'b11, 2'b00} : {ID_WIDTH{1'b0}};
    assign m_arid_o = m_arid_w;
    assign m_araddr_o = arp_addr[arp_issue[ARP_PTR_W-1:0]] + iss_off * M_BYTES;
    assign m_arlen_o = iss_cur[7:0] - 8'd1;
    assign m_arsize_o = M_AXSIZE[2:0]; assign m_arburst_o = 2'b01;
    assign m_arvalid_o = arp_unissued;
    // s_rresp_o = 拼这一拍的几拍窄响应里最严重的(下游的读错误不丢)。
    assign s_rid_o = rout_id; assign s_rdata_o = rout_data; assign s_rresp_o = rout_resp;
    assign s_rlast_o = rout_last; assign s_rvalid_o = rout_vld;
    end

end else begin : g_up
    //=== 3. g_up 升宽(S_DW < M_DW)= 窄→宽,降宽逻辑的镜像 ===
    // 用途:RISC-V core 侧 32-bit master(取指/访存/jtag,经 32-bit arb 合流后)接入
    //   可配宽度 DRAM(DRAM_DW∈{64,128,256})。窄 master 看到的仍是 32-bit AXI,本件把
    //   RATIO 个窄 beat 打包成 1 个宽 beat 写 DRAM,把 1 个宽 beat 拆成 RATIO 个窄 beat 喂回。
    //   注意:窄突发的起始地址未必对齐到宽 beat 边界。本件按 AXI 标准做"窄-in-宽"的
    //   部分宽 beat:用 wstrb 选通有效的那 RATIO 子格;读侧按窄地址的子格偏移取片。
    localparam integer RATIO        = M_DW / S_DW;       // 每宽 beat 含多少窄 beat
    localparam integer SUB_W        = (RATIO < 2) ? 1 : $clog2(RATIO);
    localparam integer S_BYTES      = S_DW / 8;
    localparam integer ALIGN_BITS_M = $clog2(M_DW / 8);  // 宽 beat 的字节对齐位数

    //--- 3.1 写:WA(收 AW)→ WACC(攒窄拍)→ WEMIT(吐一个宽拍)→ WACC 或 WB(等 B)→ WA ---
    //---- WRITE:收窄 W beat,按子格累积成宽 beat,凑满 RATIO 或遇 WLAST 即吐宽 beat ----
    // 窄突发长度 narrow=s_awlen;宽突发长度 = ceil 到宽 beat 数 - 1。起始子格 = 窄起址落在宽 beat 内的偏移。
    localparam [1:0] WA = 2'd0, WACC = 2'd1, WEMIT = 2'd2, WB = 2'd3;
    reg [1:0]          wr_state;
    reg [ID_WIDTH-1:0] w_id;
    reg [SUB_W-1:0]    w_sub;          // 当前宽 beat 内已填到第几个窄子格
    reg [M_DW-1:0]     w_data;
    reg [M_DW/8-1:0]   w_strb;
    reg                w_last_narrow;  // 已收的窄 W 是窄突发的最后一拍
    reg  [31:0]         w_awaddr_q; reg w_aw_done;
    reg [7:0] w_awlen_wide_q;  // 锁存的宽 AWLEN(与读侧 r_arlen_wide_q 一样)。不能直连组合的
                                        //   w_awlen_wide:AW 握手后上游可撤走 / 复用 s_awlen_i,下游会收到
                                        //   错的长度;只认 WLAST 的仿真 DRAM 看不出来,MIG 按 AWLEN 收拍 → W 通道失步死锁。
    // 宽突发 beat 数 = ceil((start_sub + (narrow_len+1)) / RATIO) - 1
    wire [15:0]      w_total_narrow = {8'd0, s_awlen_i} + 16'd1;
    wire [SUB_W-1:0] w_start_sub_w = s_awaddr_i[ALIGN_BITS_M-1 : ALIGN_BITS_M-SUB_W];
    wire [15:0]      w_wide_beats = (w_total_narrow + {{(16-SUB_W){1'b0}}, w_start_sub_w} + RATIO[15:0] - 16'd1) >> SUB_W;
    wire [7:0]       w_awlen_wide = w_wide_beats[7:0] - 8'd1;
    wire [SUB_W-1:0] SUB_MAX = RATIO[SUB_W-1:0] - 1'b1;  // = RATIO-1, 宽度匹配

    always @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            wr_state <= WA; w_sub <= 0; w_last_narrow <= 1'b0; w_id <= 0;
            w_data <= 0; w_strb <= 0; w_awaddr_q <= 0; w_awlen_wide_q <= 0; w_aw_done <= 1'b0;
        end else begin
            if (wr_state == WA) w_aw_done <= 1'b0;
            else if (m_awvalid_o && m_awready_i) w_aw_done <= 1'b1;
            case (wr_state)
            WA: if (s_awvalid_i && s_awready_o) begin
                    w_id <= s_awid_i;
                    w_awaddr_q <= s_awaddr_i & ~((32'd1 << ALIGN_BITS_M) - 32'd1);  // 对齐到宽 beat
                    w_awlen_wide_q <= w_awlen_wide;  // 在 AW 有效的这一拍锁存宽长度
                    w_sub <= w_start_sub_w;
                    w_data <= 0; w_strb <= 0; wr_state <= WACC;
                end
            WACC: if (s_wvalid_i && s_wready_o) begin
                    w_data[w_sub*S_DW +: S_DW] <= s_wdata_i;        // 填当前子格
                    w_strb[w_sub*S_BYTES +: S_BYTES] <= s_wstrb_i;
                    w_last_narrow <= s_wlast_i;
                    if ((w_sub == SUB_MAX) || s_wlast_i) wr_state <= WEMIT;  // 宽 beat 满 或 突发结束
                    else w_sub <= w_sub + 1'b1;
                end
            WEMIT: if (m_wvalid_o && m_wready_i) begin
                    if (w_last_narrow) begin w_sub <= 0; wr_state <= WB; end
                    else begin w_data <= 0; w_strb <= 0; w_sub <= 0; wr_state <= WACC; end
                end
            WB: if (m_bvalid_i && m_bready_o) wr_state <= WA;
            endcase
        end
    end
    assign s_awready_o = (wr_state == WA);
    assign s_wready_o = (wr_state == WACC);
    assign s_bid_o = w_id; assign s_bresp_o = m_bresp_i; assign s_bvalid_o = (wr_state == WB) && m_bvalid_i;
    assign m_awid_o = w_id; assign m_awaddr_o = w_awaddr_q; assign m_awlen_o = w_awlen_wide_q;
    assign m_awsize_o = M_AXSIZE[2:0]; assign m_awburst_o = 2'b01;
    assign m_awvalid_o = (wr_state == WACC || wr_state == WEMIT) && !w_aw_done;
    assign m_wdata_o = w_data; assign m_wstrb_o = w_strb;   // 部分宽 beat 靠 strb 选通
    assign m_wvalid_o = (wr_state == WEMIT) && w_aw_done;
    // 同 g_down 写侧:B 握手跟上游 s_bready_i 走(见 2.1 处说明)。
    assign m_wlast_o = (wr_state == WEMIT) && w_last_narrow; assign m_bready_o = (wr_state == WB) && s_bready_i;

    //--- 3.2 读:AR 描述符队列 → 按序发宽 AR → 收宽拍锁存、按子格逐拍吐窄拍 ---
    //   ① 吐当前宽拍最后一个子格(或窄突发最后一拍)的同一拍就收下一个宽拍 → RATIO 拍一个宽拍,窄侧满速
    //      (先锁存再吐要 RATIO+1 拍一个宽拍)。
    //      【所有升宽实例都生效】(含 SoC 的 u_cpu_upsizer)。
    //   ② UP_RD_PIPE=1 时 AR 收下即入队(最多 UQ_MAX=4 笔),不等上一笔的数据吐完 → 多笔在途,往返重叠。
    //      只收与队里在途各笔【同 ID】的 AR:AXI 只保证同 ID 的读按序返回,而本件按收下的次序吐数据
    //      (s_rid_o 取队头锁存的 ID);不同 ID 等队列排空再收。
    //   为什么要②:Tout 8 的矩阵口 128 位 < DRAM 256 位,u_dma_wide 走这条路,单笔在途时 GPT-2 解码比 16×16 慢 2.2 倍
    //   (docs/DSE-逐算子标定.md §1.7)。UP_RD_PIPE=0 时一次只有一笔(UQ_MAX=1),只有①。
    localparam integer UQ_MAX   = (UP_RD_PIPE != 0) ? 4 : 1;  // 最多几笔在途
    localparam integer UQ_DEPTH = (UP_RD_PIPE != 0) ? 4 : 2;  // 队列深度(2 的幂,≥ UQ_MAX)
    localparam integer UQ_PW    = (UQ_DEPTH == 4) ? 2 : 1;    // 指针位宽(自然回绕)
    reg  [ID_WIDTH-1:0] uq_id   [0:UQ_DEPTH-1];
    reg  [31:0]         uq_addr [0:UQ_DEPTH-1];                                // 已对齐到宽拍
    reg  [7:0]          uq_wlen [0:UQ_DEPTH-1];                                // 宽 ARLEN
    reg  [7:0]          uq_nlen [0:UQ_DEPTH-1];                                // 窄突发长度 - 1
    reg  [SUB_W-1:0]    uq_sub0 [0:UQ_DEPTH-1];                                // 起始子格
    reg  [UQ_PW-1:0]    uq_wp, uq_ip, uq_rp;                                   // 入队 / 下一笔要发的 / 队头(正在吐的)
    reg  [2:0]          uq_cnt;                                                // 队里的笔数(收下、还没吐完)
    reg  [2:0]          uq_icnt;                                               // 其中已发出下游 AR 的笔数
    reg  [SUB_W-1:0]    r_sub;                                                 // 下一个要吐的窄拍在宽拍里的子格
    reg  [M_DW-1:0]     r_data;                                                // 锁存的宽拍
    reg  [1:0]          r_data_resp;                                           // 锁存的那一拍宽响应的 RRESP
    reg                 r_data_vld;                                            // 锁存有效
    reg  [7:0]          r_narrow_cnt;                                          // 队头这一笔已吐的窄拍数
    wire [15:0]         r_total_narrow = {8'd0, s_arlen_i} + 16'd1;
    wire [SUB_W-1:0]    r_start_sub_w = s_araddr_i[ALIGN_BITS_M-1 : ALIGN_BITS_M-SUB_W];
    wire [15:0]         r_wide_beats = (r_total_narrow + {{(16-SUB_W){1'b0}}, r_start_sub_w} + RATIO[15:0] - 16'd1) >> SUB_W;
    wire [7:0]          r_arlen_wide = r_wide_beats[7:0] - 8'd1;
    wire [SUB_W-1:0]    R_SUB_MAX = RATIO[SUB_W-1:0] - 1'b1;
    wire [UQ_PW-1:0]    uq_rp1 = uq_rp + 1'b1;
    wire                s_ar_hs = s_arvalid_i && s_arready_o;
    wire                m_ar_hs = m_arvalid_o && m_arready_i;
    wire                r_narrow_last = (r_narrow_cnt == uq_nlen[uq_rp]);      // 队头这一笔的最后一个窄拍
    wire                r_emit = s_rvalid_o && s_rready_i;                     // 窄拍被上游取走
    wire                r_sub_top = (r_sub == R_SUB_MAX);                      // 宽拍里最后一个子格
    wire                r_beat_done = r_emit && (r_sub_top || r_narrow_last);  // 当前宽拍这一拍用完
    wire                r_pop = r_emit && r_narrow_last;                       // 队头这一笔吐完

    always @(posedge clk_i or posedge rst_i) begin
        if (rst_i) begin
            uq_wp <= 0; uq_ip <= 0; uq_rp <= 0; uq_cnt <= 0; uq_icnt <= 0;
            r_sub <= 0; r_data <= 0; r_data_vld <= 1'b0; r_narrow_cnt <= 0; r_data_resp <= 2'b00;
        end else begin
            // 入队
            if (s_ar_hs) begin
                uq_id  [uq_wp] <= s_arid_i;
                uq_addr[uq_wp] <= s_araddr_i & ~((32'd1 << ALIGN_BITS_M) - 32'd1);
                uq_wlen[uq_wp] <= r_arlen_wide;
                uq_nlen[uq_wp] <= s_arlen_i;
                uq_sub0[uq_wp] <= r_start_sub_w;
                uq_wp <= uq_wp + 1'b1;
            end
            // 发下游 AR(按入队次序)
            if (m_ar_hs) uq_ip <= uq_ip + 1'b1;
            uq_cnt  <= uq_cnt  + (s_ar_hs ? 3'd1 : 3'd0) - (r_pop ? 3'd1 : 3'd0);
            uq_icnt <= uq_icnt + (m_ar_hs ? 3'd1 : 3'd0) - (r_pop ? 3'd1 : 3'd0);
            // 吐窄拍:推进子格 / 计数;队头吐完就出队,子格换成下一笔的起始子格
            if (r_pop) begin
                uq_rp <= uq_rp1; r_narrow_cnt <= 0;
                if (uq_cnt > 3'd1)  r_sub <= uq_sub0[uq_rp1];
                else if (s_ar_hs)   r_sub <= r_start_sub_w;    // 唯一一笔出队的同一拍正好收下一笔
            end else begin
                if (s_ar_hs && uq_cnt == 3'd0) begin r_sub <= r_start_sub_w; r_narrow_cnt <= 0; end
                if (r_emit) begin
                    r_narrow_cnt <= r_narrow_cnt + 8'd1;
                    r_sub <= r_sub_top ? {SUB_W{1'b0}} : (r_sub + 1'b1);
                end
            end
            // 宽拍锁存:当前宽拍用完的同一拍就能收下一个
            if (m_rvalid_i && m_rready_o) begin
                r_data <= m_rdata_i; r_data_resp <= m_rresp_i; r_data_vld <= 1'b1;
            end else if (r_beat_done) begin
                r_data_vld <= 1'b0;
            end
        end
    end
    // 有已发出的读、而且锁存空着或者这一拍正好用完,才收宽拍。
    assign m_rready_o  = (uq_icnt != 3'd0) && (!r_data_vld || r_beat_done);
    assign s_arready_o = (uq_cnt < UQ_MAX) && ((uq_cnt == 3'd0) || (s_arid_i == uq_id[uq_rp]));
`ifdef RSZ_RDBG
    // 读通道探针(g_up):打每笔窄读的 arlen→宽 arlen 换算 + 卡住时的状态快照。
    reg rdbg_en; initial rdbg_en=$test$plusargs("RSZ_RDBG");
    reg [31:0] rdbg_stuck;
    always @(posedge clk_i) if (rdbg_en) begin
        if (s_ar_hs)
            $display("[RSZ_RD %m] AR: 窄arlen=%0d addr=0x%08x → 宽arlen=%0d 起始子格=%0d 队里 %0d 笔 t=%0t",
                     s_arlen_i, s_araddr_i, r_arlen_wide, r_start_sub_w, uq_cnt, $time);
        if (uq_cnt != 0 && !r_emit) rdbg_stuck <= rdbg_stuck + 1; else rdbg_stuck <= 0;
        if (rdbg_stuck == 5000)
            $display("[RSZ_RD %m] ★★卡住! 队里 %0d 笔(已发 %0d) narrow_cnt=%0d sub=%0d r_data_vld=%0d m_rvalid=%0d m_rready=%0d m_arvalid=%0d s_rvalid=%0d s_rready=%0d t=%0t",
                     uq_cnt, uq_icnt, r_narrow_cnt, r_sub, r_data_vld, m_rvalid_i, m_rready_o, m_arvalid_o, s_rvalid_o, s_rready_i, $time);
    end
`endif
    assign m_arid_o = uq_id[uq_ip]; assign m_araddr_o = uq_addr[uq_ip]; assign m_arlen_o = uq_wlen[uq_ip];
    assign m_arsize_o = M_AXSIZE[2:0]; assign m_arburst_o = 2'b01;
    assign m_arvalid_o = (uq_icnt != uq_cnt);          // 还有收下而没发出去的
    assign s_rid_o = uq_id[uq_rp];
    assign s_rdata_o = r_data[r_sub*S_DW +: S_DW];      // 当前子格
    // 每一拍窄响应都带它所在那一拍宽响应的 RRESP。
    assign s_rresp_o = r_data_resp; assign s_rlast_o = r_narrow_last;
    assign s_rvalid_o = r_data_vld;
end
endgenerate

endmodule
