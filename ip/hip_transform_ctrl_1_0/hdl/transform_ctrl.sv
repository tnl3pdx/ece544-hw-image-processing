module transform_ctrl #(
    parameter int AXI_DATA_WIDTH = 32,
    parameter int AXI_BEATS = 256,
    parameter int COLOR_BITS = 8,
    parameter int COLORS = 3,
    parameter int TRANSACTION_WIDTH = 8,
    parameter int KERNEL_SIZE = 3,
    parameter int SCALING_BITS = 16,

    parameter int MAX_IMAGE_WIDTH  = 1280,
    parameter int MAX_IMAGE_HEIGHT = 720,

    parameter int IN_FIFO_DEPTH = 32,
    parameter int EU_TEMP_FIFO_DEPTH = 32,
    parameter int OUT_FIFO_DEPTH = 32,

    localparam int ARR_LEN = KERNEL_SIZE * KERNEL_SIZE,
    localparam int PL_DATA_WIDTH = COLOR_BITS * COLORS,
    localparam int IMAGE_WIDTH_BITS = $clog2(MAX_IMAGE_WIDTH + 1),
    localparam int IMAGE_HEIGHT_BITS = $clog2(MAX_IMAGE_HEIGHT + 1),
    localparam int IMAGE_OFFSET = IMAGE_WIDTH_BITS + IMAGE_HEIGHT_BITS + 2
) (
    // Clock and Reset
    input logic clk,
    input logic rst_n,

    // ----- AXI Control Signals -----
    output logic start_w,
    output logic start_r,

    // Write Interface (Output FIFO to AXI Write)
    output logic [AXI_DATA_WIDTH-1:0] w_data_bus,
    output logic [TRANSACTION_WIDTH-1:0] w_count_bus,
    output logic [AXI_DATA_WIDTH-1:0] w_offset_bus,
    input logic w_slv_ready,
    output logic w_data_valid,
    input logic w_done,

    // Read Interface (AXI Read to Input FIFO)
    input logic [AXI_DATA_WIDTH-1:0] r_data_bus,
    output logic [TRANSACTION_WIDTH-1:0] r_count_bus,
    output logic [AXI_DATA_WIDTH-1:0] r_offset_bus,
    input logic r_slv_valid,
    output logic r_data_ready,
    input logic r_done,

    // -----  Transform Control Signals -----
    input  logic start_transform,
    input  logic en_gs,
    input  logic en_thrs,
    input  logic en_conv,
    input  logic en_sobel,
    output logic transform_busy,

    // -----  Transform Parameter Signals -----

    // Resolution Signals
    input logic [ IMAGE_WIDTH_BITS-1:0] image_width,
    input logic [IMAGE_HEIGHT_BITS-1:0] image_height,

    // Greyscale and Threshhold Inputs
    input logic [PL_DATA_WIDTH-1:0] gs_scaling,     // Red is LSB
    input logic [COLOR_BITS-1:0] thrs_setpoint,     // 0 - 2^COLOR_BITS-1 range

    // Kernel Inputs
    input signed [COLOR_BITS-1:0] kernel[ARR_LEN-1:0],
    input logic signed [SCALING_BITS-1:0] scaling_factor

);

  localparam int PIXEL_BITS = IMAGE_WIDTH_BITS + IMAGE_HEIGHT_BITS;

  // State Typedefs and Variables
  typedef enum logic [1:0] {
    IDLE = 2'b00,
    ISSUE = 2'b01,
    COLLECT = 2'b10,
    DONE = 2'b11
  } tc_states;

  tc_states input_state, output_state;

  // State Variables

  // AXI Burst Variables
  logic [AXI_DATA_WIDTH-1:0] in_addr, out_addr;  // byte offsets
  logic [PIXEL_BITS-1:0] total_pixels, in_remaining, out_remaining;
  logic [PIXEL_BITS-1:0] in_burst_beats, out_burst_beats;  // 1..AXI_BEATS
  logic [10:0] in_beats_to_4k, out_beats_to_4k;  // 1..1024

  assign in_beats_to_4k  = 11'd1024 - in_addr[11:2];
  assign out_beats_to_4k = 11'd1024 - out_addr[11:2];

  // AXI Burst Calculation
  always_comb begin
    in_burst_beats = in_remaining;
    if (in_burst_beats > AXI_BEATS) in_burst_beats = AXI_BEATS;
    if (in_burst_beats > in_beats_to_4k) in_burst_beats = in_beats_to_4k;

    out_burst_beats = out_remaining;
    if (out_burst_beats > AXI_BEATS) out_burst_beats = AXI_BEATS;
    if (out_burst_beats > out_beats_to_4k) out_burst_beats = out_beats_to_4k;
  end

  // Configuration Registers
  logic en_gs_reg, en_thrs_reg;
  logic [PL_DATA_WIDTH-1:0] gs_scaling_reg;
  logic [COLOR_BITS-1:0] thrs_setpoint_reg;

  // Internal Signals
  logic pending_r, pending_w;
  logic started_r, started_w;
  logic all_issued, all_collected;

  logic in_fifo_empty, in_fifo_full, out_fifo_empty, out_fifo_full;
  logic eu_temp_empty, eu_temp_full;
  logic [$clog2(EU_TEMP_FIFO_DEPTH)-1:0] eu_temp_count;

  logic [PL_DATA_WIDTH-1:0] ff2pt_data;
  logic ff2pt_valid;

  logic [PL_DATA_WIDTH-1:0] pt2eu_data;
  logic pt2eu_valid;

  logic [PL_DATA_WIDTH-1:0] eu2ff_data;
  logic eu2ff_valid;

  logic [PL_DATA_WIDTH-1:0] ff2out_data;

  logic pt_rst_n;

  localparam int PT_LATENCY = 5;  // pt_op_transform pipeline depth when en_gs=1

  // Reserve eu_temp slots for pixels still inside pt_op_transform
  assign ff2pt_valid = !in_fifo_empty && (eu_temp_count < EU_TEMP_FIFO_DEPTH - 1 - PT_LATENCY);
  assign eu2ff_valid = !eu_temp_empty && !out_fifo_full;

  // Output Assignments

  assign start_r = pending_r;
  assign start_w = pending_w;
  assign w_data_valid = !out_fifo_empty;
  assign r_data_ready = !in_fifo_full;
  assign transform_busy = (input_state != IDLE) || (output_state != IDLE);

  assign w_data_bus = {{(AXI_DATA_WIDTH - PL_DATA_WIDTH) {1'b0}}, ff2out_data};

  // Input/Output FIFOs

  fifo_param #(
      .DATA_WIDTH(PL_DATA_WIDTH),
      .FIFO_DEPTH(IN_FIFO_DEPTH)
  ) in_fifo (
      // Clock and Reset
      .clk  (clk),
      .rst_n(rst_n),

      // Enable Signals
      .wr_en(r_slv_valid),
      .rd_en(ff2pt_valid),

      // Data In and Out
      .data_in (r_data_bus[PL_DATA_WIDTH-1:0]),
      .data_out(ff2pt_data),

      // Status Signals
      .empty(in_fifo_empty),
      .full (in_fifo_full),
      .count()
  );

  pt_op_transform #(
      .COLORS(COLORS),
      .COLOR_BITS(COLOR_BITS)
  ) pt_op_inst (
      // Clock and Reset
      .clk(clk),
      .rst_n(rst_n),
      .ext_rst_n(pt_rst_n),

      // Data Signals
      .data_in (ff2pt_data),
      .data_out(pt2eu_data),

      // Control Signals
      .data_in_valid(ff2pt_valid),
      .data_out_valid(pt2eu_valid),
      .en_gs(en_gs_reg),
      .en_thrs(en_thrs_reg),

      // Greyscale and Threshold
      .gs_scaling(gs_scaling_reg),
      .thrs_setpoint(thrs_setpoint_reg)
  );

  /*
    execution_unit #(
        .KERNEL_SIZE(KERNEL_SIZE)
    ) eu_inst (
        // Clock and Reset
        .clk(clk),
        .rst_n(rst_n),

        // Convolution Signals
        .kernel(kernel),
        .scaling_factor(scaling_factor),
    );*/

  fifo_param #(
      .DATA_WIDTH(PL_DATA_WIDTH),
      .FIFO_DEPTH(EU_TEMP_FIFO_DEPTH)
  ) eu_temp (
      // Clock and Reset
      .clk  (clk),
      .rst_n(rst_n),

      // Enable Signals
      .wr_en(pt2eu_valid),
      .rd_en(eu2ff_valid),

      // Data In and Out
      .data_in (pt2eu_data),
      .data_out(eu2ff_data),

      // Status Signals
      .empty(eu_temp_empty),
      .full (eu_temp_full),
      .count(eu_temp_count)
  );

  fifo_param #(
      .DATA_WIDTH(PL_DATA_WIDTH),
      .FIFO_DEPTH(OUT_FIFO_DEPTH)
  ) out_fifo (
      // Clock and Reset
      .clk  (clk),
      .rst_n(rst_n),

      // Enable Signals
      .wr_en(eu2ff_valid),
      .rd_en(w_slv_ready),

      // Data In and Out
      .data_in (eu2ff_data),
      .data_out(ff2out_data),

      // Status Signals
      .empty(out_fifo_empty),
      .full (out_fifo_full),
      .count()
  );

  // Rising edge detection for start_transform signal
  logic start_transform_r, start_transform_edge;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      start_transform_r <= 1'b0;
    end else begin
      start_transform_r <= start_transform;
    end
  end
  assign start_transform_edge = start_transform && !start_transform_r;


  // Input State Machine
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      input_state <= IDLE;
      gs_scaling_reg <= '0;
      thrs_setpoint_reg <= '0;
      en_gs_reg <= 1'b0;
      en_thrs_reg <= 1'b0;
      in_addr <= '0;
      in_remaining <= '0;
      total_pixels <= '0;
      started_r <= 1'b0;
      pending_r <= 1'b0;
      pt_rst_n <= 1'b1;
      all_issued <= 1'b0;
    end else begin
      case (input_state)
        IDLE: begin
          // If API starts transform, begin reading in input state
          if (start_transform_edge && image_width != 0 && image_height != 0) begin
            input_state <= ISSUE;

            // Clock in configuration
            gs_scaling_reg <= gs_scaling;
            thrs_setpoint_reg <= thrs_setpoint;
            en_gs_reg <= en_gs;
            en_thrs_reg <= en_thrs;
            in_addr <= '0;
            in_remaining <= image_height * image_width;
            total_pixels <= image_height * image_width;
            pt_rst_n <= 1'b0;
          end

          started_r  <= 1'b0;
          pending_r  <= 1'b0;
          all_issued <= 1'b0;
        end
        ISSUE: begin
          pt_rst_n <= 1'b1;

          // Done Condition: when row target reached and no reads are ongoing
          if (all_issued && started_r == 1'b0) begin
            input_state <= DONE;
          end else if (!started_r) begin
            // Calculate starting address for AXI Read
            r_offset_bus <= in_addr;

            // Calculate burst count for AXI Read
            r_count_bus  <= TRANSACTION_WIDTH'(in_burst_beats - 1);
            in_addr      <= in_addr + (AXI_DATA_WIDTH'(in_burst_beats) << 2);
            in_remaining <= in_remaining - in_burst_beats;
            all_issued   <= (in_remaining == in_burst_beats);

            // Initiate started and pending flag:
            // started_r is for status of AXI Read, and pending_r is for pulsing AXI read start
            started_r    <= 1'b1;
            pending_r    <= 1'b1;
          end else begin
            // One-shot pending_r to signal AXI Read start
            pending_r <= 1'b0;
          end

          // When AXI Read is finished, reset started_r
          if (r_done && started_r) begin
            started_r <= 1'b0;
          end
        end
        DONE: begin
          // Wait for both state diagrams to reach DONE state
          // Signals a pulse for interrupt for application
          if (output_state == DONE) begin
            input_state <= IDLE;
          end
        end
        default: begin
          input_state <= IDLE;
        end
      endcase
    end
  end

  // Output State Machine
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      output_state <= IDLE;
      out_addr <= '0;
      out_remaining <= '0;
      started_w <= 1'b0;
      pending_w <= 1'b0;
      all_collected <= 1'b0;
    end else begin
      case (output_state)
        IDLE: begin
          // Wait for input state machine to enter COLLECT
          if (input_state == ISSUE) begin
            output_state <= COLLECT;
            out_addr <= AXI_DATA_WIDTH'(1) << IMAGE_OFFSET;
            out_remaining <= total_pixels;
          end

          started_w <= 1'b0;
          pending_w <= 1'b0;
          all_collected <= 1'b0;
        end
        COLLECT: begin
          // Done Condition
          if (all_collected && !started_w) begin
            output_state <= DONE;
          end else if (!started_w) begin
            // Calculate starting address for AXI Write (offset by IMAGE_OFFSET)
            w_offset_bus  <= out_addr;

            // Calculate burst count for AXI Write
            w_count_bus   <= TRANSACTION_WIDTH'(out_burst_beats - 1);
            out_addr      <= out_addr + (AXI_DATA_WIDTH'(out_burst_beats) << 2);
            out_remaining <= out_remaining - out_burst_beats;
            all_collected <= (out_remaining == out_burst_beats);

            // Initiate started and pending flag:
            // started_w is for status of AXI Write, and pending_w is for pulsing AXI Write start
            started_w     <= 1'b1;
            pending_w     <= 1'b1;

          end else begin
            // One-shot pending_w to signal AXI Write start
            pending_w <= 1'b0;
          end

          // When AXI Write is finished, reset started_w
          if (w_done && started_w) begin
            started_w <= 1'b0;
          end
        end
        DONE: begin
          // Wait for both state diagrams to reach DONE state
          // Signals a pulse for interrupt for application
          if (input_state == DONE) begin
            output_state <= IDLE;
          end
        end
        default: begin
          output_state <= IDLE;
        end
      endcase
    end
  end

endmodule : transform_ctrl
