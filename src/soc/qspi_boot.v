//-----------------------------------------------------------------
// qspi_boot.v —— QSPI flash 硬件引导器(boot-from-flash)
//
//   复位后,根据 boot_mode_i(一个 I/O 控制位)决定 SoC 启动来源:
//
//     boot_mode_i = 0 :【从 flash 拷贝到 RAM】(copy-to-RAM,默认)
//        CPU 保持复位期间,本模块化身 SPI 主机 + AXI 写引擎:
//          1) 0x03 READ 从 flash 偏移 BOOT_SRC 连续读 BOOT_LEN 字节;
//          2) 每攒满 4 字节(小端)经 mem_* AXI 写口写进 DRAM(从 BOOT_DST 起);
//          3) 写完拉低 cpu_rst_o,CPU 从 BOOT_DST(=0x80000000)正常启动。
//        拷贝期间 boot_active_o=1:顶层把 flash 引脚 + mem AXI【写口】让给本模块。
//
//     boot_mode_i = 1 :【XIP / 不拷贝】
//        立即放行 CPU(boot_active_o=0、cpu_rst_o 跟随外部复位)。配合顶层 XIP
//        读窗口(qspi_xip.v),CPU 直接从 flash 映射地址取指执行。
//
//   这是"硬件 bootloader",等价真实 SoC 复位跑的 boot ROM,但纯 RTL,易仿真。
//   单线 SPI mode 0,采样/驱动沿与 qspi_lite 一致。BOOT_LEN 要求 4 字节对齐。
//
//   设计:拆成两段——(A)SPI 字节读取器:连续读,每读满一字节给 1 拍 byte_valid;
//   (B)字组装 + AXI 写:攒 4 字节成 1 字写 DRAM。两段用简单的 stall 握手:
//   写一个字期间 SPI 停在 CS 低、SCK 暂停(W25Q 容忍连续读中途暂停 SCK)。
//-----------------------------------------------------------------
module qspi_boot
#(
     parameter [31:0] BOOT_DST = 32'h8000_0000
    ,parameter [23:0] BOOT_SRC = 24'h00_0000
    ,parameter [31:0] BOOT_LEN = 32'd4096      // 必须 4 字节对齐
    ,parameter [7:0]  SCK_DIV  = 8'd4
)
(
     input            clk_i           // 时钟
    ,input            rst_i           // 复位,高有效
    ,input            boot_mode_i     // 启动方式:0 = 从 flash 拷贝到 RAM 再启动,1 = XIP(不拷贝,直接放行 CPU)

    ,input            spi_miso_i      // SPI 主入从出
    ,output           spi_clk_o       // SPI 时钟
    ,output           spi_mosi_o      // SPI 主出从入
    ,output           spi_cs_o        // SPI 片选

    ,output reg        mem_awvalid_o  // 写地址通道:有效
    ,output [31:0]     mem_awaddr_o   // 写地址通道:首拍地址
    ,output [3:0]      mem_awid_o     // 写地址通道:事务 ID
    ,output [7:0]      mem_awlen_o    // 写地址通道:突发拍数 - 1
    ,output [1:0]      mem_awburst_o  // 写地址通道:突发类型
    ,input             mem_awready_i  // 写地址通道:就绪
    ,output reg        mem_wvalid_o   // 写数据通道:有效
    ,output [31:0]     mem_wdata_o    // 写数据通道:数据
    ,output [3:0]      mem_wstrb_o    // 写数据通道:字节选通
    ,output            mem_wlast_o    // 写数据通道:突发的最后一拍
    ,input             mem_wready_i   // 写数据通道:就绪
    ,input             mem_bvalid_i   // 写响应通道:有效
    ,input  [1:0]      mem_bresp_i    // 写响应通道:响应码
    ,output reg        mem_bready_o   // 写响应通道:就绪

    ,output           boot_active_o   // 1 = 正在拷贝:顶层把 flash 引脚和内存写口让给本模块
    ,output           cpu_rst_o       // CPU 复位,高有效;拷贝完成前保持
    ,output           boot_done_o     // 拷贝完成(XIP 模式下复位一结束就为 1)
);

//=================================================================
// (A) SPI 连续读字节读取器
//   流程:CS低 -> 发 0x03 + 3字节地址 -> 连续读 BOOT_LEN 字节。
//   每读满一字节,byte_q 有效、byte_valid_q 拉高 1 拍。
//   stall_i=1 时,字节边界处暂停 SCK(等消费者写完 DRAM)。
//=================================================================
localparam A_IDLE = 2'd0, A_PRE = 2'd1, A_READ = 2'd2, A_END = 2'd3;
reg [1:0]  a_state_q;
reg [7:0]  sck_cnt_q;
reg        sck_q;
reg        cs_q;
reg [3:0]  bit_cnt_q;      // 上升沿计数 0..8
reg [7:0]  tx_sh_q;        // 命令/地址 发移位
reg [7:0]  rx_sh_q;        // 收移位
reg        mosi_q;
reg [1:0]  pre_idx_q;      // 前导:0=cmd,1..3=addr 三字节
reg [31:0] rd_cnt_q;       // 已读数据字节数
reg [7:0]  byte_q;
reg        byte_valid_q;

wire sck_tick_w = (sck_cnt_q == 8'd0);
reg  stall_w;              // 来自消费者:本字节边界请暂停

wire a_running = (a_state_q == A_PRE) || (a_state_q == A_READ);

always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    a_state_q <= A_IDLE; sck_cnt_q <= 8'b0; sck_q <= 1'b0; cs_q <= 1'b0;
    bit_cnt_q <= 4'b0; tx_sh_q <= 8'b0; rx_sh_q <= 8'b0; mosi_q <= 1'b0;
    pre_idx_q <= 2'b0; rd_cnt_q <= 32'b0; byte_q <= 8'b0; byte_valid_q <= 1'b0;
end else begin
    byte_valid_q <= 1'b0;   // 默认 1 拍脉冲

    case (a_state_q)
    A_IDLE: begin
        // 由顶层 FSM 通过 start 触发(见 boot_start_w)
        if (boot_start_w) begin
            cs_q       <= 1'b1;
            sck_q      <= 1'b0;
            sck_cnt_q  <= SCK_DIV;
            bit_cnt_q  <= 4'd0;
            tx_sh_q    <= 8'h03;     // READ
            mosi_q     <= 1'b0;      // 0x03 MSB
            pre_idx_q  <= 2'd0;
            rd_cnt_q   <= 32'd0;
            a_state_q  <= A_PRE;
        end
    end
    A_PRE, A_READ: begin
        // 字节边界遇 stall:暂停 SCK(保持 cs 低、sck 低)
        if (stall_w && bit_cnt_q == 4'd8 && sck_q == 1'b0) begin
            // 停在"刚采满一字节、SCK 已回低"的点,等 stall 解除
        end else if (!sck_tick_w)
            sck_cnt_q <= sck_cnt_q - 8'd1;
        else begin
            sck_cnt_q <= SCK_DIV;
            sck_q     <= ~sck_q;
            if (~sck_q) begin
                //== 上升沿:采 MISO ==
                rx_sh_q   <= {rx_sh_q[6:0], spi_miso_i};
                bit_cnt_q <= bit_cnt_q + 4'd1;
                // 采满第 8 bit(bit_cnt 7->8)且在 READ 阶段:产出一字节
                if (bit_cnt_q == 4'd7 && a_state_q == A_READ) begin
                    byte_q       <= {rx_sh_q[6:0], spi_miso_i};
                    byte_valid_q <= 1'b1;
                    rd_cnt_q     <= rd_cnt_q + 32'd1;
                end
            end else begin
                //== 下降沿:字节边界 or 字节内移位 ==
                if (bit_cnt_q == 4'd8) begin
                    bit_cnt_q <= 4'd0;
                    rx_sh_q   <= 8'b0;
                    case (a_state_q)
                    A_PRE: begin
                        if (pre_idx_q == 2'd0) begin
                            tx_sh_q <= BOOT_SRC[23:16]; mosi_q <= BOOT_SRC[23]; pre_idx_q <= 2'd1;
                        end else if (pre_idx_q == 2'd1) begin
                            tx_sh_q <= BOOT_SRC[15:8];  mosi_q <= BOOT_SRC[15]; pre_idx_q <= 2'd2;
                        end else if (pre_idx_q == 2'd2) begin
                            tx_sh_q <= BOOT_SRC[7:0];   mosi_q <= BOOT_SRC[7];  pre_idx_q <= 2'd3;
                        end else begin
                            mosi_q <= 1'b0; a_state_q <= A_READ;   // 地址发完 -> 连续读
                        end
                    end
                    A_READ: begin
                        if (rd_cnt_q >= BOOT_LEN) begin
                            cs_q <= 1'b0; a_state_q <= A_END;       // 读够了,释放 CS
                        end
                    end
                    default: ;
                    endcase
                end else begin
                    tx_sh_q <= {tx_sh_q[6:0], 1'b0};
                    mosi_q  <= tx_sh_q[6];
                end
            end
        end
    end
    A_END: begin
        sck_q <= 1'b0;
    end
    default: a_state_q <= A_IDLE;
    endcase
end

//=================================================================
// (B) 字组装 + AXI 写引擎
//   收 byte_valid -> 攒进 word_q(小端)。攒满 4 字节 -> stall SPI,发一次
//   AXI 单拍写,B 响应后地址 +4、解除 stall。所有字写完 -> boot_done。
//=================================================================
localparam W_FILL = 2'd0, W_AW = 2'd1, W_W = 2'd2, W_B = 2'd3;
reg [1:0]  w_state_q;
reg [31:0] word_q;
reg [1:0]  word_byte_q;     // 0..3
reg [31:0] wr_addr_q;
reg [31:0] wr_words_q;      // 已写字数
reg        done_q;
reg        active_q;
reg        started_q;       // boot_start 单拍

wire [31:0] total_words_w = BOOT_LEN >> 2;
wire boot_start_w = started_q;

always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    w_state_q <= W_FILL; word_q <= 32'b0; word_byte_q <= 2'b0;
    wr_addr_q <= BOOT_DST; wr_words_q <= 32'b0;
    mem_awvalid_o <= 1'b0; mem_wvalid_o <= 1'b0; mem_bready_o <= 1'b0;
    done_q <= 1'b0; active_q <= 1'b0; started_q <= 1'b0;
end else begin
    started_q <= 1'b0;

    // 顶层一次性启动判定:复位释放后,根据 boot_mode 决定
    if (!active_q && !done_q) begin
        if (boot_mode_i) begin
            done_q   <= 1'b1;       // XIP:直接就绪
            active_q <= 1'b0;
        end else begin
            active_q  <= 1'b1;      // copy:占用总线
            started_q <= 1'b1;      // 触发 SPI 读取器
            wr_addr_q <= BOOT_DST;
        end
    end

    if (active_q) begin
        case (w_state_q)
        W_FILL: begin
            if (byte_valid_q) begin
                word_q[word_byte_q*8 +: 8] <= byte_q;
                if (word_byte_q == 2'd3) begin
                    word_byte_q <= 2'd0;
                    w_state_q   <= W_AW;     // 攒满一字 -> 写
                end else
                    word_byte_q <= word_byte_q + 2'd1;
            end
        end
        W_AW: begin
            mem_awvalid_o <= 1'b1;
            mem_wvalid_o  <= 1'b1;
            mem_bready_o  <= 1'b1;
            w_state_q     <= W_W;
        end
        W_W: begin
            if (mem_awvalid_o && mem_awready_i) mem_awvalid_o <= 1'b0;
            if (mem_wvalid_o  && mem_wready_i)  mem_wvalid_o  <= 1'b0;
            if ((!mem_awvalid_o || mem_awready_i) && (!mem_wvalid_o || mem_wready_i))
                w_state_q <= W_B;
        end
        W_B: begin
            if (mem_bvalid_i && mem_bready_o) begin
                mem_bready_o <= 1'b0;
                wr_addr_q    <= wr_addr_q + 32'd4;
                wr_words_q   <= wr_words_q + 32'd1;
                if (wr_words_q + 32'd1 >= total_words_w) begin
                    done_q   <= 1'b1;        // 全部写完
                    active_q <= 1'b0;
                end
                w_state_q <= W_FILL;
            end
        end
        endcase
    end
end

// stall SPI:正在写一个字(非 FILL)或攒到第 4 字节待写时,暂停字节流。
// 简化:只要不在 W_FILL,就 stall(写期间不再产新字节)。
always @* stall_w = active_q && (w_state_q != W_FILL);

//-----------------------------------------------------------------
// 输出
//-----------------------------------------------------------------
assign mem_awaddr_o  = wr_addr_q;
assign mem_awid_o    = 4'd0;
assign mem_awlen_o   = 8'd0;
assign mem_awburst_o = 2'b01;
assign mem_wdata_o   = word_q;
assign mem_wstrb_o   = 4'hF;
assign mem_wlast_o   = 1'b1;

assign spi_clk_o  = sck_q;
assign spi_mosi_o = mosi_q;
assign spi_cs_o   = ~cs_q;

assign boot_active_o = active_q;
assign boot_done_o   = done_q;
assign cpu_rst_o     = rst_i | (active_q & ~done_q);

endmodule
