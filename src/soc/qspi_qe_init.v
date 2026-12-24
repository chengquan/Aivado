//-----------------------------------------------------------------
// qspi_qe_init.v —— 上电一次性把 QSPI flash 的 QE(Quad Enable)位置 1。
//
//   真实 W25Q 系列:0xEB 四线读(XIP)前,必须先把状态寄存器2 的 QE 位(SR2.bit1)
//   置 1,否则 IO2/IO3 仍是 WP#/HOLD#,四线读出错。QE 掉电保持,通常上电设一次。
//
//   本模块复位后自动跑一遍(单线 SPI mode 0):
//     1) 0x06 WREN                      (CS 一拉一放)
//     2) 0x31 WRSR2 + 1 字节 0x02(QE=1)(CS 一拉一放)
//   跑完 qe_done_o=1,并在此前 qe_active_o=1 占用 flash 引脚(顶层 mux 让给本模块)。
//
//   之后 boot(拷贝)/ xip 再接管 flash。整条引导链:qe_init → boot/xip。
//   单线时序/采样沿与 qspi_lite / qspi_boot 一致。
//-----------------------------------------------------------------
module qspi_qe_init
#(
     parameter [7:0] SCK_DIV = 8'd4
    ,parameter [7:0] SR2_VAL = 8'h02     // 写进 SR2 的值:bit1=QE=1
)
(
     input        clk_i          // 时钟
    ,input        rst_i          // 复位,高有效
    ,output       qe_active_o    // 1=本模块正占用 flash(给顶层 mux)
    ,output       qe_done_o      // 1=QE 已设好,可放行 boot/xip
    // 单线 SPI 主机引脚(顶层归一到 IO0=mosi / IO1=miso)
    ,output       sck_o          // SPI 时钟
    ,output       cs_o           // 低有效
    ,output       mosi_o         // SPI 主出从入(IO0)
    ,input        miso_i         // 本模块不读,留口
);

// 两条命令的字节序列:WREN(1字节) + WRSR2+SR2(2字节)。中间 CS 必须拉高分隔。
// 用一个小 ROM 描述:每项 = {该字节, 该字节发完后是否结束本次 CS(=命令边界)}。
localparam S_IDLE = 2'd0, S_RUN = 2'd1, S_GAP = 2'd2, S_DONE = 2'd3;
reg [1:0]  state_q;
reg [1:0]  cmd_idx_q;      // 0=WREN, 1=WRSR2
reg [1:0]  byte_idx_q;     // 命令内字节序号
reg [7:0]  sck_cnt_q;
reg        sck_q;
reg        cs_q;
reg [3:0]  bit_cnt_q;      // 上升沿数 0..8
reg [7:0]  sh_q;           // 发移位
reg        mosi_q;
reg [7:0]  gap_q;          // CS 拉高间隔计数

wire sck_tick_w = (sck_cnt_q == 8'd0);

// 当前命令要发几个字节:WREN=1,WRSR2=2
wire [1:0] cmd_len_w = (cmd_idx_q == 2'd0) ? 2'd1 : 2'd2;
// 当前要发的字节
reg [7:0] cur_byte_r;
always @* begin
    if (cmd_idx_q == 2'd0)
        cur_byte_r = 8'h06;                       // WREN
    else
        cur_byte_r = (byte_idx_q == 2'd0) ? 8'h31 // WRSR2
                                          : SR2_VAL;
end

always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    state_q <= S_IDLE; cmd_idx_q <= 2'd0; byte_idx_q <= 2'd0;
    sck_cnt_q <= 8'd0; sck_q <= 1'b0; cs_q <= 1'b0; bit_cnt_q <= 4'd0;
    sh_q <= 8'd0; mosi_q <= 1'b0; gap_q <= 8'd0;
end else begin
    case (state_q)
    //--------------------------------------------------------
    S_IDLE: begin
        // 复位后立即开始第 1 条命令(WREN)
        cs_q      <= 1'b1;
        sck_q     <= 1'b0;
        sck_cnt_q <= SCK_DIV;
        bit_cnt_q <= 4'd0;
        cmd_idx_q <= 2'd0;
        byte_idx_q<= 2'd0;
        sh_q      <= 8'h06;        // WREN
        mosi_q    <= 1'b0;         // 0x06 MSB
        state_q   <= S_RUN;
    end
    //--------------------------------------------------------
    S_RUN: begin
        if (!sck_tick_w)
            sck_cnt_q <= sck_cnt_q - 8'd1;
        else begin
            sck_cnt_q <= SCK_DIV;
            sck_q     <= ~sck_q;
            if (~sck_q) begin
                // 即将上升沿:bit 计数(数到 8 = 一字节)
                bit_cnt_q <= bit_cnt_q + 4'd1;
            end else begin
                // 即将下降沿:字节边界 or 字节内移位
                if (bit_cnt_q == 4'd8) begin
                    bit_cnt_q <= 4'd0;
                    if (byte_idx_q + 2'd1 >= cmd_len_w) begin
                        // 本条命令字节发完 -> 拉高 CS,进间隔
                        cs_q    <= 1'b0;
                        gap_q   <= 8'd8;     // CS 高保持几拍(命令边界)
                        state_q <= S_GAP;
                    end else begin
                        // 同一命令的下一个字节
                        byte_idx_q <= byte_idx_q + 2'd1;
                        sh_q  <= (cmd_idx_q==2'd1) ? SR2_VAL : 8'h00;  // WRSR2 的第 2 字节 = SR2 值
                        mosi_q<= (cmd_idx_q==2'd1) ? SR2_VAL[7] : 1'b0;
                    end
                end else begin
                    sh_q   <= {sh_q[6:0], 1'b0};
                    mosi_q <= sh_q[6];
                end
            end
        end
    end
    //--------------------------------------------------------
    S_GAP: begin
        sck_q <= 1'b0;
        if (gap_q != 8'd0)
            gap_q <= gap_q - 8'd1;
        else begin
            if (cmd_idx_q == 2'd0) begin
                // WREN 完 -> 发 WRSR2
                cs_q      <= 1'b1;
                sck_cnt_q <= SCK_DIV;
                bit_cnt_q <= 4'd0;
                cmd_idx_q <= 2'd1;
                byte_idx_q<= 2'd0;
                sh_q      <= 8'h31;       // WRSR2
                mosi_q    <= 1'b0;        // 0x31 MSB
                state_q   <= S_RUN;
            end else begin
                state_q <= S_DONE;        // 两条命令都发完
            end
        end
    end
    //--------------------------------------------------------
    S_DONE: begin
        cs_q  <= 1'b0;
        sck_q <= 1'b0;
        // 保持 done
    end
    default: state_q <= S_IDLE;
    endcase
end

assign qe_active_o = (state_q != S_DONE);
assign qe_done_o   = (state_q == S_DONE);
assign sck_o       = sck_q;
assign cs_o        = ~cs_q;      // 低有效
assign mosi_o      = mosi_q;

endmodule
