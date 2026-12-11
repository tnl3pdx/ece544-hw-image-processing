`timescale 1ns / 1ps

// Pipeline bench for execution_unit: sliding window, convolution or Sobel, and passthrough.
// Golden model matches hip_transform_ctrl_TB.sv (mirror-101 borders, row-major kernel, RTL scaling).
// Created using AI tools from Anthropic Claude and OpenAI ChatGPT

`ifndef TB_NUM_LANES
`define TB_NUM_LANES 5
`endif

module execution_unit_TB;

  localparam int COLOR_BITS = 8;
  localparam int DATA_WIDTH = 3 * COLOR_BITS;
  localparam int KERNEL_SIZE = 3;
  localparam int ARR_LEN = KERNEL_SIZE * KERNEL_SIZE;
  localparam int W = 9;
  localparam int H = 7;
  localparam int NPIX = W * H;
  localparam int POLL_MAX = 2000;
  localparam int MODE_PASS = 0;
  localparam int MODE_CONV = 1;
  localparam int MODE_SOBEL = 2;
  localparam int NUM_LANES = `TB_NUM_LANES;
  // fewer lanes than the 5-stage lane occupancy forces lane-busy stalls
  localparam bit EXPECT_LANE_STALL = (NUM_LANES < 5);

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic stall;
  logic data_in_valid = 1'b0;
  logic data_in_ready;
  logic data_out_valid;
  logic en_conv = 1'b0;
  logic en_sobel = 1'b0;
  logic [DATA_WIDTH-1:0] data_in = '0;
  logic [DATA_WIDTH-1:0] data_out;
  logic [10:0] image_width = 11'(W);
  logic [9:0] image_height = 10'(H);
  logic signed [COLOR_BITS-1:0] kernel[ARR_LEN-1:0];
  logic signed [15:0] scaling_factor = '0;
  logic out_ready = 1'b1;

  logic [23:0] img[0:NPIX-1];
  logic [23:0] exp_px[0:NPIX-1];
  int kt[0:ARR_LEN-1];
  int SGX[0:ARR_LEN-1] = '{-1, 0, 1, -2, 0, 2, -1, 0, 1};
  int SGY[0:ARR_LEN-1] = '{-1, -2, -1, 0, 0, 0, 1, 2, 1};

  int in_idx = 0;
  int out_idx = 0;
  int errors = 0;
  bit bp_en = 1'b0;
  bit was_stalled = 1'b0;
  logic [DATA_WIDTH-1:0] stalled_data;

  always #5 clk = ~clk;

  assign stall = data_out_valid && !out_ready;

  int lane_stalls = 0;
  always @(posedge clk) if (rst_n && !stall && dut.window_valid && !dut.rr_ready) lane_stalls++;

  execution_unit #(
      .DATA_WIDTH(DATA_WIDTH),
      .COLOR_BITS(COLOR_BITS),
      .KERNEL_SIZE(KERNEL_SIZE),
      .SCALING_BITS(16),
      .IMAGE_WIDTH_BITS(11),
      .IMAGE_HEIGHT_BITS(10),
      .NUM_LANES(NUM_LANES)
  ) dut (
      .*
  );

  // ---------------- Golden functions ----------------
  // log2 of the divisor the RTL uses: floor(log2(sf+1)) for sf >= 0, floor(log2(-sf)) for sf < 0
  function automatic int sh_of(input int sf);
    int m, k;
    m = (sf >= 0) ? sf + 1 : -sf;
    k = 0;
    while ((m >> (k + 1)) != 0) k++;
    return k;
  endfunction

  // RTL scaling: magnitude shifted right, sign flipped when sf < 0
  function automatic int scale_mag(input int acc, input int sf);
    int r;
    bit neg;
    r   = ((acc < 0) ? -acc : acc) >> sh_of(sf);
    neg = (acc < 0) ^ (sf < 0);
    return neg ? -r : r;
  endfunction

  // mirror-101 index with a single-sample degenerate case
  function automatic int mirror(input int i, input int n);
    if (n == 1) return 0;
    else if (i < 0) return -i;
    else if (i > n - 1) return 2 * (n - 1) - i;
    else return i;
  endfunction

  function automatic int px_at(input int x, input int y, input int c);
    return int'(img[mirror(y, H)*W+mirror(x, W)][8*c+:8]);
  endfunction

  function automatic int win_sum(input int x, input int y, input int c, input int k[0:ARR_LEN-1]);
    int s;
    s = 0;
    for (int dy = -1; dy <= 1; dy++)
    for (int dx = -1; dx <= 1; dx++) s += k[(dy+1)*3+(dx+1)] * px_at(x + dx, y + dy, c);
    return s;
  endfunction

  function automatic logic [23:0] golden_px(input int mode, input int x, input int y, input int sf);
    logic [23:0] o;
    int acc, gx, gy, ax, ay, mx, mn, t;
    o = '0;
    case (mode)
      MODE_PASS: o = img[y*W+x];
      MODE_CONV: begin
        for (int c = 0; c < 3; c++) begin
          acc = scale_mag(win_sum(x, y, c, kt), sf);
          o[8*c+:8] = (acc < 0) ? 8'd0 : (acc > 255) ? 8'd255 : acc[7:0];
        end
      end
      MODE_SOBEL: begin
        for (int c = 0; c < 3; c++) begin
          gx = scale_mag(win_sum(x, y, c, SGX), sf);
          gy = scale_mag(win_sum(x, y, c, SGY), sf);
          ax = (gx < 0) ? -gx : gx;
          ay = (gy < 0) ? -gy : gy;
          mx = (ax > ay) ? ax : ay;
          mn = (ax > ay) ? ay : ax;
          t = mx + (mn >> 2) + (mn >> 3);
          o[8*c+:8] = (t > 255) ? 8'd255 : t[7:0];
        end
      end
      default:   o = '0;
    endcase
    return o;
  endfunction

  task automatic fail(input string msg);
    errors++;
    if (errors <= 8) $display("  ERROR t=%0t: %s", $time, msg);
  endtask

  // ---------------- Pixel feed and output checks ----------------
  // Input is offered until accepted. Output back-pressure is random when enabled.
  always @(negedge clk) begin
    if (!rst_n) begin
      data_in_valid = 1'b0;
      out_ready = 1'b1;
    end else begin
      data_in_valid = (in_idx < NPIX);
      if (in_idx < NPIX) data_in = img[in_idx];
      out_ready = !(bp_en && (($urandom % 3) == 0));
    end
  end

  always @(posedge clk) begin
    if (rst_n) begin
      if (data_in_valid && data_in_ready) in_idx++;

      if (stall) begin
        if (!was_stalled) stalled_data = data_out;
        else if (data_out !== stalled_data) fail("output data changed during stall");
        if (!data_out_valid) fail("output valid dropped during stall");
        was_stalled = 1'b1;
      end else begin
        was_stalled = 1'b0;
      end

      if (data_out_valid && out_ready) begin
        if (out_idx >= NPIX) fail("extra output");
        else if (data_out[23:0] !== exp_px[out_idx])
          fail($sformatf("output[%0d] got %h expected %h", out_idx, data_out[23:0], exp_px[out_idx]
               ));
        out_idx++;
      end
    end
  end

  // ---------------- One pipeline run ----------------
  // mode: MODE_PASS, MODE_CONV or MODE_SOBEL. ksel: 0 none, 1 gaussian (sf=15), 2 sharpen (sf=0).
  task automatic run_case(input string name, input int mode, input int ksel, input int sf,
                          input bit bp);
    int errs0;
    int n;
    errs0 = errors;

    case (ksel)
      1:       kt = '{1, 2, 1, 2, 4, 2, 1, 2, 1};
      2:       kt = '{0, -1, 0, -1, 5, -1, 0, -1, 0};
      default: kt = '{0, 0, 0, 0, 0, 0, 0, 0, 0};
    endcase
    for (int i = 0; i < ARR_LEN; i++) kernel[i] = COLOR_BITS'(kt[i]);
    scaling_factor = 16'(sf);
    en_conv = (mode == MODE_CONV);
    en_sobel = (mode == MODE_SOBEL);

    for (int y = 0; y < H; y++)
      for (int x = 0; x < W; x++) exp_px[y*W+x] = golden_px(mode, x, y, sf);

    bp_en       = bp;
    in_idx      = 0;
    out_idx     = 0;
    was_stalled = 1'b0;

    // reset clears the line buffers and window state
    @(negedge clk);
    rst_n = 1'b0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;

    n = 0;
    while (out_idx < NPIX && n < POLL_MAX) begin
      @(posedge clk);
      n++;
    end
    // allow any extra outputs to appear
    repeat (50) @(posedge clk);

    if (in_idx != NPIX) fail($sformatf("%0d of %0d inputs accepted", in_idx, NPIX));
    if (out_idx != NPIX) fail($sformatf("%0d outputs, expected %0d", out_idx, NPIX));

    $display("[%s] bp=%0d : %s (errors=%0d, outputs=%0d)", name, bp,
             (errors == errs0) ? "PASS" : "FAIL", errors - errs0, out_idx);
  endtask

  // ---------------- Stimulus ----------------
  initial begin : stimulus
    for (int i = 0; i < NPIX; i++) img[i] = 24'($urandom);
    for (int i = 0; i < ARR_LEN; i++) kernel[i] = '0;

    run_case("passthrough", MODE_PASS, 0, 0, 1'b0);
    run_case("passthrough", MODE_PASS, 0, 0, 1'b1);
    run_case("conv gauss sf=15", MODE_CONV, 1, 15, 1'b0);
    run_case("conv gauss sf=15", MODE_CONV, 1, 15, 1'b1);
    run_case("conv sharpen sf=0", MODE_CONV, 2, 0, 1'b0);
    run_case("conv sharpen sf=0", MODE_CONV, 2, 0, 1'b1);
    run_case("sobel sf=0", MODE_SOBEL, 0, 0, 1'b0);
    run_case("sobel sf=0", MODE_SOBEL, 0, 0, 1'b1);
    run_case("sobel sf=3", MODE_SOBEL, 0, 3, 1'b0);

    $display("lane-busy stall cycles: %0d", lane_stalls);
    if (EXPECT_LANE_STALL && lane_stalls == 0) fail("lane-busy stall never exercised");
    $display("RESULT: %s (total errors=%0d)", (errors == 0) ? "PASS" : "FAIL", errors);
    $finish;
  end

endmodule
