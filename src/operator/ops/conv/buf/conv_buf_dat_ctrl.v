`include "CONV_defines.vh"
//=================================================================
// conv_buf_dat_ctrl —— 把 FSM 给的 (行, 列, Tin 组) 坐标算成激活 SRAM 的读地址,并把读回的数据寄存后交给 MAC。
//   被 conv_buf 例化;SRAM 本体在上层(mem_rd_en / mem_rd_addr 出去,mem_rd_dat_vld / mem_rd_dat 回来)。
//
//   地址 = Hin_x_Win*rd_feature_chin + rd_feature_hin*Win + rd_feature_win(三项各寄存一拍,求和再寄存一拍)。
//   坐标多 1 位当符号位:符号位为 1,或 ≥ Hin / Win,就是 padding —— 不读 SRAM,输出 0,但照样给 vld。
//   时序:读请求握手(rd_feature_data_vld & rdy)之后第 4 拍 BUF2MAC_dat_vld=1
//     (2 拍出地址和读使能 + 上层 SRAM 读 1 拍 + 输出寄存 1 拍)。之后没有反压。
//   BUF_ADDR_LATENCY(默认 3)定延迟线长度:读使能取第 BUF_ADDR_LATENCY-2 级、padding 标志取第
//     BUF_ADDR_LATENCY-1 级,这两个下标与「地址流水 2 拍、SRAM 读 1 拍」是配套的,不能单独改。
//
//   ⚠ 输入 single_dat_buf_num、CHin_div_Tin 和参数 DAT_BRAM_NUM 没有人读。
//=================================================================
module conv_buf_dat_ctrl #
(
    // 激活缓存的容量参数(conv_top 按档位算好传下来)
    parameter TIN                 = 16,                                       // 输入通道并行度(conv_top 传)
    parameter LOG2_TIN            = $clog2(TIN),                              // log2(TIN);分组靠移位,TIN 须是 2 的幂
    parameter DAT_BRAM_NUM        = 1,                                        // 激活 SRAM 块数(本模块没用到)
    parameter LOG2_DAT_BRAM_NUM   = $clog2(DAT_BRAM_NUM),                     // 激活 SRAM 块号位宽
    parameter LOG2_DAT_BRAM_DEPTH = 12,                                       // 激活 SRAM 块内地址位宽(按 16 位算,比阵列深度少 1 位)
    parameter LOG2_DAT_BUF_DEPTH  = LOG2_DAT_BRAM_DEPTH + LOG2_DAT_BRAM_NUM,  // 激活 SRAM 地址位宽 = 块内地址位宽 + 块号位宽
    parameter DAT_DW              = 8,                                        // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb                  = 1,                                        // 并行份数,恒 1
    parameter log2_CH             = `log2_CH,                                 // 通道数 / 通道号的位宽
    parameter log2_H              = `log2_H,                                  // 高度 / 行号的位宽
    parameter log2_W              = `log2_W,                                  // 宽度 / 列号的位宽
    parameter BUF_ADDR_LATENCY    = `BUF_ADDR_LATENCY                         // 读请求握手到 SRAM 出数的拍数(3),定延迟线长度
)
(
    input                                clk,                  // 时钟
    input                                rst_n,                // 复位,低有效
    // from CSR
    input      [LOG2_DAT_BRAM_NUM-1:0]   single_dat_buf_num,   // 没有人读(conv_top 里也没有驱动)
    input      [log2_W-1:0]              Win,                  // 输入宽度,像素(CSR reg3)
    input      [log2_H-1:0]              Hin,                  // 输入高度,像素(CSR reg4)
    input      [(log2_W+log2_H-1):0]     Hin_x_Win,            // Win*Hin
    input      [log2_CH-LOG2_TIN-1:0]    CHin_div_Tin,         // 输入通道的 Tin 组数 = ceil(CHin / TIN),没有人读

    // Conv feature addr from FSM
    input                                rd_feature_data_vld,  // 激活读请求握手,与 rdy 同为 1 才读
    input                                rd_feature_data_rdy,  // 激活读请求握手,与 vld 同为 1 才读
    input      [log2_H:0]                rd_feature_hin,       // 读坐标:输入行号,多 1 位当符号位(负数是 padding)
    input      [log2_W:0]                rd_feature_win,       // 读坐标:输入列号,多 1 位当符号位(负数是 padding)
    input      [log2_CH-1:0]             rd_feature_chin,      // 读坐标:第几个 Tin 组

    // signal to/from logic memorys
    output reg                           mem_rd_en,            // 激活 SRAM 读使能,握手后第 2 拍;padding 时不读
    output reg [LOG2_DAT_BRAM_DEPTH-1:0] mem_rd_addr,          // 激活 SRAM 读地址 = chin·Hin_x_Win + hin·Win + win
    input                                mem_rd_dat_vld,       // SRAM 读出有效,读使能后一拍
    input      [TIN*DAT_DW-1:0]          mem_rd_dat,           // SRAM 读出的一个字:TIN 个激活

    // dat to MAC
    output reg                           BUF2MAC_dat_vld,      // 读请求握手后第 4 拍为 1;padding 也给
    output reg [TIN*DAT_DW*Tb-1:0]       BUF2MAC_dat           // TIN 个激活,组内通道 0 在低位;padding 时全 0
);

wire fsm2buf_dat_rd_en = rd_feature_data_vld & rd_feature_data_rdy;
wire fsm2buf_dat_out_of_bound = fsm2buf_dat_rd_en &
                                (rd_feature_hin[log2_H] | rd_feature_win[log2_W] | (rd_feature_hin[log2_H-1:0] >= Hin) | (rd_feature_win[log2_W-1:0] >= Win));

reg [LOG2_DAT_BUF_DEPTH-1:0] rd_addr_chin;
reg [LOG2_DAT_BUF_DEPTH-1:0] rd_addr_hin;
reg [LOG2_DAT_BUF_DEPTH-1:0] rd_addr_win;
reg [LOG2_DAT_BUF_DEPTH-1:0] fsm2buf_dat_rd_addr_d;

always @(posedge clk)
begin
    rd_addr_chin <= Hin_x_Win * rd_feature_chin;
    rd_addr_hin <= rd_feature_hin[log2_H-1:0] * Win;
    rd_addr_win <= rd_feature_win[log2_W-1:0];
end
always @(posedge clk)
    fsm2buf_dat_rd_addr_d <= rd_addr_chin + rd_addr_hin + rd_addr_win;

reg [BUF_ADDR_LATENCY-1:0] fsm2buf_dat_rd_en_d;
reg [BUF_ADDR_LATENCY-1:0] fsm2buf_dat_out_of_bound_d;


always @(posedge clk or negedge rst_n)
begin
    if (~rst_n)
    begin
        fsm2buf_dat_out_of_bound_d <= 0;
        fsm2buf_dat_rd_en_d <= 0;
    end
    else
    begin
        fsm2buf_dat_rd_en_d <= {fsm2buf_dat_rd_en_d[BUF_ADDR_LATENCY-2:0], fsm2buf_dat_rd_en};
        fsm2buf_dat_out_of_bound_d <= {fsm2buf_dat_out_of_bound_d[BUF_ADDR_LATENCY-2:0], fsm2buf_dat_out_of_bound};
    end
end


always @(*)
begin
    mem_rd_en = (fsm2buf_dat_rd_en_d[BUF_ADDR_LATENCY-2] & (~fsm2buf_dat_out_of_bound_d[BUF_ADDR_LATENCY-2]));
    mem_rd_addr = fsm2buf_dat_rd_addr_d[LOG2_DAT_BRAM_DEPTH-1:0];
end

always @(posedge clk)
    BUF2MAC_dat <= mem_rd_dat_vld ? mem_rd_dat : 0;

(* MAX_FANOUT = 64 *)reg tp_BUF2MAC_dat_vld;
always @(posedge clk or negedge rst_n)
    if (!rst_n)
        tp_BUF2MAC_dat_vld <= 0;
    else
        tp_BUF2MAC_dat_vld <= (mem_rd_dat_vld | fsm2buf_dat_out_of_bound_d[BUF_ADDR_LATENCY-1]);


always @(*) BUF2MAC_dat_vld = tp_BUF2MAC_dat_vld;

endmodule
