//=================================================================
// acc_sram256_mmio_ctrl_8mem(文件名是 sysmemctrl.sv,与模块名不一致)
//   片上 SRAM 的 MMIO 控制器:CPU 经一个 AXI4-Lite 从口,用「地址寄存器 + 256 位数据寄存器 + 启动位」
//   间接读写 8 块片上 SRAM。SRAM 本体在各算子里,本模块只出 mem{i}_wen/waddr/wdata/ren/raddr、
//   收 mem{i}_rdata。
//
// 谁例化它:三份平铺顶层 aivado_acc_flat*.v 的 u_acc_mmio(#(.RD_LATENCY(1)))。不例化别的模块。
//   tb/tb_acc_csrdrop/stub_mmio_ctrl.v 里有一个同名同端口的桩,改端口要两边一起改。
//
// 时钟 / 复位:clk_i;rst_ni 低有效异步复位。
// 参数:RD_LATENCY —— 发出 ren 之后等几拍采 rdata。
//   ⚠ 必须 ≥ 1:等拍的判据是 rd_cnt_q == RD_LATENCY-1,取 0 时这个等式不会成立(读代码得出,没有仿真过)。
//
// AXI4-Lite 侧:单事务在途,读优先于写;写要求 AWVALID 与 WVALID 同拍有效。
//   ARREADY/AWREADY/WREADY 只在 A_IDLE 拍为 1,BVALID/RVALID 在 A_RESP,地址握手与响应不同拍。
//   内部用 obi_* 这组信号把事务转给寄存器后端:obi_req 高一拍 = 一次寄存器访问,
//   读数据在下一拍随 obi_rvalid 回来。
//
// 寄存器(偏移只看地址的 [11:0];写支持字节使能):
//   0x000 CTRL    写:[0] 启动写、[1] 启动读、[8] 清 done/error;读回 0
//   0x004 STATUS  读:[0] busy、[1] done、[2] error、[3] 上一次是写、[4] 上一次是读
//   0x008 ADDR    全局地址,单位 = 256 位字
//   0x010..0x02C  WDATA0..7   256 位写数据,WDATA0 是最低 32 位
//   0x030..0x04C  RDATA0..7   256 位读数据(只读)
//   用法:写 ADDR(读操作不用写 WDATA)→ 写 CTRL 的启动位 → 轮询 STATUS 的 done → 读 RDATA。
//
// 全局地址图(单位 256 位字):
//   MEM0     0 起 4096 字(256b × 4096)        MEM1  4096 起 4096 字(128b × 8192)
//   MEM2  8192 起 4096 字                      MEM3 12288 起 4096 字
//   MEM4 16384 起 4096 字                      MEM5 20480 起  256 字(128b × 512)
//   MEM6 20736 起 2048 字(128b × 4096)        MEM7 22784 起 4096 字(128b × 8192),末尾 26880
//   MEM0 是 256 位,一拍写完 / 一次读完;MEM1..7 是 128 位,一个 256 位字拆成两项:
//   {偏移, 0} 放低 128 位,{偏移, 1} 放高 128 位,所以写两拍、读两轮。
//
// 出错:读写同时启动、忙的时候再启动、ADDR 不落在任何 MEM 里 → error=1(最后一种同时 done=1)。
//
// 文件分段:
//    1. AXI4-Lite 前端适配(a_state_q)          7. 全局地址译码(hit_mem* / target_sel / offset_sel)
//    2. 寄存器偏移                              8. 后端 FSM(state_q)
//    3. 全局地址图常量                          9. 128 位读数据选择
//    4. 内部寄存器                             10. mem* 输出控制
//    5. 字节使能函数                           11. 时序逻辑(寄存器写、状态标志、读数据采样)
//    6. 寄存器写译码                           12. 寄存器读选择 + obi 读应答
//
// 8 个 mem 口;mem6/mem7 是 ConvInt8 独立片上 SRAM 的 MMIO 调试口。
//   mem6/mem7 都是 128-bit(走和 mem1~5 一样的 2 拍 S_WR0/S_WR1 路径),不是 mem0 的 256-bit。
//   mem0~5 的处理与 mem6/7 互不相干,FP16 conv/matrix 的路径不受影响。
//=================================================================
module acc_sram256_mmio_ctrl_8mem #(
    parameter int RD_LATENCY = 1  // SRAM 读延迟:ren 后第几拍采 rdata,必须 ≥ 1
)(
    input logic          clk_i,          // 时钟
    input logic          rst_ni,         // 复位,低有效

    // ============================================================
    // Native AXI4-Lite slave (on-chip buffer MMIO window).
    // 模块内的适配器(见 1 段)把它转成内部信号 obi_* 上的 OBI 风格寄存器访问协议,
    // 后端 FSM 按 obi_* 工作。
    // ============================================================
    input logic          S_AXI_AWVALID,  // 写地址通道:有效
    output logic         S_AXI_AWREADY,  // A_IDLE 拍 AW、W 同拍有效且无 ARVALID 时组合为 1
    input logic  [31:0]  S_AXI_AWADDR,   // 寄存器偏移只看 [11:0]
    input logic  [31:0]  S_AXI_WDATA,    // 写数据通道:数据
    input logic          S_AXI_WVALID,   // 写数据通道:有效
    output logic         S_AXI_WREADY,   // 与 AWREADY 相同
    input logic  [3:0]   S_AXI_WSTRB,    // 字节使能,寄存器按字节写
    output logic [1:0]   S_AXI_BRESP,    // 恒 OKAY
    output logic         S_AXI_BVALID,   // 写响应通道:有效
    input logic          S_AXI_BREADY,   // 写响应通道:就绪
    input logic          S_AXI_ARVALID,  // 读地址通道:有效
    output logic         S_AXI_ARREADY,  // A_IDLE 拍组合 = ARVALID(读优先)
    input logic  [31:0]  S_AXI_ARADDR,   // 寄存器偏移只看 [11:0]
    output logic [31:0]  S_AXI_RDATA,    // A_WAIT 里锁存的寄存器值
    output logic [1:0]   S_AXI_RRESP,    // 恒 OKAY
    output logic         S_AXI_RVALID,   // 读数据通道:有效
    input logic          S_AXI_RREADY,   // 读数据通道:就绪

    // ============================================================
    // MEM0: 256(W) x 4096(D)
    // ============================================================
    output logic         mem0_wen,       // 一拍写一个 256 位字
    output logic [11:0]  mem0_waddr,     // 字在 MEM0 里的偏移
    output logic [255:0] mem0_wdata,     // WDATA0..7 拼成的 256 位字

    output logic         mem0_ren,       // 一拍读脉冲,第 RD_LATENCY 拍采 rdata
    output logic [11:0]  mem0_raddr,     // 字在 MEM0 里的偏移
    input logic  [255:0] mem0_rdata,     // ren 后第 RD_LATENCY 拍采进 RDATA0..7

    // ============================================================
    // MEM1: 128(W) x 8192(D)
    // ============================================================
    output logic         mem1_wen,       // 一个 256 位字分两拍写:先低半再高半
    output logic [12:0]  mem1_waddr,     // {字偏移[11:0], 半字号}
    output logic [127:0] mem1_wdata,     // 半字 0 = WDATA0..3,半字 1 = WDATA4..7

    output logic         mem1_ren,       // 每个半字一拍读脉冲,共两次
    output logic [12:0]  mem1_raddr,     // {字偏移[11:0], 半字号}
    input logic  [127:0] mem1_rdata,     // ren 后第 RD_LATENCY 拍采:半字 0 进 RDATA0..3,半字 1 进 RDATA4..7

    // ============================================================
    // MEM2: 128(W) x 8192(D)
    // ============================================================
    output logic         mem2_wen,       // 一个 256 位字分两拍写:先低半再高半
    output logic [12:0]  mem2_waddr,     // {字偏移[11:0], 半字号}
    output logic [127:0] mem2_wdata,     // 半字 0 = WDATA0..3,半字 1 = WDATA4..7

    output logic         mem2_ren,       // 每个半字一拍读脉冲,共两次
    output logic [12:0]  mem2_raddr,     // {字偏移[11:0], 半字号}
    input logic  [127:0] mem2_rdata,     // ren 后第 RD_LATENCY 拍采:半字 0 进 RDATA0..3,半字 1 进 RDATA4..7

    // ============================================================
    // MEM3: 128(W) x 8192(D)
    // ============================================================
    output logic         mem3_wen,       // 一个 256 位字分两拍写:先低半再高半
    output logic [12:0]  mem3_waddr,     // {字偏移[11:0], 半字号}
    output logic [127:0] mem3_wdata,     // 半字 0 = WDATA0..3,半字 1 = WDATA4..7

    output logic         mem3_ren,       // 每个半字一拍读脉冲,共两次
    output logic [12:0]  mem3_raddr,     // {字偏移[11:0], 半字号}
    input logic  [127:0] mem3_rdata,     // ren 后第 RD_LATENCY 拍采:半字 0 进 RDATA0..3,半字 1 进 RDATA4..7

    // ============================================================
    // MEM4: 128(W) x 8192(D)
    // ============================================================
    output logic         mem4_wen,       // 一个 256 位字分两拍写:先低半再高半
    output logic [12:0]  mem4_waddr,     // {字偏移[11:0], 半字号}
    output logic [127:0] mem4_wdata,     // 半字 0 = WDATA0..3,半字 1 = WDATA4..7

    output logic         mem4_ren,       // 每个半字一拍读脉冲,共两次
    output logic [12:0]  mem4_raddr,     // {字偏移[11:0], 半字号}
    input logic  [127:0] mem4_rdata,     // ren 后第 RD_LATENCY 拍采:半字 0 进 RDATA0..3,半字 1 进 RDATA4..7

    // ============================================================
    // MEM5: 128(W) x 512(D)
    // ============================================================
    output logic         mem5_wen,       // 一个 256 位字分两拍写:先低半再高半
    output logic [8:0]   mem5_waddr,     // {字偏移[7:0], 半字号}
    output logic [127:0] mem5_wdata,     // 半字 0 = WDATA0..3,半字 1 = WDATA4..7

    output logic         mem5_ren,       // 每个半字一拍读脉冲,共两次
    output logic [8:0]   mem5_raddr,     // {字偏移[7:0], 半字号}
    input logic  [127:0] mem5_rdata,     // ren 后第 RD_LATENCY 拍采:半字 0 进 RDATA0..3,半字 1 进 RDATA4..7

    // ============================================================
    // MEM6: 128(W) x 4096(D) —— ConvInt8 激活 SRAM(aw=12, dw=128)
    // ⚠ mem6/mem7 在这里固定 128 位;算子壳那边这两个口的数据宽是参数
    //   (如 convdw_shell:mem6 = CONVINT8_TIN*8,mem7 = AXI_DAT_WIDTH)。两边在各档位下是否对得上未核实。
    // ============================================================
    output logic         mem6_wen,       // 一个 256 位字分两拍写:先低半再高半
    output logic [11:0]  mem6_waddr,     // {字偏移[10:0], 半字号}
    output logic [127:0] mem6_wdata,     // 半字 0 = WDATA0..3,半字 1 = WDATA4..7

    output logic         mem6_ren,       // 每个半字一拍读脉冲,共两次
    output logic [11:0]  mem6_raddr,     // {字偏移[10:0], 半字号}
    input logic  [127:0] mem6_rdata,     // ren 后第 RD_LATENCY 拍采:半字 0 进 RDATA0..3,半字 1 进 RDATA4..7

    // ============================================================
    // MEM7: 128(W) x 8192(D) —— ConvInt8 权重 SRAM(aw=13, dw=128)
    // ============================================================
    output logic         mem7_wen,       // 一个 256 位字分两拍写:先低半再高半
    output logic [12:0]  mem7_waddr,     // {字偏移[11:0], 半字号}
    output logic [127:0] mem7_wdata,     // 半字 0 = WDATA0..3,半字 1 = WDATA4..7

    output logic         mem7_ren,       // 每个半字一拍读脉冲,共两次
    output logic [12:0]  mem7_raddr,     // {字偏移[11:0], 半字号}
    input logic  [127:0] mem7_rdata      // ren 后第 RD_LATENCY 拍采:半字 0 进 RDATA0..3,半字 1 进 RDATA4..7
);

    // ============================================================
    // 1. AXI4-Lite front-end adapter.
    // 把 AXI-Lite 事务转成后端仍在用的 OBI 风格寄存器访问(内部信号 obi_*)。
    // 单事务在途,读优先。后端在 obi_req 为高的那一拍就收下请求(没有 grant 信号);
    // obi_rvalid 在下一拍高一拍,那时 obi_rdata 有效。
    // A_IDLE → A_REQ(obi_req 高一拍)→ A_WAIT(只有读走这一步,等 obi_rvalid)
    //        → A_RESP(给 BVALID / RVALID,等主机 ready)。
    // ============================================================
    logic        obi_req;
    logic        obi_we;
    logic [3:0]  obi_be;
    logic [31:0] obi_addr;
    logic [31:0] obi_wdata;
    logic        obi_rvalid;
    logic [31:0] obi_rdata;

    typedef enum logic [1:0] {A_IDLE, A_REQ, A_WAIT, A_RESP} astate_t;
    astate_t      a_state_q;
    logic        a_is_read_q;
    logic [31:0] a_addr_q, a_wdata_q;
    logic [3:0]  a_be_q;
    logic [31:0] a_rdata_q;

    wire a_accept_rd = (a_state_q == A_IDLE) &&  S_AXI_ARVALID;
    wire a_accept_wr = (a_state_q == A_IDLE) && ~S_AXI_ARVALID && S_AXI_AWVALID && S_AXI_WVALID;

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            a_state_q   <= A_IDLE;
            a_is_read_q <= 1'b0;
            a_addr_q    <= 32'd0;
            a_wdata_q   <= 32'd0;
            a_be_q      <= 4'd0;
            a_rdata_q   <= 32'd0;
        end else begin
            case (a_state_q)
                A_IDLE: begin
                    if (a_accept_rd) begin
                        a_is_read_q <= 1'b1;
                        a_addr_q    <= S_AXI_ARADDR;
                        a_be_q      <= 4'hF;
                        a_state_q   <= A_REQ;
                    end else if (a_accept_wr) begin
                        a_is_read_q <= 1'b0;
                        a_addr_q    <= S_AXI_AWADDR;
                        a_wdata_q   <= S_AXI_WDATA;
                        a_be_q      <= S_AXI_WSTRB;
                        a_state_q   <= A_REQ;
                    end
                end
                // One-cycle req pulse into the back-end(后端同拍收下)。
                A_REQ:  a_state_q <= a_is_read_q ? A_WAIT : A_RESP;
                A_WAIT: if (obi_rvalid) begin
                            a_rdata_q <= obi_rdata;
                            a_state_q <= A_RESP;
                        end
                A_RESP: begin
                    if ( a_is_read_q && S_AXI_RREADY) a_state_q <= A_IDLE;
                    if (!a_is_read_q && S_AXI_BREADY) a_state_q <= A_IDLE;
                end
                default: a_state_q <= A_IDLE;
            endcase
        end
    end

    // Drive the back-end register protocol from the adapter.
    assign obi_req = (a_state_q == A_REQ);
    assign obi_we = ~a_is_read_q;
    assign obi_be = a_be_q;
    assign obi_addr = a_addr_q;
    assign obi_wdata = a_wdata_q;

    // AXI-Lite handshake back to the bus.
    assign S_AXI_ARREADY = a_accept_rd;
    assign S_AXI_AWREADY = a_accept_wr;
    assign S_AXI_WREADY = a_accept_wr;
    assign S_AXI_BVALID = (a_state_q == A_RESP) && ~a_is_read_q;
    assign S_AXI_BRESP = 2'b00;
    assign S_AXI_RVALID = (a_state_q == A_RESP) &&  a_is_read_q;
    assign S_AXI_RDATA = a_rdata_q;
    assign S_AXI_RRESP = 2'b00;

    // ============================================================
    // 2. Register map
    // ============================================================
    localparam logic [11:0] REG_CTRL   = 12'h000;
    localparam logic [11:0] REG_STATUS = 12'h004;
    localparam logic [11:0] REG_ADDR   = 12'h008;

    localparam logic [11:0] REG_WDATA0 = 12'h010;
    localparam logic [11:0] REG_WDATA1 = 12'h014;
    localparam logic [11:0] REG_WDATA2 = 12'h018;
    localparam logic [11:0] REG_WDATA3 = 12'h01C;
    localparam logic [11:0] REG_WDATA4 = 12'h020;
    localparam logic [11:0] REG_WDATA5 = 12'h024;
    localparam logic [11:0] REG_WDATA6 = 12'h028;
    localparam logic [11:0] REG_WDATA7 = 12'h02C;

    localparam logic [11:0] REG_RDATA0 = 12'h030;
    localparam logic [11:0] REG_RDATA1 = 12'h034;
    localparam logic [11:0] REG_RDATA2 = 12'h038;
    localparam logic [11:0] REG_RDATA3 = 12'h03C;
    localparam logic [11:0] REG_RDATA4 = 12'h040;
    localparam logic [11:0] REG_RDATA5 = 12'h044;
    localparam logic [11:0] REG_RDATA6 = 12'h048;
    localparam logic [11:0] REG_RDATA7 = 12'h04C;

    logic [11:0] reg_addr;
    assign reg_addr = obi_addr[11:0];

    // ============================================================
    // 3. Global 256-bit word address map
    // ============================================================
    localparam logic [31:0] MEM0_BASE = 32'd0;
    localparam logic [31:0] MEM0_SIZE = 32'd4096;  // 256b x 4096

    localparam logic [31:0] MEM1_BASE = MEM0_BASE + MEM0_SIZE;
    localparam logic [31:0] MEM1_SIZE = 32'd4096;  // 128b x 8192 = 4096 x 256b

    localparam logic [31:0] MEM2_BASE = MEM1_BASE + MEM1_SIZE;
    localparam logic [31:0] MEM2_SIZE = 32'd4096;

    localparam logic [31:0] MEM3_BASE = MEM2_BASE + MEM2_SIZE;
    localparam logic [31:0] MEM3_SIZE = 32'd4096;

    localparam logic [31:0] MEM4_BASE = MEM3_BASE + MEM3_SIZE;
    localparam logic [31:0] MEM4_SIZE = 32'd4096;

    localparam logic [31:0] MEM5_BASE = MEM4_BASE + MEM4_SIZE;
    localparam logic [31:0] MEM5_SIZE = 32'd256;  // 128b x 512 = 256 x 256b

    localparam logic [31:0] MEM6_BASE = MEM5_BASE + MEM5_SIZE;
    localparam logic [31:0] MEM6_SIZE = 32'd2048;  // 128b x 4096 = 2048 x 256b

    localparam logic [31:0] MEM7_BASE = MEM6_BASE + MEM6_SIZE;
    localparam logic [31:0] MEM7_SIZE = 32'd4096;  // 128b x 8192 = 4096 x 256b

    // ============================================================
    // 4. Internal registers
    // ============================================================
    logic [31:0]  cfg_addr;  // global 256-bit word address
    logic [255:0] wr_data_reg;
    logic [255:0] rd_data_reg;

    logic busy;
    logic done;
    logic error;
    logic last_write;
    logic last_read;

    // ============================================================
    // 5. Byte-enable helper for 32-bit MMIO register writes
    // ============================================================
    function automatic logic [31:0] apply_be32;
        input logic [31:0] old_value;  // 这个字原来的值
        input logic [31:0] new_value;  // 写进来的值
        input logic [3:0]  be;         // 字节使能:be[i]=1 的那个字节取 new_value,其余保留 old_value
        begin
            apply_be32[7:0]   = be[0] ? new_value[7:0]   : old_value[7:0];
            apply_be32[15:8]  = be[1] ? new_value[15:8]  : old_value[15:8];
            apply_be32[23:16] = be[2] ? new_value[23:16] : old_value[23:16];
            apply_be32[31:24] = be[3] ? new_value[31:24] : old_value[31:24];
        end
    endfunction

    // ============================================================
    // 6. Register write decode
    // ============================================================
    wire wr_req = obi_req & obi_we;

    wire sel_ctrl = (reg_addr == REG_CTRL);
    wire sel_addr = (reg_addr == REG_ADDR);

    wire sel_wdata0 = (reg_addr == REG_WDATA0);
    wire sel_wdata1 = (reg_addr == REG_WDATA1);
    wire sel_wdata2 = (reg_addr == REG_WDATA2);
    wire sel_wdata3 = (reg_addr == REG_WDATA3);
    wire sel_wdata4 = (reg_addr == REG_WDATA4);
    wire sel_wdata5 = (reg_addr == REG_WDATA5);
    wire sel_wdata6 = (reg_addr == REG_WDATA6);
    wire sel_wdata7 = (reg_addr == REG_WDATA7);

    wire ctrl_wr_en = wr_req & sel_ctrl;

    // CTRL:
    // bit[0] = wr_start
    // bit[1] = rd_start
    // bit[8] = done_clear
    wire wr_start_pulse = ctrl_wr_en & obi_be[0] & obi_wdata[0];
    wire rd_start_pulse = ctrl_wr_en & obi_be[0] & obi_wdata[1];
    wire done_clear_pulse = ctrl_wr_en & obi_be[1] & obi_wdata[8];

    wire cmd_collision = wr_start_pulse & rd_start_pulse;

    // ============================================================
    // 7. Address decode
    // ============================================================
    wire hit_mem0 = (cfg_addr >= MEM0_BASE) && (cfg_addr < MEM0_BASE + MEM0_SIZE);
    wire hit_mem1 = (cfg_addr >= MEM1_BASE) && (cfg_addr < MEM1_BASE + MEM1_SIZE);
    wire hit_mem2 = (cfg_addr >= MEM2_BASE) && (cfg_addr < MEM2_BASE + MEM2_SIZE);
    wire hit_mem3 = (cfg_addr >= MEM3_BASE) && (cfg_addr < MEM3_BASE + MEM3_SIZE);
    wire hit_mem4 = (cfg_addr >= MEM4_BASE) && (cfg_addr < MEM4_BASE + MEM4_SIZE);
    wire hit_mem5 = (cfg_addr >= MEM5_BASE) && (cfg_addr < MEM5_BASE + MEM5_SIZE);
    wire hit_mem6 = (cfg_addr >= MEM6_BASE) && (cfg_addr < MEM6_BASE + MEM6_SIZE);
    wire hit_mem7 = (cfg_addr >= MEM7_BASE) && (cfg_addr < MEM7_BASE + MEM7_SIZE);

    wire hit_any = hit_mem0 | hit_mem1 | hit_mem2 | hit_mem3 | hit_mem4 | hit_mem5
                 | hit_mem6 | hit_mem7;

    typedef enum logic [3:0] {
        T_NONE = 4'd0,
        T_MEM0 = 4'd1,
        T_MEM1 = 4'd2,
        T_MEM2 = 4'd3,
        T_MEM3 = 4'd4,
        T_MEM4 = 4'd5,
        T_MEM5 = 4'd6,
        T_MEM6 = 4'd7,
        T_MEM7 = 4'd8
    } target_t;

    target_t target_sel;
    logic [31:0] offset_sel;

    always_comb begin
        target_sel = T_NONE;
        offset_sel = 32'd0;

        if (hit_mem0) begin
            target_sel = T_MEM0;
            offset_sel = cfg_addr - MEM0_BASE;
        end else if (hit_mem1) begin
            target_sel = T_MEM1;
            offset_sel = cfg_addr - MEM1_BASE;
        end else if (hit_mem2) begin
            target_sel = T_MEM2;
            offset_sel = cfg_addr - MEM2_BASE;
        end else if (hit_mem3) begin
            target_sel = T_MEM3;
            offset_sel = cfg_addr - MEM3_BASE;
        end else if (hit_mem4) begin
            target_sel = T_MEM4;
            offset_sel = cfg_addr - MEM4_BASE;
        end else if (hit_mem5) begin
            target_sel = T_MEM5;
            offset_sel = cfg_addr - MEM5_BASE;
        end else if (hit_mem6) begin
            target_sel = T_MEM6;
            offset_sel = cfg_addr - MEM6_BASE;
        end else if (hit_mem7) begin
            target_sel = T_MEM7;
            offset_sel = cfg_addr - MEM7_BASE;
        end
    end

    target_t target_q;
    logic [31:0] offset_q;

    // ============================================================
    // 8. FSM
    //   S_IDLE → S_WR0 [→ S_WR1] → S_IDLE
    //   S_IDLE → S_RD0_ISSUE → S_RD0_WAIT [→ S_RD1_ISSUE → S_RD1_WAIT] → S_IDLE
    //   方括号里的后半段:MEM0(256 位,一次完成)不走,MEM1..7(128 位)要走。
    // ============================================================
    typedef enum logic [2:0] {
        S_IDLE,
        S_WR0,
        S_WR1,
        S_RD0_ISSUE,
        S_RD0_WAIT,
        S_RD1_ISSUE,
        S_RD1_WAIT
    } state_t;

    state_t state_q, state_d;

    localparam int RD_CNT_W = (RD_LATENCY <= 1) ? 1 : $clog2(RD_LATENCY + 1);
    logic [RD_CNT_W-1:0] rd_cnt_q, rd_cnt_d;

    wire target_is_256b = (target_q == T_MEM0);

    always_comb begin
        state_d  = state_q;
        rd_cnt_d = rd_cnt_q;

        unique case (state_q)
            S_IDLE: begin
                rd_cnt_d = '0;

                if (!busy && hit_any && !cmd_collision) begin
                    if (wr_start_pulse && !rd_start_pulse) begin
                        state_d = S_WR0;
                    end else if (rd_start_pulse && !wr_start_pulse) begin
                        state_d = S_RD0_ISSUE;
                    end
                end
            end

            S_WR0: begin
                if (target_is_256b) begin
                    state_d = S_IDLE;
                end else begin
                    state_d = S_WR1;
                end
            end

            S_WR1: begin
                state_d = S_IDLE;
            end

            S_RD0_ISSUE: begin
                rd_cnt_d = '0;
                state_d  = S_RD0_WAIT;
            end

            S_RD0_WAIT: begin
                if (rd_cnt_q == RD_LATENCY - 1) begin
                    if (target_is_256b) begin
                        state_d = S_IDLE;
                    end else begin
                        state_d = S_RD1_ISSUE;
                    end
                end else begin
                    rd_cnt_d = rd_cnt_q + 1'b1;
                end
            end

            S_RD1_ISSUE: begin
                rd_cnt_d = '0;
                state_d  = S_RD1_WAIT;
            end

            S_RD1_WAIT: begin
                if (rd_cnt_q == RD_LATENCY - 1) begin
                    state_d = S_IDLE;
                end else begin
                    rd_cnt_d = rd_cnt_q + 1'b1;
                end
            end

            default: begin
                state_d = S_IDLE;
            end
        endcase
    end

    // ============================================================
    // 9. 128-bit read data mux
    // ============================================================
    logic [127:0] rdata128_sel;

    always_comb begin
        rdata128_sel = 128'd0;

        unique case (target_q)
            T_MEM1: rdata128_sel = mem1_rdata;
            T_MEM2: rdata128_sel = mem2_rdata;
            T_MEM3: rdata128_sel = mem3_rdata;
            T_MEM4: rdata128_sel = mem4_rdata;
            T_MEM5: rdata128_sel = mem5_rdata;
            T_MEM6: rdata128_sel = mem6_rdata;
            T_MEM7: rdata128_sel = mem7_rdata;
            default: rdata128_sel = 128'd0;
        endcase
    end

    // ============================================================
    // 10. Memory output control
    //   下面 T_MEM1..T_MEM7 七个分支是同一段代码,只差 mem 编号和地址取 offset_q 的几位
    //   (MEM5 取 [7:0],MEM6 取 [10:0],其余取 [11:0])。
    // ============================================================
    always_comb begin
        mem0_wen   = 1'b0;
        mem0_waddr = 12'd0;
        mem0_wdata = 256'd0;
        mem0_ren   = 1'b0;
        mem0_raddr = 12'd0;

        mem1_wen   = 1'b0;
        mem1_waddr = 13'd0;
        mem1_wdata = 128'd0;
        mem1_ren   = 1'b0;
        mem1_raddr = 13'd0;

        mem2_wen   = 1'b0;
        mem2_waddr = 13'd0;
        mem2_wdata = 128'd0;
        mem2_ren   = 1'b0;
        mem2_raddr = 13'd0;

        mem3_wen   = 1'b0;
        mem3_waddr = 13'd0;
        mem3_wdata = 128'd0;
        mem3_ren   = 1'b0;
        mem3_raddr = 13'd0;

        mem4_wen   = 1'b0;
        mem4_waddr = 13'd0;
        mem4_wdata = 128'd0;
        mem4_ren   = 1'b0;
        mem4_raddr = 13'd0;

        mem5_wen   = 1'b0;
        mem5_waddr = 9'd0;
        mem5_wdata = 128'd0;
        mem5_ren   = 1'b0;
        mem5_raddr = 9'd0;

        mem6_wen   = 1'b0;
        mem6_waddr = 12'd0;
        mem6_wdata = 128'd0;
        mem6_ren   = 1'b0;
        mem6_raddr = 12'd0;

        mem7_wen   = 1'b0;
        mem7_waddr = 13'd0;
        mem7_wdata = 128'd0;
        mem7_ren   = 1'b0;
        mem7_raddr = 13'd0;

        unique case (target_q)
            T_MEM0: begin
                if (state_q == S_WR0) begin
                    mem0_wen   = 1'b1;
                    mem0_waddr = offset_q[11:0];
                    mem0_wdata = wr_data_reg;
                end

                if (state_q == S_RD0_ISSUE) begin
                    mem0_ren   = 1'b1;
                    mem0_raddr = offset_q[11:0];
                end
            end

            T_MEM1: begin
                if (state_q == S_WR0) begin
                    mem1_wen   = 1'b1;
                    mem1_waddr = {offset_q[11:0], 1'b0};
                    mem1_wdata = wr_data_reg[127:0];
                end

                if (state_q == S_WR1) begin
                    mem1_wen   = 1'b1;
                    mem1_waddr = {offset_q[11:0], 1'b1};
                    mem1_wdata = wr_data_reg[255:128];
                end

                if (state_q == S_RD0_ISSUE) begin
                    mem1_ren   = 1'b1;
                    mem1_raddr = {offset_q[11:0], 1'b0};
                end

                if (state_q == S_RD1_ISSUE) begin
                    mem1_ren   = 1'b1;
                    mem1_raddr = {offset_q[11:0], 1'b1};
                end
            end

            T_MEM2: begin
                if (state_q == S_WR0) begin
                    mem2_wen   = 1'b1;
                    mem2_waddr = {offset_q[11:0], 1'b0};
                    mem2_wdata = wr_data_reg[127:0];
                end

                if (state_q == S_WR1) begin
                    mem2_wen   = 1'b1;
                    mem2_waddr = {offset_q[11:0], 1'b1};
                    mem2_wdata = wr_data_reg[255:128];
                end

                if (state_q == S_RD0_ISSUE) begin
                    mem2_ren   = 1'b1;
                    mem2_raddr = {offset_q[11:0], 1'b0};
                end

                if (state_q == S_RD1_ISSUE) begin
                    mem2_ren   = 1'b1;
                    mem2_raddr = {offset_q[11:0], 1'b1};
                end
            end

            T_MEM3: begin
                if (state_q == S_WR0) begin
                    mem3_wen   = 1'b1;
                    mem3_waddr = {offset_q[11:0], 1'b0};
                    mem3_wdata = wr_data_reg[127:0];
                end

                if (state_q == S_WR1) begin
                    mem3_wen   = 1'b1;
                    mem3_waddr = {offset_q[11:0], 1'b1};
                    mem3_wdata = wr_data_reg[255:128];
                end

                if (state_q == S_RD0_ISSUE) begin
                    mem3_ren   = 1'b1;
                    mem3_raddr = {offset_q[11:0], 1'b0};
                end

                if (state_q == S_RD1_ISSUE) begin
                    mem3_ren   = 1'b1;
                    mem3_raddr = {offset_q[11:0], 1'b1};
                end
            end

            T_MEM4: begin
                if (state_q == S_WR0) begin
                    mem4_wen   = 1'b1;
                    mem4_waddr = {offset_q[11:0], 1'b0};
                    mem4_wdata = wr_data_reg[127:0];
                end

                if (state_q == S_WR1) begin
                    mem4_wen   = 1'b1;
                    mem4_waddr = {offset_q[11:0], 1'b1};
                    mem4_wdata = wr_data_reg[255:128];
                end

                if (state_q == S_RD0_ISSUE) begin
                    mem4_ren   = 1'b1;
                    mem4_raddr = {offset_q[11:0], 1'b0};
                end

                if (state_q == S_RD1_ISSUE) begin
                    mem4_ren   = 1'b1;
                    mem4_raddr = {offset_q[11:0], 1'b1};
                end
            end

            T_MEM5: begin
                if (state_q == S_WR0) begin
                    mem5_wen   = 1'b1;
                    mem5_waddr = {offset_q[7:0], 1'b0};
                    mem5_wdata = wr_data_reg[127:0];
                end

                if (state_q == S_WR1) begin
                    mem5_wen   = 1'b1;
                    mem5_waddr = {offset_q[7:0], 1'b1};
                    mem5_wdata = wr_data_reg[255:128];
                end

                if (state_q == S_RD0_ISSUE) begin
                    mem5_ren   = 1'b1;
                    mem5_raddr = {offset_q[7:0], 1'b0};
                end

                if (state_q == S_RD1_ISSUE) begin
                    mem5_ren   = 1'b1;
                    mem5_raddr = {offset_q[7:0], 1'b1};
                end
            end

            T_MEM6: begin   // aw=12: {offset[10:0], beat}
                if (state_q == S_WR0) begin
                    mem6_wen   = 1'b1;
                    mem6_waddr = {offset_q[10:0], 1'b0};
                    mem6_wdata = wr_data_reg[127:0];
                end
                if (state_q == S_WR1) begin
                    mem6_wen   = 1'b1;
                    mem6_waddr = {offset_q[10:0], 1'b1};
                    mem6_wdata = wr_data_reg[255:128];
                end
                if (state_q == S_RD0_ISSUE) begin
                    mem6_ren   = 1'b1;
                    mem6_raddr = {offset_q[10:0], 1'b0};
                end
                if (state_q == S_RD1_ISSUE) begin
                    mem6_ren   = 1'b1;
                    mem6_raddr = {offset_q[10:0], 1'b1};
                end
            end

            T_MEM7: begin   // aw=13: {offset[11:0], beat}
                if (state_q == S_WR0) begin
                    mem7_wen   = 1'b1;
                    mem7_waddr = {offset_q[11:0], 1'b0};
                    mem7_wdata = wr_data_reg[127:0];
                end
                if (state_q == S_WR1) begin
                    mem7_wen   = 1'b1;
                    mem7_waddr = {offset_q[11:0], 1'b1};
                    mem7_wdata = wr_data_reg[255:128];
                end
                if (state_q == S_RD0_ISSUE) begin
                    mem7_ren   = 1'b1;
                    mem7_raddr = {offset_q[11:0], 1'b0};
                end
                if (state_q == S_RD1_ISSUE) begin
                    mem7_ren   = 1'b1;
                    mem7_raddr = {offset_q[11:0], 1'b1};
                end
            end

            default: begin
            end
        endcase
    end

    // ============================================================
    // 11. Sequential logic
    // ============================================================
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            state_q     <= S_IDLE;
            rd_cnt_q    <= '0;

            cfg_addr    <= 32'd0;
            wr_data_reg <= 256'd0;
            rd_data_reg <= 256'd0;

            busy        <= 1'b0;
            done        <= 1'b0;
            error       <= 1'b0;
            last_write  <= 1'b0;
            last_read   <= 1'b0;

            target_q    <= T_NONE;
            offset_q    <= 32'd0;
        end else begin
            state_q  <= state_d;
            rd_cnt_q <= rd_cnt_d;

            // ----------------------------------------------------
            // MMIO register writes
            // ----------------------------------------------------
            if (wr_req & sel_addr) begin
                cfg_addr <= apply_be32(cfg_addr, obi_wdata, obi_be);
            end

            if (wr_req & sel_wdata0) begin
                wr_data_reg[31:0] <= apply_be32(wr_data_reg[31:0], obi_wdata, obi_be);
            end
            if (wr_req & sel_wdata1) begin
                wr_data_reg[63:32] <= apply_be32(wr_data_reg[63:32], obi_wdata, obi_be);
            end
            if (wr_req & sel_wdata2) begin
                wr_data_reg[95:64] <= apply_be32(wr_data_reg[95:64], obi_wdata, obi_be);
            end
            if (wr_req & sel_wdata3) begin
                wr_data_reg[127:96] <= apply_be32(wr_data_reg[127:96], obi_wdata, obi_be);
            end
            if (wr_req & sel_wdata4) begin
                wr_data_reg[159:128] <= apply_be32(wr_data_reg[159:128], obi_wdata, obi_be);
            end
            if (wr_req & sel_wdata5) begin
                wr_data_reg[191:160] <= apply_be32(wr_data_reg[191:160], obi_wdata, obi_be);
            end
            if (wr_req & sel_wdata6) begin
                wr_data_reg[223:192] <= apply_be32(wr_data_reg[223:192], obi_wdata, obi_be);
            end
            if (wr_req & sel_wdata7) begin
                wr_data_reg[255:224] <= apply_be32(wr_data_reg[255:224], obi_wdata, obi_be);
            end

            // ----------------------------------------------------
            // Done / error clear
            // ----------------------------------------------------
            if (done_clear_pulse) begin
                done  <= 1'b0;
                error <= 1'b0;
            end

            if (cmd_collision) begin
                error <= 1'b1;
            end

            if ((wr_start_pulse | rd_start_pulse) && busy) begin
                error <= 1'b1;
            end

            if ((wr_start_pulse | rd_start_pulse) && !busy && !cmd_collision && !hit_any) begin
                error <= 1'b1;
                done  <= 1'b1;
            end

            // Start accepted
            if (state_q == S_IDLE && !busy && !cmd_collision && hit_any) begin
                if (wr_start_pulse) begin
                    busy       <= 1'b1;
                    done       <= 1'b0;
                    error      <= 1'b0;
                    last_write <= 1'b1;
                    last_read  <= 1'b0;
                    target_q   <= target_sel;
                    offset_q   <= offset_sel;
                end else if (rd_start_pulse) begin
                    busy       <= 1'b1;
                    done       <= 1'b0;
                    error      <= 1'b0;
                    last_write <= 1'b0;
                    last_read  <= 1'b1;
                    target_q   <= target_sel;
                    offset_q   <= offset_sel;
                end
            end

            // Write done
            if (state_q == S_WR0 && target_q == T_MEM0) begin
                busy <= 1'b0;
                done <= 1'b1;
            end

            if (state_q == S_WR1) begin
                busy <= 1'b0;
                done <= 1'b1;
            end

            // Read capture
            if (state_q == S_RD0_WAIT && rd_cnt_q == RD_LATENCY - 1) begin
                if (target_q == T_MEM0) begin
                    rd_data_reg <= mem0_rdata;
                    busy        <= 1'b0;
                    done        <= 1'b1;
                end else begin
                    rd_data_reg[127:0] <= rdata128_sel;
                end
            end

            if (state_q == S_RD1_WAIT && rd_cnt_q == RD_LATENCY - 1) begin
                rd_data_reg[255:128] <= rdata128_sel;
                busy                 <= 1'b0;
                done                 <= 1'b1;
            end
        end
    end

    // ============================================================
    // 12. Register read mux
    // ============================================================
    logic [31:0] status_word;
    logic [31:0] rdata_mux;

    assign status_word = {
        27'd0,
        last_read,    // bit[4]
        last_write,   // bit[3]
        error,        // bit[2]
        done,         // bit[1]
        busy          // bit[0]
    };

    always_comb begin
        rdata_mux = 32'd0;

        unique case (reg_addr)
            REG_CTRL:   rdata_mux = 32'd0;
            REG_STATUS: rdata_mux = status_word;
            REG_ADDR:   rdata_mux = cfg_addr;

            REG_WDATA0: rdata_mux = wr_data_reg[31:0];
            REG_WDATA1: rdata_mux = wr_data_reg[63:32];
            REG_WDATA2: rdata_mux = wr_data_reg[95:64];
            REG_WDATA3: rdata_mux = wr_data_reg[127:96];
            REG_WDATA4: rdata_mux = wr_data_reg[159:128];
            REG_WDATA5: rdata_mux = wr_data_reg[191:160];
            REG_WDATA6: rdata_mux = wr_data_reg[223:192];
            REG_WDATA7: rdata_mux = wr_data_reg[255:224];

            REG_RDATA0: rdata_mux = rd_data_reg[31:0];
            REG_RDATA1: rdata_mux = rd_data_reg[63:32];
            REG_RDATA2: rdata_mux = rd_data_reg[95:64];
            REG_RDATA3: rdata_mux = rd_data_reg[127:96];
            REG_RDATA4: rdata_mux = rd_data_reg[159:128];
            REG_RDATA5: rdata_mux = rd_data_reg[191:160];
            REG_RDATA6: rdata_mux = rd_data_reg[223:192];
            REG_RDATA7: rdata_mux = rd_data_reg[255:224];

            default:    rdata_mux = 32'd0;
        endcase
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            obi_rvalid <= 1'b0;
            obi_rdata  <= 32'd0;
        end else begin
            obi_rvalid <= obi_req;

            if (obi_req && !obi_we) begin
                obi_rdata <= rdata_mux;
            end
        end
    end

endmodule
