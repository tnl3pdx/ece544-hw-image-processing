module execution_unit #(
    parameter int DATA_WIDTH = 24,
    parameter int COLOR_BITS = 8,
    parameter int KERNEL_SIZE = 3,
    parameter int SCALING_BITS = 16,
    parameter int IMAGE_WIDTH_BITS = 11,
    parameter int IMAGE_HEIGHT_BITS = 11,

    localparam int ARR_LEN = KERNEL_SIZE * KERNEL_SIZE
) (
    // Clock and Reset
    input logic clk,
    input logic rst_n,
    input logic stall,

    // Control Signals
    input  logic data_in_valid,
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

  // Matrix Variables
  logic [COLOR_BITS-1:0] window[ARR_LEN];
  logic window_valid;

  // Temporary tap source until the 2D window generator is added.
  always_comb begin
    for (int tap = 0; tap < ARR_LEN; tap++) begin
      window[tap] = data_in[COLOR_BITS-1:0];
    end
  end
  assign window_valid = data_in_valid;

  /*
  sliding_window_2d #(
      .DATA_WIDTH(DATA_WIDTH)
  ) sw_2d (
      // Clock and Reset
      .clk(clk),
      .reset(rst_n),
      .stall(stall),

      // Data Signals
      .data_in(data_in),
      .window_out(window),

      // Configuration Signals
      .image_width(image_width),
      .image_height(image_height),

      // Status Signals
      .data_valid(data_in_valid),
      .window_valid(window_valid)
  );*/

  // ---- Convolution and Sobel Operator Control Signals ----

  // Select Signals
  logic [2:0] rr_sel;
  logic alg_sel;  // 0 - Custom Convolution, 1 - Sobel Operator

  // Round-robin control for convolution pipelines
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rr_sel <= 3'b001;
    end else if (!stall) begin
      // If input is valid and the output window is valid,
      // rotate select register to the next convolution unit(s)
      if (window_valid) begin
        rr_sel <= {rr_sel[1:0], rr_sel[2]};
      end
    end
  end

  // Custom Convolution Signals
  logic [COLOR_BITS-1:0] cc_color_output[3];
  logic [COLOR_BITS-1:0] cc_dmux_output;

  // Sobel Operator Signals
  logic signed [COLOR_BITS+2:0] sb_gx_output[3];
  logic signed [COLOR_BITS+2:0] sb_gy_output[3];
  logic signed [COLOR_BITS+2:0] sb_gx_dmux_output, sb_gy_dmux_output;
  logic [COLOR_BITS-1:0] sb_mag_output;

  // Start Signals
  logic [2:0] cc_start;
  logic [2:0] sb_start;

  // Custom Convolution Valid Signals
  logic [2:0] cc_valid;
  logic cc_dmux_valid;

  // Sobel Operator Valid Signals
  logic [2:0] sb_gx_valid;
  logic [2:0] sb_gy_valid;
  logic sb_gx_dmux_valid;
  logic sb_gy_dmux_valid;
  logic sb_dmux_valid;
  logic sb_mag_valid;

  // Custom Convolution Instantiations
  genvar cc_i;
  generate
    for (cc_i = 0; cc_i < 3; cc_i++) begin
      convolution_unit #(
          .COLOR_BITS  (COLOR_BITS),
          .KERNEL_SIZE (KERNEL_SIZE),
          .SCALING_BITS(SCALING_BITS)
      ) cc_conv_unit (
          // Clock and Reset
          .clk(clk),
          .reset(!rst_n),
          .stall(stall),
          // Signal to read a new value into the pipeline
          .start(cc_start[cc_i]),
          // Input kernel
          .kernel(kernel),
          // Input scaling factor.
          .scaling_factor(scaling_factor),
          // Input color array
          .colors(window),
          // Output value of convolution
          .output_color(cc_color_output[cc_i]),
          // High if the output is stable and ready
          .valid(cc_valid[cc_i])
      );
    end
  endgenerate

  // Sobel Operator Instantiations
  genvar sb_axis, sb_i;
  generate
    for (sb_axis = 0; sb_axis < 2; sb_axis++) begin
      for (sb_i = 0; sb_i < 3; sb_i++) begin
        if (sb_axis == 0) begin
          convolution_unit #(
            .COLOR_BITS  (COLOR_BITS),
            .KERNEL_SIZE (KERNEL_SIZE),
            .SCALING_BITS(SCALING_BITS),
            .OUTPUT_BITS (COLOR_BITS + 3),
            .CLAMP_OUTPUT(1'b0)
          ) sb_gx_conv_unit (
            .clk(clk),
            .reset(!rst_n),
            .stall(stall),
            .start(sb_start[sb_i]),
            .kernel(kernel),
            .scaling_factor(scaling_factor),
            .colors(window),
            .output_color(sb_gx_output[sb_i]),
            .valid(sb_gx_valid[sb_i])
          );
        end else begin
          convolution_unit #(
            .COLOR_BITS  (COLOR_BITS),
            .KERNEL_SIZE (KERNEL_SIZE),
            .SCALING_BITS(SCALING_BITS),
            .OUTPUT_BITS (COLOR_BITS + 3),
            .CLAMP_OUTPUT(1'b0)
          ) sb_gy_conv_unit (
            .clk(clk),
            .reset(!rst_n),
            .stall(stall),
            .start(sb_start[sb_i]),
            .kernel(kernel),
            .scaling_factor(scaling_factor),
            .colors(window),
            .output_color(sb_gy_output[sb_i]),
            .valid(sb_gy_valid[sb_i])
          );
        end
      end
    end
  endgenerate

  magnitude_unit #(
      .COLOR_BITS(COLOR_BITS),
      .GRAD_BITS (COLOR_BITS + 3)
  ) mag_unit (
      .clk  (clk),
      .rst_n(rst_n),
      .ext_rst_n(rst_n),
      .stall(stall),

      .gx_valid(sb_gx_dmux_valid),
      .gy_valid(sb_gy_dmux_valid),

      .gx(sb_gx_dmux_output),
      .gy(sb_gy_dmux_output),

      .mag(sb_mag_output),
      .mag_valid(sb_mag_valid)
  );

  // Algorithm Selection: 0 - Custom Convolution, 1 - Sobel Operator
  always_comb begin
    alg_sel = 1'b0;
    if (en_conv) begin
      alg_sel = 1'b0;
    end else if (en_sobel) begin
      alg_sel = 1'b1;
    end
  end

  // Convolution Units Start Mux
  always_comb begin
    cc_start = 3'b000;
    sb_start = 3'b000;

    for (int mux_i = 0; mux_i < 3; mux_i++) begin
      if (en_conv) begin
        cc_start[mux_i] = rr_sel[mux_i] ? window_valid : 1'b0;
      end else if (en_sobel) begin
        sb_start[mux_i] = rr_sel[mux_i] ? window_valid : 1'b0;
      end
    end
  end

  // Convolution Units Data Demux
  always_comb begin
    cc_dmux_output = '0;
    sb_gx_dmux_output = '0;
    sb_gy_dmux_output = '0;

    for (int mux_i = 0; mux_i < 3; mux_i++) begin
      if (!alg_sel) begin
        if (cc_valid[mux_i]) begin
          cc_dmux_output = cc_color_output[mux_i];
        end
      end else begin
        if (sb_gx_valid[mux_i] && sb_gy_valid[mux_i]) begin
          sb_gx_dmux_output = sb_gx_output[mux_i];
          sb_gy_dmux_output = sb_gy_output[mux_i];
        end
      end
    end
  end

  // Convolution Units Valid Demux
  always_comb begin
    cc_dmux_valid = 1'b0;
    sb_gx_dmux_valid = 1'b0;
    sb_gy_dmux_valid = 1'b0;

    for (int mux_i = 0; mux_i < 3; mux_i++) begin
      if (!alg_sel) begin
        cc_dmux_valid |= cc_valid[mux_i];
      end else begin
        if (sb_gx_valid[mux_i] && sb_gy_valid[mux_i]) begin
          sb_gx_dmux_valid = 1'b1;
          sb_gy_dmux_valid = 1'b1;
        end
      end
    end
  end

  // Valid Logic
  always_comb begin
    data_out_valid = 1'b0;
    if (en_conv) begin
      // Select Custom Convolution
      data_out_valid = cc_dmux_valid;
    end else if (en_sobel) begin
      // Select Sobel Operator
      data_out_valid = sb_mag_valid;
    end else begin
      data_out_valid = data_in_valid;
    end
  end

  // Output Selection
  always_comb begin
    data_out = '0;
    if (en_conv) begin
      // Select Custom Convolution
      data_out = {cc_dmux_output, cc_dmux_output, cc_dmux_output};
    end else if (en_sobel) begin
      // Select Sobel Operator
      data_out = {sb_mag_output, sb_mag_output, sb_mag_output};
    end else begin
      data_out = data_in;
    end
  end

endmodule
