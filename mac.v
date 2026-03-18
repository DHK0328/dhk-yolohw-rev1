`timescale 1ns / 1ps

module mac(
    input  wire         clk, 
    input  wire         rstn, 
    input  wire         vld_i,
    input  wire         acc_clear,
    
    // [수정] 10비트 데이터 16개 = 160비트로 확장됨
    input  wire [159:0] win,  // Weight Transform을 거친 가중치
    input  wire [159:0] din,  // Input Transform을 거친 픽셀 데이터
    
    // [수정] 2x2 출력 픽셀을 위해 32비트 누적기 4개로 확장
    output reg  [ 31:0] acc_o_00, 
    output reg  [ 31:0] acc_o_01,
    output reg  [ 31:0] acc_o_10,
    output reg  [ 31:0] acc_o_11,
    output wire         vld_o
);

    //----------------------------------------------------------------------
    // 1. Array of Multipliers (16 Element-wise Multiplications)
    //----------------------------------------------------------------------
    wire [19:0] mul_out [0:15]; // 10-bit * 10-bit = 20-bit 결과

    genvar i;
    generate
        for (i = 0; i < 16; i = i + 1) begin : gen_mul
            // (주의: mul.v 파일 내부도 10비트 입력 / 20비트 출력으로 수정해야 함!)
            mul u_mul (
                .clk(clk),
                .w  (win[ (i*10)+9  : i*10 ]),
                .x  (din[ (i*10)+9  : i*10 ]),
                .y  (mul_out[i])
            );
        end
    endgenerate

    //----------------------------------------------------------------------
    // 2. Control Signal Delays (mul.v의 5클럭 딜레이 동기화)
    //----------------------------------------------------------------------
    reg [4:0] vld_shift;
    reg [4:0] clr_shift;

    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            vld_shift <= 5'b0;
            clr_shift <= 5'b0;
        end else begin 
            vld_shift <= {vld_shift[3:0], vld_i};
            clr_shift <= {clr_shift[3:0], acc_clear};
        end
    end

    wire vld_to_trans = vld_shift[4];
    wire clr_to_trans = clr_shift[4];

    //----------------------------------------------------------------------
    // 3. Winograd Output Transform (Y = A^T * M * A)
    // 4x4 (16개) 입력 -> 2x2 (4개) 출력으로 압축
    //----------------------------------------------------------------------
    reg signed [21:0] row_t [0:1][0:3]; // Stage 1 (Row Transform) 결과
    reg signed [23:0] col_t [0:1][0:1]; // Stage 2 (Column Transform) 결과
    reg trans_vld_s1, trans_vld_s2;
    reg trans_clr_s1, trans_clr_s2;
    integer r, c;

    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            trans_vld_s1 <= 0; trans_vld_s2 <= 0;
            trans_clr_s1 <= 0; trans_clr_s2 <= 0;
        end else begin
            // 제어 신호 파이프라인
            trans_vld_s1 <= vld_to_trans; trans_vld_s2 <= trans_vld_s1;
            trans_clr_s1 <= clr_to_trans; trans_clr_s2 <= trans_clr_s1;

            if (vld_to_trans) begin
                // Stage 1: Row Transform (가로 방향 4x4 -> 4x2 압축)
                // 수식: R0 = M0+M1+M2,  R1 = M1-M2-M3
                for (r = 0; r < 4; r = r + 1) begin
                    row_t[0][r] <= $signed(mul_out[r*4 + 0]) + $signed(mul_out[r*4 + 1]) + $signed(mul_out[r*4 + 2]);
                    row_t[1][r] <= $signed(mul_out[r*4 + 1]) - $signed(mul_out[r*4 + 2]) - $signed(mul_out[r*4 + 3]);
                end
            end

            if (trans_vld_s1) begin
                // Stage 2: Column Transform (세로 방향 4x2 -> 2x2 최종 압축)
                // 수식: C0 = R0+R1+R2,  C1 = R1-R2-R3
                for (c = 0; c < 2; c = c + 1) begin
                    col_t[0][c] <= $signed(row_t[c][0]) + $signed(row_t[c][1]) + $signed(row_t[c][2]);
                    col_t[1][c] <= $signed(row_t[c][1]) - $signed(row_t[c][2]) - $signed(row_t[c][3]);
                end
            end
        end
    end

    //----------------------------------------------------------------------
    // 4. Temporal Accumulator (2x2 픽셀 독립 누적)
    //----------------------------------------------------------------------
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            acc_o_00 <= 32'd0; acc_o_01 <= 32'd0;
            acc_o_10 <= 32'd0; acc_o_11 <= 32'd0;
        end else if (trans_vld_s2) begin
            if (trans_clr_s2) begin
                acc_o_00 <= $signed(col_t[0][0]); acc_o_01 <= $signed(col_t[0][1]);
                acc_o_10 <= $signed(col_t[1][0]); acc_o_11 <= $signed(col_t[1][1]);
            end else begin
                acc_o_00 <= $signed(acc_o_00) + $signed(col_t[0][0]);
                acc_o_01 <= $signed(acc_o_01) + $signed(col_t[0][1]);
                acc_o_10 <= $signed(acc_o_10) + $signed(col_t[1][0]);
                acc_o_11 <= $signed(acc_o_11) + $signed(col_t[1][1]);
            end
        end
    end

    assign vld_o = trans_vld_s2;

endmodule