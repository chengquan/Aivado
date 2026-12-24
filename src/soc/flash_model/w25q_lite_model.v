//-----------------------------------------------------------------
// w25q_lite_model.v —— 精简 W25Q SPI/QSPI flash 行为模型(专为 Verilator)
//
//   纯时钟边沿状态机,无 forever / disable / 多事件块联动(那些在 Verilator
//   --timing 下系统性失效)。默认 JEDEC = W25Q128JV(EF 40 18,16MB / 3 字节地址)。
//
//   4 线 IO 总线(IO[3:0]):
//     单线 SPI mode 0 命令(0x9F/0x06/0x05/0x03/0x02/0x20)走 IO0=DI、IO1=DO;
//     四线 0xEB Fast Read Quad I/O:命令 1 线,地址+dummy+数据走 IO[3:0] 四线。
//   端口与真实 W25Q 一致(IO0..IO3 + CSn/CLK + WPn=IO2/HOLDn=IO3 复用),
//   但本模型把 WP/HOLD 简化(不实现保护),四线时 IO2/IO3 当数据线用。
//
//   命令:
//     0x9F READ_JEDEC_ID  0x06 WREN  0x04 WRDI  0x05 RDSR
//     0x03 READ(单线)    0x02 PAGE_PROGRAM  0x20 SECTOR_ERASE
//     0xEB FAST_READ_QUAD_IO(四线 XIP 取指/读用)
//-----------------------------------------------------------------
module W25Q128JV
(
     input        CSn       // 片选,低有效
    ,input        CLK       // SPI 时钟
    ,inout  [3:0] IO        // IO0=DI/DO0, IO1=DO/DO1, IO2=DO2(/WPn), IO3=DO3(/HOLDn)
);

// 兼容老单线接法:DIO=IO0(主->从),DO=IO1(从->主)
wire DIO = IO[0];

// JEDEC ID:EF 40 18 = Winbond W25Q128JV(128 Mbit / 16 MB,3 字节地址)。
localparam [7:0] JEDEC_MFR  = 8'hEF;
localparam [7:0] JEDEC_TYPE = 8'h40;
localparam [7:0] JEDEC_CAP  = 8'h18;

// 命令
localparam [7:0] CMD_WREN   = 8'h06;
localparam [7:0] CMD_WRDI   = 8'h04;
localparam [7:0] CMD_RDSR   = 8'h05;   // 读状态寄存器1
localparam [7:0] CMD_RDSR2  = 8'h35;   // 读状态寄存器2(含 QE 位)
localparam [7:0] CMD_WRSR2  = 8'h31;   // 写状态寄存器2(置 QE 位,需先 WREN)
localparam [7:0] CMD_RDID   = 8'h9F;
localparam [7:0] CMD_READ   = 8'h03;
localparam [7:0] CMD_PP     = 8'h02;
localparam [7:0] CMD_SE     = 8'h20;
localparam [7:0] CMD_QREAD  = 8'hEB;   // Fast Read Quad I/O(需 QE=1)

// 0xEB 时序:cmd(1线,8 clk) -> 地址 24 位(四线,6 clk)-> mode+dummy(四线,
//   M7-0 2 clk + 4 dummy clk = 共 6 clk)-> 数据(四线,每字节 2 clk,MSB nibble 先)。
localparam QUAD_DUMMY_CLKS = 6;        // 地址后到数据前的 dummy 时钟数(含 mode 字节)

// 存储:16MB
localparam ADDR_BITS = 24;
localparam MEM_SIZE  = (1 << ADDR_BITS);
reg [7:0] mem [0:MEM_SIZE-1];

// 状态寄存器1:[0]WIP [1]WEL
reg wel_q;
wire [7:0] status_w = {6'b0, wel_q, 1'b0};
// 状态寄存器2:[1]QE(Quad Enable)。真实 W25Q:QE=1 才允许 0xEB 四线读;
//   QE 掉电保持(non-volatile)。本模型上电默认 QE=0,必须经 0x31 写 SR2 置 1。
reg qe_q;
wire [7:0] status2_w = {6'b0, qe_q, 1'b0};   // bit1 = QE

//-----------------------------------------------------------------
// 接收(主->从):单线 CLK 上升沿采 DIO 凑字节
//-----------------------------------------------------------------
reg [2:0]  rx_bit_q;
reg [7:0]  rx_sh_q;

//-----------------------------------------------------------------
// 命令解析状态机(单线路径)
//-----------------------------------------------------------------
localparam P_CMD  = 3'd0;
localparam P_ADDR = 3'd1;
localparam P_DATA = 3'd2;
localparam P_QADDR= 3'd3;   // 0xEB:四线收地址
localparam P_QDUM = 3'd4;   // 0xEB:四线 dummy
localparam P_QDATA= 3'd5;   // 0xEB:四线发数据
reg [2:0]  phase_q;
reg [7:0]  cmd_q;
reg [ADDR_BITS-1:0] addr_q;
reg [1:0]  addr_cnt_q;
reg [23:0] data_cnt_q;

// 单线输出(从->主):IO1=DO
reg [7:0]  tx_byte_q;
reg [2:0]  tx_bit_q;
reg        do_drive_q;
reg        do_q;

// 四线相关
reg [2:0]  q_addr_nib_q;    // 已收地址 nibble 数(0..5,共 6 个 nibble = 24 位)
reg [3:0]  q_dummy_cnt_q;   // dummy clk 计数
reg [ADDR_BITS-1:0] q_addr_q;
reg        q_drive_q;       // 四线驱动 IO[3:0]
reg [3:0]  q_out_q;         // 四线输出 nibble
reg [7:0]  q_tx_byte_q;     // 当前四线发的字节
reg        q_nib_hi_q;      // 1=本拍发高 nibble,0=低 nibble
reg [ADDR_BITS-1:0] q_rd_addr_q;

//-----------------------------------------------------------------
// IO 三态驱动(每位单一 assign,避免多驱动冲突):
//   - 四线读(q_drive_q):IO[3:0] = q_out_q[3:0]
//   - 单线读(do_drive_q):只驱动 IO1=do_q,IO0/2/3 高阻
//   - 否则全高阻(主驱动 IO0)
//-----------------------------------------------------------------
assign IO[0] = q_drive_q ? q_out_q[0] : 1'bz;                       // 四线时 IO0=DO0
assign IO[1] = q_drive_q ? q_out_q[1] : (do_drive_q ? do_q : 1'bz); // 单线 DO 也在 IO1
assign IO[2] = q_drive_q ? q_out_q[2] : 1'bz;
assign IO[3] = q_drive_q ? q_out_q[3] : 1'bz;

integer ei;
reg [ADDR_BITS-1:0] se_base;

//-----------------------------------------------------------------
// CS 拉低复位事务状态
//-----------------------------------------------------------------
always @(negedge CSn) begin
    phase_q    <= P_CMD;
    rx_bit_q   <= 3'd0;
    rx_sh_q    <= 8'd0;
    addr_cnt_q <= 2'd0;
    data_cnt_q <= 24'd0;
    tx_bit_q   <= 3'd0;
    do_drive_q <= 1'b0;
    q_addr_nib_q  <= 3'd0;
    q_dummy_cnt_q <= 4'd0;
    q_drive_q  <= 1'b0;
    q_nib_hi_q <= 1'b1;
end

//-----------------------------------------------------------------
// CLK 上升沿:采样(主->从)+ 推进解析
//-----------------------------------------------------------------
always @(posedge CLK) begin
    if (!CSn) begin
        case (phase_q)
        //--------- 单线:收命令/地址/写数据 ---------
        P_CMD, P_ADDR, P_DATA: begin
            rx_sh_q <= {rx_sh_q[6:0], DIO};
            if (rx_bit_q == 3'd7) begin
                rx_bit_q <= 3'd0;
                process_byte({rx_sh_q[6:0], DIO});
            end else
                rx_bit_q <= rx_bit_q + 3'd1;
        end
        //--------- 0xEB:四线收地址(每 clk 一个 nibble,IO[3:0])---------
        P_QADDR: begin
            q_addr_q <= {q_addr_q[ADDR_BITS-5:0], IO};   // 每拍收 4 bit
            if (q_addr_nib_q == 3'd5) begin
                q_addr_nib_q  <= 3'd0;
                q_dummy_cnt_q <= 4'd0;
                phase_q       <= P_QDUM;
                q_rd_addr_q   <= {q_addr_q[ADDR_BITS-5:0], IO};  // 完整地址
            end else
                q_addr_nib_q <= q_addr_nib_q + 3'd1;
        end
        //--------- 0xEB:dummy 时钟 ---------
        P_QDUM: begin
            if (q_dummy_cnt_q == QUAD_DUMMY_CLKS-1) begin
                phase_q   <= P_QDATA;
                // 预取首字节,准备在 negedge 发出
                q_tx_byte_q <= mem[q_rd_addr_q];
            end else
                q_dummy_cnt_q <= q_dummy_cnt_q + 4'd1;
        end
        //--------- 0xEB:四线发数据(读方向,采样无意义)---------
        P_QDATA: ;   // 数据驱动在 negedge;地址递增也在 negedge 字节边界
        default: ;
        endcase
    end
end

//-----------------------------------------------------------------
// process_byte:单线路径的字节处理
//-----------------------------------------------------------------
task process_byte(input [7:0] b);
begin
    case (phase_q)
    P_CMD: begin
        cmd_q <= b;
        case (b)
        CMD_WREN: begin wel_q <= 1'b1; phase_q <= P_DATA; end
        CMD_WRDI: begin wel_q <= 1'b0; phase_q <= P_DATA; end
        CMD_RDSR: begin phase_q <= P_DATA; tx_byte_q <= status_w; end
        CMD_RDSR2: begin phase_q <= P_DATA; tx_byte_q <= status2_w; end   // 读 SR2(QE)
        CMD_RDID: begin phase_q <= P_DATA; data_cnt_q <= 24'd0; tx_byte_q <= JEDEC_MFR; end
        CMD_READ, CMD_PP, CMD_SE: begin
            phase_q    <= P_ADDR;
            addr_cnt_q <= 2'd0;
            addr_q     <= {ADDR_BITS{1'b0}};
        end
        CMD_WRSR2: begin                 // 0x31:命令后 1 字节数据 = SR2 新值(需 WREN)
            phase_q    <= P_DATA;
            data_cnt_q <= 24'd0;
        end
        CMD_QREAD: begin                 // 0xEB:仅当 QE=1 才走四线;否则真机不四线响应
            if (qe_q) begin
                phase_q      <= P_QADDR;
                q_addr_nib_q <= 3'd0;
                q_addr_q     <= {ADDR_BITS{1'b0}};
            end else
                phase_q <= P_DATA;       // QE=0:忽略(模拟真机不进 quad,XIP 会读到垃圾)
        end
        default: phase_q <= P_DATA;
        endcase
    end
    P_ADDR: begin
        addr_q <= {addr_q[ADDR_BITS-9:0], b};
        if (addr_cnt_q == 2'd2) begin
            phase_q    <= P_DATA;
            data_cnt_q <= 24'd0;
            if (cmd_q == CMD_READ)
                tx_byte_q <= mem[{addr_q[ADDR_BITS-9:0], b}];
            if (cmd_q == CMD_SE && wel_q) begin
                se_base = { {addr_q[ADDR_BITS-9:0], b}[ADDR_BITS-1:12], 12'b0 };
                for (ei = 0; ei < 4096; ei = ei + 1)
                    mem[se_base + ei[ADDR_BITS-1:0]] = 8'hFF;
                wel_q <= 1'b0;
            end
        end else
            addr_cnt_q <= addr_cnt_q + 2'd1;
    end
    P_DATA: begin
        if (cmd_q == CMD_PP && wel_q)
            mem[addr_q + data_cnt_q[ADDR_BITS-1:0]] <= b;
        // 写 SR2(0x31):第 1 个数据字节的 bit1 = 新 QE(需先 WREN);写完清 WEL。
        if (cmd_q == CMD_WRSR2 && wel_q && data_cnt_q == 24'd0) begin
            qe_q  <= b[1];
            wel_q <= 1'b0;
        end
        data_cnt_q <= data_cnt_q + 24'd1;
        if (cmd_q == CMD_READ)
            tx_byte_q <= mem[addr_q + data_cnt_q[ADDR_BITS-1:0] + 1];
        else if (cmd_q == CMD_RDID) begin
            case (data_cnt_q[1:0])
            2'd0: tx_byte_q <= JEDEC_TYPE;
            2'd1: tx_byte_q <= JEDEC_CAP;
            default: tx_byte_q <= JEDEC_MFR;
            endcase
        end
    end
    default: ;
    endcase
end
endtask

//-----------------------------------------------------------------
// CLK 下降沿:驱动输出(从->主)。
//   单线读:逐 bit 发 tx_byte 到 IO1。
//   四线读:每 clk 发一个 nibble 到 IO[3:0](高 nibble 先),每 2 clk 一字节,地址 +1。
//-----------------------------------------------------------------
wire reading_w = (phase_q == P_DATA) &&
                 (cmd_q == CMD_READ || cmd_q == CMD_RDID || cmd_q == CMD_RDSR);

always @(negedge CLK) begin
    if (!CSn && reading_w) begin
        // ----- 单线读 -----
        do_drive_q <= 1'b1;
        do_q       <= tx_byte_q[7 - tx_bit_q];
        if (tx_bit_q == 3'd7) tx_bit_q <= 3'd0;
        else                  tx_bit_q <= tx_bit_q + 3'd1;
    end else begin
        do_drive_q <= 1'b0;
    end

    if (!CSn && phase_q == P_QDATA) begin
        // ----- 四线读:发 nibble -----
        q_drive_q <= 1'b1;
        if (q_nib_hi_q) begin
            q_out_q   <= q_tx_byte_q[7:4];     // 高 nibble 先
            q_nib_hi_q<= 1'b0;
        end else begin
            q_out_q   <= q_tx_byte_q[3:0];     // 低 nibble
            q_nib_hi_q<= 1'b1;
            // 一字节发完,地址 +1,预取下一字节
            q_rd_addr_q <= q_rd_addr_q + 1'b1;
            q_tx_byte_q <= mem[q_rd_addr_q + 1'b1];
        end
    end else if (phase_q != P_QDATA) begin
        q_drive_q <= 1'b0;
    end
end

//-----------------------------------------------------------------
// 上电初值
//-----------------------------------------------------------------
integer k;
initial begin
    for (k = 0; k < MEM_SIZE; k = k + 1) mem[k] = 8'hFF;
    wel_q = 1'b0;
    qe_q  = 1'b0;       // 上电 QE=0:0xEB 四线读默认不可用,须先 0x31 写 SR2 置 QE

    phase_q = P_CMD; cmd_q = 8'd0; addr_q = 0; addr_cnt_q = 0; data_cnt_q = 0;
    rx_bit_q = 0; rx_sh_q = 0; tx_bit_q = 0; tx_byte_q = 0; do_drive_q = 0; do_q = 0;
    q_addr_nib_q = 0; q_dummy_cnt_q = 0; q_addr_q = 0; q_drive_q = 0; q_out_q = 0;
    q_tx_byte_q = 0; q_nib_hi_q = 1; q_rd_addr_q = 0;
end

endmodule
