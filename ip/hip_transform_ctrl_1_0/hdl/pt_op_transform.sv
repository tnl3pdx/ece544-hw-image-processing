/**
  * @file pt_op_transform.sv
  * @brief Point Operation Transform Module
  *
  * @author Truong Le (tnl3@pdx.edu)
  *
  * @details
  * This module instantiates point operation transform module that applies 2 algorithms:
  * Greyscale and Thresholding. The input data takes the form of RGB values that then
  * get pipelined through this transform.
  *
  * Note: threshold is only applied if greyscale is enabled
*/

module pt_op_transform #(
    parameter int COLORS = 3,
    parameter int COLOR_BITS = 8,

    localparam int DATA_WIDTH = COLORS * COLOR_BITS
) (
    // Clock and Reset
    input logic clk,
    input logic rst_n,
    input logic ext_rst_n,

    // Data Signals
    input  logic [DATA_WIDTH-1:0] data_in,
    output logic [DATA_WIDTH-1:0] data_out,

    // Control Signals
    input logic data_in_valid,
    output logic data_out_valid,
    input logic en_gs,  // For entire transfrom, gs and thrs are stable via external registers
    input logic en_thrs,

    // Greyscale and Threshold
    input logic [DATA_WIDTH-1:0] gs_scaling,    // Red is LSB
    input logic [COLOR_BITS-1:0] thrs_setpoint  // 0 - 2^COLOR_BITS-1 range
);

  localparam int SUM_WIDTH = 2 * COLOR_BITS + $clog2(COLORS);

  // Operand Registers
  logic [COLOR_BITS-1:0] a_reg[COLORS];
  logic [COLOR_BITS-1:0] b_reg[COLORS];

  // Greyscale Registers
  logic [(2*COLOR_BITS)-1:0] gs_scaled_reg[COLORS];
  logic [SUM_WIDTH-1:0] gs_sum_reg, gs_sum_next;
  logic [COLOR_BITS-1:0] gs_clamped_reg;

  // Output Register
  logic [COLOR_BITS-1:0] final_reg[COLORS];

  // Valid registers
  logic prop_valid0, prop_valid1, prop_valid2, prop_valid3, prop_valid4;

  // Transform Pipeline
  always_ff @(posedge clk) begin
    if (!rst_n || !ext_rst_n) begin
      for (int i = 0; i < COLORS; i = i + 1) begin
        a_reg[i] <= '0;
        b_reg[i] <= '0;
        gs_scaled_reg[i] <= '0;
        final_reg[i] <= '0;
      end
      gs_sum_reg <= '0;
      gs_clamped_reg <= '0;
      prop_valid0 <= 1'b0;
      prop_valid1 <= 1'b0;
      prop_valid2 <= 1'b0;
      prop_valid3 <= 1'b0;
      prop_valid4 <= 1'b0;
    end else begin
      // Greyscale and Threshold Path
      if (en_gs) begin
        // Pipeline valid signal
        prop_valid0 <= data_in_valid;
        prop_valid1 <= prop_valid0;
        prop_valid2 <= prop_valid1;
        prop_valid3 <= prop_valid2;
        prop_valid4 <= prop_valid3;

        // Stage 1: Register Inputs into operand arrays
        for (int i = 0; i < COLORS; i++) begin
          a_reg[i] <= data_in[i*COLOR_BITS+:COLOR_BITS];
          b_reg[i] <= gs_scaling[i*COLOR_BITS+:COLOR_BITS];
        end

        // Stage 2: Multiply array components by greyscale scaling factors
        for (int i = 0; i < COLORS; i++) begin
          gs_scaled_reg[i] <= a_reg[i] * b_reg[i];
        end

        // Stage 3: Clock in combinational adder into greyscale summation register
        gs_sum_reg <= gs_sum_next;

        // Stage 4: Clamp summation to max value if either of upper two bits are 1
        if (|gs_sum_reg[SUM_WIDTH-1:SUM_WIDTH-2]) begin
          gs_clamped_reg <= '1;
        end else begin
          gs_clamped_reg <= gs_sum_reg[COLOR_BITS+:COLOR_BITS];
        end

        // Stage 5: Apply Threshold
        if (en_thrs) begin
          // Enabled: If clamped greyscale is greater than threshold setpoint
          // set all bits in final register to 1, else set to 0.
          for (int i = 0; i < COLORS; i++) begin
            if (gs_clamped_reg > thrs_setpoint) begin
              final_reg[i] <= '1;
              // Else set all to 0s
            end else begin
              final_reg[i] <= '0;
            end
          end
        end else begin
          // Disabled: Duplicate clamped greyscale for all color channels
          for (int i = 0; i < COLORS; i++) begin
            final_reg[i] <= gs_clamped_reg;
          end
        end
        // If disabled, output data directly with valid signal
      end else begin
        for (int i = 0; i < COLORS; i++) begin
          final_reg[i] <= data_in[i*COLOR_BITS+:COLOR_BITS];
        end
        prop_valid4 <= data_in_valid;
      end
    end
  end

  // 0-clock Summation
  always_comb begin
    gs_sum_next = '0;
    for (int i = 0; i < COLORS; i++) begin
      gs_sum_next = gs_sum_next + {2'b00, gs_scaled_reg[i]};
    end
  end


  // Output Concatenation
  genvar i;
  generate
    for (i = 0; i < COLORS; i++) begin : gen_data_out
      assign data_out[i*COLOR_BITS+:COLOR_BITS] = final_reg[i];
    end
  endgenerate

  // Valid signal assignment
  assign data_out_valid = prop_valid4;

endmodule : pt_op_transform
