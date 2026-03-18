`timescale 1ns / 1ps

module wino_compute_core #(
    parameter BUFF_ADDR_W = 12,
    parameter AXI_WIDTH_DA = 32
)(
    input  wire clk,
    input  wire rstn,
    
    // Control
    input  wire start_compute,
    output reg  compute_done,
    
    // 1. 메모리에서 데이터를 읽어오기 위한 포트 (SRAM Wrapper의 Port B와 연결됨)
    output reg  [BUFF_ADDR_W-1:0]  sram_rd_addr,  // 우리가 계산해서 쏴줘야 할 '주소'
    input  wire [AXI_WIDTH_DA-1:0] sram_rd_data,  // 창고에서 튀어나오는 '데이터'
    
    // 메모리에 연산 결과를 쓰기 위한 포트
    output reg  [BUFF_ADDR_W-1:0]  sram_wr_addr,
    output reg  [AXI_WIDTH_DA-1:0] sram_wr_data,
    output reg                     sram_wr_vld
);

    //----------------------------------------------------------------------
    // [우리의 목표 1] Address Generator & Sliding Window
    //----------------------------------------------------------------------

    // 1. 아주 단순해진 순차적 주소 생성기
    reg [7:0] valid_cnt;
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            valid_cnt <= 0;
            tile_vld <= 0;
        end else if (start_compute) begin
            // 64워드 지연 * 3줄 = 192 클럭 이후에 유효한 데이터가 나옴
            if (valid_cnt < 8'd192) valid_cnt <= valid_cnt + 1;
            else tile_vld <= 1'b1; // 이때부터 계속 Valid
        end
    end

    // 2. Line Buffer (세로 줄 지연기)
    // 256픽셀(가로) / 4픽셀(1워드) = 64워드. 즉 64클럭을 지연시키는 FIFO가 필요함.
    wire [31:0] row0_data = sram_rd_data;         // 현재 줄
    wire [31:0] row1_data;                        // 1줄 위 (Line Buffer 1 출력)
    wire [31:0] row2_data;                        // 2줄 위 (Line Buffer 2 출력)
    wire [31:0] row3_data;                        // 3줄 위 (Line Buffer 3 출력)

    // (여기에 IP Catalog에서 만든 64-depth FIFO 3개를 연결합니다)
    fifo_64x32 lb1(.clk(clk), .din(row0_data), .dout(row1_data));
    fifo_64x32 lb2(.clk(clk), .din(row1_data), .dout(row2_data));
    fifo_64x32 lb3(.clk(clk), .din(row2_data), .dout(row3_data));

    // 3. Sliding Window (가로 8픽셀 유지)
    // [1]은 과거 데이터(Old), [0]은 현재 데이터(New)
    reg [31:0] win_row0 [0:1];
    reg [31:0] win_row1 [0:1];
    reg [31:0] win_row2 [0:1];
    reg [31:0] win_row3 [0:1];

    always @(posedge clk) begin
        // 데이터가 들어올 때마다 한 칸씩 옆으로 Shift
        win_row0[1] <= win_row0[0]; win_row0[0] <= row0_data;
        win_row1[1] <= win_row1[0]; win_row1[0] <= row1_data;
        win_row2[1] <= win_row2[0]; win_row2[0] <= row2_data;
        win_row3[1] <= win_row3[0]; win_row3[0] <= row3_data;
    end

    // 4. Stride=2 MUX 로직 (아까 짠 Input Transform의 'tile_buf'에 연결됨!)
    reg toggle_x; // 0, 1을 반복하며 Stride를 결정하는 플립플롭

    always @(posedge clk or negedge rstn) begin
        if (!rstn) toggle_x <= 0;
        else if (start_compute) toggle_x <= ~toggle_x; // 매 클럭 토글
    end

    // 아까 짠 변환 코드의 입력인 tile_buf[0~3]에 MUX로 잘라서 넣어줌
    always @(*) begin
        if (toggle_x == 1'b0) begin
            // X=0, 4, 8... 일 때 (과거 데이터 전체 선택)
            tile_buf[0] = win_row0[1];
            tile_buf[1] = win_row1[1];
            tile_buf[2] = win_row2[1];
            tile_buf[3] = win_row3[1];
        end else begin
            // X=2, 6, 10... 일 때 (과거 데이터 절반 + 현재 데이터 절반 섞기)
            // [31:16]은 과거의 오른쪽 두 픽셀, [15:0]은 현재의 왼쪽 두 픽셀
            tile_buf[0] = {win_row0[1][15:0], win_row0[0][31:16]};
            tile_buf[1] = {win_row1[1][15:0], win_row1[0][31:16]};
            tile_buf[2] = {win_row2[1][15:0], win_row2[0][31:16]};
            tile_buf[3] = {win_row3[1][15:0], win_row3[0][31:16]};
        end
    end



    //----------------------------------------------------------------------
    // [우리의 목표 2] Winograd Input Transform (F(2x2, 3x3) - d' = B^T * d * B)
    //----------------------------------------------------------------------

    // Step 2-1: Tile Buffer (데이터 모으기)
    // SRAM에서 4클럭 동안 들어오는 32비트(픽셀 4개) 데이터를 4줄짜리 레지스터에 쌓음
    reg [31:0] tile_buf [0:3]; 
    reg        tile_vld; // 주소 생성기에서 만들어줄 "16개 픽셀 다 모였음" 신호

    // (참고: 이 부분은 주소 생성기와 연동되어 SRAM 데이터를 받아오는 로직에 들어갑니다)
    // always @(posedge clk) begin ... end 

    //----------------------------------------------------------------------
    // Step 2-2: Stage 1 - 1D Column Transform (세로 변환)
    // 수식: y0 = x0 - x2,  y1 = x1 + x2,  y2 = x2 - x1,  y3 = x1 - x3
    // 입력 8비트 -> 연산 결과 9비트로 확장
    //----------------------------------------------------------------------
    reg signed [8:0] col_t [0:3][0:3]; 
    reg              col_t_vld;
    integer i;

    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            col_t_vld <= 1'b0;
        end else begin
            col_t_vld <= tile_vld;
            if (tile_vld) begin
                // i는 Column(열) 인덱스 (0~3)
                for (i = 0; i < 4; i = i + 1) begin
                    // [i*8 +: 8] 문법은 [i*8+7 : i*8]과 동일한 Verilog-2001 표준 슬라이싱입니다.
                    col_t[0][i] <= $signed(tile_buf[0][i*8 +: 8]) - $signed(tile_buf[2][i*8 +: 8]);
                    col_t[1][i] <= $signed(tile_buf[1][i*8 +: 8]) + $signed(tile_buf[2][i*8 +: 8]);
                    col_t[2][i] <= $signed(tile_buf[2][i*8 +: 8]) - $signed(tile_buf[1][i*8 +: 8]);
                    col_t[3][i] <= $signed(tile_buf[1][i*8 +: 8]) - $signed(tile_buf[3][i*8 +: 8]);
                end
            end
        end
    end

    //----------------------------------------------------------------------
    // Step 2-3: Stage 2 - 1D Row Transform (가로 변환)
    // 수식: Stage 1과 완전히 동일한 연산을 가로 방향(Row)으로 수행
    // 입력 9비트 -> 연산 결과 10비트로 확장
    //----------------------------------------------------------------------
    reg signed [9:0] row_t [0:3][0:3];
    reg              row_t_vld;
    integer j;

    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            row_t_vld <= 1'b0;
        end else begin
            row_t_vld <= col_t_vld;
            if (col_t_vld) begin
                // j는 Row(행) 인덱스 (0~3)
                for (j = 0; j < 4; j = j + 1) begin
                    row_t[j][0] <= $signed(col_t[j][0]) - $signed(col_t[j][2]);
                    row_t[j][1] <= $signed(col_t[j][1]) + $signed(col_t[j][2]);
                    row_t[j][2] <= $signed(col_t[j][2]) - $signed(col_t[j][1]);
                    row_t[j][3] <= $signed(col_t[j][1]) - $signed(col_t[j][3]);
                end
            end
        end
    end

    //----------------------------------------------------------------------
    // Step 2-4: Flattening (mac.v에 밀어넣기 위한 패킹)
    // 2차원 배열(4x4)의 10비트 데이터 16개를 1차원 160비트 와이어로 쫙 폅니다.
    //----------------------------------------------------------------------
    wire [159:0] wino_din;  // 16 pixels * 10 bits = 160 bits
    
    genvar r, c;
    generate
        for (r = 0; r < 4; r = r + 1) begin : pack_row
            for (c = 0; c < 4; c = c + 1) begin : pack_col
                // [행*4 + 열] 인덱스에 맞게 10비트씩 할당
                assign wino_din[((r*4 + c)*10) +: 10] = row_t[r][c];
            end
        end
    endgenerate

    // 이제 이 wino_din 신호와 row_t_vld 신호를 
    // 나중에 인스턴스화할 mac.v의 din 포트와 vld_i 포트에 연결해주면 됩니다!

    //----------------------------------------------------------------------
    // [우리의 목표 3] Weight Buffer (가중치 저장소)
    //----------------------------------------------------------------------
    // mac.v에 들어갈 160비트짜리 가중치 덩어리를 담아둘 거대한 레지스터
    reg [159:0] weight_reg; 

    // 가중치를 DRAM -> DMA Read -> SRAM(Input Buffer)을 거쳐서 읽어온다고 가정했을 때,
    // AXI_WIDTH_DA가 32비트라면, 160비트를 채우기 위해 총 5번(5클럭) 읽어와야 함!
    // (160 / 32 = 5)
    
    reg [2:0] weight_load_cnt; // 0 ~ 4까지 카운트
    
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            weight_load_cnt <= 0;
            weight_reg <= 160'd0;
        end else if (load_weight_state) begin 
            // 상태 머신(FSM)이 "가중치 불러와!" 상태일 때 5클럭 동안 조립
            if (sram_rd_vld) begin
                // 32비트씩 차곡차곡 Shift하면서 160비트를 채움
                weight_reg <= {weight_reg[127:0], sram_rd_data}; 
                weight_load_cnt <= weight_load_cnt + 1;
            end
        end
    end

    // 이렇게 160비트가 다 채워지면 load_weight_state가 끝나고, 
    // 아까 만들었던 start_compute 신호를 켜서 이미지 Sliding Window를 시작함.

    //----------------------------------------------------------------------
    // 대망의 MAC Core 인스턴스화 및 포트 연결!
    //----------------------------------------------------------------------
    mac u_winograd_mac (
        .clk        (clk),
        .rstn       (rstn),
        .vld_i      (row_t_vld),    // Input Transform에서 나온 Valid 신호
        .acc_clear  (acc_clear),    // 채널 시작할 때 누적기 0으로 초기화
        
        .win        (weight_reg),   // 160비트로 조립된 가중치 직결!
        .din        (wino_din),     // 아까 만든 160비트 Input Transform 데이터
        
        .acc_o_00   (out_pixel_00),
        .acc_o_01   (out_pixel_01),
        .acc_o_10   (out_pixel_10),
        .acc_o_11   (out_pixel_11),
        .vld_o      (mac_done_vld)
    );

endmodule