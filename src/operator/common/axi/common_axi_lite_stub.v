//=================================================================
// common_axi_lite_stub —— 空控制窗口的应答者:写一律 OKAY、丢掉,读一律回 0。
//
// 谁例化它:平铺顶层里没有算子的控制窗口(编译期裁掉的算子、窗口号的空位),matrix_group / elem_group 里
//   用 DISABLE_* 裁掉的算子。读回 0 = ID 寄存器的算子编号 0,固件据此知道这个窗口没有算子。
//
// 时序照 common_axi_lite_xbar_1ton 的隐含约定:地址握手与响应错开一拍。
//   AWREADY / WREADY 在还没收下的那一路上恒高;两路都收下后的下一拍起给 BVALID,BREADY 后回到空闲。
//   ARREADY 空闲时恒高;收下后的下一拍起给 RVALID,RREADY 后回到空闲。
//=================================================================
module common_axi_lite_stub (
    input         clk,            // 时钟
    input         rst_n,          // 复位,低有效
    input         S_AXI_AWVALID,  // 写地址有效
    output        S_AXI_AWREADY,  // 空闲时恒高
    input  [31:0] S_AXI_AWADDR,   // 不看
    input  [31:0] S_AXI_WDATA,    // 不看
    input         S_AXI_WVALID,   // 写数据有效
    output        S_AXI_WREADY,   // 空闲时恒高
    input  [3:0]  S_AXI_WSTRB,    // 不看
    output [1:0]  S_AXI_BRESP,    // 恒 OKAY
    output        S_AXI_BVALID,   // 地址、数据都收下之后
    input         S_AXI_BREADY,   // 写响应就绪
    input         S_AXI_ARVALID,  // 读地址有效
    output        S_AXI_ARREADY,  // 空闲时恒高
    input  [31:0] S_AXI_ARADDR,   // 不看
    output [31:0] S_AXI_RDATA,    // 恒 0
    output [1:0]  S_AXI_RRESP,    // 恒 OKAY
    output        S_AXI_RVALID,   // 读地址收下之后
    input         S_AXI_RREADY    // 读数据就绪
);
    reg aw_q, w_q, rd_q;  // 已收下写地址 / 写数据 / 读地址

    assign S_AXI_AWREADY = ~aw_q;
    assign S_AXI_WREADY  = ~w_q;
    assign S_AXI_BVALID  = aw_q & w_q;
    assign S_AXI_BRESP   = 2'b00;
    assign S_AXI_ARREADY = ~rd_q;
    assign S_AXI_RVALID  = rd_q;
    assign S_AXI_RDATA   = 32'd0;
    assign S_AXI_RRESP   = 2'b00;

    always @(posedge clk or negedge rst_n) begin
        if (~rst_n) begin
            aw_q <= 1'b0; w_q <= 1'b0; rd_q <= 1'b0;
        end else begin
            if (aw_q & w_q) begin
                if (S_AXI_BREADY) begin aw_q <= 1'b0; w_q <= 1'b0; end
            end else begin
                if (S_AXI_AWVALID) aw_q <= 1'b1;
                if (S_AXI_WVALID)  w_q  <= 1'b1;
            end
            if (rd_q) begin
                if (S_AXI_RREADY) rd_q <= 1'b0;
            end else if (S_AXI_ARVALID) rd_q <= 1'b1;
        end
    end
endmodule
