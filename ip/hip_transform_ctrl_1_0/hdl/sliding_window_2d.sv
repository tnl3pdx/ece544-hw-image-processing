// written by Waylon and Claude
//
// Sliding window with mirror-101 borders and KERNEL_SIZE+1 line buffers.
//
// Row r of the image lives in line buffer (r % NBUF). While row y is being
// generated, rows y-CENTER..y+CENTER are read and the spare buffer receives
// row y+CENTER+1, so input keeps flowing instead of being dropped.
//
// Input handshake: a pixel is accepted when data_in_valid && data_in_ready.
// data_in_ready drops while stalled, and when every line the module could use
// is already held. The producer must hold its pixel while data_in_ready is low.
// A buffer is free exactly when it is not `full`: it is cleared once the row
// that was using it is done.
module sliding_window_2d #(
    parameter int DATA_WIDTH = 24,
    parameter int IMAGE_WIDTH_BITS = 11,
    parameter int IMAGE_HEIGHT_BITS = 11,
    parameter int KERNEL_SIZE = 3,
    localparam int ARR_LEN = KERNEL_SIZE * KERNEL_SIZE,
    localparam int N_ROWS = KERNEL_SIZE / 2 + 1,
    localparam int CENTER = KERNEL_SIZE / 2,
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
    input logic [ IMAGE_WIDTH_BITS-1:0] image_width,
    input logic [IMAGE_HEIGHT_BITS-1:0] image_height,

    // Status Signals
    input  logic data_in_valid,
    output logic data_in_ready,
    output logic data_in_space,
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

  enum logic [1:0] {
    WAIT,
    GENERATING,
    DONE
  }
      state, next_state;

  // we only write to one linebuf at a time
  // but we read from every linebuf to fill a whole column at once
  logic [NBUF-1:0] linebuf_write_select;
  logic [NBUF-1:0] linebuf_full;
  logic [NBUF-1:0] linebuf_clear;
  logic linebuf_read_select;
  logic [DATA_WIDTH-1:0] linebuf_data[NBUF-1:0];
  logic [DATA_WIDTH-1:0] shifted_linebuf_data[KERNEL_SIZE-1:0];

  // logic for rotating the linebuffer to output the correct data
  always_comb begin
    for (int i = 0; i < KERNEL_SIZE; i++) begin
      shifted_linebuf_data[i] = linebuf_data[(i+int'(center_buf)-CENTER+NBUF)%NBUF];
    end
  end

  // ---------------------------------------------------------------------------
  // Input side
  // ---------------------------------------------------------------------------

  // ready while there are lines left to receive and the target buffer is free
  // (not full, and not being cleared this cycle)
  // data_in_space ignores stall; data_in_ready additionally honours it.
  assign data_in_space = (int'(lines_in) < int'(image_height)) && !linebuf_full[wbuf]
                    && !linebuf_clear[wbuf];
  assign data_in_ready = !stall && data_in_space;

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
      if (in_x == image_width - 1) begin
        in_x <= '0;
        lines_in <= lines_in + 1'b1;
        wbuf <= (int'(wbuf) + 1) % NBUF;
      end else begin
        in_x <= in_x + 1'b1;
      end
    end
  end

  for (genvar i = 0; i < NBUF; i++) begin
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

  // rows_needed is the number of lines that must be received before row y can
  // be generated, clamped to the image bottom. It is registered, so it lags y by
  // one cycle; rows_fresh masks lines_ready until it has caught up.
  logic [IMAGE_HEIGHT_BITS:0] rows_needed;
  logic rows_fresh;
  logic y_is_last;
  logic lines_ready;
  int last_row;
  always_comb begin
    last_row = int'(y) + CENTER;
    if (last_row > int'(image_height) - 1) last_row = int'(image_height) - 1;
  end
  always_ff @(posedge clk) begin
    rows_needed <= (IMAGE_HEIGHT_BITS + 1)'(last_row + 1);
    rows_fresh  <= (state == WAIT);
    y_is_last   <= (int'(y) == int'(image_height) - 1);
  end
  // rows_needed is 0 until the registered height catches up with a latched START; stay idle until then
  assign lines_ready = rows_fresh && (rows_needed != 0) && (lines_in >= rows_needed) && (image_width != 0);

  // state selection logic
  // NOTE: if a state is returning to itself then the logic is handled in  the
  //       main always_ff block as some setup has to happen at the end of each
  //       state
  always_comb begin
    unique case (state)
      WAIT: next_state = GENERATING;
      GENERATING:
      if (y_is_last) next_state = DONE;
      else next_state = WAIT;

      // Have to reset the module to allow for more input
      DONE: next_state = WAIT;

      // Default is to  do nothing if hw is broken
      default: next_state = DONE;

    endcase

  end

  // Mirror-101 borders. The window shown next cycle is centred on the next
  // column/row; lo/hi are how far that centre is from each image edge,
  // saturated at CENTER because only the nearest CENTER pixels can need
  // mirroring. They come from equality compares against registered edge
  // constants, so the path from x/y stays short.
  localparam int DW = $clog2(CENTER + 1) + 1;   // bits for a distance 0..CENTER

  // w_edge[i] = image_width - 1 - i, h_edge[i] = image_height - 1 - i
  logic signed [IMAGE_WIDTH_BITS+1:0] w_edge[CENTER+1];
  logic signed [IMAGE_HEIGHT_BITS+1:0] h_edge[CENTER+1];
  logic [DW-1:0] w_sat, h_sat;    // sat(width - 1), sat(height - 1)
  always_ff @(posedge clk) begin
    for (int i = 0; i <= CENTER; i++) begin
      w_edge[i] <= $signed({2'b0, image_width}) - 1 - i;
      h_edge[i] <= $signed({2'b0, image_height}) - 1 - i;
    end
    w_sat <= (image_width > CENTER) ? DW'(CENTER) : (image_width == 0) ? '0 : DW'(image_width - 1);
    h_sat <= (image_height > CENTER) ? DW'(CENTER) : (image_height == 0) ? '0 : DW'(image_height - 1);
  end

  logic x_mid, next_row;
  assign x_mid    = (state == GENERATING) && (x != 0) && (x != image_width);   // centre moves to column x
  assign next_row = (state == GENERATING) && (x == image_width);               // centre moves to (0, y+1)

  logic [DW-1:0] col_lo, col_hi, row_lo, row_hi;
  always_comb begin
    // columns: centre 0, or x in the middle of a row
    col_lo = '0;
    col_hi = w_sat;
    if (x_mid) begin
      col_lo = DW'(CENTER);
      col_hi = DW'(CENTER);
      for (int i = CENTER - 1; i >= 0; i--) begin
        if (x == i) col_lo = DW'(i);
        if (x == w_edge[i]) col_hi = DW'(i);
      end
    end
    // rows: centre y, y + 1 at the end of a row, or 0 after DONE
    row_lo = DW'(CENTER);
    row_hi = DW'(CENTER);
    if (state == DONE) begin
      row_lo = '0;
      row_hi = h_sat;
    end else if (next_row) begin
      for (int i = CENTER - 1; i >= 0; i--) begin
        if (y == i - 1) row_lo = DW'(i);
        if (y == h_edge[i] - 1) row_hi = DW'(i);
      end
      if (y + 1 > h_edge[0]) row_hi = '0;   // past the last row: DONE follows
    end else begin
      for (int i = CENTER - 1; i >= 0; i--) begin
        if (y == i) row_lo = DW'(i);
        if (y == h_edge[i]) row_hi = DW'(i);
      end
    end
  end

  // raw index (0..KERNEL_SIZE-1) of tap k along one axis: offset k-CENTER is
  // reflected about whichever edge it crosses. Two passes cover offsets of up
  // to 2 on a 2-pixel image; a 1-pixel image uses the centre for every tap.
  // Only ever called with constants, so it folds into a small table.
  function automatic int tap_src(int k, int lo, int hi);
    int d;
    d = k - CENTER;
    if (lo == 0 && hi == 0) return CENTER;
    for (int pass = 0; pass < 2; pass++) begin
      if (d < -lo) d = -2 * lo - d;
      if (d > hi) d = 2 * hi - d;
    end
    return d + CENTER;
  endfunction

  // Raw sources each tap can ever read: bit k*KERNEL_SIZE+s is set when tap k
  // can read source s. The window mux only wires those.
  function automatic logic [KERNEL_SIZE*KERNEL_SIZE-1:0] reach_all();
    reach_all = '0;
    for (int k = 0; k < KERNEL_SIZE; k++)
    for (int l = 0; l <= CENTER; l++)
    for (int h = 0; h <= CENTER; h++) reach_all[k*KERNEL_SIZE+tap_src(k, l, h)] = 1'b1;
  endfunction
  localparam logic [KERNEL_SIZE*KERNEL_SIZE-1:0] REACH = reach_all();

  localparam int SW = $clog2(KERNEL_SIZE);
  function automatic logic [SW-1:0] tap_lookup(int k, logic [DW-1:0] lo, logic [DW-1:0] hi);
    tap_lookup = '0;
    for (int l = 0; l <= CENTER; l++)
    for (int h = 0; h <= CENTER; h++)
    if (lo == DW'(l) && hi == DW'(h)) tap_lookup = SW'(tap_src(k, l, h));
  endfunction

  // per-axis source of each window row and column, registered one cycle ahead
  logic [SW-1:0] row_src_q[KERNEL_SIZE];
  logic [SW-1:0] col_src_q[KERNEL_SIZE];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      row_src_q <= '{default: '0};
      col_src_q <= '{default: '0};
    end else if (!(state == GENERATING && stall)) begin
      for (int k = 0; k < KERNEL_SIZE; k++) begin
        row_src_q[k] <= tap_lookup(k, row_lo, row_hi);
        col_src_q[k] <= tap_lookup(k, col_lo, col_hi);
      end
    end
  end

  // generate the real window (101 mirroring): pick the column, then the row,
  // each from only the sources that position can reach
  logic [DATA_WIDTH-1:0] col_pick[KERNEL_SIZE][KERNEL_SIZE];   // [raw row][window column]
  always_comb begin
    for (int r = 0; r < KERNEL_SIZE; r++)
    for (int c = 0; c < KERNEL_SIZE; c++) begin
      col_pick[r][c] = '0;
      for (int s = 0; s < KERNEL_SIZE; s++)
      if (REACH[c*KERNEL_SIZE+s] && col_src_q[c] == SW'(s)) col_pick[r][c] = raw_window[r*KERNEL_SIZE+s];
    end
    for (int r = 0; r < KERNEL_SIZE; r++)
    for (int c = 0; c < KERNEL_SIZE; c++) begin
      window[r*KERNEL_SIZE+c] = '0;
      for (int s = 0; s < KERNEL_SIZE; s++)
      if (REACH[r*KERNEL_SIZE+s] && row_src_q[r] == SW'(s)) window[r*KERNEL_SIZE+c] = col_pick[s][c];
    end
  end

  // shift the raw window over by one and shift in the next column of the data
  // from the line buffers
  always_comb begin
    // shift window data over
    // loop over every column except the rightmost
    for (int i = 0; i < KERNEL_SIZE - 1; i++) begin
      // loop over rows
      for (int j = 0; j < KERNEL_SIZE; j++) begin
        next_raw_window[KERNEL_SIZE*j+i] = raw_window[KERNEL_SIZE*j+i+1];
      end
    end
    // fill in rightmost colum
    for (int j = 1; j <= KERNEL_SIZE; j++) begin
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
      linebuf_clear <= 0;
      raw_window <= 0;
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
          end else if (x == 0) begin
            counter <= counter + 1;
            // counter==0: rd_data is registered, so it is still stale
            if (counter != 0) begin
              for (int j = 0; j < KERNEL_SIZE; j++) begin
                raw_window[KERNEL_SIZE*j+CENTER+counter-1] <= shifted_linebuf_data[j];
              end
            end
            // last fill cycle: window is full, center is column 0
            if (counter == N_ROWS) begin
              window_valid <= 1;
              x <= x + 1;
            end
          end else if (x == image_width) begin
            //advance to the next state and stop reading
            state <= next_state;
            y <= y + 1;
            x <= 0;
            linebuf_read_select <= 0;
            window_valid <= 0;
            // Row y-CENTER is no longer needed: free its buffer so the
            // input side can reuse it. For y < CENTER there is no such
            // row, and that buffer may already hold a line that was
            // received early, so it must not be cleared.
            if (y >= CENTER) linebuf_clear[(int'(center_buf)+NBUF-CENTER)%NBUF] <= 1;
            center_buf <= (int'(center_buf) + 1) % NBUF;
          end else begin
            x <= x + 1;
            raw_window <= next_raw_window;
            window_valid <= 1;

          end
        end
        // Nothing to do in the done state
        DONE: begin
          state <= next_state;
          done <= 1;
          x <= '0;
          y <= '0;
          center_buf <= '0;
          window_valid <= 0;
          linebuf_read_select <= 0;
          counter <= 0;
          // empty every buffer so the next frame starts clean
          linebuf_clear <= '1;
          raw_window <= 0;
        end
      endcase
    end
  end

endmodule
