//=================================================================
// elem_silu_shim —— 逐元素 mode 3 的 A 路查表:一拍里每个 FP16 lane 以自己的 16 位为地址查一张 64K×16 的表,
//   查完的一拍送进 A 突发 FIFO。
//   上级:elem_dat2buf(实例 u_silu_shim,en = elem_mode == 3;接在 MCIF 读响应和 A 突发 FIFO 之间)。
//   另有单元测试 fpga/zcu102_psddr/sim_int4_dequant/tb_silu_shim.v。无下级。
//
//   表的内容由宏决定(每份表都一样,用 $readmemh 烤进 bitstream,与 CPU 固件用的表逐项同一张):
//     默认                 silu_lut.hex      SiLU(models/pack_qwen.py 的公式,float32 算再就近舍入到 FP16;
//                                            formal/cosim/silu_lut_check.py 逐项核过)
//     ELEM_GELU            gelu_lut.hex      DeiT 的 GELU(二次多项式)
//     再加 ELEM_GELU_NEW   gelu_new_lut.hex  GPT-2 的 gelu_new(tanh 式;lean_tools/gen_gelu_new_lut.c 与 acc_gpt2.c 同一份 C 代码,
//                                            板上 -DGELU_HW_SELFTEST 全部 65536 个输入比过)
//     指数域全 1 的输入照表里填的值出(0 或 0x7C00),数据通路别处把这种位型当普通的数。
//
//   参数:AXI_DW(一拍的位宽,lane 数 = AXI_DW / 16)、LUT_COPIES(表的份数)。
//     每份表是一块双口 ROM(64K×16 = 32 个 RAMB36),每周期查 2 个 lane;一拍分 PHASES = lane 数 / (2·份数) 相查完。
//     默认 4 份 = 128 个 RAMB36,每周期 8 个 lane:Tout 8 每周期一拍、Tout 16 两周期一拍、Tout 32 四周期一拍。
//     lane 数要是 2·份数的整数倍;份数多于 lane 数 / 2 时按 lane 数 / 2 份算。
//
//   en = 0(mode 0/1/2 等):纯组合直通,out = in、in_rdy = 1,与没有这个模块逐位、逐周期相同。
//   en = 1:流水线,输出没有反压(下游 A 突发 FIFO 装得下一整个突发,见 elem_dat2buf.v 文件头)。
//     in_rdy  空闲、或正在发上一拍的最后一相时为 1:每 PHASES 个周期收一拍,拍与拍之间不空周期。
//     out_vld 单拍脉冲,out_pkt 是寄存器,脉冲那拍有效;比收拍那拍晚 PHASES + 3 个周期。
//     en 在一次运算期间不变;一次运算结束时流水线是空的(收进来的 A 拍都已被 B 拍配走)。
//
//   流水(收拍那拍记为第 0 拍):
//     第 1 .. PHASES 拍  发地址:第 p 相把 lane p·PORTS .. p·PORTS + PORTS - 1 送到 PORTS 个读口
//     再 2 拍            读表:BRAM 读出锁存 + 输出寄存(rd_q1 → rd_q2)
//     再 1 拍            按相号写进 res 的对应 lane;最后一相写完的那一拍 out_vld = 1
//
//   为什么多份表、跨拍流水、放在 FIFO 之前:一份表每周期只能查 2 个 lane,不流水时 256 位一拍要约 12 个周期
//     (0.74 周期 / 元素),B 流得停下来等查表;放在 FIFO 之前、多份并行,查表就藏在 A 突发的接收里。
//     lane 数必须跟 AXI_DW 走(不能写死):AXI_DW = 512(Tout 32)时一拍有 32 个 lane。
//
//   文件结构:
//     1. 发地址(hold / ph)
//     2. 查表(COPIES 份双口 ROM)
//     3. 收结果(相号随数据走两拍,写 res)
//     4. 输出(en 选直通或查表结果)
//=================================================================
module elem_silu_shim
#(
    parameter AXI_DW     = 256,  // 一拍的位宽;每 16 位一个 FP16 lane,全部查表
    parameter LUT_COPIES = 4     // 表的份数(每份 32 个 RAMB36,每周期查 2 个 lane)
)
(
    input               clk,      // 时钟
    input               rst_n,    // 复位,低有效
    input               en,       // 1 = 查表(elem_mode == 3);一次运算期间不变
    input               in_vld,   // 一拍 A 有效(elem_dat2buf:A 突发里的一拍读响应)
    output              in_rdy,   // en = 1:空闲或正在发上一拍的最后一相;en = 0:恒 1
    input  [AXI_DW-1:0] in_pkt,   // 一拍 A,lane i 在 [16i +: 16]
    output              out_vld,  // en = 1:查完一拍的单拍脉冲;en = 0:= in_vld
    output [AXI_DW-1:0] out_pkt   // en = 1:每个 lane 换成 lut[该 lane];en = 0:= in_pkt
);

localparam LANES  = AXI_DW / 16;                                        // 一拍的 lane 数
localparam COPIES = (LUT_COPIES < LANES / 2) ? LUT_COPIES : LANES / 2;  // 实际的表份数
localparam PORTS  = 2 * COPIES;                                         // 读口数 = 每周期查的 lane 数
localparam PHASES = LANES / PORTS;                                      // 一拍分几相查完
localparam PH_W   = (PHASES > 1) ? $clog2(PHASES) : 1;                  // 相号位宽

localparam [PH_W-1:0] PH_LAST = PHASES - 1;  // 最后一相的相号

//=== 1. 发地址(hold / ph) =====================================================
reg [AXI_DW-1:0] hold;      // 正在查的一拍
reg              hold_vld;  // hold 里有一拍:这一周期发 ph 相的地址
reg [PH_W-1:0]   ph;        // 这一周期发的相号

wire ph_last = (ph == PH_LAST);
wire accept = en & in_vld & in_rdy;

always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        hold_vld <= 1'b0;
        ph       <= {PH_W{1'b0}};
    end else if (accept) begin
        hold_vld <= 1'b1;
        ph       <= {PH_W{1'b0}};
    end else if (hold_vld) begin
        hold_vld <= ~ph_last;
        ph       <= ph_last ? {PH_W{1'b0}} : ph + 1'b1;
    end

always @(posedge clk)
    if (accept)
        hold <= in_pkt;

//=== 2. 查表(COPIES 份双口 ROM) ==============================================
// 读口 q 是第 q/2 份表的第 q%2 个口,第 p 相查 lane p·PORTS + q。读出打两拍:Vivado 把 rd_q1、rd_q2 放进
//   BRAM 自带的输出锁存和输出寄存器,BRAM 到 res 的路径从寄存器起。rd_dat 把 PORTS 个读口的 rd_q2 拼成一排。
wire [16*PORTS-1:0] rd_dat;  // 地址后 2 拍的读出,读口 q 在 [16q +: 16]

genvar c, q;
generate
    for (c = 0; c < COPIES; c = c + 1)
    begin: copy
        (* rom_style = "block" *) reg [15:0] lut [0:65535];
`ifdef ELEM_GELU_NEW
        initial $readmemh("gelu_new_lut.hex", lut);
`elsif ELEM_GELU
        initial $readmemh("gelu_lut.hex", lut);
`else
        initial $readmemh("silu_lut.hex", lut);
`endif
        for (q = 2 * c; q < 2 * c + 2; q = q + 1)
        begin: rd
            wire [15:0] addr = hold[16 * (PORTS * ph + q) +: 16];
            reg  [15:0] rd_q1;  // BRAM 读出(地址后 1 拍)
            reg  [15:0] rd_q2;  // BRAM 输出寄存(地址后 2 拍)
            always @(posedge clk) begin
                rd_q1 <= lut[addr];
                rd_q2 <= rd_q1;
            end
            assign rd_dat[16 * q +: 16] = rd_q2;
        end
    end
endgenerate

//=== 3. 收结果(相号随数据走两拍,写 res) =======================================
reg              tag_vld1, tag_vld2;  // 地址后 1 / 2 拍:这一相有效
reg [PH_W-1:0]   tag_ph1, tag_ph2;    // 地址后 1 / 2 拍:这一相的相号
reg [AXI_DW-1:0] res;                 // 查表结果拍,按相逐段写
reg              res_vld;             // 单拍:res 刚写完一整拍

always @(posedge clk or negedge rst_n)
    if (~rst_n) begin
        tag_vld1 <= 1'b0;
        tag_vld2 <= 1'b0;
        res_vld  <= 1'b0;
    end else begin
        tag_vld1 <= hold_vld;
        tag_vld2 <= tag_vld1;
        res_vld  <= tag_vld2 & (tag_ph2 == PH_LAST);
    end

always @(posedge clk) begin
    tag_ph1 <= ph;
    tag_ph2 <= tag_ph1;
end

always @(posedge clk)
    if (tag_vld2)
        res[16 * PORTS * tag_ph2 +: 16 * PORTS] <= rd_dat;

//=== 4. 输出(en 选直通或查表结果) ==============================================
assign in_rdy  = en ? (~hold_vld | ph_last) : 1'b1;
assign out_vld = en ? res_vld : in_vld;
assign out_pkt = en ? res : in_pkt;

endmodule
