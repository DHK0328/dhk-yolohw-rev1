`timescale 1ns / 1ps

// 파라미터를 추가하여 입력 폭과 출력 폭을 유연하게 설정!
module mul #(
    parameter IN_W = 10,
    parameter OUT_W = 20   // 일반적으로 IN_W * 2
)(
    input  wire              clk, 
    input  wire [ IN_W-1:0]  w,     // [9:0] 10비트로 동작
    input  wire [ IN_W-1:0]  x,     // [9:0] 10비트로 동작
    output wire [OUT_W-1:0]  y      // [19:0] 20비트로 출력
);

`include "user_define_h.v"

`ifdef FPGA    
    wire [17:0] dsp_A, dsp_B;
    wire [47:0] dsp_P;

    // 1. 부호 확장 (10비트 -> 18비트로 자동 확장됨)
    assign dsp_A = $signed(w);
    assign dsp_B = $signed(x);
    
    // 20비트 결과만 잘라서 출력
    assign y = dsp_P[OUT_W-1:0];

    // *중요*: Vivado IP Catalog에서 u_dsp 생성 시, 
    // 포트 A와 B의 입력 폭이 '18'로 설정되어 있는지 꼭 확인하세요!
    xbip_dsp48_macro_0 u_dsp(
        .CLK(clk), 
        .A  (dsp_A), 
        .B  (dsp_B), 
        .C  (48'b0), 
        .P  (dsp_P)
    );
    
`else 
    // 2. 시뮬레이션용 5-Stage 파이프라인
    reg [OUT_W-1:0] dsp_P [0:4];
    
    always @(posedge clk) begin 
        // Stage 0: 순수 곱셈 (10비트 * 10비트 = 20비트)
        dsp_P[0] <= $signed(w) * $signed(x);
        
        // Stage 1~4: 전용 DSP IP의 레이턴시(5)와 박자를 맞추기 위한 Shift
        dsp_P[1] <= dsp_P[0];
        dsp_P[2] <= dsp_P[1];
        dsp_P[3] <= dsp_P[2];
        dsp_P[4] <= dsp_P[3];
    end 
    
    assign y = dsp_P[4];
`endif  
  
endmodule