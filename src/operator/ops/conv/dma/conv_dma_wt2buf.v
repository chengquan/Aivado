`include "CONV_defines.vh"
`include "acc_dbg.vh"
//=================================================================
// conv_dma_wt2buf —— 收权重的读响应,攒成「一组」(WT_BRAM_NUM 行,每行 TIN*WT_DW 位)写进权重 SRAM。
//   被 conv_dma_wt 例化。
//
//   MULTI_WT_BUF 分支(Tout=4 档以外都走这里):
//     WRITE_FACTOR = WT_BRAM_NUM*TIN*WT_DW / AXI_DW 拍攒一组(FP 档恒 1)(beat_cnt 数拍,dff_line 攒数据);
//     攒齐的下一拍 dma2buf_WT_wr_en=1,写地址 = 组号(wr_cnt)* WT_BRAM_NUM;
//     一共 total_transfer_nums / WRITE_FACTOR 组,最后一组攒齐的那一拍给 done。
//   else 分支:同样的逻辑按「一行 = TIN*WT_DW/AXI_DW 拍」又写了一遍。
//
//   接口:
//     rd_resp_vld/rdy/pkt     rdy = working;每消费一拍给一次 rd_fifo_pop。
//     dma2buf_WT_wr_*         SRAM 写口,没有握手。
//     wr_wt_addr_dma(_updt)   已经写到的最高行地址(= 写地址 + WT_BRAM_NUM-1),与写使能同拍更新;
//                             取数侧据此放行权重读。
//
//   ⚠ MULTI_WT_BUF 分支的 wr_cnt_max 没有 total_transfer_nums==0 的保护(那时是全 1),else 分支有。
//   dbg_* 是 ILA 探针(`ACC_DBG_PROBE)。
//=================================================================
module conv_dma_wt2buf #
(
    parameter TOUT        = 8,                                                          // 输出通道并行度,一组 TOUT 个通道(默认档 8,CNN 档 32)
    parameter TIN         = 16,                                                         // 输入通道并行度(conv_top 传)
    parameter DAT_DW      = 8,                                                          // 激活位宽:INT8 档 8,FP16 档 16(定 AXI_DW)
    parameter WT_DW       = 8,                                                          // 权重位宽:INT8 档 8,FP16×INT4 档 4
    parameter Tb          = 1,                                                          // 并行份数,恒 1
    parameter AXI_DW      = DAT_DW * TOUT * Tb,                                         // 对外 AXI 数据宽 = DAT_DW·TOUT 位,一拍 = 一个像素的 TOUT 个激活
    parameter WT_BRAM_NUM = ((AXI_DW / WT_DW / TIN) > 0 ? (AXI_DW / WT_DW / TIN) : 1),  // ≥1保护(窄AXI靠wt2buf factor攒笔补足)
    // WT total bit budget (log2) — the settable knob; default == global macro.
    parameter WT_BUF_LOG2BITS      = 20,                                                    // 权重 SRAM 总位数的 log2(容量旋钮,默认 20)
    parameter SINGLE_WT_BRAM_DEPTH = (1 << WT_BUF_LOG2BITS) / (WT_DW * TIN) / WT_BRAM_NUM,  // 每块权重 SRAM 的行数(一行 `I8_WT_BRAM_WIDTH 位)
    parameter LOG2_WT_BUF_DEPTH    = $clog2(SINGLE_WT_BRAM_DEPTH) + $clog2(WT_BRAM_NUM)     // 权重 SRAM 地址位宽 = 块内地址位宽 + 块号位宽
)
(
    input                                  clk,                  // 时钟
    input                                  rst_n,                // 复位,低有效

    // from CSR
    input                                  start,                // 启动脉冲,一拍
    input      [32-1:0]                    total_transfer_nums,  // 权重一共几拍(一拍 AXI_DW 位)
    output                                 done,                 // 权重收完:最后一组攒齐的那一拍(下一拍写 SRAM),一拍脉冲

    // rd response from MCIF
    input                                  rd_resp_vld,          // MCIF 读响应(数据):有效
    output                                 rd_resp_rdy,          // MCIF 读响应(数据):就绪
    input      [AXI_DW-1:0]                rd_resp_pkt,          // 读回的一拍权重,AXI_DW 位
    output                                 rd_fifo_pop,          // 每收下一拍给一拍,还 MCIF 一个信用

    // wt to BUF
    output reg                             dma2buf_WT_wr_en,     // 权重 SRAM 写使能,一拍写一组 WT_BRAM_NUM 行
    output reg [LOG2_WT_BUF_DEPTH-1:0]     dma2buf_WT_wr_addr,   // 这一组第一行的地址 = 组号·WT_BRAM_NUM

`ifdef MULTI_WT_BUF
    // 攒笔后输出 = WT_BRAM_NUM 个 base_Tin*WT_DW(=128)行 = WT_BRAM_NUM*128。
    //   窄 AXI(8*Tout)下一笔<一行,靠 dff_line 攒 WRITE_FACTOR 笔拼满(见下)。
    output reg [WT_BRAM_NUM*TIN*WT_DW-1:0] dma2buf_WT_wr_data,   // 一组 WT_BRAM_NUM 行,先收到的拍在低位
`else
    output reg [TIN*WT_DW-1:0]             dma2buf_WT_wr_data,   // 一行 TIN 个权重,先收到的拍在低位
`endif

    // wt information to BUF
    output                                 wr_wt_addr_updt,      // = 写使能,wr_wt_addr_dma 更新的那一拍
    output reg [LOG2_WT_BUF_DEPTH-1:0]     wr_wt_addr_dma        // 已写进权重 SRAM 的最高行地址
);


`ifdef MULTI_WT_BUF
    // 窄 AXI(8*Tout)攒笔:一笔 AXI=AXI_DW 位,一组写出=WT_BRAM_NUM 行(每行 128)。
    //   WRITE_FACTOR = 攒几笔凑齐一组写出。
    //     Tout8: WT_BRAM_NUM=1,AXI_DW=64 → (1*128)/64 = 2(攒2笔成128)
    //     Tout16:WT_BRAM_NUM=1,AXI_DW=128→ (1*128)/128= 1(1笔1行,直通)
    //     Tout32:WT_BRAM_NUM=2,AXI_DW=256→ (2*128)/256= 1(1笔2行横切,直通)
    //   一个公式覆盖三档,WRITE_FACTOR=1 时退化为原"一笔直写"。
    localparam WT_GROUP_WIDTH    = WT_BRAM_NUM * TIN * WT_DW;  // 一组写出宽
    localparam WRITE_FACTOR      = WT_GROUP_WIDTH / AXI_DW;    // 攒几笔
    localparam LOG2_WRITE_FACTOR = $clog2(WRITE_FACTOR);

    // 笔内计数 beat_cnt:0..WRITE_FACTOR-1,每收一笔自增,满即攒齐一组。
    //   WRITE_FACTOR=1 时 beat_cnt 恒 0(beat_cnt_is_max_now 恒真,退化为一笔直写)。
    reg  [31:0] beat_cnt;
    wire        beat_now = rd_resp_vld & rd_resp_rdy;
    wire        beat_cnt_is_max_now = (beat_cnt == WRITE_FACTOR - 1);
    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            beat_cnt <= 0;
        else
            if (beat_now)
                beat_cnt <= beat_cnt_is_max_now ? 0 : (beat_cnt + 1);

    // 行(组)计数 wr_cnt:每攒齐一组才进 1。wr_cnt_max = 总组数-1。
    wire [32-1:0] wr_cnt_max = (total_transfer_nums >> LOG2_WRITE_FACTOR) - 1;  // 组数=总笔数/WRITE_FACTOR
    reg  [32-1:0] wr_cnt;
    wire          wr_cnt_is_max_now = (wr_cnt == wr_cnt_max);
    wire          wr_cnt_will_update_now = beat_now & beat_cnt_is_max_now;      // 攒齐一组才更新行
    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            wr_cnt <= 0;
        else
            if (wr_cnt_will_update_now)
                wr_cnt <= wr_cnt_is_max_now ? 0 : (wr_cnt + 1);

    reg working;
    assign done = wr_cnt_is_max_now & wr_cnt_will_update_now;
    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            working <= 1'b0;
        else
            if (start)
                working <= 1'b1;
            else
                if (done)
                    working <= 1'b0;

//////////////// dma2buf_WT write ////////////////////
    // 攒笔寄存器:第 beat_cnt 笔写进第 beat_cnt 个 AXI_DW 切片,凑满 WT_GROUP_WIDTH。
    reg [WT_GROUP_WIDTH-1:0] dff_line;
    always @(posedge clk)
        if (beat_now)
            dff_line[AXI_DW*beat_cnt +: AXI_DW] <= rd_resp_pkt;

    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            dma2buf_WT_wr_en <= 1'b0;
        else
            dma2buf_WT_wr_en <= wr_cnt_will_update_now;

    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            dma2buf_WT_wr_addr <= 0;
        else
            if (wr_cnt_will_update_now)
                dma2buf_WT_wr_addr <= wr_cnt * WT_BRAM_NUM;

    always @(*) wr_wt_addr_dma = dma2buf_WT_wr_addr + WT_BRAM_NUM - 1;
    always @(*) dma2buf_WT_wr_data = dff_line;   // 攒齐一组整体写出

    assign rd_resp_rdy = working;
    assign rd_fifo_pop = rd_resp_vld & rd_resp_rdy;
    assign wr_wt_addr_updt = dma2buf_WT_wr_en;

`else

///////////////// cnt for wt             ////////////////////////
    parameter factor = (WT_DW * TIN) / AXI_DW;
    reg  [31:0] beat_cnt;
    wire        beat_cnt_is_max_now = (beat_cnt == (WT_DW * TIN) / AXI_DW - 1);
    wire        beat_cnt_will_update_now = rd_resp_vld & rd_resp_rdy;
    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            beat_cnt <= 0;
        else
            if (beat_cnt_will_update_now)
            begin
                if (beat_cnt_is_max_now)
                    beat_cnt <= 0;
                else
                    beat_cnt <= beat_cnt + 1;
            end

    wire [32-1:0] wr_cnt_max = total_transfer_nums == 0 ? 0 : (total_transfer_nums >> $clog2(factor)) - 1;
    reg  [32-1:0] wr_cnt;
    wire          wr_cnt_is_max_now = (wr_cnt == wr_cnt_max);
    wire          wr_cnt_will_update_now = beat_cnt_is_max_now & beat_cnt_will_update_now;
    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            wr_cnt <= 0;
        else
            if (wr_cnt_will_update_now)
            begin
                if (wr_cnt_is_max_now)
                    wr_cnt <= 0;
                else
                    wr_cnt <= wr_cnt + 1;
            end

    reg working;
    assign done = wr_cnt_is_max_now & wr_cnt_will_update_now;
    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            working <= 1'b0;
        else
            if (start)
                working <= 1'b1;
            else
                if (done)
                    working <= 1'b0;

//////////////// dma2buf_WT write ////////////////////
    reg [TIN*WT_DW-1:0] dff_line;
    always @(posedge clk)
        if (beat_cnt_will_update_now)
            dff_line[AXI_DW*beat_cnt+:AXI_DW] <= rd_resp_pkt;

    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            dma2buf_WT_wr_en <= 1'b0;
        else
            dma2buf_WT_wr_en <= wr_cnt_will_update_now;

    always @(posedge clk or negedge rst_n)
        if (~rst_n)
            dma2buf_WT_wr_addr <= 0;
        else
            if (wr_cnt_will_update_now)
                dma2buf_WT_wr_addr <= wr_cnt * WT_BRAM_NUM;


    always @(*) wr_wt_addr_dma = dma2buf_WT_wr_addr + WT_BRAM_NUM - 1;
    always @(*) dma2buf_WT_wr_data = dff_line;

    assign rd_resp_rdy = working;
    assign rd_fifo_pop = rd_resp_vld & rd_resp_rdy;
    assign wr_wt_addr_updt = dma2buf_WT_wr_en;
`endif
// ILA:权重读消费端 —— rrdy 冻0 而 rvld=1 = 权重侧死锁
`ACC_DBG_PROBE wire dbg_wt_rrdy = rd_resp_rdy;
`ACC_DBG_PROBE wire dbg_wt_rvld = rd_resp_vld;
endmodule
