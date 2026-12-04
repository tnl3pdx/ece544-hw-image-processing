`timescale 1ns/1ps

module tb_hip_slave_driver;

  // Clock and reset
  reg clk = 0;
  reg rstn = 0;
  always #5 clk = ~clk;   // 100 MHz

  // AXI-Lite signals (driven by the testbench as the master)
  reg  [5:0]  awaddr = 0;
  reg  [2:0]  awprot = 0;
  reg         awvalid = 0;
  wire        awready;
  reg  [31:0] wdata = 0;
  reg  [3:0]  wstrb = 4'hF;
  reg         wvalid = 0;
  wire        wready;
  wire [1:0]  bresp;
  wire        bvalid;
  reg         bready = 1;
  reg  [5:0]  araddr = 0;
  reg  [2:0]  arprot = 0;
  reg         arvalid = 0;
  wire        arready;
  wire [31:0] rdata;
  wire [1:0]  rresp;
  wire        rvalid;
  reg         rready = 1;

  // Core side (stubbed: the test drives busy/done itself)
  reg         core_busy = 0;
  reg         core_done = 0;
  reg         core_error = 0;
  wire        start_pulse, soft_reset, irq;
  wire [2:0]  algorithm;
  wire [7:0]  threshold;
  wire [23:0] rgb;
  wire [31:0] img_width, img_height;
  wire [3:0]  kernel_size;
  wire [15:0] kernel_scale;      // ours: CHANGED, KSCALE is 16 bits signed
  wire [8*25-1:0] kernel_flat;

  integer fails = 0;

  // DUT: the slave alone
  hip_transform_ctrl_slave_lite_v1_0_S00_AXI #(
    .C_S_AXI_DATA_WIDTH(32),
    .C_S_AXI_ADDR_WIDTH(6)
  ) dut (
    .S_AXI_ACLK(clk), .S_AXI_ARESETN(rstn),
    .S_AXI_AWADDR(awaddr), .S_AXI_AWPROT(awprot), .S_AXI_AWVALID(awvalid), .S_AXI_AWREADY(awready),
    .S_AXI_WDATA(wdata), .S_AXI_WSTRB(wstrb), .S_AXI_WVALID(wvalid), .S_AXI_WREADY(wready),
    .S_AXI_BRESP(bresp), .S_AXI_BVALID(bvalid), .S_AXI_BREADY(bready),
    .S_AXI_ARADDR(araddr), .S_AXI_ARPROT(arprot), .S_AXI_ARVALID(arvalid), .S_AXI_ARREADY(arready),
    .S_AXI_RDATA(rdata), .S_AXI_RRESP(rresp), .S_AXI_RVALID(rvalid), .S_AXI_RREADY(rready),
    .core_busy(core_busy), .core_done(core_done), .core_error(core_error),
    .start_pulse(start_pulse), .soft_reset(soft_reset),
    .algorithm(algorithm), .threshold(threshold), .rgb(rgb),
    .img_width(img_width), .img_height(img_height),
    .kernel_size(kernel_size), .kernel_scale(kernel_scale),
    .kernel_flat(kernel_flat), .irq(irq)
  );

  // Simple AXI-Lite write
  task axi_write(input [5:0] a, input [31:0] d);
    begin
      @(posedge clk);
      awaddr <= a; awvalid <= 1;
      wdata  <= d; wstrb <= 4'hF; wvalid <= 1;
      wait (awready && wready);
      @(posedge clk);
      awvalid <= 0; wvalid <= 0;
      wait (bvalid);
      @(posedge clk);
    end
  endtask

  // Simple AXI-Lite read
  task axi_read(input [5:0] a, output [31:0] d);
    begin
      @(posedge clk);
      araddr <= a; arvalid <= 1;
      wait (arready);
      @(posedge clk);
      arvalid <= 0;
      wait (rvalid);
      d = rdata;
      @(posedge clk);
    end
  endtask

  task check(input [255:0] name, input [31:0] got, input [31:0] exp);
    begin
      if (got === exp) $display("PASS %0s got=%h", name, got);
      else begin
        $display("FAIL %0s got=%h exp=%h", name, got, exp);
        fails = fails + 1;
      end
    end
  endtask

  reg [31:0] r;

  initial begin
    // Reset
    #50 rstn = 1;
    #20;

    // ALGORITHM = 2 (threshold) at CTRL bits 4:2
    axi_write(6'h00, 32'h0000_0008);
    axi_read(6'h00, r);
    check("CTRL algorithm", algorithm, 3'd2);

    // START read-back must be 0
    axi_write(6'h00, 32'h0000_0009);   // START + algorithm 2
    axi_read(6'h00, r);
    check("START read-back", r[1:0], 2'b00);

    // THRESHOLD, RGB, WIDTH, HEIGHT
    axi_write(6'h04, 32'h0000_0080);
    check("threshold out", threshold, 8'h80);
    axi_write(6'h08, 32'h0A141E);      // R=0x1E, G=0x14, B=0x0A
    check("rgb out", rgb, 24'h0A141E);
    axi_write(6'h10, 32'd640);
    check("width out", img_width, 32'd640);
    axi_write(6'h14, 32'd480);
    check("height out", img_height, 32'd480);

    // KSIZE
    axi_write(6'h18, 32'd3);
    check("ksize out", kernel_size, 4'd3);

    // KSCALE: signed 16-bit. Write, then check the port and the read-back.
    axi_write(6'h1C, 32'h00007FFF);    // positive maximum
    check("kscale max out", kernel_scale, 16'h7FFF);
    axi_read(6'h1C, r);
    check("kscale max readback", r, 32'h00007FFF);

    axi_write(6'h1C, 32'h0000FFFF);    // -1 in 16 bits
    check("kscale -1 out", kernel_scale, 16'hFFFF);
    axi_read(6'h1C, r);
    check("kscale -1 readback", r, 32'h0000FFFF);

    // Kernel: write 9 coefficients via KIDX/KDATA, then read back index 0
    axi_write(6'h20, 32'd0);
    axi_write(6'h24, 32'hFF);          // -1 at index 0
    axi_write(6'h20, 32'd0);
    axi_read(6'h24, r);
    check("kdata[0] readback", r, 32'hFFFF_FFFF);
    check("kernel_flat[7:0]", kernel_flat[7:0], 8'hFF);

    // IRQ: core_done sets it, write 1 to 0x30 clears it
    @(posedge clk); core_done <= 1; @(posedge clk); core_done <= 0; @(posedge clk);
    axi_read(6'h30, r);
    check("irq set", r[0], 1'b1);
    axi_write(6'h30, 32'd1);
    axi_read(6'h30, r);
    check("irq cleared", r[0], 1'b0);

    // START ignored while busy
    core_busy = 1;
    axi_write(6'h00, 32'd1);
    @(posedge clk);
    check("start while busy", start_pulse, 1'b0);
    core_busy = 0;

    $display("DONE, fails=%0d", fails);
    $finish;
  end

  // Watchdog
  initial begin
    #200000 $display("TIMEOUT"); $finish;
  end

endmodule