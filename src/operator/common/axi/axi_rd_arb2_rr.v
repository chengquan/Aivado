//=================================================================
// axi_rd_arb2_rr —— 两个只读主口合用一条宽读通路(平台的 512 位读口 dmax_*,ACC_RD512)的仲裁器:按突发轮流。
//   用在平铺顶层 aivado_acc_flat.v:MX 算子(ACC_MX_RD512,主口 0)和矩阵组 GEMM 的宽装载(ACC_GEMM_WT_RD512,主口 1)
//   同时编进来时两家共用 dmax_*。只有一家编进来时不例化本模块,那一家直接接 dmax_*(交付的 MX bit 就是这样,网表不变)。
//
//   AR:每个突发仲裁一次。两家都要时给上一次没拿到的那家(轮流);只有一家要就给它。
//     下游的 ARVALID 一拉起就锁住这次的主,直到握手(AXI 要求 VALID 拉起后地址不变、不撤)。
//     所以一家一直在发时另一家最多等一个突发:等待上界见 formal/AivadoFormal/Arb2Rr.lean 的 rr_wait_one,
//     对拍台 formal/cosim/tb_arb2_rr.v 的监视器逐拍查。
//   R:下游按 AR 的次序回数(axi_rd_2path 按次序 FIFO 出数、RID 恒 0)。每收下一个 AR 把主号压进次序 FIFO,
//     R 通道按队头的主号选路,带 RLAST 的那一拍弹出 —— 每家收到的就是自己的突发、按自己发的次序。不看 RID。
//   次序 FIFO 满(在途突发 = 2^ORD_W)时不放行 AR。
//
//   两家各自的读 DMA 都要满足下游(axi_rd_2path)的约定:地址按 64 字节对齐、不跨 4 KB(MX 的读 DMA 自己保证,
//   GEMM 的读口 2 在 matrix_mcif 里过了 axi_rd_4kb_split)。
//=================================================================
`timescale 1ns/1ps
module axi_rd_arb2_rr #(
     parameter integer IDW   = 4      // ID 位宽(两家、下游相同;下游回的 RID 不用)
    ,parameter integer DW    = 512    // 数据位宽
    ,parameter integer ORD_W = 4      // 次序 FIFO 深度 = 2^ORD_W(同时在途的突发数上限)
)(
     input              clk
    ,input              rst_n
    // ---- 主口 0(MX)----
    ,input  [IDW-1:0]   s0_arid      // 读地址:ID(原样给下游)
    ,input  [31:0]      s0_araddr    // 读地址:首拍地址
    ,input  [7:0]       s0_arlen     // 读地址:拍数 - 1
    ,input              s0_arvalid   // 读地址:有效
    ,output             s0_arready   // 读地址:就绪
    ,output [DW-1:0]    s0_rdata     // 读数据:数据
    ,output [1:0]       s0_rresp     // 读数据:响应码
    ,output             s0_rlast     // 读数据:末拍
    ,output             s0_rvalid    // 读数据:有效
    ,input              s0_rready    // 读数据:就绪
    // ---- 主口 1(GEMM 宽装载)----
    ,input  [IDW-1:0]   s1_arid
    ,input  [31:0]      s1_araddr
    ,input  [7:0]       s1_arlen
    ,input              s1_arvalid
    ,output             s1_arready
    ,output [DW-1:0]    s1_rdata
    ,output [1:0]       s1_rresp
    ,output             s1_rlast
    ,output             s1_rvalid
    ,input              s1_rready
    // ---- 下游(平台的宽读口)----
    ,output [IDW-1:0]   m_arid
    ,output [31:0]      m_araddr
    ,output [7:0]       m_arlen
    ,output             m_arvalid
    ,input              m_arready
    ,input  [DW-1:0]    m_rdata
    ,input  [1:0]       m_rresp
    ,input              m_rlast
    ,input              m_rvalid
    ,output             m_rready
);

localparam integer DEPTH = 1 << ORD_W;

//=== 1. AR:按突发轮流 ===========================================================
reg  last;            // 上一个被收下的突发是谁的
reg  lock_v;          // 下游 ARVALID 已经拉起、还没握手:主锁住
reg  lock_g;          // 锁住的主
reg  [ORD_W:0] cnt;   // 次序 FIFO 里的项数(= 在途突发数)
wire full  = (cnt == DEPTH);
wire both  = s0_arvalid & s1_arvalid;
wire pick  = lock_v ? lock_g : (both ? ~last : s1_arvalid);   // 这一拍给谁
wire req   = pick ? s1_arvalid : s0_arvalid;
assign m_arvalid  = req & ~full;
assign m_arid     = pick ? s1_arid   : s0_arid;
assign m_araddr   = pick ? s1_araddr : s0_araddr;
assign m_arlen    = pick ? s1_arlen  : s0_arlen;
assign s0_arready = ~pick & ~full & m_arready;
assign s1_arready =  pick & ~full & m_arready;
wire ar_hs = m_arvalid & m_arready;

always @(posedge clk or negedge rst_n)
    if (!rst_n) begin
        last <= 1'b1; lock_v <= 1'b0; lock_g <= 1'b0;
    end else if (ar_hs) begin
        last <= pick; lock_v <= 1'b0;
    end else if (m_arvalid) begin
        lock_v <= 1'b1; lock_g <= pick;
    end

//=== 2. 次序 FIFO:每个收下的突发记一个主号 ======================================
reg  [DEPTH-1:0] ord;          // 主号
reg  [ORD_W-1:0] wp, rp;
wire head  = ord[rp];
wire r_hs  = m_rvalid & m_rready;
wire r_end = r_hs & m_rlast;
always @(posedge clk or negedge rst_n)
    if (!rst_n) begin
        wp <= {ORD_W{1'b0}}; rp <= {ORD_W{1'b0}}; cnt <= {(ORD_W+1){1'b0}};
    end else begin
        if (ar_hs)  wp <= wp + 1'b1;
        if (r_end)  rp <= rp + 1'b1;
        case ({ar_hs, r_end})
            2'b10:   cnt <= cnt + 1'b1;
            2'b01:   cnt <= cnt - 1'b1;
            default: cnt <= cnt;
        endcase
    end
always @(posedge clk) if (ar_hs) ord[wp] <= pick;

//=== 3. R:按队头选路 ============================================================
//   cnt = 0 时下游不该有 R(没有在途突发),这时 RREADY 给 0、两边 RVALID 都是 0。
wire r_ok = (cnt != 0);
assign s0_rdata  = m_rdata;          assign s1_rdata  = m_rdata;
assign s0_rresp  = m_rresp;          assign s1_rresp  = m_rresp;
assign s0_rlast  = m_rlast;          assign s1_rlast  = m_rlast;
assign s0_rvalid = m_rvalid & r_ok & ~head;
assign s1_rvalid = m_rvalid & r_ok &  head;
assign m_rready  = r_ok & (head ? s1_rready : s0_rready);

endmodule
