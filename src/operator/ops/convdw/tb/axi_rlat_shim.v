//=================================================================
// axi_rlat_shim -- 只给仿真用:在 DUT 的 M_AXI 和 dram128 之间插入【读地址相位延迟】。
//
// 为什么需要:dram128 是零延迟行为模型,读请求当拍就回数据。而融合模式下
//   **conv 和 dw 两个主口是同时在读的**(dw 先取权重+参数,那段时间 cfg_ready=0、stream_rdy=0,
//   conv 也在取自己的参数/权重/激活)—— 两者要在 u_op_xbar 上被仲裁。
//   零延迟时这个仲裁几乎不会交错,等于没验;真实 DDR 有几十拍延迟,交错才会真的发生。
//   dw_engine.v 里记的量级:「RLAT=0 时 427 拍、RLAT=60 时 1497 拍」。
//
// 模型:一次只接一笔读(dram128 本身也是一次一笔),AR 收下后等 RLAT 拍再转给 DRAM,
//   R 原样穿过。写通道整条直通(融合省掉的正是写,写侧不是这轮的风险点)。
//   这不是精确的 DDR 模型 —— 目的只是把「两个主口的读在时间上真的交错起来」。
//=================================================================
module axi_rlat_shim #(
     parameter ID_W = 4  // AXI ID 位宽
    ,parameter DW   = 256  // 读数据位宽
    ,parameter RLAT = 60  // AR 握手后第 RLAT+1 拍才转发给 DRAM
)(
     input clk  // 时钟
    ,input              rst_n      // 复位,低有效
    // ---- 从口:接 DUT 的 M_AXI ----
    ,input  [ID_W-1:0]  s_arid     // 读地址通道:事务 ID
    ,input  [31:0]      s_araddr   // 读地址通道:首拍地址
    ,input  [7:0]       s_arlen    // 读地址通道:突发拍数 - 1
    ,input              s_arvalid  // 读地址通道:有效
    ,output             s_arready  // 只在空闲态为 1:一次只接一笔读
    ,output [ID_W-1:0]  s_rid      // 读数据通道:事务 ID
    ,output [DW-1:0]    s_rdata  // R 通道整组组合直通 m_r*
    ,output [1:0]       s_rresp    // 读数据通道:响应码
    ,output             s_rlast    // 读数据通道:突发的最后一拍
    ,output             s_rvalid   // 读数据通道:有效
    ,input              s_rready   // 读数据通道:就绪
    // ---- 主口:接 dram128 ----
    ,output [ID_W-1:0]  m_arid  // AR 收下时锁存
    ,output [31:0]      m_araddr  // AR 收下时锁存
    ,output [7:0]       m_arlen  // AR 收下时锁存
    ,output             m_arvalid  // 等满延迟后拉高,保持到 m_arready
    ,input              m_arready  // 读地址通道:就绪
    ,input  [ID_W-1:0]  m_rid      // 读数据通道:事务 ID
    ,input  [DW-1:0]    m_rdata    // 读数据通道:数据
    ,input  [1:0]       m_rresp    // 读数据通道:响应码
    ,input              m_rlast    // 读数据通道:突发的最后一拍
    ,input              m_rvalid   // 读数据通道:有效
    ,output             m_rready  // 直通 s_rready
);
    localparam S_IDLE = 2'd0, S_WAIT = 2'd1, S_ISS = 2'd2, S_DATA = 2'd3;
    reg [1:0]      st;
    reg [15:0]     cnt;
    reg [ID_W-1:0] id_q;
    reg [31:0]     addr_q;
    reg [7:0]      len_q;

    assign s_arready = (st == S_IDLE);
    assign m_arvalid = (st == S_ISS);
    assign m_arid = id_q;
    assign m_araddr = addr_q;
    assign m_arlen = len_q;
    // R 通道直通
    assign s_rid = m_rid;
    assign s_rdata = m_rdata;
    assign s_rresp = m_rresp;
    assign s_rlast = m_rlast;
    assign s_rvalid = m_rvalid;
    assign m_rready = s_rready;

    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin st <= S_IDLE; cnt <= 0; id_q <= 0; addr_q <= 0; len_q <= 0; end
        else case (st)
            S_IDLE: if (s_arvalid) begin
                        id_q <= s_arid; addr_q <= s_araddr; len_q <= s_arlen;
                        cnt  <= RLAT[15:0];
                        st   <= (RLAT == 0) ? S_ISS : S_WAIT;
                    end
            S_WAIT: if (cnt <= 1) st <= S_ISS; else cnt <= cnt - 1'b1;
            S_ISS:  if (m_arready) st <= S_DATA;
            S_DATA: if (m_rvalid & s_rready & m_rlast) st <= S_IDLE;
            default: st <= S_IDLE;
        endcase
    end
endmodule
