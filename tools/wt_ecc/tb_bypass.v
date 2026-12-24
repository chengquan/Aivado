module tb_bypass;
  reg [63:0] w; wire [63:0] o; wire ed,ec,eu;
  integer i,err; 
  common_misc_wt_ecc40_dec dut(.word_i(w),.rad_on_i(1'b0),.wt_o(o),
                   .err_detected_o(ed),.err_corrected_o(ec),.err_uncorrectable_o(eu));
  initial begin
    err=0;
    for(i=0;i<20000;i=i+1) begin
      w={$random,$random}; #1;
      if(o!==w || {ed,ec,eu}!==3'b000) err=err+1;
    end
    if(err==0) $display("bypass PASS: RAD_OFF 时 20000 例位精确直通,错误标志恒零");
    else       $display("bypass FAIL: %0d",err);
    $finish;
  end
endmodule
