`timescale 1ns / 1ps

module execution_unit_stall_TB;
  localparam int COLOR_BITS = 8;
  localparam int DATA_WIDTH = 3 * COLOR_BITS;
  localparam int KERNEL_SIZE = 3;
  localparam int ARR_LEN = KERNEL_SIZE * KERNEL_SIZE;
  localparam int NUM_PIXELS = 12;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic stall;
  logic data_in_valid = 1'b0;
  logic data_out_valid;
  logic en_conv = 1'b1;
  logic en_sobel = 1'b0;
  logic [DATA_WIDTH-1:0] data_in = '0;
  logic [DATA_WIDTH-1:0] data_out;
  logic [10:0] image_width = NUM_PIXELS;
  logic [9:0] image_height = 1;
  logic signed [COLOR_BITS-1:0] kernel[ARR_LEN-1:0];
  logic signed [15:0] scaling_factor = '0;
  logic out_ready = 1'b1;
  logic stall_injected = 1'b0;
  logic was_stalled = 1'b0;
  logic [DATA_WIDTH-1:0] stalled_data;
  int stall_cycles = 0;
  int output_count = 0;
  int watchdog = 0;

  always #5 clk = ~clk;

  assign stall = data_out_valid && !out_ready;

  execution_unit #(
      .DATA_WIDTH(DATA_WIDTH),
      .COLOR_BITS(COLOR_BITS),
      .KERNEL_SIZE(KERNEL_SIZE),
      .SCALING_BITS(16),
      .IMAGE_WIDTH_BITS(11),
      .IMAGE_HEIGHT_BITS(10)
  ) dut (
      .clk(clk),
      .rst_n(rst_n),
      .stall(stall),
      .data_in_valid(data_in_valid),
      .data_out_valid(data_out_valid),
      .en_conv(en_conv),
      .en_sobel(en_sobel),
      .data_in(data_in),
      .data_out(data_out),
      .image_width(image_width),
      .image_height(image_height),
      .kernel(kernel),
      .scaling_factor(scaling_factor)
  );

  always @(negedge clk) begin
    if (!rst_n) begin
      out_ready = 1'b1;
      stall_cycles = 0;
    end else if (!stall_injected && data_out_valid) begin
      out_ready = 1'b0;
      stall_injected = 1'b1;
      stall_cycles = 0;
    end else if (!out_ready) begin
      stall_cycles++;
      if (stall_cycles == 3) begin
        out_ready = 1'b1;
      end
    end
  end

  always @(posedge clk) begin
    if (rst_n) begin
      if (stall) begin
        if (!was_stalled) begin
          stalled_data = data_out;
        end else if (data_out !== stalled_data) begin
          $fatal(1, "output data changed during stall");
        end
        if (!data_out_valid) begin
          $fatal(1, "output valid dropped during stall");
        end
        was_stalled = 1'b1;
      end else begin
        was_stalled = 1'b0;
      end

      if (data_out_valid && out_ready) begin
        if (data_out !== {8'(output_count * 7 + 3), 8'(output_count * 7 + 3),
              8'(output_count * 7 + 3)}) begin
          $fatal(1, "output[%0d] mismatch: got 0x%06h", output_count, data_out);
        end
        output_count++;
      end
    end
  end

  task automatic send_pixel(input int pixel_index);
    logic [7:0] red;
    begin
      red = 8'(pixel_index * 7 + 3);
      @(negedge clk);
      data_in = {8'hC3, 8'h5A, red};
      data_in_valid = 1'b1;
      do begin
        @(posedge clk);
      end while (stall);
    end
  endtask

  initial begin
    for (int i = 0; i < ARR_LEN; i++) begin
      kernel[i] = '0;
    end
    kernel[0] = 1;

    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int pixel = 0; pixel < NUM_PIXELS; pixel++) begin
      send_pixel(pixel);
    end
    @(negedge clk);
    data_in_valid = 1'b0;

    while (output_count < NUM_PIXELS && watchdog < 500) begin
      @(posedge clk);
      watchdog++;
    end

    if (output_count != NUM_PIXELS) begin
      $fatal(1, "expected %0d outputs, observed %0d", NUM_PIXELS, output_count);
    end
    if (!stall_injected || stall_cycles < 3) begin
      $fatal(1, "expected a three-cycle output stall");
    end

    $display("PASS: %0d outputs, output remained stable during stall", output_count);
    $finish;
  end
endmodule
