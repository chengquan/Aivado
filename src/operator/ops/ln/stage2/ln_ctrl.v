`include "MATRIX_defines.vh"
//=================================================================
// ln_ctrl —— stage2 的读数据接收与对齐:收下输入拍,同时给出 mean / 1/σ、γ、β 三块缓存的读地址。
//   谁例化它:ln_stage_2(u_ctrl)。
//
//   credit:credit_cnt 初值 LN_credit_cnt(= 下游 FIFO 深度)。每收一拍输入减 1,下游每取走一拍(credit_vld)加 1;
//           为 0 时 rd_resp_rdy = 0。名叫 FSM_go 的信号就是「credit 不为 0」,这里没有状态机。
//   输入:rd_resp_*;rd_resp_rdy = working & FSM_go;rd_fifo_pop 每收一拍给一拍。
//   输出(T = 收下输入的那一拍):
//     rd_mean_en / rd_mean_addr      T。地址 = h_cnt × seg_m + w_burst_cnt × AXI_BURST_LEN + w_cnt(像素号)。
//     original_feature(_vld)         T+1。
//     rd_wt_en / rd_wt_addr          T+1,地址 = 通道组号 ch_cnt。
//     rd_bias_en / rd_bias_addr      T+3,地址 = 通道组号。
//     这几个延迟与 ln_calculation 的四步运算一一对应(见那个文件的头注),改任何一处都要两边一起改。
//   计数:w_cnt(突发内像素)→ ch_cnt(通道组)→ w_burst_cnt(w 方向突发)→ h_cnt。
// ⚠ 输出口 done 在模块外没有读者(ln_stage_2 没有接它;模块内用它清 working)。有意留着:删掉行为不变,但综合网表会变,拿不到「电路没变」的证明
//   (改成模块内的 wire 之后 transformer 配置里本模块多 5 个 LUT)。记录见 docs/rtl-cleanup/2026-11-18/E-03_Matrix.md 开头。
//=================================================================

module ln_ctrl
#(
    parameter TOUT               = 16,                     // 一拍的通道数;例化方显式传(默认值不起作用,档位从顶层来)
    parameter LOG2_TOUT          = $clog2(TOUT),              // log2(TOUT),随 TOUT 算出
    parameter AXI_DW             = `MAX_DAT_DW * TOUT * `Tb,  // 一拍 AXI 数据的位宽 = TOUT 个 FP16
    parameter AXI_BURST_LEN      = `AXI_BURST_LEN,            // 一条突发最多几拍,也是一段的最大长度(默认 128)
    parameter LN_credit_cnt      = `LN_credit_cnt,            // 输出 FIFO 深度 = credit 初值,宏 LN_credit_cnt(8)
    parameter log2_AXI_BURST_LEN = `log2_AXI_BURST_LEN,       // 命令包里 len 字段的位宽 = log2(AXI_BURST_LEN)
    parameter log2_Matrix_ch     = `log2_Matrix_ch,           // 通道数字段的位宽,宏 log2_Matrix_ch(16)
    parameter log2_Matrix_pixel  = `log2_Matrix_pixel         // 行数 / 像素数字段的位宽,宏 log2_Matrix_pixel(16)
)
(
    input                                     clk,                   // 时钟
    input                                     rst_n,                 // 复位,低有效

    input                                     start,                 // 一拍:= stage2 的 start
    output                                    done,                  // 模块外没有读者,有意留着,见文件头
    input                                     credit_vld,            // 下游 FIFO 被取走一拍,credit 加 1

    input      [log2_Matrix_ch-LOG2_TOUT:0]   n_groups,         // ceil(ch_in/Tout)
    input      [log2_Matrix_pixel-1:0]        h_in,                  // h 方向行数,最外层计数
    input      [log2_Matrix_pixel-1:0]        seg_m,                  // 本段像素数

    // rd response from MCIF
    input                                     rd_resp_vld,           // MCIF 读响应(数据):有效
    output                                    rd_resp_rdy,           // = working & credit 不为 0
    input      [AXI_DW-1:0]                   rd_resp_pkt,           // 一拍读数据:一个像素的 TOUT 个 FP16
    output                                    rd_fifo_pop,           // 每收下一拍给一拍,归还 MCIF 的读 credit

    // dat2LN calculation
    output reg [AXI_DW-1:0]                   original_feature,      // delay 1clk
    output reg                                original_feature_vld,  // delay 1clk
    output                                    rd_mean_en,            // = 收下一拍输入,同拍给 SRAM 读使能
    output     [log2_Matrix_pixel-1:0]        rd_mean_addr,          // 像素号 = h_cnt × seg_m + w_burst_cnt × AXI_BURST_LEN + w_cnt
    output reg                                rd_wt_en,              // delay 1clk
    output reg [log2_Matrix_ch-LOG2_TOUT-1:0] rd_wt_addr,            // delay 1clk
    output reg                                rd_bias_en,            // delay 3clk
    output reg [log2_Matrix_ch-LOG2_TOUT-1:0] rd_bias_addr           // delay 3clk
);

reg  [log2_AXI_BURST_LEN:0] credit_cnt;
wire                        FSM_go = |credit_cnt;  // credit_cnt!=0

wire credit_cnt_decrease = rd_resp_vld & rd_resp_rdy;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        credit_cnt <= LN_credit_cnt;
    else
        case ({credit_cnt_decrease, credit_vld})
            2'b01: begin if (credit_cnt != LN_credit_cnt) credit_cnt <= credit_cnt + 1; end
            2'b10: credit_cnt <= credit_cnt - 1;
        endcase


wire [log2_AXI_BURST_LEN-1:0] current_burst_len;
reg  [log2_Matrix_pixel-1:0]  w_cnt;
wire                          w_cnt_will_update_now = rd_resp_vld & rd_resp_rdy;
wire                          w_cnt_is_max_now = (w_cnt == current_burst_len);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        w_cnt <= 0;
    else
        if (w_cnt_will_update_now)
        begin
            if (w_cnt_is_max_now)
                w_cnt <= 0;
            else
                w_cnt <= w_cnt + 1;
        end
end

reg  [log2_Matrix_ch-LOG2_TOUT-1:0] ch_cnt;
wire                                ch_cnt_will_update_now = w_cnt_will_update_now & w_cnt_is_max_now;
wire                                ch_cnt_is_max_now = (ch_cnt == n_groups - 1);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        ch_cnt <= 0;
    else
        if (ch_cnt_will_update_now)
        begin
            if (ch_cnt_is_max_now)
                ch_cnt <= 0;
            else
                ch_cnt <= ch_cnt + 1;
        end
end

reg  [log2_Matrix_pixel-1:0] w_burst_cnt;
wire                         w_burst_cnt_will_update_now = ch_cnt_will_update_now & ch_cnt_is_max_now;
wire                         w_burst_cnt_is_max_now = (w_burst_cnt == ((seg_m - 1) >> log2_AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        w_burst_cnt <= 0;
    else
        if (w_burst_cnt_will_update_now)
        begin
            if (w_burst_cnt_is_max_now)
                w_burst_cnt <= 0;
            else
                w_burst_cnt <= w_burst_cnt + 1;
        end
end

assign current_burst_len = w_burst_cnt_is_max_now ? (seg_m[log2_AXI_BURST_LEN-1:0] - 1) : (AXI_BURST_LEN - 1);


reg  [log2_Matrix_pixel-1:0] h_cnt;
wire                         h_cnt_will_update_now = w_burst_cnt_will_update_now & w_burst_cnt_is_max_now;
wire                         h_cnt_is_max_now = (h_cnt == h_in - 1);
always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
        h_cnt <= 0;
    else
        if (h_cnt_will_update_now)
        begin
            if (h_cnt_is_max_now)
                h_cnt <= 0;
            else
                h_cnt <= h_cnt + 1;
        end
end


reg working;
assign done = h_cnt_will_update_now & h_cnt_is_max_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (done)
                working <= 1'b0;

assign rd_resp_rdy = working & FSM_go;
assign rd_fifo_pop = rd_resp_vld & rd_resp_rdy;



always @(posedge clk) original_feature <= rd_resp_pkt;
always @(posedge clk) original_feature_vld <= rd_resp_vld & rd_resp_rdy;

assign rd_mean_en = rd_resp_vld & rd_resp_rdy;
assign rd_mean_addr = h_cnt * seg_m + w_burst_cnt * AXI_BURST_LEN + w_cnt;

always @(posedge clk) rd_wt_en <= rd_resp_vld & rd_resp_rdy;  // delay 1clk
always @(posedge clk) rd_wt_addr <= ch_cnt;                   // delay 1clk

reg                                tp_rd_bias_en_d1, tp_rd_bias_en_d2;
reg [log2_Matrix_ch-LOG2_TOUT-1:0] tp_rd_bias_addr_d1, tp_rd_bias_addr_d2;
always @(posedge clk)
begin
    tp_rd_bias_en_d1 <= rd_resp_vld & rd_resp_rdy;  // delay 3clk
    tp_rd_bias_en_d2 <= tp_rd_bias_en_d1;
    rd_bias_en       <= tp_rd_bias_en_d2;

    tp_rd_bias_addr_d1 <= ch_cnt;               // delay 3clk
    tp_rd_bias_addr_d2 <= tp_rd_bias_addr_d1;
    rd_bias_addr       <= tp_rd_bias_addr_d2;

end

endmodule
