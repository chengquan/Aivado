//=================================================================
// common_misc_sync_async_reset —— 复位同步器(异步复位、同步释放),两级触发器。
//   rst_n 拉低:sync_async_rst_n 立即(异步)变 0;
//   rst_n 释放:经过 2 个 clk 上升沿 sync_async_rst_n 才变 1。
// 例化者:各算子外壳(conv_shell、convdw_shell、elem_group、matrix_group 等)
//         (例化名都是 u_sync_async_reset)。
//=================================================================
module common_misc_sync_async_reset
(
    input  clk,              // 时钟
    input  rst_n,            // 复位,低有效
    output sync_async_rst_n  // rst_n 拉低立即变 0;释放后第 2 个 clk 上升沿变 1
);
reg rst_s1_n;
reg rst_s2_n;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        rst_s1_n <= 1'b0;
        rst_s2_n <= 1'b0;
    end
    else begin
        rst_s1_n <= 1'b1;
        rst_s2_n <= rst_s1_n;
    end
end

assign sync_async_rst_n = rst_s2_n;

endmodule
