// common_misc_wt_ecc_repair —— 旁路修复(write-back scrubbing)
//
// 解码器检出【可纠单错】时,除了把纠正值送给计算,还把整字写回 SRAM。
// 不写回的话:同一处每次读都要重纠(无害但浪费),更要命的是单错会在原地
// 累积 —— 再来一个粒子就变成双错,而双错纠不了。
// 实测(TinyStories 真实权重,200 轮 × 3 次翻转/轮):
//   只纠读出不写回 → 累计双错 9371;纠正并写回 → 614,减少 93.4%。
//
// 时序:与读通路解耦。检出后拉 req,拿到 SRAM 写口空闲窗口再回写,
// 故不阻塞取数;busy 期间再来的修复请求丢弃(下次读到同一字会重新触发)。
module common_misc_wt_ecc_repair #(
    parameter W = 256,  // 一组权重的位宽
    parameter A = 12    // SRAM 地址位宽
)(
    input              clk,              // 时钟
    input              rst_n,            // 复位,低有效
    input              rad_on_i,         // 抗辐射模式总开关(关闭时本模块完全静默)
    // 来自解码器
    input              err_corrected_i,  // 解码器报可纠单错;与 rd_vld_i、rad_on_i 同为 1 才算
    input      [W-1:0] fixed_word_i,     // 纠正后的整字
    input      [A-1:0] rd_addr_i,        // 该字所在地址
    input              rd_vld_i,         // 本拍读出有效
    // 写回 SRAM(与功能写口仲裁,优先级最低)
    output reg         wb_req_o,         // 回写请求,电平;与 wb_gnt_i 同拍为 1 后下一拍撤;等授权期间新错误丢弃
    output reg [A-1:0] wb_addr_o,        // 回写地址,接受请求时锁存 rd_addr_i
    output reg [W-1:0] wb_data_o,        // 回写整字,接受请求时锁存 fixed_word_i
    input              wb_gnt_i,         // 写口授权;与 wb_req_o 同拍为 1 即算写完
    // 统计
    output reg [15:0]  repair_cnt_o      // 已完成的回写次数,满了回绕
);

always @(posedge clk or negedge rst_n)
    if (!rst_n) begin
        wb_req_o     <= 1'b0;
        wb_addr_o    <= {A{1'b0}};
        wb_data_o    <= {W{1'b0}};
        repair_cnt_o <= 16'd0;
    end else begin
        // 授权后撤请求
        if (wb_req_o && wb_gnt_i) begin
            wb_req_o     <= 1'b0;
            repair_cnt_o <= repair_cnt_o + 16'd1;
        end
        // 新的可纠错误:仅在空闲时接受(busy 时丢弃,下次读到会再触发)
        else if (rad_on_i && rd_vld_i && err_corrected_i && !wb_req_o) begin
            wb_req_o  <= 1'b1;
            wb_addr_o <= rd_addr_i;
            wb_data_o <= fixed_word_i;
        end
    end

endmodule
