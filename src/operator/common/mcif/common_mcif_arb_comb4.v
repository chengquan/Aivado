`include "TOP_defines.vh"
//=================================================================
// common_mcif_arb_comb4 —— 4 路轮转仲裁的纯组合部分(无时钟、无状态)。
// 例化者:只有 common_mcif_rr_arb4。
//
// arb_en=1:从 cur_arb_id 的下一个口起按 +1、+2、+3、自己 的顺序找第一个有请求的口,
//           输出它的口号 nxt_arb_id。
// arb_en=0:nxt_arb_id = cur_arb_id(保持)。
// 没有任何请求时的输出:cur=1 保持 1,cur=0/2/3 都回 0 —— 不对称但无害
//   (没有请求就没有授权,授权由 common_mcif_rr_arb4 再与 arb_req 相与)。
// 本文件不使用 TOP_defines.vh 里的任何宏。
//=================================================================

module common_mcif_arb_comb4
(
    input      [1:0]   cur_arb_id,  // 上一拍选中的口号(common_mcif_rr_arb4 里的寄存器)
    input      [4-1:0] arb_req,     // 位 i = 口 i 的请求
    input              arb_en,      // =1 从 cur_arb_id+1 起轮转找;=0 保持 cur_arb_id
    output reg [1:0]   nxt_arb_id   // 本拍选中的口号;没有请求时 cur=1 出 1,其余出 0
);


always @(*)
begin
    if (arb_en)
    begin
        case (cur_arb_id)
            2'd0:
                case (1'b1)
                    arb_req[1]: nxt_arb_id = 2'd1;
                    arb_req[2]: nxt_arb_id = 2'd2;
                    arb_req[3]: nxt_arb_id = 2'd3;
                    arb_req[0]: nxt_arb_id = 2'd0;
                    default: nxt_arb_id = 2'd0;
                endcase
            2'd1:
                case (1'b1)
                    arb_req[2]: nxt_arb_id = 2'd2;
                    arb_req[3]: nxt_arb_id = 2'd3;
                    arb_req[0]: nxt_arb_id = 2'd0;
                    arb_req[1]: nxt_arb_id = 2'd1;
                    default: nxt_arb_id = 2'd1;
                endcase
            2'd2:
                case (1'b1)
                    arb_req[3]: nxt_arb_id = 2'd3;
                    arb_req[0]: nxt_arb_id = 2'd0;
                    arb_req[1]: nxt_arb_id = 2'd1;
                    arb_req[2]: nxt_arb_id = 2'd2;
                    default: nxt_arb_id = 2'd0;
                endcase
            2'd3:
                case (1'b1)
                    arb_req[0]: nxt_arb_id = 2'd0;
                    arb_req[1]: nxt_arb_id = 2'd1;
                    arb_req[2]: nxt_arb_id = 2'd2;
                    arb_req[3]: nxt_arb_id = 2'd3;
                    default: nxt_arb_id = 2'd0;
                endcase
            default: nxt_arb_id = 2'd0;
        endcase
    end
    else
        nxt_arb_id = cur_arb_id;
end

endmodule
