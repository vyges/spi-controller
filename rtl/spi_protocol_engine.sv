//=============================================================================
// Module Name: spi_protocol_engine
//=============================================================================
// Description: SPI master serial engine. One word per start: the settings are
//              taken when the word starts and hold until it completes.
//
// - SCLK period is CLOCK_DIV pclk cycles (values below 2 run as 2); the first
//   half period is the longer one when CLOCK_DIV is odd.
// - CPHA 0: the first bit is on MOSI before the first (leading) edge; MISO is
//   sampled on leading edges and MOSI changes on trailing edges.
//   CPHA 1: MOSI changes on leading edges; MISO is sampled on trailing edges.
// - A word is 8, 16 or 32 bits (width code 00, 01, 1x), MSB first; the
//   received word is right aligned.
// - CS delay: that many cycles between chip select and the first SCLK edge's
//   half period.
// - cs_hold_i: a chip-select frame is held open from the previous word. SCLK
//   stays where that word left it (its CPOL) while idle, and the next word
//   starts without the CS delay (chip select is already low).
//
// Author: shivaram@vyges.com
// License: Apache-2.0
//=============================================================================

module spi_protocol_engine (
    input  logic        clk_i,          // System clock input
    input  logic        reset_n_i,      // Reset input (active low)
    input  logic        enable_i,       // A word may start
    input  logic        cpol_i,         // Clock polarity (MODE)
    input  logic        cpha_i,         // Clock phase (MODE)
    input  logic [1:0]  width_i,        // Word width code (MODE): 00 = 8, 01 = 16, 1x = 32
    input  logic [15:0] baud_div_i,     // SCLK period in clk_i cycles
    input  logic [7:0]  cs_delay_i,     // Cycles between chip select and the first half period
    input  logic        cs_hold_i,      // A chip-select frame is held open from the previous word
    input  logic [31:0] tx_data_i,      // Transmit word (low bits for 8 and 16)
    input  logic        tx_valid_i,     // A transmit word is waiting
    output logic        tx_ready_o,     // The word starts this cycle (pops it)
    output logic [31:0] rx_data_o,      // Received word, right aligned
    output logic        rx_valid_o,     // Received word valid (one cycle)
    output logic        spi_clk_o,      // SPI clock output
    output logic        spi_mosi_o,     // SPI master out, slave in
    input  logic        spi_miso_i,     // SPI master in, slave out
    output logic        busy_o,         // A word is in progress
    output logic        done_o          // The word completes (one cycle)
);

    typedef enum logic [2:0] {
        ST_IDLE,
        ST_DELAY,
        ST_XFER,
        ST_TAIL,
        ST_DONE
    } state_t;

    state_t      state;
    logic        cpol_q, cpha_q;
    logic [5:0]  width_q;
    logic [15:0] div_q;
    logic [7:0]  delay_q;
    logic [31:0] tx_shift, rx_shift;
    logic [6:0]  edge_cnt;
    logic [15:0] cnt;
    logic        sclk_q;
    logic        sample_q;

    // A word starts only once SCLK sits at the CPOL it will use, so a CPOL change never shows as an
    // SCLK edge after chip select asserts.
    wire         start       = (state == ST_IDLE) && enable_i && tx_valid_i && (sclk_q == cpol_i);
    wire [5:0]   width_d     = width_i[1] ? 6'd32 : (width_i[0] ? 6'd16 : 6'd8);
    wire [15:0]  div_eff     = (div_q < 16'd2) ? 16'd2 : div_q;
    wire [15:0]  half_short  = div_eff >> 1;
    wire [15:0]  half_long   = div_eff - half_short;
    wire [15:0]  half        = edge_cnt[0] ? half_short : half_long;
    wire         tick        = (state == ST_XFER) && (cnt == half - 16'd1);
    wire         sample_edge = (edge_cnt[0] == cpha_q);
    wire         shift_edge  = cpha_q ? (!edge_cnt[0] && (edge_cnt != 7'd0)) : edge_cnt[0];
    wire         last_edge   = (edge_cnt == {width_q, 1'b0} - 7'd1);

    always_ff @(posedge clk_i or negedge reset_n_i) begin
        if (!reset_n_i) begin
            state    <= ST_IDLE;
            cpol_q   <= 1'b0;
            cpha_q   <= 1'b0;
            width_q  <= 6'd8;
            div_q    <= 16'd2;
            delay_q  <= 8'd0;
            tx_shift <= '0;
            rx_shift <= '0;
            edge_cnt <= '0;
            cnt      <= '0;
            sclk_q   <= 1'b0;
            sample_q <= 1'b0;
        end else begin
            sample_q <= tick && sample_edge;
            if (sample_q) begin
                rx_shift <= {rx_shift[30:0], spi_miso_i};
            end
            case (state)
                ST_IDLE: begin
                    // Inside a held frame SCLK stays at the frame's CPOL; a word with another CPOL
                    // cannot start until the frame is released.
                    sclk_q <= cs_hold_i ? sclk_q : cpol_i;
                    if (start) begin
                        cpol_q   <= cpol_i;
                        cpha_q   <= cpha_i;
                        width_q  <= width_d;
                        div_q    <= baud_div_i;
                        delay_q  <= cs_delay_i;
                        tx_shift <= tx_data_i;
                        rx_shift <= '0;
                        edge_cnt <= '0;
                        cnt      <= '0;
                        state    <= (cs_hold_i || (cs_delay_i == 8'd0)) ? ST_XFER : ST_DELAY;
                    end
                end
                ST_DELAY: begin
                    if (cnt == {8'd0, delay_q} - 16'd1) begin
                        cnt   <= '0;
                        state <= ST_XFER;
                    end else begin
                        cnt <= cnt + 16'd1;
                    end
                end
                ST_XFER: begin
                    if (tick) begin
                        cnt      <= '0;
                        sclk_q   <= ~sclk_q;
                        edge_cnt <= edge_cnt + 7'd1;
                        if (shift_edge) begin
                            tx_shift <= {tx_shift[30:0], 1'b0};
                        end
                        if (last_edge) begin
                            state <= ST_TAIL;
                        end
                    end else begin
                        cnt <= cnt + 16'd1;
                    end
                end
                ST_TAIL: state <= ST_DONE;   // the last sample is captured in this cycle
                ST_DONE: state <= ST_IDLE;
                default: state <= ST_IDLE;
            endcase
        end
    end

    assign spi_clk_o  = sclk_q;
    assign spi_mosi_o = (width_q == 6'd32) ? tx_shift[31] : (width_q == 6'd16) ? tx_shift[15] : tx_shift[7];
    assign tx_ready_o = start;
    assign busy_o     = (state != ST_IDLE);
    assign done_o     = (state == ST_DONE);
    assign rx_data_o  = rx_shift;
    assign rx_valid_o = done_o;

endmodule
