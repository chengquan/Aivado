// 直接测表决逻辑:把三份副本当输入,穷举单副本翻转
module vote #(parameter W=4)(input [W-1:0] c0,c1,c2, output [W-1:0] d, output mism);
  assign d = (c0 & c1) | (c1 & c2) | (c0 & c2);
  assign mism = |((c0 ^ d) | (c1 ^ d) | (c2 ^ d));
endmodule
module tb_tmr;
  reg [3:0] good, c0,c1,c2; wire [3:0] d; wire mism;
  integer v,b,err,det,n;
  vote #(4) u(.c0(c0),.c1(c1),.c2(c2),.d(d),.mism(mism));
  initial begin
    err=0;det=0;n=0;
    for(v=0;v<16;v=v+1) begin
      good=v[3:0];
      // 无错
      c0=good;c1=good;c2=good; #1; n=n+1;
      if(d!==good) err=err+1;
      if(mism) det=det+1;
      // 单副本单位翻转 × 3 副本 × 4 位
      for(b=0;b<4;b=b+1) begin
        c0=good^(4'b1<<b); c1=good; c2=good; #1; n=n+1;
        if(d!==good) err=err+1; if(!mism) det=det+1;
        c0=good; c1=good^(4'b1<<b); c2=good; #1; n=n+1;
        if(d!==good) err=err+1; if(!mism) det=det+1;
        c0=good; c1=good; c2=good^(4'b1<<b); #1; n=n+1;
        if(d!==good) err=err+1; if(!mism) det=det+1;
      end
    end
    if(err==0&&det==0) $display("TMR 表决 PASS: %0d 例(含无错与单副本翻转),表决全对且翻转全检出",n);
    else $display("TMR FAIL: 表决错 %0d, 漏检 %0d / %0d",err,det,n);
    $finish;
  end
endmodule
