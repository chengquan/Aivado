//-----------------------------------------------------------------
// qspi_xip.v —— QSPI flash XIP(eXecute-In-Place)读控制器
//
//   把 CPU 的 AXI 取指/读请求,实时翻译成 flash 的 0xEB Fast Read Quad I/O,
//   从片外 QSPI flash 四线读回,作为 AXI 读数据返回。CPU 由此【直接在 flash 上
//   原地执行】,无需先拷到 RAM。
//
//   AXI:只实现【读通道】(ar/r)——XIP 区只读。写通道恒不就绪(XIP 不可写)。
//   支持 INCR 突发(biriscv I-cache 一次取 8 word/32B,arlen=7),一次 0xEB 事务
//   读 (arlen+1) 个字,逐拍 rvalid 返回,末拍 rlast。
//
//   四线时序(单线 SPI mode 0 基底,quad 段每 clk 传 4 bit):
//     cmd 0xEB(1线,8 SCK)-> 地址 24 位(四线,6 SCK)-> dummy(四线,6 SCK)
//     -> 数据(四线,每字节 2 SCK,高 nibble 先)。
//   IO 总线:io_oe_o=1 时本控制器驱动 io_o[3:0];否则采 io_i[3:0]。
//   命令/地址阶段单线:只驱动 IO0(=io_o[0]),其余 oe=0。dummy/数据阶段全采样。
//-----------------------------------------------------------------
module qspi_xip
#(
     parameter [31:0] XIP_BASE = 32'hA000_0000   // XIP 窗口基址(AXI 侧)
    ,parameter [7:0]  SCK_DIV  = 8'd4
    ,parameter [3:0]  DUMMY    = 4'd6            // 地址后 dummy SCK 数(与 flash 模型一致)
)
(
     input          clk_i           // 时钟
    ,input          rst_i           // 复位,高有效

    // AXI4 读从口(接 CPU 取指/读)
    ,input          arvalid_i       // 读地址通道:有效
    ,input  [31:0]  araddr_i        // 读地址通道:首拍地址
    ,input  [3:0]   arid_i          // 读地址通道:事务 ID
    ,input  [7:0]   arlen_i         // 读地址通道:突发拍数 - 1
    ,input  [1:0]   arburst_i       // 读地址通道:突发类型
    ,output         arready_o       // 读地址通道:就绪
    ,output         rvalid_o        // 读数据通道:有效
    ,output [31:0]  rdata_o         // 读数据通道:数据
    ,output [1:0]   rresp_o         // 读数据通道:响应码
    ,output         rlast_o         // 读数据通道:突发的最后一拍
    ,output [3:0]   rid_o           // 读数据通道:事务 ID
    ,input          rready_i        // 读数据通道:就绪
    // 写通道:XIP 只读,恒不就绪(防止误写挂死,直接给响应丢弃)
    ,input          awvalid_i       // 写地址通道:有效
    ,input  [3:0]   awid_i          // 写地址通道:事务 ID
    ,output         awready_o       // 写地址通道:就绪
    ,input          wvalid_i        // 写数据通道:有效
    ,input          wlast_i         // 写数据通道:突发的最后一拍
    ,output         wready_o        // 写数据通道:就绪
    ,output         bvalid_o        // 写响应通道:有效
    ,output [1:0]   bresp_o         // 写响应通道:响应码
    ,output [3:0]   bid_o           // 写响应通道:事务 ID
    ,input          bready_i        // 写响应通道:就绪

    // QSPI flash 四线 IO(由顶层 mux 接到 flash 引脚)
    ,output         xip_active_o    // 1=本控制器正占用 flash(给顶层 mux)
    ,output         sck_o           // flash SCK
    ,output         cs_o            // 低有效
    ,output [3:0]   io_o            // 四线 IO 的输出值(io_oe_o 对应位为 1 时驱动)
    ,output [3:0]   io_oe_o         // 每位输出使能(1=驱动)
    ,input  [3:0]   io_i            // 四线 IO 的输入值
);

//-----------------------------------------------------------------
// AXI 写通道:吞掉并立即回 OKAY(XIP 区写无效,但不能挂死总线)
//-----------------------------------------------------------------
reg bvalid_q; reg [3:0] bid_q;
reg aw_seen_q, w_seen_q;
always @(posedge clk_i or posedge rst_i)
if (rst_i) begin aw_seen_q<=0; w_seen_q<=0; bvalid_q<=0; bid_q<=0; end
else begin
    if (awvalid_i && awready_o) begin aw_seen_q<=1; bid_q<=awid_i; end
    if (wvalid_i  && wready_o && wlast_i) w_seen_q<=1;
    if (aw_seen_q && w_seen_q && !bvalid_q) bvalid_q<=1;
    if (bvalid_q && bready_i) begin bvalid_q<=0; aw_seen_q<=0; w_seen_q<=0; end
end
assign awready_o = !bvalid_q;
assign wready_o  = !bvalid_q;
assign bvalid_o  = bvalid_q;
assign bresp_o   = 2'b00;
assign bid_o     = bid_q;

//-----------------------------------------------------------------
// 读 FSM
//-----------------------------------------------------------------
localparam X_IDLE  = 4'd0;
localparam X_CMD   = 4'd1;   // 发 0xEB(单线)
localparam X_ADDR  = 4'd2;   // 发 24 位地址(四线,6 nibble)
localparam X_DUM   = 4'd3;   // dummy(四线)
localparam X_DATA  = 4'd4;   // 收数据(四线,每字节 2 nibble)
localparam X_RESP  = 4'd5;   // 逐拍 rvalid 返回
localparam X_END   = 4'd6;

reg [3:0]  state_q;
reg [7:0]  sck_cnt_q;
reg        sck_q;
reg        cs_q;
reg [23:0] addr_q;            // flash 字节地址(=AXI 地址低 24 位)
reg [3:0]  arid_q;
reg [8:0]  beats_q;           // 还要返回多少个字(arlen+1)
reg [3:0]  cmd_bit_q;         // 命令位计数 0..7
reg [2:0]  addr_nib_q;        // 地址 nibble 计数 0..5
reg [3:0]  dummy_cnt_q;
reg [3:0]  data_nib_q;        // 数据 nibble 计数(每字 8 nibble)
reg [31:0] word_q;            // 攒中的字(小端)
reg        nib_phase_q;       // 采样相位

reg [3:0]  io_drive_q;        // 当前 io 输出值
reg [3:0]  io_oe_q;           // 当前 oe
reg [7:0]  cmd_sh_q;          // 命令移位

// rvalid 输出 FIFO(简化:攒一个字 -> 推一个 beat)
reg        rvalid_q;
reg [31:0] rdata_q;
reg        rlast_q;
reg [8:0]  resp_left_q;       // 待返回 beat 数

wire sck_tick_w = (sck_cnt_q == 8'd0);

// 数据 nibble:每字 32 bit = 8 nibble(高 nibble 先)。采进 word_q。
// 字节顺序:flash 先发地址 A 的字节(小端 word 的最低字节)。

always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    state_q <= X_IDLE; sck_cnt_q <= 8'b0; sck_q <= 1'b0; cs_q <= 1'b0;
    addr_q <= 24'b0; arid_q <= 4'b0; beats_q <= 9'b0;
    cmd_bit_q <= 4'b0; addr_nib_q <= 3'b0; dummy_cnt_q <= 4'b0; data_nib_q <= 4'b0;
    word_q <= 32'b0; nib_phase_q <= 1'b0;
    io_drive_q <= 4'b0; io_oe_q <= 4'b0; cmd_sh_q <= 8'b0;
    rvalid_q <= 1'b0; rdata_q <= 32'b0; rlast_q <= 1'b0; resp_left_q <= 9'b0;
end else begin
    case (state_q)
    //=============================================================
    X_IDLE: begin
        io_oe_q <= 4'b0; cs_q <= 1'b0; sck_q <= 1'b0;
        if (arvalid_i && arready_o) begin
            addr_q     <= araddr_i[23:0];   // XIP 内偏移
            arid_q     <= arid_i;
            beats_q    <= {1'b0, arlen_i} + 9'd1;
            resp_left_q<= {1'b0, arlen_i} + 9'd1;
            // 启动 0xEB
            cs_q       <= 1'b1;
            sck_q      <= 1'b0;
            sck_cnt_q  <= SCK_DIV;
            cmd_sh_q   <= 8'hEB;
            cmd_bit_q  <= 4'd0;
            io_oe_q    <= 4'b0001;          // 单线发命令:只驱动 IO0
            io_drive_q <= {3'b0, 1'b1};     // 0xEB MSB=1
            state_q    <= X_CMD;
        end
    end
    //=============================================================
    // 单线发 0xEB:8 个 SCK,mode0 上升沿采(从机),我们在下降沿换 MOSI。
    X_CMD: begin
        if (!sck_tick_w) sck_cnt_q <= sck_cnt_q - 8'd1;
        else begin
            sck_cnt_q <= SCK_DIV;
            sck_q     <= ~sck_q;
            if (sck_q) begin
                // 即将下降沿:推进命令位
                if (cmd_bit_q == 4'd7) begin
                    // 命令发完 -> 转四线地址。地址第 1 个 nibble = addr[23:20]
                    io_oe_q    <= 4'b1111;
                    io_drive_q <= addr_q[23:20];
                    addr_nib_q <= 3'd0;
                    state_q    <= X_ADDR;
                end else begin
                    cmd_bit_q  <= cmd_bit_q + 4'd1;
                    cmd_sh_q   <= {cmd_sh_q[6:0],1'b0};
                    io_drive_q <= {3'b0, cmd_sh_q[6]};
                end
            end
        end
    end
    //=============================================================
    // 四线发地址:6 nibble(addr[23:20],[19:16],...,[3:0])
    X_ADDR: begin
        if (!sck_tick_w) sck_cnt_q <= sck_cnt_q - 8'd1;
        else begin
            sck_cnt_q <= SCK_DIV;
            sck_q     <= ~sck_q;
            if (sck_q) begin
                // 下降沿:换下一个地址 nibble
                if (addr_nib_q == 3'd5) begin
                    // 地址发完 -> dummy(四线但不驱动,采样无意义)
                    io_oe_q    <= 4'b0000;
                    dummy_cnt_q<= 4'd0;
                    state_q    <= X_DUM;
                end else begin
                    addr_nib_q <= addr_nib_q + 3'd1;
                    case (addr_nib_q)
                    3'd0: io_drive_q <= addr_q[19:16];
                    3'd1: io_drive_q <= addr_q[15:12];
                    3'd2: io_drive_q <= addr_q[11:8];
                    3'd3: io_drive_q <= addr_q[7:4];
                    3'd4: io_drive_q <= addr_q[3:0];
                    default: io_drive_q <= 4'b0;
                    endcase
                end
            end
        end
    end
    //=============================================================
    // dummy:DUMMY 个 SCK,之后开始四线收数据
    X_DUM: begin
        if (!sck_tick_w) sck_cnt_q <= sck_cnt_q - 8'd1;
        else begin
            sck_cnt_q <= SCK_DIV;
            sck_q     <= ~sck_q;
            if (sck_q) begin
                if (dummy_cnt_q == DUMMY-4'd1) begin
                    data_nib_q  <= 4'd0;
                    word_q      <= 32'b0;
                    nib_phase_q <= 1'b0;
                    state_q     <= X_DATA;
                end else
                    dummy_cnt_q <= dummy_cnt_q + 4'd1;
            end
        end
    end
    //=============================================================
    // 四线收数据:每 SCK 上升沿采 1 nibble。每字 8 nibble。
    //   字节顺序:flash 先发地址 A 的字节(放 word 低位);nibble 高先。
    X_DATA: begin
        if (!sck_tick_w) sck_cnt_q <= sck_cnt_q - 8'd1;
        else begin
            sck_cnt_q <= SCK_DIV;
            sck_q     <= ~sck_q;
            if (~sck_q) begin
                //== 即将上升沿:采 io_i 一个 nibble ==
                // 第 n 个 nibble 落到 word 的位置:字节 b=n>>1,高 nibble 先。
                // 小端:字节 0 在 word[7:0]。高 nibble = bit[7:4]。
                // n=0 -> byte0 hi, n=1 -> byte0 lo, n=2 -> byte1 hi, ...
                case (data_nib_q)
                4'd0: word_q[7:4]   <= io_i;
                4'd1: word_q[3:0]   <= io_i;
                4'd2: word_q[15:12] <= io_i;
                4'd3: word_q[11:8]  <= io_i;
                4'd4: word_q[23:20] <= io_i;
                4'd5: word_q[19:16] <= io_i;
                4'd6: word_q[31:28] <= io_i;
                4'd7: word_q[27:24] <= io_i;
                default: ;
                endcase
            end else begin
                //== 即将下降沿:nibble 计数 / 字边界 ==
                if (data_nib_q == 4'd7) begin
                    data_nib_q <= 4'd0;
                    // 一个字攒满 -> 进响应(把 word 推给 AXI)
                    rdata_q  <= word_q;       // 注:第8 nibble 在上升沿刚采,下面用 word_q 旧值
                    state_q  <= X_RESP;
                end else
                    data_nib_q <= data_nib_q + 4'd1;
            end
        end
    end
    //=============================================================
    // 返回一个 beat(rvalid),握手后看还有没有字要读
    X_RESP: begin
        // 把刚采满的字(含第 8 nibble)装好:第 8 nibble 在 X_DATA 上升沿已写 word_q,
        // 但 rdata_q 取的是上一拍 word_q。这里直接重取当前 word_q 保证完整。
        if (!rvalid_q) begin
            rdata_q  <= word_q;
            rvalid_q <= 1'b1;
            rlast_q  <= (resp_left_q == 9'd1);
        end else if (rvalid_q && rready_i) begin
            rvalid_q <= 1'b0;
            resp_left_q <= resp_left_q - 9'd1;
            if (resp_left_q == 9'd1) begin
                // 全部 beat 发完
                cs_q    <= 1'b0;
                io_oe_q <= 4'b0;
                state_q <= X_END;
            end else begin
                // 还有字:继续四线收(CS 保持低,0xEB 连续读自动地址 +1)
                addr_q     <= addr_q + 24'd4;
                data_nib_q <= 4'd0;
                word_q     <= 32'b0;
                state_q    <= X_DATA;
            end
        end
    end
    //=============================================================
    X_END: begin
        cs_q <= 1'b0; sck_q <= 1'b0; io_oe_q <= 4'b0;
        state_q <= X_IDLE;
    end
    default: state_q <= X_IDLE;
    endcase
end

//-----------------------------------------------------------------
// 输出
//-----------------------------------------------------------------
assign arready_o = (state_q == X_IDLE);
assign rvalid_o  = rvalid_q;
assign rdata_o   = rdata_q;
assign rresp_o   = 2'b00;
assign rlast_o   = rlast_q;
assign rid_o     = arid_q;

assign xip_active_o = (state_q != X_IDLE);
assign sck_o   = sck_q;
assign cs_o    = ~cs_q;          // 低有效
assign io_o    = io_drive_q;
assign io_oe_o = io_oe_q;

endmodule
