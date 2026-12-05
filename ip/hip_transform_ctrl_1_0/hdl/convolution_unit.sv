module convolution_unit #(
    parameter int KERNEL_SIZE = 3,
    parameter int COLOR_BITS = 8,
    parameter int SCALING_BITS = 16,
    //NOTE: This is not pipelined and just operates in place. It shoud be
    //similarly resource efficient to pipelining because each stage reuses
    //the same resources.
    //
    //Also of note. If your NCYCLES does not divide ARR_SIZE^2, then you will
    //end up with a bonus cycle that calculates the remainder of entries.
    //Picking 1, ARR_SIZE, ARR_SIZE^2/2, or ARR_SIZE^2 are all sensible
    //options.
    parameter int NCYCLES = 3,
    // 1: take |result| before clamping (Sobel); 0: clamp negatives to 0
    parameter bit ABS_OUTPUT = 1'b0,
    localparam ARR_LEN = KERNEL_SIZE * KERNEL_SIZE,
    // number of bits needed to represent the gradient (Sobel) output
    localparam GRAD_BITS = COLOR_BITS + 3
) (
    input logic clk,
    input logic reset,
    input logic stall,
    // signal to read a new value into the pipeline
    input logic start,
    // input kernel
    input logic signed [COLOR_BITS-1:0] kernel[ARR_LEN-1:0],
    // input scaling factor. factor is 1/(n+1) for positive n and 1/n for
    // negative n
    input logic signed [SCALING_BITS-1:0] scaling_factor,
    // input color array
    input logic [COLOR_BITS-1:0] colors[ARR_LEN-1:0],
    // output value of convolution
    output logic [COLOR_BITS-1:0] output_color,
    // unclamped output
    output logic [GRAD_BITS-1:0] unclamped_color,
    // high if the output is stable and ready
    output logic valid
);

  // multiplication doubles the bit length
  // ARR_LEN copies of addition
  // add 1 because clog2 undercounts for powers of 2
  localparam ACC_BITS = 2 * COLOR_BITS + $clog2(ARR_LEN + 1);

  // +1 to hold exact powers of 2
  // +1 for the bonus remainder cycle
  localparam CYCLE_BITS = $clog2(NCYCLES + 2);

  // how many multiplications we do per cycle
  localparam MULT_CHUNK = ARR_LEN / NCYCLES;
  localparam MULT_REMAINDER = ARR_LEN % NCYCLES;

  // registered inputs
  logic signed [COLOR_BITS-1:0] kernel_reg[ARR_LEN-1:0];
  logic [COLOR_BITS-1:0] colors_reg[ARR_LEN-1:0];

  logic signed [ACC_BITS-1:0] accumulators[MULT_CHUNK];
  // accumulators summed + scaled by the scaling factor
  logic signed [ACC_BITS-1:0] acc_sum;
  logic signed [ACC_BITS-1:0] scaled_result;
  // clamped version of the above value
  logic [COLOR_BITS-1:0] total;
  logic signed [ACC_BITS-1:0] clamp_input;

  logic busy;
  logic [CYCLE_BITS-1:0] stage;
  // stage value at which all products are accumulated and the result is ready
  localparam int DONE_STAGE = (MULT_REMAINDER == 0) ? NCYCLES : NCYCLES + 1;

  logic finish_op, start_op;
  assign finish_op = busy && (stage == CYCLE_BITS'(DONE_STAGE));
  assign start_op  = start && (!busy || finish_op);

  always_comb begin
    acc_sum = '0;
    for (int i = 0; i < MULT_CHUNK; i++) acc_sum += accumulators[i];

    if (scaling_factor >= 0) scaled_result = acc_sum / (1 + scaling_factor);
    else scaled_result = acc_sum / scaling_factor;

    clamp_input = (ABS_OUTPUT && scaled_result < 0) ? -scaled_result : scaled_result;

    // clamp total if it is out of the range of 0 .. 2^COLOR_BITS
    if (clamp_input >= (1 << COLOR_BITS)) total = '1;
    else if (clamp_input < 0) total = '0;
    else total = COLOR_BITS'(clamp_input);
  end

  always_ff @(posedge clk) begin
    if (reset) begin
      busy  <= 0;
      valid <= 0;
      stage <= 0;
      for (int i = 0; i < MULT_CHUNK; i++) begin
        accumulators[i] <= '0;
      end
      for (int i = 0; i < ARR_LEN; i++) begin
        colors_reg[i] <= '0;
        kernel_reg[i] <= '0;
      end
      output_color <= '0;
      unclamped_color <= '0;
    end else if (!stall) begin
      valid <= 1'b0;
      if (finish_op) begin
        output_color <= total;
        unclamped_color <= scaled_result[GRAD_BITS-1:0];
        valid <= 1'b1;
      end

      if (start_op) begin
        for (int i = 0; i < MULT_CHUNK; i++) begin
          accumulators[i] <= signed'({1'b0, colors[i]}) * kernel[ARR_LEN-i-1];
        end
        colors_reg <= colors;
        kernel_reg <= kernel;
        stage <= 1;
        busy <= 1'b1;
      end else if (finish_op) begin
        busy <= 1'b0;
      end else if (busy) begin
        if (stage < CYCLE_BITS'(NCYCLES)) begin
          for (int i = 0; i < MULT_CHUNK; i++) begin
            accumulators[i] <= accumulators[i] + signed'({1'b0, colors_reg[i + MULT_CHUNK*stage]}) * kernel_reg[ARR_LEN-i-1-MULT_CHUNK*stage];
          end
        end else begin
          // leftover products after the last full chunk
          for (int i = 0; i < MULT_REMAINDER; i++) begin
            accumulators[i] <= accumulators[i] + signed'({1'b0, colors_reg[i + MULT_CHUNK*stage]}) * kernel_reg[ARR_LEN-i-1-MULT_CHUNK*stage];
          end
        end
        stage <= stage + 1;
      end
    end
  end

endmodule
