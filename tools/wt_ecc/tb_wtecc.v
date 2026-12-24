module tb_wtecc;
  reg [63:0] raw [0:4095]; reg [63:0] exp [0:4095]; reg [2:0] flg [0:4095];
  reg [63:0] w; wire [63:0] o; wire ed,ec,eu;
  integer i,err;
  common_misc_wt_ecc40_dec dut(.word_i(w),.rad_on_i(1'b1),.wt_o(o),
                   .err_detected_o(ed),.err_corrected_o(ec),.err_uncorrectable_o(eu));
  initial begin
    $readmemh("raw.hex",raw); $readmemh("exp.hex",exp); $readmemb("flg.hex",flg);
    err=0;
    for(i=0;i<4000;i=i+1) begin
      w=raw[i]; #1;
      if(o!==exp[i] || {ed,ec,eu}!==flg[i]) begin
        err=err+1;
        if(err<4) $display("MISM i=%0d w=%h got=%h exp=%h flag=%b/%b",i,w,o,exp[i],{ed,ec,eu},flg[i]);
      end
    end
    if(err==0) $display("tb_wtecc PASS: 4000 向量与 Python 模型逐位一致");
    else       $display("tb_wtecc FAIL: %0d 例不一致",err);
    $finish;
  end
endmodule
