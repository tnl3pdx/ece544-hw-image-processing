`timescale 1 ns / 1 ps

// Hierarchy:
//   tb_top
//     dut                       : hip_axi_bd (BD wrapper)
//       hip_transform_ctrl_0    : BD IP wrapper (generated)
//         inst                  : hip_transform_ctrl (top wrapper, M00_AXI master)
//           tc_inst             : transform_ctrl (controller under test)
//       axi_vip_0.inst.IF       : AXI VIP slave (memory model at 0x4000_0000)
`define TOP dut.hip_transform_ctrl_0
`define TC dut.hip_transform_ctrl_0.inst.tc_inst

import hip_axi_bd_axi_vip_0_0_pkg::*;

module tb_top ();

  // ---------------------------------------------------------------------------
  // Address map (matches hip_transform_ctrl defaults, 1920x1080)
  // ---------------------------------------------------------------------------
  localparam logic [31:0] AXI_BASE = 32'h4000_0000;  // C_M00_AXI_TARGET_SLAVE_BASE_ADDR
  localparam int IMAGE_OFFSET = 24;  // 11 + 11 + 2
  localparam logic [31:0] IN_BASE = AXI_BASE;  // input offset 0
  localparam logic [31:0] OUT_BASE = AXI_BASE + (32'd1 << IMAGE_OFFSET);
  localparam logic [31:0] SENTINEL = 32'hDEAD_BEEF;  // never equals a golden word

  // Greyscale weights: {B, G, R}, R is LSB. Luma-like (77, 150, 29), sum = 256.
  localparam logic [23:0] W_LUMA = {8'd29, 8'd150, 8'd77};
  localparam logic [23:0] W_SAT = 24'hFF_FF_FF;  // forces clamp to 255

  // ---------------------------------------------------------------------------
  // Clock, reset, DUT
  // ---------------------------------------------------------------------------
  logic clk = 1'b0;
  logic rst = 1'b0;

  always #5 clk = ~clk;

  hip_axi_bd dut (
      .clk_100MHz (clk),
      .reset_rtl_0(rst)
  );

  // ---------------------------------------------------------------------------
  // AXI VIP slave (memory model)
  // ---------------------------------------------------------------------------
  hip_axi_bd_axi_vip_0_0_slv_mem_t slv_agent;

  // ---------------------------------------------------------------------------
  // Test state
  // ---------------------------------------------------------------------------
  logic [31:0] in_img[];  // input pixel words, 24-bit RGB in [23:0]
  int pass_cnt = 0;
  int fail_cnt = 0;

  // ---------------------------------------------------------------------------
  // Golden model (mirrors pt_op_transform.sv)
  //   en_gs = 0 : passthrough, en_thrs ignored
  //   en_gs = 1 : sum = R*w[7:0] + G*w[15:8] + B*w[23:16]
  //               clamped = (sum >= 65536) ? 255 : sum[15:8]
  //               en_thrs ? (clamped > thrs ? FF : 00) replicated : {c,c,c}
  // ---------------------------------------------------------------------------
  function automatic logic [31:0] golden_pixel(input logic [31:0] pix, input bit gs, input bit thr,
                                               input logic [23:0] scale, input logic [7:0] thrs);
    logic [7:0] r, g, b, c, t;
    int unsigned sum;

    if (!gs) begin
      return {8'h00, pix[23:0]};
    end

    r   = pix[7:0];
    g   = pix[15:8];
    b   = pix[23:16];
    sum = r * scale[7:0] + g * scale[15:8] + b * scale[23:16];
    c   = (sum >= 65536) ? 8'hFF : sum[15:8];

    if (thr) begin
      t = (c > thrs) ? 8'hFF : 8'h00;
      return {8'h00, t, t, t};
    end

    return {8'h00, c, c, c};
  endfunction

  // ---------------------------------------------------------------------------
  // Control: force the (undriven in the wrapper) controller inputs
  // ---------------------------------------------------------------------------
  task automatic force_defaults();
    force `TC.start_transform = 1'b0;
    force `TC.en_gs = 1'b0;
    force `TC.en_thrs = 1'b0;
    force `TC.image_width = '0;
    force `TC.image_height = '0;
    force `TC.gs_scaling = '0;
    force `TC.thrs_setpoint = '0;
  endtask

  // Static: force targets cannot take automatic task arguments
  task drive_config(input int width, input int height, input bit gs, input bit thr,
                    input logic [23:0] scale, input logic [7:0] thrs);
    force `TC.image_width = 11'(width);
    force `TC.image_height = 11'(height);
    force `TC.en_gs = gs;
    force `TC.en_thrs = thr;
    force `TC.gs_scaling = scale;
    force `TC.thrs_setpoint = thrs;
  endtask

  // One-cycle start pulse (controller edge-detects start_transform)
  task automatic pulse_start();
    @(negedge clk);
    force `TC.start_transform = 1'b1;
    @(negedge clk);
    force `TC.start_transform = 1'b0;
  endtask

  // Wait for transform_busy to assert, then deassert, with watchdog
  task automatic wait_done(input int npix, output bit ok);
    int cyc;
    int timeout;

    ok = 1'b0;
    timeout = 2000 + 50 * npix;

    cyc = 0;
    while (`TC.transform_busy !== 1'b1 && cyc < 50) begin
      @(posedge clk);
      cyc++;
    end
    if (`TC.transform_busy !== 1'b1) begin
      $display("    ERROR: transform did not start (transform_busy stayed low)");
      return;
    end

    cyc = 0;
    while (`TC.transform_busy !== 1'b0 && cyc < timeout) begin
      @(posedge clk);
      cyc++;
    end
    if (`TC.transform_busy !== 1'b0) begin
      $display("    ERROR: watchdog timeout after %0d cycles", timeout);
      return;
    end

    // Let the final AXI write response settle
    repeat (10) @(posedge clk);
    ok = 1'b1;
  endtask

  // ---------------------------------------------------------------------------
  // VIP memory: preload input, sentinel-fill output
  // ---------------------------------------------------------------------------
  task automatic prefill(input int npix);
    for (int i = 0; i < npix; i++) begin
      slv_agent.mem_model.backdoor_memory_write_4byte(IN_BASE + 32'(4 * i), in_img[i], 4'hF);
      slv_agent.mem_model.backdoor_memory_write_4byte(OUT_BASE + 32'(4 * i), SENTINEL, 4'hF);
    end
  endtask

  task automatic gen_input(input int npix);
    in_img = new[npix];
    foreach (in_img[i]) begin
      in_img[i] = $urandom() & 32'h00FF_FFFF;
    end
  endtask

  // Compare VIP output memory against golden model
  task automatic check_output(input int npix, input bit gs, input bit thr, input logic [23:0] scale,
                              input logic [7:0] thrs, output int errs);
    logic [31:0] got;
    logic [31:0] exp_w;
    int shown;

    errs  = 0;
    shown = 0;
    for (int i = 0; i < npix; i++) begin
      got   = slv_agent.mem_model.backdoor_memory_read_4byte(OUT_BASE + 32'(4 * i));
      exp_w = golden_pixel(in_img[i], gs, thr, scale, thrs);
      if (got !== exp_w) begin
        errs++;
        if (shown < 8) begin
          $display("    MISMATCH px[%0d] in=0x%08h exp=0x%08h got=0x%08h", i, in_img[i], exp_w,
                   got);
          shown++;
        end
      end
    end
  endtask

  // ---------------------------------------------------------------------------
  // Test tasks
  // ---------------------------------------------------------------------------
  task automatic check_idle(input string when);
    if (`TC.transform_busy !== 1'b0 ||
        `TOP.m00_axi_awvalid !== 1'b0 ||
        `TOP.m00_axi_arvalid !== 1'b0 ||
        `TOP.m00_axi_wvalid !== 1'b0) begin
      $display("[FAIL] idle check %s: busy=%b awvalid=%b arvalid=%b wvalid=%b", when,
               `TC.transform_busy, `TOP.m00_axi_awvalid, `TOP.m00_axi_arvalid, `TOP.m00_axi_wvalid);
      fail_cnt++;
    end else begin
      $display("[PASS] idle check %s", when);
      pass_cnt++;
    end
  endtask

  // Zero width or height: no transform must start
  task automatic zero_size_test(input int width, input int height);
    bit seen_busy;

    seen_busy = 1'b0;
    $display("[TEST] zero-size guard %0dx%0d (no transform expected)", width, height);
    drive_config(width, height, 1'b0, 1'b0, '0, '0);
    pulse_start();
    repeat (100) begin
      @(posedge clk);
      if (`TC.transform_busy === 1'b1) seen_busy = 1'b1;
    end

    if (seen_busy) begin
      $display("[FAIL] zero-size guard %0dx%0d : transform started", width, height);
      fail_cnt++;
    end else begin
      $display("[PASS] zero-size guard %0dx%0d", width, height);
      pass_cnt++;
    end
  endtask

  task automatic run_case(input string name, input int width, input int height, input bit gs,
                          input bit thr, input logic [23:0] scale, input logic [7:0] thrs);
    int npix;
    int errs;
    bit ok;

    npix = width * height;
    gen_input(npix);

    $display("[TEST] %s : %0dx%0d gs=%0d thrs_en=%0d scale=0x%06h thrs=%0d", name, width, height,
             gs, thr, scale, thrs);

    prefill(npix);
    drive_config(width, height, gs, thr, scale, thrs);
    pulse_start();
    wait_done(npix, ok);

    if (!ok) begin
      $display("[FAIL] %s", name);
      fail_cnt++;
      return;
    end

    check_output(npix, gs, thr, scale, thrs, errs);
    if (errs == 0) begin
      $display("[PASS] %s", name);
      pass_cnt++;
    end else begin
      $display("[FAIL] %s : %0d mismatches", name, errs);
      fail_cnt++;
    end
  endtask

  // start_transform held high through the whole transform: exactly one transform
  task automatic held_start_test(input int width, input int height);
    int npix;
    int errs;
    bit ok;
    bit retrig;

    npix   = width * height;
    retrig = 1'b0;
    gen_input(npix);

    $display("[TEST] held start_transform (single transform expected) %0dx%0d", width, height);

    prefill(npix);
    drive_config(width, height, 1'b1, 1'b0, W_LUMA, 8'd0);
    force `TC.start_transform = 1'b1;

    wait_done(npix, ok);

    // Keep start high after completion; busy must not re-trigger
    repeat (50) begin
      @(posedge clk);
      if (`TC.transform_busy === 1'b1) retrig = 1'b1;
    end
    force `TC.start_transform = 1'b0;

    if (!ok || retrig) begin
      $display("[FAIL] held start : done=%0d retrigger=%0d", ok, retrig);
      fail_cnt++;
      return;
    end

    check_output(npix, 1'b1, 1'b0, W_LUMA, 8'd0, errs);
    if (errs == 0) begin
      $display("[PASS] held start");
      pass_cnt++;
    end else begin
      $display("[FAIL] held start : %0d mismatches", errs);
      fail_cnt++;
    end
  endtask

  // ---------------------------------------------------------------------------
  // Main sequence
  // ---------------------------------------------------------------------------
  initial begin
    force_defaults();

    // Start AXI Slave VIP
    slv_agent = new("AXI Slave Agent", dut.axi_vip_0.inst.IF);
    slv_agent.start_slave();

    // Reset
    rst = 1'b1;
    repeat (5) @(posedge clk);
    rst = 1'b0;
    wait (`TOP.axi_aresetn === 1'b1);
    repeat (5) @(posedge clk);

    check_idle("after reset");

    // Guards
    zero_size_test(0, 5);
    zero_size_test(5, 0);

    // Passthrough (en_gs = 0)
    run_case("passthrough 1x1", 1, 1, 0, 0, '0, '0);
    run_case("passthrough 16x1", 16, 1, 0, 0, '0, '0);
    run_case("passthrough 17x3", 17, 3, 0, 0, '0, '0);
    run_case("passthrough 256x1", 256, 1, 0, 0, '0, '0);
    run_case("passthrough 257x1", 257, 1, 0, 0, '0, '0);
    run_case("passthrough 1000x2 (multi-row)", 1000, 2, 0, 0, '0, '0);
    run_case("passthrough, thrs ignored when gs off", 17, 3, 0, 1, '0, 8'h80);

    // Greyscale (en_gs = 1, en_thrs = 0)
    run_case("greyscale luma 1x1", 1, 1, 1, 0, W_LUMA, 8'd0);
    run_case("greyscale luma 16x1", 16, 1, 1, 0, W_LUMA, 8'd0);
    run_case("greyscale luma 17x3", 17, 3, 1, 0, W_LUMA, 8'd0);
    run_case("greyscale luma 256x1", 256, 1, 1, 0, W_LUMA, 8'd0);
    run_case("greyscale luma 257x1", 257, 1, 1, 0, W_LUMA, 8'd0);
    run_case("greyscale luma 1000x2", 1000, 2, 1, 0, W_LUMA, 8'd0);
    run_case("greyscale luma 160x120", 160, 120, 1, 0, W_LUMA, 8'd0);
    run_case("greyscale saturate (clamp) 17x3", 17, 3, 1, 0, W_SAT, 8'd0);
    run_case("greyscale zero weights 17x3", 17, 3, 1, 0, '0, 8'd0);

    // Threshold (en_gs = 1, en_thrs = 1)
    run_case("threshold 0 17x3", 17, 3, 1, 1, W_LUMA, 8'd0);
    run_case("threshold 127 17x3", 17, 3, 1, 1, W_LUMA, 8'd127);
    run_case("threshold 255 17x3", 17, 3, 1, 1, W_LUMA, 8'd255);
    run_case("threshold 128 1000x2", 1000, 2, 1, 1, W_LUMA, 8'd128);

    // Held start_transform
    held_start_test(17, 3);

    // Back-to-back with config change (no reset in between)
    run_case("back-to-back passthrough 16x1", 16, 1, 0, 0, '0, '0);
    run_case("back-to-back threshold 16x1", 16, 1, 1, 1, W_LUMA, 8'd100);

    check_idle("after all tests");

    $display("==== %0d passed, %0d failed ====", pass_cnt, fail_cnt);
    $finish;
  end

  // Global watchdog
  initial begin
    #100_000_000;
    $display("[FAIL] global simulation timeout");
    $finish;
  end

endmodule

