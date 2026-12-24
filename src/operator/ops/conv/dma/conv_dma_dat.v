`include "CONV_defines.vh"
//=================================================================
// conv_dma_dat —— 激活搬运。纯连线:conv_dma_dat_cmd(发读命令)+ conv_dma_dat2buf(收数据、拼字、写 SRAM)。
//   被 conv_dma 例化。两个子模块共用同一个 start,各自独立数拍子:一个数发出去的命令,
//   一个数收回来的数据,循环的层次和上限必须一致(见两个文件的文件头)。
//=================================================================
module conv_dma_dat #
(
    parameter TOUT      = 8,                   // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT = $clog2(TOUT),        // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter TIN       = 16,                  // 输入通道并行度(conv_top 传)
    parameter LOG2_TIN  = $clog2(TIN),         // log2(TIN);分组靠移位,TIN 须是 2 的幂
    parameter DAT_DW    = 8,                   // 激活位宽:INT8 档 8,FP 档 16
    parameter Tb        = 1,                   // 并行份数,恒 1
    parameter AXI_DW    = DAT_DW * TOUT * Tb,  // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
    // 激活缓存的容量参数(conv_top 按档位算好传下来)
    parameter DAT_BRAM_NUM        = 1,                                        // 激活 SRAM 块数(只往下传,conv_dma_dat2buf 没用到)
    parameter DAT_BRAM_DEPTH      = (1 << 20) / TIN / DAT_DW / DAT_BRAM_NUM,  // 激活 SRAM 阵列深度(只往下传,conv_dma_dat2buf 没用到)
    parameter LOG2_DAT_BRAM_NUM   = $clog2(DAT_BRAM_NUM),                     // 激活 SRAM 块号位宽(只往下传,conv_dma_dat2buf 没用到)
    parameter LOG2_DAT_BRAM_DEPTH = $clog2(DAT_BRAM_DEPTH),                   // 激活 SRAM 块内地址位宽(只往下传,conv_dma_dat2buf 没用到)
    parameter LOG2_DAT_BUF_DEPTH  = LOG2_DAT_BRAM_DEPTH + LOG2_DAT_BRAM_NUM,  // 激活 SRAM 地址位宽 = 块内地址位宽 + 块号位宽
    parameter log2_CH             = `log2_CH,                                 // 通道数 / 通道号的位宽
    parameter log2_H              = `log2_H,                                  // 高度 / 行号的位宽
    parameter log2_W              = `log2_W,                                  // 宽度 / 列号的位宽
    parameter log2_AXI_BURST_LEN  = `log2_AXI_BURST_LEN                       // 读写命令长度字段的位宽(128 拍 → 7)
)
(
    input                                 clk,                           // 时钟
    input                                 rst_n,                         // 复位,低有效
    input                                 start,                         // 启动脉冲,一拍

    // from CSR
    input  [log2_W-1:0]                   Win,                           // 输入宽度,像素(CSR reg3)
    input  [log2_H-1:0]                   Hin,                           // 输入高度,像素(CSR reg4)
    input  [(log2_W+log2_H-1):0]          Hin_x_Win,                     // Hin·Win,激活 SRAM 里一个 Tin 组占的行数
    input  [log2_CH-LOG2_TOUT-1:0]        CHin_res_Tin_div_Tout_minus1,  // 最后一个 Tin 组有几个 Tout 片,减 1
    input  [log2_CH-LOG2_TIN-1:0]         CHin_div_Tin,                  // 输入通道的 Tin 组数 = ceil(CHin / TIN)
    input  [31:0]                         dat_base_addr,                 // 输入特征图在 DRAM 的基址,字节(CSR reg10)
    input  [31:0]                         surface_stride_in,             // 输入面间距:相邻两组 TOUT 通道相隔几字节(CSR reg29)
    input  [31:0]                         line_stride_in,                // 输入行间距,字节(CSR reg30)

    // to CSR
    output                                dma_dat_done,                  // 激活收完:最后一拍被收下的那一拍,一拍脉冲

    // rd CMD to MCIF
    output                                rd_req_vld,                    // MCIF 读请求:有效
    input                                 rd_req_rdy,                    // MCIF 读请求:就绪
    output [log2_AXI_BURST_LEN+32+32-1:0] rd_req_pkt,                    // 读命令 {拍数-1, 基址[31:0], 偏移[31:0]}

    // rd response from MCIF
    input                                 rd_resp_vld,                   // MCIF 读响应(数据):有效
    output                                rd_resp_rdy,                   // MCIF 读响应(数据):就绪
    input  [AXI_DW-1:0]                   rd_resp_pkt,                   // 读回的一拍:一个像素的 TOUT 个激活(INT8 / FP16),通道 0 在低位
    output                                rd_fifo_pop,                   // 每收下一拍给一拍,还 MCIF 一个信用

    // dat to BUF
    output                                dma2buf_DAT_wr_en,             // 激活 SRAM 写使能,一拍写一个字;比对应的读响应晚 1 拍
    output [LOG2_DAT_BUF_DEPTH-1:0]       dma2buf_DAT_wr_addr,           // 激活 SRAM 写地址 = chin·Hin_x_Win + hin·Win + win
    output [TIN*DAT_DW*Tb-1:0]            dma2buf_DAT_wr_data,           // 一个像素的 TIN 个激活(一个 Tin 组),组内通道 0 在低位

    // row information to BUF
    output                                wr_dat_hin_num_updt,           // 一拍:wr_dat_hin_num 这一行已全部写进 SRAM
    output [log2_W-1:0]                   wr_dat_hin_num,                // ⚠ 行号,位宽却用 log2_W(conv_dma_dat2buf 那边是 log2_H,两者现在相等)
    output                                wr_dat_chin_num_updt,          // 一拍:一个 Tin 组的一段搬完(取数侧没有人读)
    output [log2_CH-1:0]                  wr_dat_chin_num                // 刚搬完的 Tin 组号,与 _updt 同拍有效(取数侧没有人读)
);

conv_dma_dat_cmd #(
    .TOUT               (TOUT),
    .TIN                (TIN),
    .LOG2_TOUT          (LOG2_TOUT),
    .LOG2_TIN           (LOG2_TIN),
    .DAT_DW             (DAT_DW),
    .Tb                 (Tb),
    .log2_CH            (log2_CH),
    .log2_H             (log2_H),
    .log2_W             (log2_W),
    .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN)
) u_dma_dat
(
    .clk                          (clk),
    .rst_n                        (rst_n),

    // from CSR
    .start                        (start),
    .Win                          (Win),
    .Hin                          (Hin),
    .CHin_res_Tin_div_Tout_minus1 (CHin_res_Tin_div_Tout_minus1),
    .CHin_div_Tin                 (CHin_div_Tin),
    .dat_base_addr                (dat_base_addr),
    .surface_stride_in            (surface_stride_in),
    .line_stride_in               (line_stride_in),

    // rd CMD to MCIF
    .rd_req_vld                   (rd_req_vld),
    .rd_req_rdy                   (rd_req_rdy),
    .rd_req_pkt                   (rd_req_pkt)
);


conv_dma_dat2buf #
(
    .TOUT                (TOUT),
    .TIN                 (TIN),
    .DAT_BRAM_NUM        (DAT_BRAM_NUM),
    .DAT_BRAM_DEPTH      (DAT_BRAM_DEPTH),
    .LOG2_DAT_BRAM_NUM   (LOG2_DAT_BRAM_NUM),
    .LOG2_DAT_BRAM_DEPTH (LOG2_DAT_BRAM_DEPTH),
    .LOG2_DAT_BUF_DEPTH  (LOG2_DAT_BUF_DEPTH),
    .DAT_DW              (DAT_DW),
    .Tb                  (Tb),
    .log2_CH             (log2_CH),
    .log2_H              (log2_H),
    .log2_W              (log2_W),
    .log2_AXI_BURST_LEN  (log2_AXI_BURST_LEN)
) u_dat2buf
(
    .clk                          (clk),
    .rst_n                        (rst_n),

    // from CSR
    .start                        (start),
    .Win                          (Win),
    .Hin                          (Hin),
    .Hin_x_Win                    (Hin_x_Win),
    .CHin_res_Tin_div_Tout_minus1 (CHin_res_Tin_div_Tout_minus1),
    .CHin_div_Tin                 (CHin_div_Tin),

    // to CSR
    .dma_dat_done                 (dma_dat_done),

    // rd response from MCIF
    .rd_resp_vld                  (rd_resp_vld),
    .rd_resp_rdy                  (rd_resp_rdy),
    .rd_resp_pkt                  (rd_resp_pkt),
    .rd_fifo_pop                  (rd_fifo_pop),

    // dat to BUF
    .dma2buf_DAT_wr_en            (dma2buf_DAT_wr_en),
    .dma2buf_DAT_wr_addr          (dma2buf_DAT_wr_addr),
    .dma2buf_DAT_wr_data          (dma2buf_DAT_wr_data),


    // row information to BUF
    .wr_dat_hin_num_updt          (wr_dat_hin_num_updt),
    .wr_dat_hin_num               (wr_dat_hin_num),
    .wr_dat_chin_num_updt         (wr_dat_chin_num_updt),
    .wr_dat_chin_num              (wr_dat_chin_num)
);

endmodule
