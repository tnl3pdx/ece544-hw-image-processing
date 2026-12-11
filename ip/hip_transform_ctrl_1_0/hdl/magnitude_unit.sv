/**
 * @file magnitude_unit.sv
 * @brief Magnitude computation unit for HIP transform control.
 * @author Truong Le
 *
 * @details
 * This module computes the magnitude of the gradient using the Alpha-Max + Beta-Min approximation.
 * It takes the Gx and Gy components as inputs and produces the magnitude as output.
 *
 * @note Assistance of AI tools from Anthropic Claude and OpenAI ChatGPT has been used in the development of this module.
 *
 */

module magnitude_unit #(
    parameter  int COLOR_BITS = 8,
    localparam int GRAD_BITS  = COLOR_BITS + 3
) (
    input logic clk,
    input logic rst_n,
    input logic ext_rst_n,
    input logic stall,

    input logic gx_valid,
    input logic gy_valid,

    input logic [GRAD_BITS-1:0] gx,
    input logic [GRAD_BITS-1:0] gy,

    output logic [GRAD_BITS-1:0] mag,
    output logic mag_valid
);

  // Pipeline Variables
  logic [GRAD_BITS-1:0] abs_gx, abs_gy;
  logic [GRAD_BITS-1:0] max, min;
  logic [GRAD_BITS-1:0] temp_mag;
  logic [2:0] valid_pipe;

  // Magnitude Pipeline using Alpha-Max + Beta-Min Approximation
  always_ff @(posedge clk) begin
    if (!rst_n || !ext_rst_n) begin
      abs_gx <= '0;
      abs_gy <= '0;
      max <= '0;
      min <= '0;
      temp_mag <= '0;
      valid_pipe <= '0;
    end else if (!stall) begin
      // Stage 1: Abs of Gx and Gy
      abs_gx <= (gx[GRAD_BITS-1]) ? $unsigned(-gx) : $unsigned(gx);
      abs_gy <= (gy[GRAD_BITS-1]) ? $unsigned(-gy) : $unsigned(gy);

      // Stage 2: Get max(abs_gx, abs_gy) and min(abs_gx, abs_gy)
      if (abs_gx > abs_gy) begin
        max <= abs_gx;
        min <= abs_gy;
      end else begin
        max <= abs_gy;
        min <= abs_gx;
      end

      // Stage 3: G = max + (3/8)min = max + min >> 2 + min >> 3
      temp_mag   <= {1'b0, max} + ({1'b0, min} >> 2) + ({1'b0, min} >> 3);

      // Valid Pipeline
      valid_pipe <= {valid_pipe[1:0], (gx_valid && gy_valid)};
    end
  end

  // Output Assignment
  // Clamp the output to COLOR_BITS if necessary
  assign mag = (|temp_mag[GRAD_BITS-1:COLOR_BITS]) ? {COLOR_BITS{1'b1}} : temp_mag[COLOR_BITS-1:0];
  assign mag_valid = valid_pipe[2];

endmodule
