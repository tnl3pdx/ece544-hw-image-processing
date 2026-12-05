// written by Waylon and Claude
//
// Sliding window with mirror-101 borders and KERNEL_SIZE+1 line buffers.
//
// Row r of the image lives in line buffer (r % NBUF). While row y is being
// generated, rows y-CENTER..y+CENTER are read and the spare buffer receives
// row y+CENTER+1, so input keeps flowing instead of being dropped.
//
// Input handshake: a pixel is accepted when data_in_valid && data_in_ready.
// data_in_ready drops when every line the module could use is already held
// (the next buffer in order is still occupied by a row the window needs).
// The input side runs on its own (wbuf / in_x / lines_in) and is not tied to
// the state machine. A buffer is free exactly when it is not `full`: it is
// cleared once the row that was using it is done.
module sliding_window_2d #(
    parameter int DATA_WIDTH = 24,
    parameter int IMAGE_WIDTH_BITS = 11,
    parameter int IMAGE_HEIGHT_BITS = 11,
    parameter int KERNEL_SIZE = 3,
    localparam int ARR_LEN = KERNEL_SIZE * KERNEL_SIZE,
    localparam int N_ROWS = KERNEL_SIZE/2 + 1,
    localparam int CENTER = KERNEL_SIZE/2,
    localparam int NBUF = KERNEL_SIZE + 1
) (
          // Clock and Reset
      input logic clk,
      input logic rst_n,
      input logic stall,

      // Data Signals
      input logic [DATA_WIDTH-1:0] data_in,
      output logic [ARR_LEN-1:0][DATA_WIDTH-1:0] window,

      // Configuration Signals
      input logic [IMAGE_WIDTH_BITS-1:0] image_width,
      input logic [IMAGE_HEIGHT_BITS-1:0] image_height,

      // Status Signals
      input logic data_in_valid,
      output logic data_in_ready,
      output logic window_valid,
      // Restarts operation once its finished
      output logic done
);

// x,y indexed from top left of image
logic signed [IMAGE_HEIGHT_BITS:0] y;
logic signed [IMAGE_WIDTH_BITS:0] x;

// counter to count up to NROWS
logic [$clog2(N_ROWS):0] counter;

// Which linebuffer represents the current center of the image (= y % NBUF)
logic [$clog2(NBUF)-1:0] center_buf;

// Input side: which buffer is being filled, how far into the line we are, and
// how many whole lines have been received
logic [$clog2(NBUF)-1:0] wbuf;
logic [IMAGE_WIDTH_BITS-1:0] in_x;
logic [IMAGE_HEIGHT_BITS:0] lines_in;

// raw_window contains some real values and some invalid values that need to
// be clamped/mirrored/zeroed out
logic [ARR_LEN-1:0][DATA_WIDTH-1:0] raw_window;
logic [ARR_LEN-1:0][DATA_WIDTH-1:0] next_raw_window;

// Three states
// - Waiting until the lines needed for the next row have arrived
// - Generating window
// - Done generating windows, should reset for next run

enum logic [1:0] {WAIT, GENERATING, DONE} state,next_state;

// we only write to one linebuf at a time
// but we read from every linebuf to fill a whole column at once
logic [NBUF-1:0] linebuf_write_select;
logic [NBUF-1:0] linebuf_full;
logic [NBUF-1:0] linebuf_clear;
logic linebuf_read_select;
logic [DATA_WIDTH-1:0] linebuf_data [NBUF-1:0];
logic [DATA_WIDTH-1:0] shifted_linebuf_data [KERNEL_SIZE-1:0];

// logic for rotating the linebuffer to output the correct data
always_comb begin
    for (int i=0; i<KERNEL_SIZE; i++) begin
        shifted_linebuf_data[i] = linebuf_data[(i + int'(center_buf) - CENTER + NBUF) % NBUF];
    end
end

// ---------------------------------------------------------------------------
// Input side
// ---------------------------------------------------------------------------

// ready while there are lines left to receive and the target buffer is free
// (not full, and not being cleared this cycle)
assign data_in_ready = (int'(lines_in) < int'(image_height)) && !linebuf_full[wbuf]
                    && !linebuf_clear[wbuf];

logic accept;
assign accept = data_in_valid && data_in_ready;

always_comb begin
    linebuf_write_select = '0;
    linebuf_write_select[wbuf] = accept;
end

always_ff @(posedge clk) begin
    if (!rst_n || state == DONE) begin
        wbuf <= '0;
        in_x <= '0;
        lines_in <= '0;
    end else if (accept) begin
        if (in_x == image_width-1) begin
            in_x <= '0;
            lines_in <= lines_in + 1'b1;
            wbuf <= (int'(wbuf) + 1) % NBUF;
        end else begin
            in_x <= in_x + 1'b1;
        end
    end
end

for (genvar i=0; i<NBUF; i++) begin
    line_buffer #(
        .DATA_WIDTH(DATA_WIDTH),
        .IMAGE_WIDTH_BITS(IMAGE_WIDTH_BITS)
    ) window_buf (
        .clk,
        .rst_n,
        .write(linebuf_write_select[i]),
        .width(image_width),
        .read(linebuf_read_select),
        .hold(stall),
        .wr_data(data_in),
        .rd_data(linebuf_data[i]),
        .full(linebuf_full[i]),
        .clear(linebuf_clear[i]),
        .empty()
    );

end

// ---------------------------------------------------------------------------
// Window generation
// ---------------------------------------------------------------------------

// True once every line the window for row y needs has been received. Rows
// past the bottom of the image are mirrored and never read.
logic lines_ready;
assign lines_ready = (int'(lines_in) >= int'(y) + CENTER + 1)
                  || (int'(y) + CENTER >= int'(image_height));

// state selection logic
// NOTE: if a state is returning to itself then the logic is handled in  the
//       main always_ff block as some setup has to happen at the end of each
//       state
always_comb begin
    unique case (state)
        WAIT: next_state = GENERATING;
        GENERATING:
            if (y == image_height-1)
                next_state = DONE;
            else
                next_state = WAIT;

        // Have to reset the module to allow for more input
        DONE: next_state = WAIT;

        // Default is to  do nothing if hw is broken
        default: next_state = DONE;

    endcase

end

// handles mirroring of the index. returns an index into the raw array that
// represents the correct value
function automatic int mirror_off(int dn, int n, int max);
    if (dn+n < 0)          return -2*n - dn;
    else if (dn+n > max-1) return 2*(max-1-n) - dn;
    else                   return dn;
endfunction

function automatic logic [$clog2(ARR_LEN):0] index(
    logic signed [IMAGE_WIDTH_BITS-1:0] dx,
    logic signed [IMAGE_HEIGHT_BITS-1:0] dy
);
    // x is one ahead of the window center while window_valid is high
    return (mirror_off(dy,y,image_height)+CENTER)*KERNEL_SIZE + mirror_off(dx,x-1,image_width) + CENTER;
endfunction

// generate the real window based off index and raw window
// creates 101 mirroring
always_comb begin
    // loop over rows
    for (int dy=-CENTER; dy<= CENTER; dy++) begin
        // loop over columns
        for (int dx=-CENTER; dx<= CENTER; dx++) begin
            window[(dy+CENTER)*KERNEL_SIZE + dx +  CENTER] = raw_window[index(dx,dy)];
        end
    end
end

// shift the raw window over by one and shift in the next column of the data
// from the line buffers
always_comb begin
    // shift window data over
    // loop over every column except the rightmost
    for (int i=0; i<KERNEL_SIZE-1; i++) begin
        // loop over rows
        for (int j=0; j<KERNEL_SIZE; j++) begin
            next_raw_window[KERNEL_SIZE*j+i] = raw_window[KERNEL_SIZE*j+i+1];
        end
    end
    // fill in rightmost colum
    for (int j=1; j<=KERNEL_SIZE; j++) begin
        next_raw_window[KERNEL_SIZE*j-1] = shifted_linebuf_data[j-1];
    end
end

always_ff @(posedge clk) begin
    if (!rst_n) begin
        done <= 0;
        x <= '0;
        y <= '0;
        center_buf <= '0;
        state <= WAIT;
        window_valid <= 0;
        linebuf_read_select <= 0;
        counter <= 0;
        linebuf_clear <=0;
        raw_window  <=0;
    end else begin
        // clear is a one-cycle pulse
        linebuf_clear <= '0;
        unique case (state)
            WAIT: begin
                window_valid <= 0;
                if (lines_ready) begin
                    done <= 0;
                    linebuf_read_select <= 1'b1;
                    state <= next_state;
                    counter <= 0;
                end
            end
            // Every cycle a new column is available in linebuf_data
            GENERATING: begin
                if (stall) begin
                    // NOOP if in stall state
                end else if (x==0) begin
                    counter <= counter + 1;
                    // counter==0: rd_data is registered, so it is still stale
                    if (counter != 0) begin
                        for (int j=0; j<KERNEL_SIZE; j++) begin
                            raw_window[KERNEL_SIZE*j+CENTER+counter-1] <= shifted_linebuf_data[j];
                        end
                    end
                    // last fill cycle: window is full, center is column 0
                    if (counter == N_ROWS) begin
                        window_valid <= 1;
                        x <= x+1;
                    end
                end else if (x==image_width) begin
                    //advance to the next state and stop reading
                    state <= next_state;
                    y <= y+1;
                    x <= 0;
                    linebuf_read_select <= 0;
                    window_valid <=0;
                    // Row y-CENTER is no longer needed: free its buffer so the
                    // input side can reuse it. For y < CENTER there is no such
                    // row, and that buffer may already hold a line that was
                    // received early, so it must not be cleared.
                    if (y >= CENTER)
                        linebuf_clear[(int'(center_buf) + NBUF - CENTER) % NBUF] <= 1;
                    center_buf <= (int'(center_buf)+1) % NBUF;
                end else begin
                    x <= x+1;
                    raw_window <= next_raw_window;
                    window_valid <=1;

                end
            end
            // Nothing to do in the done state
            DONE: begin
                state <= next_state;
                done  <= 1;
                x <= '0;
                y <= '0;
                center_buf <= '0;
                window_valid <= 0;
                linebuf_read_select <= 0;
                counter <= 0;
                // empty every buffer so the next frame starts clean
                linebuf_clear <= '1;
                raw_window  <=0;
            end
        endcase
    end
end

endmodule
