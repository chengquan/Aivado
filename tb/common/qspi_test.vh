//-----------------------------------------------------------------
// qspi_test.vh —— QSPI flash 控制器自测(+QSPITEST)
//
//   经 SBA(直驱 DMI tdmi_*,绕过慢 JTAG)写 qspi_lite 控制器寄存器(@0x95000000),
//   驱动它对 W25Q256 flash 模型收发,验证:
//     1) 读 JEDEC ID(0x9F)-> 期望 EF 40 18(W25Q128)
//     2) 写使能(0x06) + 页编程(0x02)写几个字节
//     3) 读数据(0x03)读回,核对一致
//   结果打到屏幕 + qspi_result.txt。
//-----------------------------------------------------------------

// qspi_lite 寄存器(基址 0x9500_0000)
localparam [31:0] Q_CMD    = 32'h9500_0000;
localparam [31:0] Q_ADDR   = 32'h9500_0004;
localparam [31:0] Q_LEN    = 32'h9500_0008;
localparam [31:0] Q_CTRL   = 32'h9500_000c;
localparam [31:0] Q_STATUS = 32'h9500_0010;
localparam [31:0] Q_WDATA  = 32'h9500_0014;
localparam [31:0] Q_RDATA  = 32'h9500_0018;

// SBA 读一个字
task qsba_rd(input [31:0] addr, output [31:0] val);
    reg [31:0] r; reg [1:0] resp;
begin
    t_dmi(T_SBCS,    32'h0014_0000, 2'd2, r, resp);   // 32位 + readonaddr
    t_dmi(T_SBADDR0, addr,          2'd2, r, resp);   // 写地址触发 AXI 读
    repeat (24) @(posedge clk);                       // 等 AXI 读完成(够久,避免读到 stale)
    t_dmi(T_SBDATA0, 32'b0,         2'd1, val, resp); // 读 sbdata 拿结果
end
endtask

// 启动一次 qspi 事务并等 done(轮询 STATUS.done)
task qspi_go_wait(input [31:0] ctrl);
    reg [31:0] st; integer guard;
begin
    sba_wr(Q_CTRL, ctrl | 32'h1);   // bit0=go
    guard = 0;
    st = 0;
    while (!st[1] && guard < 2000) begin   // 等 done(bit1)
        qsba_rd(Q_STATUS, st);
        guard = guard + 1;
    end
end
endtask

integer qt_f, qt_err;
reg [31:0] qt_rd;
reg [7:0]  id0, id1, id2;
reg [7:0]  rb0, rb1, rb2, rb3;
reg qok;

initial begin : QSPI_TEST
    if ($test$plusargs("QSPITEST")) begin
        qt_err = 0;
        qt_f = $fopen("qspi_result.txt", "w");
        tdmi_en = 1'b1;
        wait (rst == 1'b0);
        repeat (300) @(posedge clk);
        $display("======= QSPI flash 自测(经 SBA 驱控制器)=======");
        $fwrite(qt_f, "======= QSPI flash 自测 =======\n"); $fflush(qt_f);

        //--------------------------------------------------------
        // 1) 读 JEDEC ID:CMD=0x9F, 无地址, 有数据 LEN=3, 读方向
        //--------------------------------------------------------
        sba_wr(Q_CMD,  32'h0000_009F);
        sba_wr(Q_LEN,  32'd3);
        // CTRL: has_data(bit2)=1, is_write(bit3)=0(读) -> 0x04
        qspi_go_wait(32'h0000_0004);
        qsba_rd(Q_RDATA, qt_rd); id0 = qt_rd[7:0];
        qsba_rd(Q_RDATA, qt_rd); id1 = qt_rd[7:0];
        qsba_rd(Q_RDATA, qt_rd); id2 = qt_rd[7:0];
        $display("[QSPI] JEDEC ID = %02x %02x %02x  (期望 EF 40 18 = W25Q128)", id0, id1, id2);
        $fwrite(qt_f, "[QSPI] JEDEC ID = %02x %02x %02x (期望 EF 40 18 = W25Q128)\n", id0, id1, id2); $fflush(qt_f);
        qok = (id0==8'hEF) && (id1==8'h40) && (id2==8'h18);
        if (!qok) qt_err = qt_err + 1;
        $display(qok ? "[QSPI]   读 JEDEC ID:PASS" : "[QSPI]   读 JEDEC ID:FAIL");
        $fwrite(qt_f, "%s\n", qok ? "[QSPI]   读 JEDEC ID:PASS" : "[QSPI]   读 JEDEC ID:FAIL"); $fflush(qt_f);

        //--------------------------------------------------------
        // 2) 写使能(0x06)
        //--------------------------------------------------------
        sba_wr(Q_CMD,  32'h0000_0006);
        sba_wr(Q_LEN,  32'd0);
        qspi_go_wait(32'h0000_0000);   // 无地址无数据

        //--------------------------------------------------------
        // 3) 页编程(0x02):地址 0x000000,写 4 字节 DE AD BE EF
        //--------------------------------------------------------
        sba_wr(Q_CMD,  32'h0000_0002);
        sba_wr(Q_ADDR, 32'h0000_0000);
        sba_wr(Q_LEN,  32'd4);
        sba_wr(Q_WDATA, 32'h0000_00DE);
        sba_wr(Q_WDATA, 32'h0000_00AD);
        sba_wr(Q_WDATA, 32'h0000_00BE);
        sba_wr(Q_WDATA, 32'h0000_00EF);
        // CTRL: has_addr(bit1)=1, has_data(bit2)=1, is_write(bit3)=1 -> 0x0E
        qspi_go_wait(32'h0000_000E);
        repeat (200) @(posedge clk);   // 等编程提交

        //--------------------------------------------------------
        // 4) 读数据(0x03):地址 0x000000,读 4 字节,核对
        //--------------------------------------------------------
        sba_wr(Q_CMD,  32'h0000_0003);
        sba_wr(Q_ADDR, 32'h0000_0000);
        sba_wr(Q_LEN,  32'd4);
        qspi_go_wait(32'h0000_0006);   // has_addr + has_data, 读方向
        qsba_rd(Q_RDATA, qt_rd); rb0 = qt_rd[7:0];
        qsba_rd(Q_RDATA, qt_rd); rb1 = qt_rd[7:0];
        qsba_rd(Q_RDATA, qt_rd); rb2 = qt_rd[7:0];
        qsba_rd(Q_RDATA, qt_rd); rb3 = qt_rd[7:0];
        $display("[QSPI] 读回 = %02x %02x %02x %02x  (期望 DE AD BE EF)", rb0, rb1, rb2, rb3);
        $fwrite(qt_f, "[QSPI] 读回 = %02x %02x %02x %02x (期望 DE AD BE EF)\n", rb0, rb1, rb2, rb3); $fflush(qt_f);
        qok = (rb0==8'hDE) && (rb1==8'hAD) && (rb2==8'hBE) && (rb3==8'hEF);
        if (!qok) qt_err = qt_err + 1;
        $display(qok ? "[QSPI]   页编程+读回:PASS" : "[QSPI]   页编程+读回:FAIL");
        $fwrite(qt_f, "%s\n", qok ? "[QSPI]   页编程+读回:PASS" : "[QSPI]   页编程+读回:FAIL"); $fflush(qt_f);

        $display(qt_err==0 ? "===== QSPI 自测 全 PASS =====" : "===== QSPI 有 FAIL =====");
        $fwrite(qt_f, "ERR=%0d\n", qt_err); $fflush(qt_f);
        $fclose(qt_f);
        $finish;
    end
end
