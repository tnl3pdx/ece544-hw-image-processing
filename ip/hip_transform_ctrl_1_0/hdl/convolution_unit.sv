/**
 * @file convolution_unit.sv
 * @brief Convolution Unit Module
 * @author Waylon Cude
 *
 * @details
 * This module implements the convolution unit for the image processing pipeline.
 * It handles convolution operations using an input kernel and color array.
 *
 * @note Assistance of AI tools from Anthropic Claude and OpenAI ChatGPT has been used in the development of this module.
 */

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
    output logic valid,
    // high if a start would be accepted this cycle (ignores stall)
    output logic ready
);

  // multiplication doubles the bit length
  // ARR_LEN copies of addition
  // add 1 because clog2 undercounts for powers of 2
  localparam ACC_BITS = 2 * COLOR_BITS + $clog2(ARR_LEN + 1);

  // +1 bonus remainder cycle, +2 operand/product stages, +2 sum/magnitude stages
  localparam CYCLE_BITS = $clog2(NCYCLES + 6);

  // how many multiplications we do per cycle
  localparam MULT_CHUNK = ARR_LEN / NCYCLES;
  localparam MULT_REMAINDER = ARR_LEN % NCYCLES;

  // lane i reads index i; both arrays shift by MULT_CHUNK each cycle
  logic [COLOR_BITS-1:0] colors_sh[ARR_LEN-1:0];
  // kernel_sh[j] = kernel[j] (row-major), shifted in step with colors_sh
  logic signed [COLOR_BITS-1:0] kernel_sh[ARR_LEN-1:0];

  // operand registers feed the multiplier directly so the DSP inputs have no mux
  logic [COLOR_BITS-1:0] op_color[MULT_CHUNK];
  logic signed [COLOR_BITS-1:0] op_kernel[MULT_CHUNK];

  // products are registered before accumulation so each multiply maps to a DSP
  localparam PROD_BITS = 2 * COLOR_BITS + 1;
  (* use_dsp = "yes" *) logic signed [PROD_BITS-1:0] products[MULT_CHUNK];
  (* use_dsp = "yes" *) logic signed [ACC_BITS-1:0] accumulators[MULT_CHUNK];
  logic signed [ACC_BITS-1:0] acc_sum;
  (* use_dsp = "no" *) logic signed [ACC_BITS-1:0] sum_reg;
  logic [ACC_BITS-1:0] abs_sum;
  logic [ACC_BITS-1:0] mag_reg;
  logic neg_reg;
  logic over;
  logic [COLOR_BITS-1:0] total;

  // scaling_factor must be 2^k-1 for n>=0 or -2^k for n<0
  localparam SHIFT_BITS = $clog2(SCALING_BITS + 1);
  logic [SHIFT_BITS-1:0] div_shift;
  logic div_neg;
  logic signed [SCALING_BITS+1:0] sf_ext;
  logic [SCALING_BITS+1:0] div_mag;
  assign sf_ext  = scaling_factor;
  assign div_mag = (sf_ext >= 0) ? sf_ext + 1 : -sf_ext;

  function automatic logic [SHIFT_BITS-1:0] log2_floor(input logic [SCALING_BITS+1:0] v);
    log2_floor = '0;
    for (int i = 0; i <= SCALING_BITS + 1; i++) if (v[i]) log2_floor = SHIFT_BITS'(i);
  endfunction

  logic busy;
  logic [CYCLE_BITS-1:0] stage;
  // stage at which the accumulators hold the full sum (last product is added one stage earlier)
  localparam int ACC_DONE   = (MULT_REMAINDER == 0) ? NCYCLES + 2 : NCYCLES + 3;
  // stage at which the clamped output is registered
  localparam int DONE_STAGE = ACC_DONE + 2;

  logic finish_op, start_op;
  assign finish_op = busy && (stage == CYCLE_BITS'(DONE_STAGE));
  assign start_op  = start && (!busy || finish_op);
  assign ready     = !busy || finish_op;

  // synthesis translate_off
  start_accepted_busy :
  assert property (@(posedge clk) disable iff (reset) (!stall && start && ready) |=> busy)
  else $error("convolution_unit: accepted start did not set busy");
  // synthesis translate_on

  always_comb begin
    acc_sum = '0;
    for (int i = 0; i < MULT_CHUNK; i++) acc_sum += accumulators[i];

    abs_sum = sum_reg[ACC_BITS-1] ? -ACC_BITS'(sum_reg) : ACC_BITS'(sum_reg);

    // clamp the magnitude to 0 .. 2^COLOR_BITS-1; negative values clamp to 0 unless ABS_OUTPUT
    over = |mag_reg[ACC_BITS-1:COLOR_BITS];
    if (!ABS_OUTPUT && neg_reg) total = '0;
    else if (over) total = '1;
    else total = mag_reg[COLOR_BITS-1:0];
  end

  always_ff @(posedge clk) begin
    if (reset) begin
      busy  <= 0;
      valid <= 0;
      stage <= 0;
      for (int i = 0; i < MULT_CHUNK; i++) begin
        accumulators[i] <= '0;
        products[i] <= '0;
        op_color[i] <= '0;
        op_kernel[i] <= '0;
      end
      for (int i = 0; i < ARR_LEN; i++) begin
        colors_sh[i] <= '0;
        kernel_sh[i] <= '0;
      end
      sum_reg <= '0;
      mag_reg <= '0;
      neg_reg <= 1'b0;
      output_color <= '0;
      unclamped_color <= '0;
      div_shift <= '0;
      div_neg <= 1'b0;
    end else if (!stall) begin
      valid <= 1'b0;

      if (busy && stage == CYCLE_BITS'(ACC_DONE)) sum_reg <= acc_sum;
      if (busy && stage == CYCLE_BITS'(ACC_DONE + 1)) begin
        mag_reg <= abs_sum >> div_shift;
        neg_reg <= sum_reg[ACC_BITS-1] ^ div_neg;
      end

      if (finish_op) begin
        output_color <= total;
        unclamped_color <= neg_reg ? -GRAD_BITS'(mag_reg) : GRAD_BITS'(mag_reg);
        valid <= 1'b1;
      end

      if (start_op) begin
        div_shift <= log2_floor(div_mag);
        div_neg   <= (sf_ext < 0);
        for (int i = 0; i < MULT_CHUNK; i++) begin
          accumulators[i] <= '0;
          products[i] <= '0;
          op_color[i] <= colors[i];
          op_kernel[i] <= kernel[i];
        end
        for (int j = 0; j < ARR_LEN; j++) begin
          if (j + MULT_CHUNK < ARR_LEN) begin
            colors_sh[j] <= colors[j+MULT_CHUNK];
            kernel_sh[j] <= kernel[j+MULT_CHUNK];
          end else begin
            colors_sh[j] <= '0;
            kernel_sh[j] <= '0;
          end
        end
        stage <= 1;
        busy  <= 1'b1;
      end else if (finish_op) begin
        busy <= 1'b0;
      end else if (busy) begin
        // stage s adds chunk s-2, multiplies chunk s-1 from op, and loads op with chunk s
        if (stage < CYCLE_BITS'(ACC_DONE)) begin
          if (stage <= CYCLE_BITS'(NCYCLES + 1)) begin
            for (int i = 0; i < MULT_CHUNK; i++) accumulators[i] <= accumulators[i] + products[i];
          end else begin
            for (int i = 0; i < MULT_REMAINDER; i++)
            accumulators[i] <= accumulators[i] + products[i];
          end
        end
        if (stage < CYCLE_BITS'(ACC_DONE - 1)) begin
          if (stage <= CYCLE_BITS'(NCYCLES)) begin
            for (int i = 0; i < MULT_CHUNK; i++)
            products[i] <= signed'({1'b0, op_color[i]}) * op_kernel[i];
          end else begin
            for (int i = 0; i < MULT_REMAINDER; i++)
            products[i] <= signed'({1'b0, op_color[i]}) * op_kernel[i];
          end
          for (int i = 0; i < MULT_CHUNK; i++) begin
            op_color[i]  <= colors_sh[i];
            op_kernel[i] <= kernel_sh[i];
          end
          for (int j = 0; j < ARR_LEN; j++) begin
            if (j + MULT_CHUNK < ARR_LEN) begin
              colors_sh[j] <= colors_sh[j+MULT_CHUNK];
              kernel_sh[j] <= kernel_sh[j+MULT_CHUNK];
            end else begin
              colors_sh[j] <= '0;
              kernel_sh[j] <= '0;
            end
          end
        end
        stage <= stage + 1;
      end
    end
  end

endmodule
