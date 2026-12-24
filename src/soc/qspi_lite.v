//-----------------------------------------------------------------
// qspi_lite.v —— 命令式 QSPI flash 控制器(单线 SPI mode 0)
//
//   挂在 SoC 的 AXI-Lite 上(基址 0x95000000),软件/JTAG 用"命令式"寄存器
//   驱动它对外部 SPI flash(如 W25Q256)收发:写 CMD/ADDR/LEN/数据,置 go,
//   轮询 done,读回数据。对外暴露标准 SPI 4 线(cs/clk/mosi/miso)。
//
//   寄存器(偏移,相对 0x95000000):
//     0x00 CMD     [7:0]  flash 命令字节(0x9F 读 JEDEC ID / 0x03 读 / 0x02 页编程 ...)
//     0x04 ADDR    [31:0] flash 地址
//     0x08 LEN     [15:0] 数据字节数(命令+地址之后收/发多少字节)
//     0x0C CTRL    [0]go(写 1 启动一次事务,自清) [1]has_addr [2]has_data
//                  [3]is_write(1=写方向,把 WDATA 发出去;0=读方向,收到 RDATA)
//                  [8]addr_4byte(地址 4 字节,否则 3 字节)
//     0x10 STATUS  [0]busy [1]done(事务完成,读 STATUS 或发新 go 清)
//     0x14 WDATA   写:push 一个字节进 TX FIFO(发数据前先填够 LEN 个)
//     0x18 RDATA   读:pop 一个字节出 RX FIFO(读方向事务完后读 LEN 次)
//     0x1c FIFOCNT [7:0]rx_count [15:8]tx_count(调试用)
//
//   只做单线(1-1-1) SPI。四线 QSPI 加速留待以后(引脚已引出)。
//-----------------------------------------------------------------
module qspi_lite
(
     input          clk_i          // 时钟
    ,input          rst_i          // 复位,高有效
    // AXI-Lite slave (cfg_*)
    ,input          cfg_awvalid_i  // 写地址通道:有效
    ,input  [31:0]  cfg_awaddr_i   // 写地址通道:首拍地址
    ,input          cfg_wvalid_i   // 写数据通道:有效
    ,input  [31:0]  cfg_wdata_i    // 写数据通道:数据
    ,input  [3:0]   cfg_wstrb_i    // 写数据通道:字节选通
    ,input          cfg_bready_i   // 写响应通道:就绪
    ,input          cfg_arvalid_i  // 读地址通道:有效
    ,input  [31:0]  cfg_araddr_i   // 读地址通道:首拍地址
    ,input          cfg_rready_i   // 读数据通道:就绪
    ,output         cfg_awready_o  // 写地址通道:就绪
    ,output         cfg_wready_o   // 写数据通道:就绪
    ,output         cfg_bvalid_o   // 写响应通道:有效
    ,output [1:0]   cfg_bresp_o    // 写响应通道:响应码
    ,output         cfg_arready_o  // 读地址通道:就绪
    ,output         cfg_rvalid_o   // 读数据通道:有效
    ,output [31:0]  cfg_rdata_o    // 读数据通道:数据
    ,output [1:0]   cfg_rresp_o    // 读数据通道:响应码
    // SPI flash 引脚(单线:mosi=DIO, miso=DO)
    ,input          spi_miso_i     // SPI 主入从出
    ,output         spi_clk_o      // SPI 时钟
    ,output         spi_mosi_o     // SPI 主出从入
    ,output         spi_cs_o       // SPI 片选
    ,output         intr_o         // 事务完成中断(= done 位)
);

//-----------------------------------------------------------------
// 寄存器偏移
//-----------------------------------------------------------------
localparam REG_CMD    = 8'h00;
localparam REG_ADDR   = 8'h04;
localparam REG_LEN    = 8'h08;
localparam REG_CTRL   = 8'h0c;
localparam REG_STATUS = 8'h10;
localparam REG_WDATA  = 8'h14;
localparam REG_RDATA  = 8'h18;
localparam REG_FIFOCNT= 8'h1c;

// SPI 时钟分频:每个 SCK 半周期 = SCK_DIV 个 clk_i
localparam [7:0] SCK_DIV = 8'd4;

//-----------------------------------------------------------------
// AXI-Lite 握手(照 spi_lite 的风格)
//-----------------------------------------------------------------
wire read_en_w  = cfg_arvalid_i & cfg_arready_o;
wire write_en_w = cfg_awvalid_i & cfg_awready_o;

assign cfg_arready_o = ~cfg_rvalid_o;
// AW 和 W 只在同一拍一起收:写的数据是 AW 握手那一拍的 cfg_wdata_i,只有一路有效时两路都不收
// (AWREADY / WREADY 若不看对方的 VALID,主机先给 AW、后给 W 时会把无效数据写进去;
//  交付 SoC 里的主机都是 AW、W 同拍给。docs/rtl-cleanup/2026-12-07-cache-fix.md)
assign cfg_awready_o = ~cfg_bvalid_o && ~cfg_arvalid_i && cfg_wvalid_i;
assign cfg_wready_o  = ~cfg_bvalid_o && ~cfg_arvalid_i && cfg_awvalid_i;

wire [7:0] wr_off_w = cfg_awaddr_i[7:0];
wire [7:0] rd_off_w = cfg_araddr_i[7:0];
wire wr_cmd_w    = write_en_w && (wr_off_w == REG_CMD);
wire wr_addr_w   = write_en_w && (wr_off_w == REG_ADDR);
wire wr_len_w    = write_en_w && (wr_off_w == REG_LEN);
wire wr_ctrl_w   = write_en_w && (wr_off_w == REG_CTRL);
wire wr_wdata_w  = write_en_w && (wr_off_w == REG_WDATA);
wire rd_rdata_w  = read_en_w  && (rd_off_w == REG_RDATA);

//-----------------------------------------------------------------
// 配置寄存器
//-----------------------------------------------------------------
reg [7:0]  cmd_q;
reg [31:0] addr_q;
reg [15:0] len_q;
reg        ctrl_has_addr_q, ctrl_has_data_q, ctrl_is_write_q, ctrl_addr4_q;

always @ (posedge clk_i or posedge rst_i)
if (rst_i) begin
    cmd_q <= 8'b0; addr_q <= 32'b0; len_q <= 16'b0;
    ctrl_has_addr_q <= 1'b0; ctrl_has_data_q <= 1'b0;
    ctrl_is_write_q <= 1'b0; ctrl_addr4_q <= 1'b0;
end else begin
    if (wr_cmd_w)  cmd_q  <= cfg_wdata_i[7:0];
    if (wr_addr_w) addr_q <= cfg_wdata_i;
    if (wr_len_w)  len_q  <= cfg_wdata_i[15:0];
    if (wr_ctrl_w) begin
        ctrl_has_addr_q <= cfg_wdata_i[1];
        ctrl_has_data_q <= cfg_wdata_i[2];
        ctrl_is_write_q <= cfg_wdata_i[3];
        ctrl_addr4_q    <= cfg_wdata_i[8];
    end
end

wire go_w = wr_ctrl_w && cfg_wdata_i[0];

//-----------------------------------------------------------------
// TX / RX FIFO(深度 256,够一页)
//-----------------------------------------------------------------
reg  [7:0] tx_mem_q [0:255];
reg  [7:0] tx_wptr_q, tx_rptr_q;
reg  [7:0] rx_mem_q [0:255];
reg  [7:0] rx_wptr_q, rx_rptr_q;

wire [7:0] tx_count_w = tx_wptr_q - tx_rptr_q;
wire [7:0] rx_count_w = rx_wptr_q - rx_rptr_q;
wire       tx_empty_w = (tx_wptr_q == tx_rptr_q);

//-----------------------------------------------------------------
// 事务状态机
//-----------------------------------------------------------------
localparam S_IDLE  = 3'd0;
localparam S_CMD   = 3'd1;  // 发命令字节
localparam S_ADDR  = 3'd2;  // 发地址字节
localparam S_DATA  = 3'd3;  // 收/发数据字节
localparam S_DONE  = 3'd4;

reg [2:0]  state_q;
reg [7:0]  sck_cnt_q;       // SCK 半周期分频计数
reg        sck_q;           // SCK 电平
reg        cs_q;            // CS(低有效,这里存"激活=0")
reg [3:0]  bit_cnt_q;       // 当前字节已传 bit 数(0..8)
reg [7:0]  shift_tx_q;      // 发移位寄存器
reg [7:0]  shift_rx_q;      // 收移位寄存器
reg [2:0]  addr_bytes_q;    // 本次要发几个地址字节(3 或 4)
reg [2:0]  addr_idx_q;      // 已发地址字节数
reg [15:0] data_idx_q;      // 已传数据字节数
reg        busy_q, done_q;
reg        mosi_q;

// SCK 边沿脉冲:sck_cnt 到 0 时翻转 SCK
wire sck_tick_w = (sck_cnt_q == 8'd0);

// 当前要发的地址字节(MSB first;4 字节从 bit31,3 字节从 bit23)
wire [7:0] addr_byte_w =
      (addr_bytes_q == 3'd4) ?
        ((addr_idx_q==0)?addr_q[31:24]:(addr_idx_q==1)?addr_q[23:16]:
         (addr_idx_q==2)?addr_q[15:8]:addr_q[7:0])
      : ((addr_idx_q==0)?addr_q[23:16]:(addr_idx_q==1)?addr_q[15:8]:addr_q[7:0]);

// 数据阶段:写方向从 TX FIFO 取,读方向发 0x00
wire [7:0] tx_data_byte_w = ctrl_is_write_q ? tx_mem_q[tx_rptr_q] : 8'h00;

// 下一个要发的源字节(按相位:命令/地址/数据)。phase_q 表示当前正在发哪个字节,
// 这里给出"当前字节传完后,下一个字节"的来源。
// 字节阶段计数:用 state_q + 各 idx 表达。
// 本次事务要发的"前导字节数"(命令1 + 地址addr_bytes),数据阶段单独计。

reg [7:0]  cur_byte_q;   // 当前正在移位发出的字节(已锁存)
reg [15:0] data_total_q; // 数据阶段总字节数

// 取下一字节的组合函数:给定将进入的 state 和 idx
// (在字节边界调用,决定下一个 cur_byte / mosi)

integer i;
always @ (posedge clk_i or posedge rst_i)
if (rst_i) begin
    state_q <= S_IDLE; sck_cnt_q <= 8'b0; sck_q <= 1'b0; cs_q <= 1'b0;
    bit_cnt_q <= 4'b0; shift_tx_q <= 8'b0; shift_rx_q <= 8'b0;
    addr_bytes_q <= 3'b0; addr_idx_q <= 3'b0; data_idx_q <= 16'b0;
    busy_q <= 1'b0; done_q <= 1'b0; mosi_q <= 1'b0;
    cur_byte_q <= 8'b0; data_total_q <= 16'b0;
    tx_wptr_q <= 8'b0; tx_rptr_q <= 8'b0; rx_wptr_q <= 8'b0; rx_rptr_q <= 8'b0;
end else begin

    // ---- FIFO push/pop(软件侧)----
    if (wr_wdata_w) begin
        tx_mem_q[tx_wptr_q] <= cfg_wdata_i[7:0];
        tx_wptr_q <= tx_wptr_q + 8'd1;
    end
    if (rd_rdata_w && (rx_count_w != 8'd0))
        rx_rptr_q <= rx_rptr_q + 8'd1;

    // ---- 启动一次事务 ----
    if (go_w && state_q == S_IDLE) begin
        busy_q     <= 1'b1;
        done_q     <= 1'b0;
        cs_q       <= 1'b1;          // CS 激活(对外 spi_cs_o = ~cs_q)
        sck_q      <= 1'b0;          // CPOL=0,空闲低
        sck_cnt_q  <= SCK_DIV;
        bit_cnt_q  <= 4'd0;
        cur_byte_q <= cmd_q;         // 先发命令字节
        mosi_q     <= cmd_q[7];      // CS 拉低后即驱动 MSB(第一个上升沿前稳定)
        addr_bytes_q <= ctrl_addr4_q ? 3'd4 : 3'd3;
        addr_idx_q <= 3'd0;
        data_idx_q <= 16'd0;
        data_total_q <= len_q;
        state_q    <= S_CMD;
    end
    else if (state_q != S_IDLE && state_q != S_DONE) begin
        // ---- SCK 半周期分频 ----
        if (!sck_tick_w)
            sck_cnt_q <= sck_cnt_q - 8'd1;
        else begin
            sck_cnt_q <= SCK_DIV;
            sck_q     <= ~sck_q;

            if (~sck_q) begin
                //========== 即将产生上升沿:采样 MISO,bit 计数 +1 ==========
                // mode 0:数据在上升沿被采样。把 miso 移进接收移位寄存器。
                shift_rx_q <= {shift_rx_q[6:0], spi_miso_i};
                bit_cnt_q  <= bit_cnt_q + 4'd1;   // 数到 8 个上升沿 = 一字节
            end else begin
                //========== 即将产生下降沿:处理 bit 边界、驱动下一 MOSI ==========
                if (bit_cnt_q == 4'd8) begin
                    //---- 一个字节传完(已采满 8 个上升沿)----
                    bit_cnt_q <= 4'd0;   // 复位,下一字节由后续上升沿重新计 1..8

                    // 读方向 + 数据阶段:把刚收满的字节存 RX FIFO
                    // (8 个上升沿已把整字节移进 shift_rx_q)
                    if (state_q == S_DATA && !ctrl_is_write_q) begin
                        rx_mem_q[rx_wptr_q] <= shift_rx_q;
                        rx_wptr_q <= rx_wptr_q + 8'd1;
                    end
                    shift_rx_q <= 8'b0;   // 清空,下一字节从干净状态移入(避免残留泄漏)

                    // ---- 决定下一个字节(状态转移)----
                    case (state_q)
                    S_CMD: begin
                        if (ctrl_has_addr_q) begin
                            cur_byte_q <= addr_byte_w;
                            mosi_q     <= addr_byte_w[7];
                            addr_idx_q <= addr_idx_q + 3'd1;
                            state_q    <= S_ADDR;
                        end else if (ctrl_has_data_q && data_total_q != 16'd0) begin
                            cur_byte_q <= tx_data_byte_w;
                            mosi_q     <= tx_data_byte_w[7];
                            if (ctrl_is_write_q) tx_rptr_q <= tx_rptr_q + 8'd1;
                            state_q    <= S_DATA;
                        end else
                            state_q <= S_DONE;
                    end
                    S_ADDR: begin
                        if (addr_idx_q < addr_bytes_q) begin
                            cur_byte_q <= addr_byte_w;
                            mosi_q     <= addr_byte_w[7];
                            addr_idx_q <= addr_idx_q + 3'd1;
                        end else if (ctrl_has_data_q && data_total_q != 16'd0) begin
                            cur_byte_q <= tx_data_byte_w;
                            mosi_q     <= tx_data_byte_w[7];
                            if (ctrl_is_write_q) tx_rptr_q <= tx_rptr_q + 8'd1;
                            state_q    <= S_DATA;
                        end else
                            state_q <= S_DONE;
                    end
                    S_DATA: begin
                        data_idx_q <= data_idx_q + 16'd1;
                        if (data_idx_q + 16'd1 >= data_total_q)
                            state_q <= S_DONE;
                        else begin
                            cur_byte_q <= tx_data_byte_w;
                            mosi_q     <= tx_data_byte_w[7];
                            if (ctrl_is_write_q) tx_rptr_q <= tx_rptr_q + 8'd1;
                        end
                    end
                    default: state_q <= S_DONE;
                    endcase
                end else begin
                    //---- 字节内(下降沿):移位驱动下一 bit(上升沿前稳定);bit_cnt 由上升沿数 ----
                    cur_byte_q <= {cur_byte_q[6:0], 1'b0};
                    mosi_q     <= cur_byte_q[6];
                end
            end
        end
    end

    // ---- 完成:拉高 CS,回 IDLE ----
    if (state_q == S_DONE) begin
        cs_q    <= 1'b0;
        sck_q   <= 1'b0;
        busy_q  <= 1'b0;
        done_q  <= 1'b1;
        state_q <= S_IDLE;
    end

    // 读 STATUS 或发新 go 清 done
    if (go_w) done_q <= 1'b0;
end

//-----------------------------------------------------------------
// 读 mux
//-----------------------------------------------------------------
reg [31:0] data_r;
always @ * begin
    data_r = 32'b0;
    case (rd_off_w)
    REG_CMD:    data_r = {24'b0, cmd_q};
    REG_ADDR:   data_r = addr_q;
    REG_LEN:    data_r = {16'b0, len_q};
    REG_CTRL:   data_r = {23'b0, ctrl_addr4_q, 4'b0, ctrl_is_write_q,
                          ctrl_has_data_q, ctrl_has_addr_q, 1'b0};
    REG_STATUS: data_r = {30'b0, done_q, busy_q};
    REG_RDATA:  data_r = {24'b0, rx_mem_q[rx_rptr_q]};
    REG_FIFOCNT:data_r = {16'b0, tx_count_w, rx_count_w};
    default:    data_r = 32'b0;
    endcase
end

//-----------------------------------------------------------------
// RVALID / 读响应
//-----------------------------------------------------------------
reg rvalid_q;
always @ (posedge clk_i or posedge rst_i)
if (rst_i)            rvalid_q <= 1'b0;
else if (read_en_w)   rvalid_q <= 1'b1;
else if (cfg_rready_i) rvalid_q <= 1'b0;
assign cfg_rvalid_o = rvalid_q;

reg [31:0] rd_data_q;
always @ (posedge clk_i or posedge rst_i)
if (rst_i)                          rd_data_q <= 32'b0;
else if (!cfg_rvalid_o || cfg_rready_i) rd_data_q <= data_r;
assign cfg_rdata_o = rd_data_q;
assign cfg_rresp_o = 2'b0;

//-----------------------------------------------------------------
// BVALID / 写响应
//-----------------------------------------------------------------
reg bvalid_q;
always @ (posedge clk_i or posedge rst_i)
if (rst_i)             bvalid_q <= 1'b0;
else if (write_en_w)   bvalid_q <= 1'b1;
else if (cfg_bready_i) bvalid_q <= 1'b0;
assign cfg_bvalid_o = bvalid_q;
assign cfg_bresp_o  = 2'b0;

//-----------------------------------------------------------------
// SPI 引脚输出
//-----------------------------------------------------------------
assign spi_clk_o  = sck_q;
assign spi_mosi_o = mosi_q;
assign spi_cs_o   = ~cs_q;          // 低有效
assign intr_o     = done_q;         // 事务完成中断(简单版)

endmodule
