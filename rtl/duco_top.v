// Tang Nano 20K Top-Level Wrapper for DUCO-S1 Pipelined Shared-Schedule Miner
// Protocol over UART (8N1):
//   RX: <40-char base_hash>,<40-char hex target_hash>,<decimal max_nonce>\n
//   TX: <0|1>,<decimal found_nonce>,<decimal cycles>\n

module duco_top #(
    parameter integer CLKS_PER_BIT     = 107,       // 99,000,000 / 921,600
    parameter [23:0]  LED_BLINK_CYCLES = 24'd9900000 // ~0.1s pulse @ 99 MHz
) (
    input  wire clk,      // 27 MHz onboard oscillator (pin 4)
    input  wire btn_rst,  // Active-high reset button S1 (pin 88)
    input  wire uart_rx,  // UART RX (pin 70)
    output wire uart_tx,  // UART TX (pin 69)
    output wire led       // Active-low onboard LED (pin 15), blinks on done job
);

    wire sys_clk;
    wire pll_locked;

    pll u_pll (
        .clock_in  (clk),
        .clock_out (sys_clk),
        .locked    (pll_locked)
    );

    // 2-FF synchronizer for async reset button + PLL lock, followed by Power-On Reset counter
    reg [1:0] rst_sync = 2'b11;
    reg [7:0] por_cnt  = 8'd0;
    always @(posedge sys_clk) begin
        rst_sync <= {rst_sync[0], (btn_rst || !pll_locked)};
        if (rst_sync[1])
            por_cnt <= 8'd0;
        else if (!por_cnt[7])
            por_cnt <= por_cnt + 8'd1;
    end
    wire rst_n = por_cnt[7];

    wire       rx_valid;
    wire [7:0] rx_data;
    reg        tx_start;
    reg  [7:0] tx_data;
    wire       tx_busy;

    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_rx (
        .clk      (sys_clk),
        .rst_n    (rst_n),
        .rx       (uart_rx),
        .rx_valid (rx_valid),
        .rx_data  (rx_data)
    );

    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_tx (
        .clk      (sys_clk),
        .rst_n    (rst_n),
        .tx_start (tx_start),
        .tx_data  (tx_data),
        .tx       (uart_tx),
        .tx_busy  (tx_busy)
    );

    reg          miner_start;
    reg  [319:0] base_hash;
    reg  [159:0] target_hash;
    reg  [31:0]  max_nonce;
    wire         miner_busy;
    wire         miner_done;
    wire         miner_found;
    wire [31:0]  miner_nonce;

    duco_miner u_miner (
        .clk         (sys_clk),
        .rst_n       (rst_n),
        .start       (miner_start),
        .base_hash   (base_hash),
        .target_hash (target_hash),
        .max_nonce   (max_nonce),
        .busy        (miner_busy),
        .done        (miner_done),
        .found       (miner_found),
        .found_nonce (miner_nonce)
    );

    function automatic [3:0] ascii_to_hex(input [7:0] ch);
        begin
            if (ch >= "0" && ch <= "9")
                ascii_to_hex = ch[3:0];
            else if (ch >= "a" && ch <= "f")
                ascii_to_hex = ch[3:0] + 4'd9;
            else if (ch >= "A" && ch <= "F")
                ascii_to_hex = ch[3:0] + 4'd9;
            else
                ascii_to_hex = 4'd0;
        end
    endfunction

    // Pure LUT4 Double-Dabble (+3 if >= 5)
    function automatic [3:0] dabble_add3(input [3:0] nib);
        begin
            case (nib)
                4'd5:    dabble_add3 = 4'd8;
                4'd6:    dabble_add3 = 4'd9;
                4'd7:    dabble_add3 = 4'd10;
                4'd8:    dabble_add3 = 4'd11;
                4'd9:    dabble_add3 = 4'd12;
                default: dabble_add3 = nib;
            endcase
        end
    endfunction

    localparam [2:0] ST_RX_BASE   = 3'd0;
    localparam [2:0] ST_RX_TARGET = 3'd1;
    localparam [2:0] ST_RX_MAX    = 3'd2;
    localparam [2:0] ST_MINING    = 3'd3;
    localparam [2:0] ST_BIN2BCD   = 3'd4;
    localparam [2:0] ST_TX_CTRL   = 3'd5;

    reg [2:0]  state;
    reg [2:0]  tx_phase;
    reg        res_found;
    reg [31:0] res_nonce;
    reg [31:0] job_cycles;
    reg [31:0] bcd_shift_bin;
    reg [39:0] bcd_digits;
    reg [5:0]  bcd_cnt;
    reg [3:0]  dig_idx;
    reg        seen_nz;
    reg [23:0] share_cnt;

    assign led = !(share_cnt != 24'd0);

    // Combinational Double-Dabble +3 across all 10 BCD nibbles
    wire [39:0] bcd_adj = {
        dabble_add3(bcd_digits[39:36]),
        dabble_add3(bcd_digits[35:32]),
        dabble_add3(bcd_digits[31:28]),
        dabble_add3(bcd_digits[27:24]),
        dabble_add3(bcd_digits[23:20]),
        dabble_add3(bcd_digits[19:16]),
        dabble_add3(bcd_digits[15:12]),
        dabble_add3(bcd_digits[11:8]),
        dabble_add3(bcd_digits[7:4]),
        dabble_add3(bcd_digits[3:0])
    };

    // Select current BCD digit for zero-stripped UART streaming
    reg [3:0] cur_dig;
    always @(*) begin
        case (dig_idx)
            4'd9:    cur_dig = bcd_digits[39:36];
            4'd8:    cur_dig = bcd_digits[35:32];
            4'd7:    cur_dig = bcd_digits[31:28];
            4'd6:    cur_dig = bcd_digits[27:24];
            4'd5:    cur_dig = bcd_digits[23:20];
            4'd4:    cur_dig = bcd_digits[19:16];
            4'd3:    cur_dig = bcd_digits[15:12];
            4'd2:    cur_dig = bcd_digits[11:8];
            4'd1:    cur_dig = bcd_digits[7:4];
            default: cur_dig = bcd_digits[3:0];
        endcase
    end

    // Shift-add decimal accumulation: max_nonce * 10 = (max_nonce << 3) + (max_nonce << 1)
    wire [31:0] max_nonce_x10 = {max_nonce[28:0], 3'b000} + {max_nonce[30:0], 1'b0};

    // Reset-free datapath registers (minimizes DFFRE control-set fragmentation)
    always @(posedge sys_clk) begin
        case (state)
            ST_RX_BASE: begin
                if (rx_valid && rx_data != "," && rx_data != "\r" && rx_data != "\n")
                    base_hash <= {base_hash[311:0], rx_data};
            end
            ST_RX_TARGET: begin
                if (rx_valid) begin
                    if (rx_data == ",")
                        max_nonce <= 32'd0;
                    else if (rx_data != "\r" && rx_data != "\n")
                        target_hash <= {target_hash[155:0], ascii_to_hex(rx_data)};
                end
            end
            ST_RX_MAX: begin
                if (rx_valid) begin
                    if (rx_data == "\n" || rx_data == "\r")
                        job_cycles <= 32'd0;
                    else if (rx_data >= "0" && rx_data <= "9")
                        max_nonce <= max_nonce_x10 + {28'd0, rx_data[3:0]};
                end
            end
            ST_MINING: begin
                job_cycles <= job_cycles + 32'd1;
                if (miner_done) begin
                    res_found <= miner_found;
                    res_nonce <= miner_found ? miner_nonce : 32'd0;
                end
            end
            ST_BIN2BCD: begin
                if (bcd_cnt < 6'd32) begin
                    bcd_digits    <= {bcd_adj[38:0], bcd_shift_bin[31]};
                    bcd_shift_bin <= {bcd_shift_bin[30:0], 1'b0};
                end
            end
            ST_TX_CTRL: begin
                if (!tx_busy && !tx_start) begin
                    if (tx_phase == 3'd1) begin
                        bcd_shift_bin <= res_nonce;
                        bcd_digits    <= 40'd0;
                    end else if (tx_phase == 3'd3) begin
                        bcd_shift_bin <= job_cycles;
                        bcd_digits    <= 40'd0;
                    end
                end
            end
            default: ;
        endcase
    end

    always @(posedge sys_clk) begin
        if (!rst_n) begin
            state       <= ST_RX_BASE;
            tx_phase    <= 3'd0;
            miner_start <= 1'b0;
            tx_start    <= 1'b0;
            tx_data     <= 8'd0;
            bcd_cnt     <= 6'd0;
            dig_idx     <= 4'd0;
            seen_nz     <= 1'b0;
            share_cnt   <= 24'd0;
        end else begin
            miner_start <= 1'b0;
            tx_start    <= 1'b0;
            if (share_cnt != 24'd0)
                share_cnt <= share_cnt - 24'd1;

            case (state)
                ST_RX_BASE: begin
                    if (rx_valid && rx_data == ",")
                        state <= ST_RX_TARGET;
                end

                ST_RX_TARGET: begin
                    if (rx_valid) begin
                        if (rx_data == ",")
                            state <= ST_RX_MAX;
                        else if (rx_data == "\r" || rx_data == "\n")
                            state <= ST_RX_BASE;
                    end
                end

                ST_RX_MAX: begin
                    if (rx_valid && (rx_data == "\n" || rx_data == "\r")) begin
                        miner_start <= 1'b1;
                        state       <= ST_MINING;
                    end
                end

                ST_MINING: begin
                    if (miner_done) begin
                        share_cnt <= LED_BLINK_CYCLES;
                        tx_phase  <= 3'd0;
                        state     <= ST_TX_CTRL;
                    end
                end

                ST_BIN2BCD: begin
                    if (bcd_cnt < 6'd32) begin
                        bcd_cnt <= bcd_cnt + 6'd1;
                    end else begin
                        dig_idx <= 4'd9;
                        seen_nz <= 1'b0;
                        state   <= ST_TX_CTRL;
                    end
                end

                ST_TX_CTRL: begin
                    if (!tx_busy && !tx_start) begin
                        case (tx_phase)
                            3'd0: begin
                                tx_data  <= res_found ? "1" : "0";
                                tx_start <= 1'b1;
                                tx_phase <= 3'd1;
                            end
                            3'd1: begin
                                tx_data  <= ",";
                                tx_start <= 1'b1;
                                tx_phase <= 3'd2;
                                bcd_cnt  <= 6'd0;
                                state    <= ST_BIN2BCD;
                            end
                            3'd2: begin
                                if (!seen_nz && cur_dig == 4'd0 && dig_idx != 4'd0) begin
                                    dig_idx <= dig_idx - 4'd1;
                                end else begin
                                    tx_data  <= {4'h3, cur_dig};
                                    tx_start <= 1'b1;
                                    seen_nz  <= 1'b1;
                                    if (dig_idx == 4'd0)
                                        tx_phase <= 3'd3;
                                    else
                                        dig_idx  <= dig_idx - 4'd1;
                                end
                            end
                            3'd3: begin
                                tx_data  <= ",";
                                tx_start <= 1'b1;
                                tx_phase <= 3'd4;
                                bcd_cnt  <= 6'd0;
                                state    <= ST_BIN2BCD;
                            end
                            3'd4: begin
                                if (!seen_nz && cur_dig == 4'd0 && dig_idx != 4'd0) begin
                                    dig_idx <= dig_idx - 4'd1;
                                end else begin
                                    tx_data  <= {4'h3, cur_dig};
                                    tx_start <= 1'b1;
                                    seen_nz  <= 1'b1;
                                    if (dig_idx == 4'd0)
                                        tx_phase <= 3'd5;
                                    else
                                        dig_idx  <= dig_idx - 4'd1;
                                end
                            end
                            3'd5: begin
                                tx_data  <= "\n";
                                tx_start <= 1'b1;
                                tx_phase <= 3'd6;
                            end
                            default: begin
                                state <= ST_RX_BASE;
                            end
                        endcase
                    end
                end

                default: state <= ST_RX_BASE;
            endcase
        end
    end

endmodule
