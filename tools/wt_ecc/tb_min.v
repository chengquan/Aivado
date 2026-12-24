// 最小测试:只验 conv_top -> conv_buf 的 wt_rad_on_i 端口是否真的连通
module tb_min;
  reg clk=0, rst_n=0, rad=0;
  wire [127:0] wt_o; wire ed,ec,eu;
  reg [127:0] word;
  always #5 clk=~clk;
  common_misc_wt_ecc80_dec u(.word_i(word),.rad_on_i(rad),.wt_o(wt_o),
                 .err_detected_o(ed),.err_corrected_o(ec),.err_uncorrectable_o(eu));
  initial begin
    word = 128'h0000_0000_0000_0000_1234_5678_9abc_def0;
    rad=0; #10; $display("rad=0 -> wt_o=%h (应等于 word)", wt_o);
    rad=1; #10; $display("rad=1 -> wt_o=%h (应不同)", wt_o);
    $finish;
  end
endmodule
