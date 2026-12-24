`include "TOP_defines.vh"
//=================================================================
// common_mcif_rr_arb4 —— 4 路轮转仲裁,带「握手完成前锁住授权」。
//
// 例化者:mcif_rd_2r(高 2 路请求接 0)、mcif_rd_4r。例化:common_mcif_arb_comb4(纯组合的选路)。
// clk;rst_n 低有效异步复位。
//
// arb_req[3:0] → arb_gnt[3:0]:授权是【组合】输出,独热或全 0
//   (arb_gnt[i] = (nxt_arb_id == i) & arb_req[i]),请求当拍就能拿到授权。
// gnt_valid / gnt_ready:使用方回送的「授权已经变成 valid」和下游的 ready
//   (mcif_rd_* 接的是 M_AXI_ARVALID / M_AXI_ARREADY)。
//   gnt_valid & ~gnt_ready 的下一拍起 arb_en=0:授权口保持不变,直到握手;
//   gnt_valid &  gnt_ready 的下一拍 arb_en 回 1:从刚服务完的口的下一个开始重新轮转。
// cur_arb_id 每拍打一拍 nxt_arb_id,记的是「上一拍选中的口」。
// 已证明(穷举,Mcif.lean):授权独热或全 0 且只给有请求的口(arb_onehot);放开时有请求就有授权
//   (arb_work_conserving);握手之前授权不动(arb_hold);一直在请求的口最多让别人 3 次握手(arb_fair)。
//   「握手前锁住」这一条去掉的话数值对拍看不出来,只有 DRAM 口的协议检查在 ARREADY 被压时报 AR 中途变了。
// 本文件不使用 TOP_defines.vh 里的任何宏。
//=================================================================

module common_mcif_rr_arb4
(
    input          clk,        // 时钟
    input          rst_n,      // 复位,低有效

    input          gnt_valid,  // 授权已变成 valid,mcif_rd_* 接 M_AXI_ARVALID
    input          gnt_ready,  // 下游收下,接 M_AXI_ARREADY;valid 而无 ready 时下一拍起锁住授权

    input  [4-1:0] arb_req,    // 位 i = 口 i 想发(有命令且 credit 够)
    output [4-1:0] arb_gnt     // 组合输出,独热或全 0;握手前一直授给同一个口
);

reg  [1:0] cur_arb_id;
wire [1:0] nxt_arb_id;

reg arb_en;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        arb_en <= 1'b1;
    else
        if (gnt_valid)
        begin
            if (gnt_ready)
                arb_en <= 1'b1;
            else
                arb_en <= 1'b0;
        end

common_mcif_arb_comb4 u_arb_comb4
(
    .cur_arb_id (cur_arb_id),
    .arb_req    (arb_req),
    .arb_en     (arb_en),
    .nxt_arb_id (nxt_arb_id)
);

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        cur_arb_id <= 2'd0;
    else
        cur_arb_id <= nxt_arb_id;

assign arb_gnt[0] = (nxt_arb_id == 2'd0) & arb_req[0];
assign arb_gnt[1] = (nxt_arb_id == 2'd1) & arb_req[1];
assign arb_gnt[2] = (nxt_arb_id == 2'd2) & arb_req[2];
assign arb_gnt[3] = (nxt_arb_id == 2'd3) & arb_req[3];

endmodule
