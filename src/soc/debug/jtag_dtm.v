//-----------------------------------------------------------------
// jtag_dtm.v —— RISC-V Debug Spec 0.13 的 JTAG Debug Transport Module
//
//   实现标准 JTAG TAP(16 状态)+ 三个扫描寄存器:
//     IDCODE (IR=0x01, 32b)  DTMCS (IR=0x10, 32b)  DMI (IR=0x11, abits+34b)
//   其余 IR -> BYPASS(1b)。OpenOCD 的 remote_bitbang 驱动可原生识别。
//
//   单时钟域设计:整个 DTM 跑在 clk_i,对 tck/tms/tdi 做 2-FF 同步 + 边沿检测
//   (clk_i 远快于 OpenOCD 的 TCK,过采样安全),从而免去 TCK/clk 跨时钟域。
//
//   DMI 接口(同 clk 域)对接 Debug Module(dm_sba):
//     Update-DR 且 IR=DMI、op!=0 时,把 {addr,data,op} 发给 DM(dmi_req_o 脉冲);
//     DM 立即处理寄存器读写(1 拍),把读数据/状态经 dmi_rdata_i/dmi_resp_i 返回,
//     下次 Capture-DR 时回填给主机。SBA 总线事务在后台跑,忙时 DM 让 dmi_resp=BUSY。
//-----------------------------------------------------------------
module jtag_dtm
#(
     parameter [31:0] IDCODE_VALUE = 32'hDEB10001   // bit0 必须为 1
    ,parameter        ABITS        = 7              // DMI 地址位宽
    // IR 可参数化(默认 5 位 = 独立 JTAG 口):FPGA 走 BSCANE2 锁步
    //   方案时设 IR_BITS=6 且把 DTMCS/DMI/JTAGSPI 编码对齐 Xilinx USER3/USER4/USER1
    //   (0x22/0x23/0x02)——配置 TAP 选 USERn 的同一次 IR 移位,恰好把本 DTM 的 IR
    //   也移成对应功能码,两 TAP 天然锁步,无需隧道协议。
    ,parameter        IR_BITS      = 5
    ,parameter [7:0]  IRC_DTMCS    = 8'h10
    ,parameter [7:0]  IRC_DMI      = 8'h11
    ,parameter [7:0]  IRC_JTAGSPI  = 8'h12
)
(
     input            clk_i                // 时钟
    ,input            rst_i                // 复位,高有效
    // JTAG 引脚(由 tb 的 remote_bitbang 桥驱动)
    ,input            tck_i
    ,input            tms_i                // JTAG 模式选择
    ,input            tdi_i                // JTAG 数据入
    ,output           tdo_o                // JTAG 数据出
    // DMI <-> Debug Module(clk_i 域)
    ,output           dmi_req_o            // 1 拍脉冲:发起一次 DMI 访问
    ,output [ABITS-1:0] dmi_addr_o         // DMI 寄存器地址,dmi_req_o 那拍有效
    ,output [31:0]    dmi_wdata_o          // DMI(调试模块接口)的写数据
    ,output [1:0]     dmi_op_o             // 1=read 2=write
    ,input  [31:0]    dmi_rdata_i          // DMI(调试模块接口)的读数据
    ,input  [1:0]     dmi_resp_i           // 0=ok 2=fail 3=busy
    // jtagspi 旁路(OpenOCD jtagspi flash driver):IR=JTAGSPI 时 SHIFT-DR 直通 SPI
    ,output           jtagspi_active_o     // 1=当前在 jtagspi 模式(给 SoC 顶层做引脚 mux)
    ,output           jtagspi_clk_o        // -> flash SCK(SHIFT-DR 期间 = 同步后的 TCK)
    ,output           jtagspi_mosi_o       // -> flash MOSI(= TDI)
    ,output           jtagspi_cs_o         // -> flash CS#(低有效,SHIFT-DR 期间拉低)
    ,input            jtagspi_miso_i       // <- flash MISO(直接送 TDO)
);

//--------------------------------------------------------------
// TCK/TMS/TDI 同步 + 边沿检测(过采样)
//--------------------------------------------------------------
reg [2:0] tck_sync_q;
reg [1:0] tms_sync_q;
reg [1:0] tdi_sync_q;
always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    tck_sync_q <= 3'b0; tms_sync_q <= 2'b0; tdi_sync_q <= 2'b0;
end else begin
    tck_sync_q <= {tck_sync_q[1:0], tck_i};
    tms_sync_q <= {tms_sync_q[0],   tms_i};
    tdi_sync_q <= {tdi_sync_q[0],   tdi_i};
end
wire tck_rise = (tck_sync_q[2:1] == 2'b01);   // TCK 上升沿:采样/移位/换状态
wire tck_fall = (tck_sync_q[2:1] == 2'b10);   // TCK 下降沿:更新 TDO
wire tms      = tms_sync_q[1];
wire tdi      = tdi_sync_q[1];

//--------------------------------------------------------------
// TAP 状态机(IEEE 1149.1 标准 16 态)
//--------------------------------------------------------------
localparam TLR=4'h0, RTI=4'h1, SEL_DR=4'h2, CAP_DR=4'h3, SHIFT_DR=4'h4,
           EXIT1_DR=4'h5, PAUSE_DR=4'h6, EXIT2_DR=4'h7, UPDATE_DR=4'h8,
           SEL_IR=4'h9, CAP_IR=4'hA, SHIFT_IR=4'hB, EXIT1_IR=4'hC,
           PAUSE_IR=4'hD, EXIT2_IR=4'hE, UPDATE_IR=4'hF;

reg [3:0] state_q;
reg [3:0] next_state;
always @* begin
    case (state_q)
    TLR:      next_state = tms ? TLR      : RTI;
    RTI:      next_state = tms ? SEL_DR   : RTI;
    SEL_DR:   next_state = tms ? SEL_IR   : CAP_DR;
    CAP_DR:   next_state = tms ? EXIT1_DR : SHIFT_DR;
    SHIFT_DR: next_state = tms ? EXIT1_DR : SHIFT_DR;
    EXIT1_DR: next_state = tms ? UPDATE_DR: PAUSE_DR;
    PAUSE_DR: next_state = tms ? EXIT2_DR : PAUSE_DR;
    EXIT2_DR: next_state = tms ? UPDATE_DR: SHIFT_DR;
    UPDATE_DR:next_state = tms ? SEL_DR   : RTI;
    SEL_IR:   next_state = tms ? TLR      : CAP_IR;
    CAP_IR:   next_state = tms ? EXIT1_IR : SHIFT_IR;
    SHIFT_IR: next_state = tms ? EXIT1_IR : SHIFT_IR;
    EXIT1_IR: next_state = tms ? UPDATE_IR: PAUSE_IR;
    PAUSE_IR: next_state = tms ? EXIT2_IR : PAUSE_IR;
    EXIT2_IR: next_state = tms ? UPDATE_IR: SHIFT_IR;
    UPDATE_IR:next_state = tms ? SEL_DR   : RTI;
    default:  next_state = TLR;
    endcase
end
always @(posedge clk_i or posedge rst_i)
if (rst_i)         state_q <= TLR;
else if (tck_rise) state_q <= next_state;

//--------------------------------------------------------------
// IR(IR_BITS 位,默认 5)
//--------------------------------------------------------------
localparam [IR_BITS-1:0] IR_IDCODE  = 'h01;
localparam [IR_BITS-1:0] IR_DTMCS   = IRC_DTMCS[IR_BITS-1:0];
localparam [IR_BITS-1:0] IR_DMI     = IRC_DMI[IR_BITS-1:0];
localparam [IR_BITS-1:0] IR_JTAGSPI = IRC_JTAGSPI[IR_BITS-1:0];   // OpenOCD jtagspi 旁路
localparam [IR_BITS-1:0] IR_BYPASS  = {IR_BITS{1'b1}};
reg [IR_BITS-1:0] ir_shift_q;
reg [IR_BITS-1:0] ir_q;
always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    ir_shift_q <= {IR_BITS{1'b0}}; ir_q <= IR_IDCODE;   // 复位后默认 IDCODE
end else if (tck_rise) begin
    if (state_q == CAP_IR)        ir_shift_q <= {{(IR_BITS-1){1'b0}}, 1'b1};   // 规范:capture 低位为 01
    else if (state_q == SHIFT_IR) ir_shift_q <= {tdi, ir_shift_q[IR_BITS-1:1]};
    else if (state_q == UPDATE_IR)ir_q       <= ir_shift_q;
    if (state_q == TLR)           ir_q       <= IR_IDCODE;
end

//--------------------------------------------------------------
// DTMCS(只读+两个 W1 reset 位)
//   [3:0]=version(1=0.13) [9:4]=abits [11:10]=dmistat
//   [14:12]=idle [16]=dmireset(W1) [17]=dmihardreset(W1)
//--------------------------------------------------------------
wire [31:0] dtmcs_rd = {15'b0, 1'b0 /*dmihardreset rd0*/, 1'b0 /*dmireset rd0*/,
                        3'd1 /*idle: 1 个 RTI 周期*/, 2'b00 /*dmistat ok*/,
                        ABITS[5:0], 4'd1 /*version 0.13*/};

//--------------------------------------------------------------
// DR 移位寄存器:宽度随 IR 变化
//   IDCODE=32 / DTMCS=32 / DMI=ABITS+34 / BYPASS=1
//--------------------------------------------------------------
localparam DMI_W = ABITS + 34;   // {addr[ABITS], data[32], op[2]}
reg [DMI_W-1:0] dr_shift_q;

// 捕获值(Capture-DR 时载入)
wire [DMI_W-1:0] dmi_cap   = {dmi_addr_hold_q, dmi_rdata_i, dmi_resp_i};
reg  [ABITS-1:0] dmi_addr_hold_q;   // 上次访问的地址,回读时回显

reg [DMI_W-1:0] capture_val;
always @* begin
    case (ir_q)
    IR_IDCODE: capture_val = {{(DMI_W-32){1'b0}}, IDCODE_VALUE};
    IR_DTMCS:  capture_val = {{(DMI_W-32){1'b0}}, dtmcs_rd};
    IR_DMI:    capture_val = dmi_cap;
    default:   capture_val = {DMI_W{1'b0}};   // BYPASS: 0
    endcase
end

// 当前 IR 下 DR 的有效位宽(决定移位时回灌位置 & UPDATE 时怎么解读)
function [5:0] dr_len; input [4:0] ir;
    case (ir)
    IR_IDCODE: dr_len = 6'd32;
    IR_DTMCS:  dr_len = 6'd32;
    IR_DMI:    dr_len = DMI_W[5:0];
    default:   dr_len = 6'd1;     // BYPASS
    endcase
endfunction
wire [5:0] curlen = dr_len(ir_q);

always @(posedge clk_i or posedge rst_i)
if (rst_i)
    dr_shift_q <= {DMI_W{1'b0}};
else if (tck_rise) begin
    if (state_q == CAP_DR)
        dr_shift_q <= capture_val;
    else if (state_q == SHIFT_DR)
        // 从 MSB 注入 tdi 到第 (curlen-1) 位,整体右移;TDO = 最低位
        dr_shift_q <= (dr_shift_q >> 1) | ({{(DMI_W-1){1'b0}}, tdi} << (curlen-1));
end

//--------------------------------------------------------------
// jtagspi 旁路(OpenOCD jtagspi flash driver,proxy 模式 = xilinx_bscan_spi)
//   OpenOCD 发的 DR 不是裸 SPI 流,而是:[1 bit marker=1][32 bit length][SPI 数据]。
//   所以必须照 proxy 状态机解析:
//     JS_IDLE:等 marker(SHIFT-DR 且 tdi=1)-> 进 HEAD,CS 保持高
//     JS_HEAD:收 32 bit length(不送 flash,CS 高)-> 进 XFER
//     JS_XFER:length 倒数;此时才 CS 低、tdi->MOSI、MISO->TDO、TCK->SCK;
//             倒数到 0 -> CS 高,回 IDLE
//   length = (cmd+addr+data 字节数)*8 - 1,big-endian + 每字节 bit 翻转后送入(MSB先)。
//--------------------------------------------------------------
localparam JS_IDLE=2'd0, JS_HEAD=2'd1, JS_XFER=2'd2;
reg [1:0]  js_state_q;
reg [4:0]  js_head_cnt_q;    // HEAD 阶段倒数 31->0(收 32 bit)
reg [31:0] js_len_q;         // XFER 剩余 bit 数
reg        js_armed_q;       // 进 XFER 后,等 TCK 先回低再放行时钟(消除进入时的伪上升沿)
wire jtagspi_mode_w = (ir_q == IR_JTAGSPI);

// 在 SHIFT-DR 且 tck_rise(新 bit 进 TAP)时推进 jtagspi 状态机
always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    js_state_q <= JS_IDLE; js_head_cnt_q <= 5'd0; js_len_q <= 32'd0;
end else if (!jtagspi_mode_w) begin
    js_state_q <= JS_IDLE;   // 离开 jtagspi 模式即复位
end else if (tck_rise && state_q == SHIFT_DR) begin
    case (js_state_q)
    JS_IDLE: if (tdi) begin                       // marker=1:命令开始
        js_state_q    <= JS_HEAD;
        js_head_cnt_q <= 5'd31;
    end
    JS_HEAD: begin                                // 收 32 bit length(MSB 先)
        js_len_q <= {js_len_q[30:0], tdi};
        if (js_head_cnt_q == 5'd0)
            js_state_q <= JS_XFER;
        else
            js_head_cnt_q <= js_head_cnt_q - 5'd1;
    end
    JS_XFER: begin                                // SPI 数据:每 bit 倒数
        // proxy length = 总 bit 数 - 1,所以要传 (js_len_q+1) 个 bit。
        // 在处理"最后一个 bit"(js_len_q==0)那次 tck_rise 才回 IDLE,
        // 但这一拍 js_state_q 仍为 XFER —— 该 bit 仍会被发出(不丢最后一位)。
        if (js_len_q == 32'd0)
            js_state_q <= JS_IDLE;                 // 最后一位也发了,回 IDLE
        else
            js_len_q <= js_len_q - 32'd1;
    end
    default: js_state_q <= JS_IDLE;
    endcase
end

wire js_xfer_w = jtagspi_mode_w && (state_q == SHIFT_DR) && (js_state_q == JS_XFER);

// CS 必须保持到【最后一位的 SCK 脉冲打完】才能抬高。js_xfer_w 在处理
// js_len_q==0 的 tck_rise 当拍仍为高(状态下一拍才变 IDLE),但脉冲发生器
// 需要再 2 拍 clk 才把 SCK 拉高/拉低。故用一个"拖尾"信号:只要脉冲发生器
// 还在跑(js_pulse_q!=0),就视为 XFER 仍在进行,CS 保持低。

// SCK 重建:不从 TCK 电平直接重建(那样进入 XFER 时会多一个伪上升沿)。改为
// 每个 XFER 数据位在 tck_rise 那刻产生一个干净的单周期(clk_i)SCK 脉冲:
//   tck_rise(XFER)-> SCK 拉高一拍,下一拍拉低。flash 在 SCK 上升沿采 MOSI。
//   这样 flash 恰好收到 length 个上升沿,MOSI=tdi 在每个上升沿稳定,无伪沿、无相位歧义。
// 每个 XFER 数据位(在 tck_rise 那刻)启动一个 2 拍 SCK 脉冲发生器:
//   pulse_q: 0=空闲, 1=MOSI 已锁存/SCK 低(建立), 2=SCK 高(flash 采样)
// 这样 flash 每位收到一个干净上升沿,MOSI 在上升前一拍已稳定。无伪沿、无相位歧义。
reg js_mosi_q;
reg [1:0] js_pulse_q;
always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    js_mosi_q <= 1'b0; js_pulse_q <= 2'd0;
end else if (js_xfer_w && tck_rise && js_pulse_q == 2'd0) begin
    js_mosi_q <= tdi;                        // 锁存本位 MOSI,启动脉冲
    js_pulse_q <= 2'd1;                      // 进入"SCK 低/建立"
end else if (js_pulse_q == 2'd1)
    js_pulse_q <= 2'd2;                      // 下一拍:SCK 拉高
else if (js_pulse_q == 2'd2)
    js_pulse_q <= 2'd0;                      // 再下一拍:SCK 回低,脉冲结束

assign jtagspi_active_o = jtagspi_mode_w;
// CS 低有效:XFER 进行中、或脉冲发生器还没打完(拖尾)期间保持低,
// 确保最后一位的 SCK 上升沿仍在 CS 低窗口内被 flash 采到。
assign jtagspi_cs_o     = ~(js_xfer_w | (js_pulse_q != 2'd0));
assign jtagspi_mosi_o   = js_mosi_q;                     // 锁存的 MOSI(SCK 上升前已稳定)
assign jtagspi_clk_o    = (js_pulse_q == 2'd2);          // 单周期 SCK 上升沿

// MISO 捕获:SPI mode-0 主机在 SCK 【上升沿】采 MISO(本设计 SCK 上升 = pulse==2)。
// flash 在上一位的 SCK 下降沿已把本位 DO 驱稳,故 pulse==2 这拍采到的正是该上升沿
// 对应的回读位 —— 与真实 SPI 主机时序一致。最后一个回读位靠 FSM 末尾补一个 SCK
// 脉冲(JS_TAIL)产生采样上升沿(见下),否则最后一位无上升沿、丢失(0x19->0x18)。
reg js_miso_cap_q;
always @(posedge clk_i or posedge rst_i)
if (rst_i) js_miso_cap_q <= 1'b0;
else if (js_pulse_q == 2'd2)
    js_miso_cap_q <= jtagspi_miso_i;

// TDO(普通扫描):Shift 态输出 DR/IR 最低位,TCK 下降沿更新(标准 JTAG 时序)。
reg tdo_q;
always @(posedge clk_i or posedge rst_i)
if (rst_i) tdo_q <= 1'b0;
else if (tck_fall) begin
    if (jtagspi_mode_w && state_q == SHIFT_DR) tdo_q <= 1'b0;  // jtagspi marker/head 阶段 TDO=0
    else if (state_q == SHIFT_DR) tdo_q <= dr_shift_q[0];
    else if (state_q == SHIFT_IR) tdo_q <= ir_shift_q[0];
end

// jtagspi 回读:flash 的 MISO 经 js_miso_cap_q 锁存后【组合直送 TDO】。
//   普通扫描走 tck_fall 寄存的 tdo_q(标准时序);jtagspi XFER 走组合 js_miso_cap_q。
//   组合直送消除了"tck_fall 再寄一拍"的 1-bit 流水延迟 —— 否则 OpenOCD 在 TCK
//   上升后读 TDO 时拿到的是上一位的 MISO,回读整体错位。
//   js_miso_cap_q 在 SCK 脉冲(本位时钟)上升那拍采 flash DO,XFER 期间一直保持。
//
//   关键:最后一个回读位。OpenOCD 在【最后一个数据 bit 的 tck_rise】把 XFER 倒数
//   到 0、js_state_q 当拍即回 IDLE;但 OpenOCD 之后(同一 TCK 高电平窗口内)才发
//   'R' 读 TDO,此时 js_state_q 已不是 XFER、SCK 脉冲也早已打完。若仅用
//   (js_state_q==XFER) 选通,最后一位会丢(0x19 读成 0x18)。
//   故用 js_xfer_seen_q 锁存"本次 SHIFT-DR 已进入过 XFER",直到离开 SHIFT-DR 才清,
//   保证最后一位的 'R' 仍从 js_miso_cap_q 取值。
reg js_xfer_seen_q;
always @(posedge clk_i or posedge rst_i)
if (rst_i) js_xfer_seen_q <= 1'b0;
else if (!jtagspi_mode_w || state_q != SHIFT_DR)
    js_xfer_seen_q <= 1'b0;                       // 离开 jtagspi / SHIFT-DR 即清
else if (js_state_q == JS_XFER)
    js_xfer_seen_q <= 1'b1;                       // 进过 XFER 就一直记到本次 SHIFT-DR 结束

wire js_read_w = jtagspi_mode_w && (state_q == SHIFT_DR) &&
                 (js_state_q == JS_XFER || js_xfer_seen_q);
assign tdo_o = js_read_w ? js_miso_cap_q : tdo_q;

//--------------------------------------------------------------
// DMI 访问:Update-DR 且 IR=DMI 时,取 {addr,data,op} 发给 DM
//--------------------------------------------------------------
reg              dmi_req_q;
reg [ABITS-1:0]  dmi_addr_q;
reg [31:0]       dmi_wdata_q;
reg [1:0]        dmi_op_q;
always @(posedge clk_i or posedge rst_i)
if (rst_i) begin
    dmi_req_q <= 1'b0; dmi_addr_q <= {ABITS{1'b0}}; dmi_wdata_q <= 32'b0; dmi_op_q <= 2'b0;
    dmi_addr_hold_q <= {ABITS{1'b0}};
end else begin
    dmi_req_q <= 1'b0;   // 默认拉低,只在 update 那一拍为 1
    if (tck_rise && state_q == UPDATE_DR && ir_q == IR_DMI) begin
        dmi_op_q        <= dr_shift_q[1:0];
        dmi_wdata_q     <= dr_shift_q[33:2];
        dmi_addr_q      <= dr_shift_q[DMI_W-1:34];
        dmi_addr_hold_q <= dr_shift_q[DMI_W-1:34];
        if (dr_shift_q[1:0] != 2'b00)   // op != nop
            dmi_req_q <= 1'b1;
    end
end
assign dmi_req_o   = dmi_req_q;
assign dmi_addr_o  = dmi_addr_q;
assign dmi_wdata_o = dmi_wdata_q;
assign dmi_op_o    = dmi_op_q;

endmodule
