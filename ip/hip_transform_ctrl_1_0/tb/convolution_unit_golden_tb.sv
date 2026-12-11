`timescale 1ns / 1ps

// Golden-model testbench for convolution_unit. Both ABS_OUTPUT modes run in parallel on the same stimulus.
// This testbench verifies the convolution_unit against a golden model.
// Created using AI tools from Anthropic Claude and OpenAI ChatGPT

module convolution_unit_golden_tb;

  localparam int COLOR_BITS = 8;
  localparam int KERNEL_SIZE = 3;
  localparam int SCALING_BITS = 16;
  localparam int NCYCLES = 3;
  localparam int ARR_LEN = KERNEL_SIZE * KERNEL_SIZE;
  localparam int GRAD_BITS = COLOR_BITS + 3;
  localparam int NUM_RANDOM = 2000;
  // upper bound on start-to-valid latency in cycles
  localparam int TIMEOUT = 64;

  logic clk = 1'b0;
  logic reset = 1'b1;
  logic stall = 1'b0;
  logic start = 1'b0;
  logic signed [COLOR_BITS-1:0] kernel[ARR_LEN-1:0];
  logic [COLOR_BITS-1:0] colors[ARR_LEN-1:0];
  logic signed [SCALING_BITS-1:0] scaling_factor = '0;

  logic [COLOR_BITS-1:0] out_cc, out_sb;
  logic [GRAD_BITS-1:0] unc_cc, unc_sb;
  logic valid_cc, valid_sb;

  int errors = 0;
  int n_tests = 0;
  int n_zero = 0;
  int n_mid = 0;
  int n_sat = 0;

  always #10 clk = ~clk;

  convolution_unit #(
      .COLOR_BITS  (COLOR_BITS),
      .KERNEL_SIZE (KERNEL_SIZE),
      .SCALING_BITS(SCALING_BITS),
      .NCYCLES     (NCYCLES),
      .ABS_OUTPUT  (1'b0)
  ) dut_cc (
      .clk(clk),
      .reset(reset),
      .stall(stall),
      .start(start),
      .kernel(kernel),
      .scaling_factor(scaling_factor),
      .colors(colors),
      .output_color(out_cc),
      .unclamped_color(unc_cc),
      .valid(valid_cc)
  );

  convolution_unit #(
      .COLOR_BITS  (COLOR_BITS),
      .KERNEL_SIZE (KERNEL_SIZE),
      .SCALING_BITS(SCALING_BITS),
      .NCYCLES     (NCYCLES),
      .ABS_OUTPUT  (1'b1)
  ) dut_sb (
      .clk(clk),
      .reset(reset),
      .stall(stall),
      .start(start),
      .kernel(kernel),
      .scaling_factor(scaling_factor),
      .colors(colors),
      .output_color(out_sb),
      .unclamped_color(unc_sb),
      .valid(valid_sb)
  );

  // colors[i] pairs with kernel[i] (row-major), matching convolution_unit
  function automatic int golden_sum(input logic signed [SCALING_BITS-1:0] sf,
                                    input logic signed [COLOR_BITS-1:0] k[ARR_LEN-1:0],
                                    input logic [COLOR_BITS-1:0] c[ARR_LEN-1:0]);
    int sum = 0;
    int divisor;
    for (int i = 0; i < ARR_LEN; i++) sum += int'(k[i]) * int'(c[i]);
    // sf >= 0 divides by sf+1; sf < 0 divides by sf (negative, so the result is negated)
    divisor = (int'(sf) >= 0) ? int'(sf) + 1 : int'(sf);
    return sum / divisor;
  endfunction

  // ABS_OUTPUT=1 takes |u|; ABS_OUTPUT=0 clamps negatives to 0; both saturate at 255
  function automatic int golden_clamp(input int u, input bit abs_out);
    int a;
    if (abs_out) begin
      a = (u < 0) ? -u : u;
      return (a > 255) ? 255 : a;
    end
    if (u < 0) return 0;
    return (u > 255) ? 255 : u;
  endfunction

  // valid scaling encodings: 2^k-1 (divide by 2^k) or -2^k (divide by 2^k and negate)
  function automatic logic signed [SCALING_BITS-1:0] pick_sf(input int min_k);
    int k;
    k = $urandom_range(min_k, 8);
    if ($urandom_range(0, 1)) return SCALING_BITS'((1 << k) - 1);
    else return -SCALING_BITS'(1 << k);
  endfunction

  // Called at a negedge with inputs already set. Returns at the next negedge.
  task automatic fire();
    int exp_u;
    int exp_cc;
    int exp_sb;
    int waited;
    logic [GRAD_BITS-1:0] exp_unc;

    exp_u   = golden_sum(scaling_factor, kernel, colors);
    exp_cc  = golden_clamp(exp_u, 1'b0);
    exp_sb  = golden_clamp(exp_u, 1'b1);
    exp_unc = GRAD_BITS'(exp_u);

    start   = 1'b1;
    @(negedge clk);
    start  = 1'b0;

    waited = 0;
    while (!valid_cc && !valid_sb) begin
      if (waited == TIMEOUT) $fatal(1, "no valid within %0d cycles", TIMEOUT);
      @(negedge clk);
      waited++;
    end

    if (valid_cc !== valid_sb) begin
      errors++;
      $display("ERROR t=%0t: valid_cc=%b valid_sb=%b differ", $time, valid_cc, valid_sb);
    end

    n_tests++;
    if (exp_cc == 0) n_zero++;
    else if (exp_cc == 255) n_sat++;
    else n_mid++;

    if (out_cc !== COLOR_BITS'(exp_cc) || unc_cc !== exp_unc) begin
      errors++;
      $display("ERROR t=%0t ABS=0: sum=%0d exp out=%0d unc=%0d got out=%0d unc=%0d", $time, exp_u,
               exp_cc, $signed(exp_unc), out_cc, $signed(unc_cc));
    end

    if (out_sb !== COLOR_BITS'(exp_sb) || unc_sb !== exp_unc) begin
      errors++;
      $display("ERROR t=%0t ABS=1: sum=%0d exp out=%0d unc=%0d got out=%0d unc=%0d", $time, exp_u,
               exp_sb, $signed(exp_unc), out_sb, $signed(unc_sb));
    end

    // valid must be a single-cycle pulse
    @(negedge clk);
    if (valid_cc || valid_sb) begin
      errors++;
      $display("ERROR t=%0t: valid held for more than one cycle", $time);
    end
  endtask

  initial begin
    foreach (colors[i]) colors[i] = '0;
    foreach (kernel[i]) kernel[i] = '0;

    repeat (3) @(posedge clk);
    @(negedge clk);
    reset = 1'b0;

    // all-saturating positive sum
    foreach (colors[i]) colors[i] = 8'hFF;
    foreach (kernel[i]) kernel[i] = 8'sd127;
    scaling_factor = 0;
    fire();

    // all-saturating negative sum: 0 for ABS=0, 255 for ABS=1
    foreach (kernel[i]) kernel[i] = -8'sd128;
    fire();

    // large positive sum divided by 256, then negated
    foreach (kernel[i]) kernel[i] = 8'sd127;
    scaling_factor = -16'sd256;
    fire();

    // negative sum divided by 8
    foreach (kernel[i]) kernel[i] = -8'sd128;
    scaling_factor = 16'sd7;
    fire();

    // zero colors
    foreach (colors[i]) colors[i] = '0;
    fire();

    // identity: center tap passes colors[4] through
    scaling_factor = 0;
    foreach (kernel[i]) kernel[i] = (i == 4) ? 8'sd1 : 8'sd0;
    foreach (colors[i]) colors[i] = 8'($urandom);
    fire();

    // Sobel gx kernel on random colors
    kernel = '{-8'sd1, 8'sd0, 8'sd1, -8'sd2, 8'sd0, 8'sd2, -8'sd1, 8'sd0, 8'sd1};
    fire();

    // random: even iterations use the full kernel range, odd ones use small kernels with large divisors
    for (int i = 0; i < NUM_RANDOM; i++) begin
      foreach (colors[j]) colors[j] = 8'($urandom);
      if (i % 2 == 0) begin
        foreach (kernel[j]) kernel[j] = 8'($urandom);
        scaling_factor = pick_sf(0);
      end else begin
        foreach (kernel[j]) kernel[j] = 8'($urandom_range(0, 4)) - 8'sd2;
        scaling_factor = pick_sf(2);
      end
      fire();
    end

    $display("coverage (ABS=0 output): zero=%0d mid=%0d saturated=%0d", n_zero, n_mid, n_sat);
    if (errors == 0)
      $display("PASS: %0d transactions matched golden model in both ABS modes", n_tests);
    else $fatal(1, "FAIL: %0d mismatches", errors);
    $finish;
  end

endmodule
