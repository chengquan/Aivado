`include "CONV_defines.vh"
`include "acc_dbg.vh"
//=================================================================
// conv_dma_dat2buf —— 收激活的读响应,把同一段像素的 TIN/TOUT 个 Tout 片拼成一个 TIN*DAT_DW 位的字写进激活 SRAM,
//   并向取数侧报告「哪一行搬完了」。被 conv_dma_dat 例化。
//   例化:mem[j].u_tp_dat_mem : conv_dma_dat_line ×(TIN/TOUT-1)(行缓存)、shift : common_misc_vld_shift。
//
//   计数器(内 → 外),与 conv_dma_dat_cmd 发命令的顺序逐层对应:
//     len_cnt(burst 内第几拍)→ tout_slice_cnt(Tin 组里第几个 Tout 片)→ chin(Tin 组)→
//     w_burst_cnt(行内第几段)→ hin(行)。
//   同一段的前几个片逐拍存进各自的行缓存(按 len_cnt 寻址)。最后一个片到来时,每来一拍就把行缓存里
//   同一位置的前几个片读出来,和这一拍(寄存成 rd_resp_pkt_d)拼成一个字,下一拍写 SRAM。
//   最后一个 Tin 组片数不足时,缺的高位片补 0。TIN==TOUT 时没有行缓存,每拍直接写。
//   SRAM 写地址 = chin*Hin_x_Win + hin*Win + w_burst_cnt*AXI_BURST_LEN + len_cnt(前三项是累加出来的 *_bias)。
//
//   接口:
//     rd_resp_vld/rdy/pkt     rdy = working;每消费一拍给一次 rd_fifo_pop。
//     dma2buf_DAT_wr_*        SRAM 写口,比对应的那一拍读响应晚 1 拍,没有握手。
//     wr_dat_hin_num(_updt)   一行的最后一拍收完之后第 2 拍,报这一行的行号;取数侧据此放行对这一行的读。
//     wr_dat_chin_num(_updt)  同样晚 2 拍(上层没有人读)。
//     dma_dat_done            最后一行的最后一拍被收下的那一拍。
//
//   ⚠ 拼字那个 always 里的 if(tout_slice_cnt_max_d<=BASE_TIN_DIV_TOUT-1),在 CHin_res_Tin_div_Tout_minus1
//     不超过 TIN/TOUT-1 时恒真,else 分支走不到。
//   ⚠ 参数 DAT_BRAM_NUM / DAT_BRAM_DEPTH / LOG2_DAT_BRAM_NUM / LOG2_DAT_BRAM_DEPTH 没有用到。
//   dbg_* 是 ILA 探针(`ACC_DBG_PROBE)。
//
//   目录:
//     1. 五层计数器
//     2. 行缓存、SRAM 写使能与写地址
//     3. 拼字(dma2buf_DAT_wr_data)
//     4. 行进度上报、working、探针
//=================================================================
module conv_dma_dat2buf #
(
    parameter TOUT      = 8,             // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter LOG2_TOUT = $clog2(TOUT),  // log2(TOUT);分组靠移位,TOUT 须是 2 的幂
    parameter TIN       = 16,            // 输入通道并行度(conv_top 传)
    parameter LOG2_TIN  = $clog2(TIN),   // log2(TIN);分组靠移位,TIN 须是 2 的幂
    // 激活缓存的容量参数(conv_top 按档位算好传下来)
    parameter DAT_BRAM_NUM        = 1,                                        // 激活 SRAM 块数(本模块没用到)
    parameter DAT_DW              = 8,                                        // 激活位宽:INT8 档 8,FP 档 16
    parameter DAT_BRAM_DEPTH      = (1 << 20) / TIN / DAT_DW / DAT_BRAM_NUM,  // 激活 SRAM 阵列深度(本模块没用到)
    parameter LOG2_DAT_BRAM_NUM   = $clog2(DAT_BRAM_NUM),                     // 激活 SRAM 块号位宽(本模块没用到)
    parameter LOG2_DAT_BRAM_DEPTH = $clog2(DAT_BRAM_DEPTH),                   // 激活 SRAM 块内地址位宽(本模块没用到)
    parameter LOG2_DAT_BUF_DEPTH  = LOG2_DAT_BRAM_DEPTH + LOG2_DAT_BRAM_NUM,  // 激活 SRAM 地址位宽 = 块内地址位宽 + 块号位宽
    parameter Tb                  = 1,                                        // 并行份数,恒 1
    parameter log2_CH             = `log2_CH,                                 // 通道数 / 通道号的位宽
    parameter log2_H              = `log2_H,                                  // 高度 / 行号的位宽
    parameter log2_W              = `log2_W,                                  // 宽度 / 列号的位宽
    parameter log2_AXI_BURST_LEN  = `log2_AXI_BURST_LEN,                      // 读写命令长度字段的位宽(128 拍 → 7)
    parameter AXI_BURST_LEN       = `AXI_BURST_LEN                            // 一条读写命令最多几拍(128)
)
(
    input                               clk,                           // 时钟
    input                               rst_n,                         // 复位,低有效

    // from CSR
    input                               start,                         // 启动脉冲,一拍
    input      [log2_W-1:0]             Win,                           // 输入宽度,像素(CSR reg3)
    input      [log2_H-1:0]             Hin,                           // 输入高度,像素(CSR reg4)
    input      [(log2_W+log2_H-1):0]    Hin_x_Win,                     // Hin·Win,激活 SRAM 里一个 Tin 组占的行数
    input      [log2_CH-LOG2_TOUT-1:0]  CHin_res_Tin_div_Tout_minus1,  // 最后一个 Tin 组有几个 Tout 片,减 1
    input      [log2_CH-LOG2_TIN-1:0]   CHin_div_Tin,                  // 输入通道的 Tin 组数 = ceil(CHin / TIN)

    // to CSR
    output                              dma_dat_done,                  // 激活收完:最后一拍被收下的那一拍,一拍脉冲

    // rd response from MCIF
    input                               rd_resp_vld,                   // MCIF 读响应(数据):有效
    output                              rd_resp_rdy,                   // MCIF 读响应(数据):就绪
    input      [DAT_DW*TOUT*Tb-1:0]     rd_resp_pkt,                   // 读回的一拍:一个像素的 TOUT 个激活(INT8 / FP16),通道 0 在低位
    output                              rd_fifo_pop,                   // 每收下一拍给一拍,还 MCIF 一个信用

    // dat to BUF
    output reg                          dma2buf_DAT_wr_en,             // 激活 SRAM 写使能,一拍写一个字;比对应的读响应晚 1 拍
    output reg [LOG2_DAT_BUF_DEPTH-1:0] dma2buf_DAT_wr_addr,           // 激活 SRAM 写地址 = chin·Hin_x_Win + hin·Win + win
    output reg [TIN*DAT_DW*Tb-1:0]      dma2buf_DAT_wr_data,           // 一个像素的 TIN 个激活(一个 Tin 组),组内通道 0 在低位

    // row information to BUF
    output                              wr_dat_hin_num_updt,           // 一拍:wr_dat_hin_num 这一行已全部写进 SRAM
    output     [log2_H-1:0]             wr_dat_hin_num,                // 刚搬完的行号,与 _updt 同拍有效
    output                              wr_dat_chin_num_updt,          // 一拍:一个 Tin 组的一段搬完(取数侧没有人读)
    output     [log2_CH-1:0]            wr_dat_chin_num                // 刚搬完的 Tin 组号,与 _updt 同拍有效(取数侧没有人读)
);

localparam BASE_TIN_DIV_TOUT = TIN / TOUT;

//=== 1. 五层计数器(与 conv_dma_dat_cmd 逐层对应)========================
wire [log2_AXI_BURST_LEN-1:0] len_cur;  // 当前 burst 的拍数减 1
reg  [log2_AXI_BURST_LEN-1:0] len_cnt;
wire                          len_cnt_will_update_now = rd_resp_vld & rd_resp_rdy;
wire                          len_cnt_is_max_now = (len_cnt == len_cur);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        len_cnt <= 0;
    else
        if (len_cnt_will_update_now)
        begin
            if (len_cnt_is_max_now)
                len_cnt <= 0;
            else
                len_cnt <= len_cnt + 1;
        end

wire [LOG2_TIN-LOG2_TOUT:0] tout_slice_cnt_max;
reg  [LOG2_TIN-LOG2_TOUT:0] tout_slice_cnt;
wire                        tout_slice_cnt_will_update_now = len_cnt_will_update_now & len_cnt_is_max_now;
wire                        tout_slice_cnt_is_max_now = (tout_slice_cnt == tout_slice_cnt_max);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        tout_slice_cnt <= 0;
    else
        if (tout_slice_cnt_will_update_now)
        begin
            if (tout_slice_cnt_is_max_now)
                tout_slice_cnt <= 0;
            else
                tout_slice_cnt <= tout_slice_cnt + 1;
        end

reg  [log2_CH-1:0]               chin;
reg  [log2_CH+log2_W+log2_H-1:0] chin_bias;
wire                             chin_will_update_now = tout_slice_cnt_will_update_now & tout_slice_cnt_is_max_now;
wire                             chin_is_max_now = (chin == CHin_div_Tin - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        chin <= 0;
        chin_bias <= 0;
    end
    else
    begin
        if (chin_will_update_now)
        begin
            if (chin_is_max_now)
            begin
                chin <= 0;
                chin_bias <= 0;
            end
            else
            begin
                chin <= chin + 1;
                chin_bias <= chin_bias + Hin_x_Win;
            end
        end
    end

reg  [log2_W-log2_AXI_BURST_LEN-1:0] w_burst_cnt;
reg  [log2_W-1:0]                    w_burst_cnt_bias;
wire                                 w_burst_cnt_will_update_now = chin_will_update_now & chin_is_max_now;
wire                                 w_burst_cnt_is_max_now = (w_burst_cnt == ((Win - 1) >> log2_AXI_BURST_LEN));
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        w_burst_cnt <= 0;
        w_burst_cnt_bias <= 0;
    end
    else
    begin
        if (w_burst_cnt_will_update_now)
        begin
            if (w_burst_cnt_is_max_now)
            begin
                w_burst_cnt <= 0;
                w_burst_cnt_bias <= 0;
            end
            else
            begin
                w_burst_cnt <= w_burst_cnt + 1;
                w_burst_cnt_bias <= w_burst_cnt_bias + AXI_BURST_LEN;
            end
        end
    end

reg  [log2_H-1:0]        hin;
reg  [log2_H+log2_W-1:0] hin_bias;
wire                     hin_will_update_now = w_burst_cnt_will_update_now & w_burst_cnt_is_max_now;
wire                     hin_is_max_now = (hin == Hin - 1);
always @(posedge clk or negedge rst_n)
    if (~rst_n)
    begin
        hin <= 0;
        hin_bias <= 0;
    end
    else
    begin
        if (hin_will_update_now)
        begin
            if (hin_is_max_now)
            begin
                hin <= 0;
                hin_bias <= 0;
            end
            else
            begin
                hin <= hin + 1;
                hin_bias <= hin_bias + Win;
            end
        end
    end

assign len_cur = w_burst_cnt_is_max_now ? (Win[log2_AXI_BURST_LEN-1:0] - 1) : (AXI_BURST_LEN - 1);
assign tout_slice_cnt_max = chin_is_max_now ? CHin_res_Tin_div_Tout_minus1 : (BASE_TIN_DIV_TOUT - 1);

reg [LOG2_TIN-LOG2_TOUT:0] tout_slice_cnt_max_d;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        tout_slice_cnt_max_d <= 0;
    else
        tout_slice_cnt_max_d <= tout_slice_cnt_max;

//=== 2. 行缓存、SRAM 写使能与写地址 ================================
wire [log2_AXI_BURST_LEN-1:0] mem_rd_addr = len_cnt;

wire mem_rd_en = tout_slice_cnt_is_max_now & len_cnt_will_update_now;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dma2buf_DAT_wr_en <= 1'b0;
    else
        dma2buf_DAT_wr_en <= mem_rd_en;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        dma2buf_DAT_wr_addr <= 0;
    else
        dma2buf_DAT_wr_addr <= (chin_bias + hin_bias) + (w_burst_cnt_bias + len_cnt);

reg [TOUT*DAT_DW*Tb-1:0] rd_resp_pkt_d;
always @(posedge clk or negedge rst_n)
    if (~rst_n)
        rd_resp_pkt_d <= 0;
    else
        if (mem_rd_en)
            rd_resp_pkt_d <= rd_resp_pkt;

wire [TOUT*DAT_DW*Tb-1:0]    mem_out[BASE_TIN_DIV_TOUT-1:0];
reg  [BASE_TIN_DIV_TOUT-1:0] mem_wr_en;

genvar j;
generate
    for (j = 0; j < BASE_TIN_DIV_TOUT - 1; j = j + 1)
    begin:mem
        always @(*)
            mem_wr_en[j] = (tout_slice_cnt == j) & len_cnt_will_update_now;

        conv_dma_dat_line #(.TOUT(TOUT), .DAT_DW(DAT_DW), .Tb(Tb),
                        .log2_AXI_BURST_LEN (log2_AXI_BURST_LEN),
                        .AXI_BURST_LEN(AXI_BURST_LEN)) u_tp_dat_mem
        (
            .clk   (clk),

            .wr_en (mem_wr_en[j]),
            .waddr (len_cnt),
            .wdata (rd_resp_pkt),

            .rd_en (mem_rd_en),
            .raddr (mem_rd_addr),
            .rdata (mem_out[j])
        );
    end
endgenerate

//=== 3. 拼字 ======================================================
// tp_mem_out[j][b][i]:第 j 个片的第 i 个通道(8 位)。最后一个下标位置放的是刚收到的那一片。
reg [DAT_DW-1:0] tp_mem_out[BASE_TIN_DIV_TOUT-1:0][Tb-1:0][TOUT-1:0];
genvar i, b;
generate
    for (b = 0; b < Tb; b = b + 1)
    begin:DAT_b
        for (i = 0; i < TOUT; i = i + 1)
        begin:DAT_tout
            for (j = 0; j < (BASE_TIN_DIV_TOUT - 1); j = j + 1)
            begin:DAT_tin
                always @(*) tp_mem_out[j][b][i] = mem_out[j][(b*TOUT+i)*DAT_DW+:DAT_DW];
            end

            always @(*) tp_mem_out[BASE_TIN_DIV_TOUT-1][b][i] = rd_resp_pkt_d[(b*TOUT+i)*DAT_DW+:DAT_DW];

            for (j = 0; j < BASE_TIN_DIV_TOUT; j = j + 1)
            begin:out

                always @(*)
                    if (tout_slice_cnt_max_d <= BASE_TIN_DIV_TOUT - 1)
                    begin
                        if (j < tout_slice_cnt_max_d)
                            dma2buf_DAT_wr_data[(b*BASE_TIN_DIV_TOUT*TOUT+j*TOUT+i)*DAT_DW+:DAT_DW] = tp_mem_out[j][b][i];
                        else
                            if (j == tout_slice_cnt_max_d)
                                dma2buf_DAT_wr_data[(b*BASE_TIN_DIV_TOUT*TOUT+j*TOUT+i)*DAT_DW+:DAT_DW] = rd_resp_pkt_d[(b*TOUT+i)*DAT_DW+:DAT_DW];
                            else
                                dma2buf_DAT_wr_data[(b*BASE_TIN_DIV_TOUT*TOUT+j*TOUT+i)*DAT_DW+:DAT_DW] = 0;
                    end
                    else
                        dma2buf_DAT_wr_data[(b*BASE_TIN_DIV_TOUT*TOUT+j*TOUT+i)*DAT_DW+:DAT_DW] = tp_mem_out[j][b][i];
            end
        end
    end
endgenerate

//=== 4. 行进度上报、working、探针 ==================================
common_misc_vld_shift #
(
   .DATA_WIDTH (log2_CH + 2 + log2_H),
   .DEPTH      (2)
)u_vld_shift
(
   .clk      (clk),
   .rst_n    (rst_n),
   .data_in  ({chin,            chin_will_update_now, hin_will_update_now, hin}),
   .data_out ({wr_dat_chin_num, wr_dat_chin_num_updt, wr_dat_hin_num_updt, wr_dat_hin_num})
);

reg working;
assign dma_dat_done = hin_will_update_now & hin_is_max_now;

always @(posedge clk or negedge rst_n)
    if (~rst_n)
        working <= 1'b0;
    else
        if (start)
            working <= 1'b1;
        else
            if (dma_dat_done)
                working <= 1'b0;

assign rd_resp_rdy = working;
assign rd_fifo_pop = rd_resp_vld & rd_resp_rdy;
// ILA:数据读消费端 —— working(=rready)冻0 而 rvld=1 = 数据侧死锁
`ACC_DBG_PROBE wire dbg_dat_working = working;
`ACC_DBG_PROBE wire dbg_dat_rvld    = rd_resp_vld;
`ACC_DBG_PROBE wire dbg_dat_done    = dma_dat_done;


endmodule
