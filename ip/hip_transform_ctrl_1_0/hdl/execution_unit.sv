module execution_unit #(
    parameter int DATA_WIDTH = 24,
    parameter int COLOR_BITS = 8,
    parameter int KERNEL_SIZE = 3,
    parameter int SCALING_BITS = 16,
    parameter int IMAGE_WIDTH_BITS = 11,
    parameter int IMAGE_HEIGHT_BITS = 11,
    parameter int NUM_LANES = 7,
    // Multipliers per convolution unit. A unit spends about ARR_LEN / CONV_MULTS
    // cycles per pixel, so a larger kernel costs time instead of DSPs.
    parameter int CONV_MULTS = 3,

    localparam int ARR_LEN = KERNEL_SIZE * KERNEL_SIZE,
    localparam int CONV_NCYCLES = ARR_LEN / CONV_MULTS
) (
    // Clock and Reset
    input logic clk,
    input logic rst_n,
    input logic stall,

    // Control Signals
    input  logic data_in_valid,
    output logic data_in_ready,
    output logic data_out_valid,

    // Algorithm Selection
    input logic en_conv,
    input logic en_sobel,

    // Data In and Out
    input  logic [DATA_WIDTH-1:0] data_in,
    output logic [DATA_WIDTH-1:0] data_out,

    // Resolution Signals
    input logic [ IMAGE_WIDTH_BITS-1:0] image_width,
    input logic [IMAGE_HEIGHT_BITS-1:0] image_height,

    // Kernel Inputs
    input signed [COLOR_BITS-1:0] kernel[ARR_LEN-1:0],
    input logic signed [SCALING_BITS-1:0] scaling_factor
);

  // ---- Sliding Window and Matrix Variables ----

  localparam int NUM_CH = 3;

  // Sobel is always 3x3; it reads the centre of a larger window.
  localparam int SB_SIZE = 3;
  localparam int SB_LEN = SB_SIZE * SB_SIZE;
  localparam int SB_OFF = KERNEL_SIZE / 2 - SB_SIZE / 2;

  // Sobel kernels, element i pairs with colors[i] (row-major window)
  localparam logic signed [COLOR_BITS-1:0] SOBEL_GX[SB_LEN-1:0] = '{-1, 0, 1, -2, 0, 2, -1, 0, 1};
  localparam logic signed [COLOR_BITS-1:0] SOBEL_GY[SB_LEN-1:0] = '{-1, -2, -1, 0, 0, 0, 1, 2, 1};

  typedef logic [COLOR_BITS-1:0] window_t[ARR_LEN];
  typedef logic [COLOR_BITS-1:0] sb_window_t[SB_LEN];

  // Matrix Variables
  window_t window_array[NUM_CH];
  sb_window_t sb_window_array[NUM_CH];
  logic [ARR_LEN-1:0][DATA_WIDTH-1:0] window;

  logic window_valid;

  // Registered window stage read by the lanes, valid until a lane accepts it
  logic [ARR_LEN-1:0][DATA_WIDTH-1:0] window_q;
  logic window_q_valid;

  // Window can take a pixel this cycle, ignoring stall (no loop through stall)
  logic window_space;

  // Round-robin lane select, per-lane ready, and the window stall they drive
  logic [NUM_LANES-1:0] rr_sel;
  logic [NUM_LANES-1:0] cc_lane_ready;
  logic [NUM_LANES-1:0] sb_lane_ready;
  logic [NUM_LANES-1:0] lane_ready;
  logic rr_ready;
  logic win_stall;

  always_comb begin
    for (int ch = 0; ch < NUM_CH; ch++) begin
      for (int i = 0; i < ARR_LEN; i++) begin
        window_array[ch][i] = window_q[i][(ch*COLOR_BITS)+:COLOR_BITS];
      end
      for (int r = 0; r < SB_SIZE; r++) begin
        for (int c = 0; c < SB_SIZE; c++) begin
          sb_window_array[ch][r*SB_SIZE+c] = window_array[ch][(r+SB_OFF)*KERNEL_SIZE+c+SB_OFF];
        end
      end
    end
  end

  //window_array[ch][tap] = data_in[ch*COLOR_BITS+:COLOR_BITS];


  // Forward the resolution widths so the window's counters match the port widths
  sliding_window_2d #(
      .DATA_WIDTH(DATA_WIDTH),
      .KERNEL_SIZE(KERNEL_SIZE),
      .IMAGE_WIDTH_BITS(IMAGE_WIDTH_BITS),
      .IMAGE_HEIGHT_BITS(IMAGE_HEIGHT_BITS)
  ) sw_2d (
      // Clock and Reset
      .clk,
      .rst_n,
      .stall(win_stall),

      // Data Signals
      .data_in(data_in),
      .window (window),

      // Configuration Signals
      .image_width (image_width),
      .image_height(image_height),

      // Status Signals
      .data_in_valid,
      .window_valid (window_valid),
      //
      // Used to check if sliding window can receive data without corruption
      // An output
      .data_in_ready(data_in_ready),
      .data_in_space(window_space)
  );

  // ---- Convolution and Sobel Operator Control Signals ----

  localparam GRAD_BITS = COLOR_BITS + 3;

  // Round-robin control for convolution pipelines
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rr_sel <= NUM_LANES'(1);
    end else if (!stall) begin
      // Rotate once the selected lane has accepted the window
      if (window_q_valid && rr_ready) begin
        rr_sel <= {rr_sel[NUM_LANES-2:0], rr_sel[NUM_LANES-1]};
      end
    end
  end

  // Convolution lane outputs, indexed [lane][channel]
  logic [COLOR_BITS-1:0] cc_color_output[NUM_LANES][NUM_CH];
  logic [GRAD_BITS-1:0] sb_gx_output[NUM_LANES][NUM_CH];
  logic [GRAD_BITS-1:0] sb_gy_output[NUM_LANES][NUM_CH];
  logic cc_valid[NUM_LANES][NUM_CH];
  logic sb_gx_valid[NUM_LANES][NUM_CH];
  logic sb_gy_valid[NUM_LANES][NUM_CH];
  logic cc_ready[NUM_LANES][NUM_CH];
  logic sb_gx_ready[NUM_LANES][NUM_CH];
  logic sb_gy_ready[NUM_LANES][NUM_CH];

  // Start Signals
  logic [NUM_LANES-1:0] cc_start;
  logic [NUM_LANES-1:0] sb_start;

  // Selected per-channel results
  logic [COLOR_BITS-1:0] cc_pix[NUM_CH];
  logic [GRAD_BITS-1:0] sb_gx_sel[NUM_CH];
  logic [GRAD_BITS-1:0] sb_gy_sel[NUM_CH];
  logic [GRAD_BITS-1:0] sb_mag[NUM_CH];
  logic mag_valid[NUM_CH];

  logic cc_lane_done, sb_lane_done;
  logic cc_pixel_valid, sb_pixel_valid, sb_mag_pixel_valid;

  // Custom Convolution Instantiations
  genvar gen_ch, gen_lane;
  generate
    for (gen_ch = 0; gen_ch < NUM_CH; gen_ch++) begin : gen_cc_ch
      for (gen_lane = 0; gen_lane < NUM_LANES; gen_lane++) begin : gen_cc_lane
        convolution_unit #(
            .COLOR_BITS  (COLOR_BITS),
            .KERNEL_SIZE (KERNEL_SIZE),
            .SCALING_BITS(SCALING_BITS),
            .NCYCLES     (CONV_NCYCLES),
            .ABS_OUTPUT  (1'b0)
        ) cc_conv_unit (
            .clk(clk),
            .reset(!rst_n),
            .stall(stall),
            .start(cc_start[gen_lane]),
            .kernel(kernel),
            .scaling_factor(scaling_factor),
            .colors(window_array[gen_ch]),
            .output_color(cc_color_output[gen_lane][gen_ch]),
            .valid(cc_valid[gen_lane][gen_ch]),
            .ready(cc_ready[gen_lane][gen_ch])
        );
      end
    end
  endgenerate

  // Sobel Operator Instantiations
  generate
    for (gen_ch = 0; gen_ch < NUM_CH; gen_ch++) begin : gen_sb_ch
      for (gen_lane = 0; gen_lane < NUM_LANES; gen_lane++) begin : gen_sb_lane
        convolution_unit #(
            .COLOR_BITS  (COLOR_BITS),
            .KERNEL_SIZE (SB_SIZE),
            .SCALING_BITS(SCALING_BITS),
            .ABS_OUTPUT  (1'b1)
        ) sb_gx_conv_unit (
            .clk(clk),
            .reset(!rst_n),
            .stall(stall),
            .start(sb_start[gen_lane]),
            .kernel(SOBEL_GX),
            .scaling_factor(scaling_factor),
            .colors(sb_window_array[gen_ch]),
            .unclamped_color(sb_gx_output[gen_lane][gen_ch]),
            .valid(sb_gx_valid[gen_lane][gen_ch]),
            .ready(sb_gx_ready[gen_lane][gen_ch])
        );
        convolution_unit #(
            .COLOR_BITS  (COLOR_BITS),
            .KERNEL_SIZE (SB_SIZE),
            .SCALING_BITS(SCALING_BITS),
            .ABS_OUTPUT  (1'b1)
        ) sb_gy_conv_unit (
            .clk(clk),
            .reset(!rst_n),
            .stall(stall),
            .start(sb_start[gen_lane]),
            .kernel(SOBEL_GY),
            .scaling_factor(scaling_factor),
            .colors(sb_window_array[gen_ch]),
            .unclamped_color(sb_gy_output[gen_lane][gen_ch]),
            .valid(sb_gy_valid[gen_lane][gen_ch]),
            .ready(sb_gy_ready[gen_lane][gen_ch])
        );
      end
    end
  endgenerate

  // Magnitude Instantiations
  generate
    for (gen_ch = 0; gen_ch < NUM_CH; gen_ch++) begin : gen_mag_ch
      magnitude_unit #(
          .COLOR_BITS(COLOR_BITS)
      ) mag_unit (
          .clk(clk),
          .rst_n(rst_n),
          .ext_rst_n(rst_n),
          .stall(stall),
          .gx_valid(sb_pixel_valid),
          .gy_valid(sb_pixel_valid),
          .gx(sb_gx_sel[gen_ch]),
          .gy(sb_gy_sel[gen_ch]),
          .mag(sb_mag[gen_ch]),
          .mag_valid(mag_valid[gen_ch])
      );
    end
  endgenerate

  assign sb_mag_pixel_valid = mag_valid[0] && mag_valid[1] && mag_valid[2];

  // A lane is ready when all of its units are; the active mode selects which units matter
  always_comb begin
    for (int ln = 0; ln < NUM_LANES; ln++) begin
      cc_lane_ready[ln] = 1'b1;
      sb_lane_ready[ln] = 1'b1;
      for (int ch = 0; ch < NUM_CH; ch++) begin
        cc_lane_ready[ln] &= cc_ready[ln][ch];
        sb_lane_ready[ln] &= sb_gx_ready[ln][ch] && sb_gy_ready[ln][ch];
      end
    end
  end

  // Passthrough never starts a lane, so it is always ready
  always_comb begin
    if (en_conv) lane_ready = cc_lane_ready;
    else if (en_sobel) lane_ready = sb_lane_ready;
    else lane_ready = '1;
  end

  assign rr_ready  = |(rr_sel & lane_ready);
  assign win_stall = stall || (window_q_valid && !rr_ready);

  // Window stage: loads when the sliding window advances, and empties when a lane accepts it
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      window_q_valid <= 1'b0;
    end else begin
      if (window_q_valid && rr_ready && !stall) window_q_valid <= 1'b0;
      if (window_valid && !win_stall) begin
        window_q_valid <= 1'b1;
        window_q <= window;
      end
    end
  end

  // synthesis translate_off
  busy_start_holds_window :
  assert property (@(posedge clk) disable iff (!rst_n) (((cc_start | sb_start) & ~lane_ready) != '0) |-> win_stall)
  else $error("execution_unit: start to busy lane did not hold window");
  // synthesis translate_on

  // Convolution Units Start Mux
  always_comb begin
    cc_start = '0;
    sb_start = '0;

    for (int mux_i = 0; mux_i < NUM_LANES; mux_i++) begin
      if (en_conv) begin
        cc_start[mux_i] = rr_sel[mux_i] ? window_q_valid : 1'b0;
      end else if (en_sobel) begin
        sb_start[mux_i] = rr_sel[mux_i] ? window_q_valid : 1'b0;
      end
    end
  end

  // Lane selection: all channels of a lane complete on the same cycle
  always_comb begin
    cc_pixel_valid = 1'b0;
    for (int ch = 0; ch < NUM_CH; ch++) begin
      cc_pix[ch] = '0;
    end
    for (int ln = 0; ln < NUM_LANES; ln++) begin
      cc_lane_done = 1'b1;
      for (int ch = 0; ch < NUM_CH; ch++) begin
        cc_lane_done &= cc_valid[ln][ch];
      end
      if (cc_lane_done) begin
        cc_pixel_valid = 1'b1;
        for (int ch = 0; ch < NUM_CH; ch++) begin
          cc_pix[ch] = cc_color_output[ln][ch];
        end
      end
    end
  end

  always_comb begin
    sb_pixel_valid = 1'b0;
    for (int ch = 0; ch < NUM_CH; ch++) begin
      sb_gx_sel[ch] = '0;
      sb_gy_sel[ch] = '0;
    end
    for (int ln = 0; ln < NUM_LANES; ln++) begin
      sb_lane_done = 1'b1;
      for (int ch = 0; ch < NUM_CH; ch++) begin
        sb_lane_done &= sb_gx_valid[ln][ch] && sb_gy_valid[ln][ch];
      end
      if (sb_lane_done) begin
        sb_pixel_valid = 1'b1;
        for (int ch = 0; ch < NUM_CH; ch++) begin
          sb_gx_sel[ch] = sb_gx_output[ln][ch];
          sb_gy_sel[ch] = sb_gy_output[ln][ch];
        end
      end
    end
  end

  // Valid Logic
  always_comb begin
    if (en_conv) begin
      data_out_valid = cc_pixel_valid;
    end else if (en_sobel) begin
      data_out_valid = sb_mag_pixel_valid;
    end else begin
      // Passthrough outputs only the pixels the window accepts, so an output
      // write always matches an accepted input (no duplicate on stall)
      data_out_valid = data_in_valid && window_space;
    end
  end

  // Output Selection
  always_comb begin
    data_out = data_in;
    if (en_conv) begin
      for (int ch = 0; ch < NUM_CH; ch++) begin
        data_out[ch*COLOR_BITS+:COLOR_BITS] = cc_pix[ch];
      end
    end else if (en_sobel) begin
      for (int ch = 0; ch < NUM_CH; ch++) begin
        data_out[ch*COLOR_BITS+:COLOR_BITS] = sb_mag[ch];
      end
    end
  end

endmodule
