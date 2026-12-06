// 冒烟测试用：模拟引擎导出的 big_circuit（端口顺序/风格与导出器一致）
module big_circuit(
    input clk,
    input a,
    input b,
    output y,
    output q
);
    reg q_r;
    assign y = a & b;
    always @(posedge clk) begin
        q_r <= a ^ b;
    end
    assign q = q_r;
endmodule
