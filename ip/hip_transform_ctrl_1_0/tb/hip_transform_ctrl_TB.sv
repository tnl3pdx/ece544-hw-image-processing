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

  // Execution-stage configuration (forced into the controller by drive_config)
  bit eu_conv = 1'b0;  // en_conv: custom convolution (has priority over en_sobel)
  bit eu_sobel = 1'b0;  // en_sobel: Sobel gradient + magnitude
  logic signed [15:0] eu_scale = '0;  // scaling_factor: divide by (1+sf) if sf>=0, else by sf
  logic signed [7:0] eu_kernel[8:0] = '{default: '0};  // custom kernel taps

  // ---------------------------------------------------------------------------
  // Golden model
  //   Point stage (pt_op_transform.sv):
  //     en_gs = 0 : passthrough, en_thrs ignored
  //     en_gs = 1 : sum = R*w[7:0] + G*w[15:8] + B*w[23:16]
  //                 clamped = (sum >= 65536) ? 255 : sum[15:8]
  //                 en_thrs ? (clamped > thrs ? FF : 00) replicated : {c,c,c}
  //   Execution stage (execution_unit.sv), per channel on the point output:
  //     en_conv  : clamp(scale(v * sum(K)))                  ABS_OUTPUT = 0
  //     en_sobel : alpha-max+beta-min(|scale(v*GX)|, |scale(v*GY)|)
  //     neither  : bypass
  //   Window placeholder: sliding_window_2d is not wired yet, so every tap of the
  //   window equals the center channel value. Tap sums are therefore v * sum(taps).
  //   Update the sum helpers when the real 2D window is added.
  // ---------------------------------------------------------------------------
  localparam int TAPS = 9;
  localparam int SOBEL_GX[TAPS] = '{-1, 0, 1, -2, 0, 2, -1, 0, 1};
  localparam int SOBEL_GY[TAPS] = '{-1, -2, -1, 0, 0, 0, 1, 2, 1};

  function automatic int sum_eu_kernel();
    int s;
    s = 0;
    for (int i = 0; i < TAPS; i++) s += int'(eu_kernel[i]);
    return s;
  endfunction

  function automatic int sum_taps(input int k[TAPS]);
    int s;
    s = 0;
    for (int i = 0; i < TAPS; i++) s += k[i];
    return s;
  endfunction

  // Same as convolution_unit: divide by (1+sf) or sf, optional abs, clamp to 8 bits
  function automatic int scale_clamp(input int acc, input int sf, input bit abs_out);
    int s;
    s = (sf >= 0) ? acc / (1 + sf) : acc / sf;
    if (abs_out && s < 0) s = -s;
    if (s < 0) return 0;
    if (s > 255) return 255;
    return s;
  endfunction

  // Same as magnitude_unit: max + min*3/8, saturated to 8 bits
  function automatic int alpha_beta(input int gx, input int gy);
    int mx, mn, t;
    mx = (gx > gy) ? gx : gy;
    mn = (gx > gy) ? gy : gx;
    t  = mx + (mn >> 2) + (mn >> 3);
    return (t > 255) ? 255 : t;
  endfunction

  function automatic logic [23:0] golden_pt(input logic [23:0] pix, input bit gs, input bit thr,
                                            input logic [23:0] scale, input logic [7:0] thrs);
    logic [7:0] r, g, b, c, t;
    int unsigned sum;

    if (!gs) return pix;

    r   = pix[7:0];
    g   = pix[15:8];
    b   = pix[23:16];
    sum = r * scale[7:0] + g * scale[15:8] + b * scale[23:16];
    c   = (sum >= 65536) ? 8'hFF : sum[15:8];

    if (thr) begin
      t = (c > thrs) ? 8'hFF : 8'h00;
      return {t, t, t};
    end

    return {c, c, c};
  endfunction

  // Full pipeline golden: point stage followed by the execution stage
  function automatic logic [31:0] golden_pixel(input logic [31:0] pix, input bit gs, input bit thr,
                                               input logic [23:0] scale, input logic [7:0] thrs);
    logic [23:0] pt;
    int v[3];
    int o[3];
    int gx, gy;

    pt = golden_pt(pix[23:0], gs, thr, scale, thrs);
    for (int ch = 0; ch < 3; ch++) begin
      v[ch] = int'(pt[ch*8+:8]);
      if (eu_conv) begin
        o[ch] = scale_clamp(v[ch] * sum_eu_kernel(), int'(eu_scale), 1'b0);
      end else if (eu_sobel) begin
        gx    = scale_clamp(v[ch] * sum_taps(SOBEL_GX), int'(eu_scale), 1'b1);
        gy    = scale_clamp(v[ch] * sum_taps(SOBEL_GY), int'(eu_scale), 1'b1);
        o[ch] = alpha_beta(gx, gy);
      end else begin
        o[ch] = v[ch];
      end
    end
    return {8'h00, 8'(o[2]), 8'(o[1]), 8'(o[0])};
  endfunction

  // ---------------------------------------------------------------------------
  // Golden model
  //   Point stage (pt_op_transform.sv):
  //     en_gs = 0 : passthrough, en_thrs ignored
  //     en_gs = 1 : sum = R*w[7:0] + G*w[15:8] + B*w[23:16]
  //                 clamped = (sum >= 65536) ? 255 : sum[15:8]
  //                 en_thrs ? (clamped > thrs ? FF : 00) replicated : {c,c,c}
  //   Execution stage (execution_unit.sv), per channel on the point output:
  //     en_conv  : clamp(scale(v * sum(K)))                  ABS_OUTPUT = 0
  //     en_sobel : alpha-max+beta-min(|scale(v*GX)|, |scale(v*GY)|)
  //     neither  : bypass
  //   Window placeholder: sliding_window_2d is not wired yet, so every tap of the
  //   window equals the center channel value. Tap sums are therefore v * sum(taps).
  //   Update the sum helpers when the real 2D window is added.
  // ---------------------------------------------------------------------------
  localparam int TAPS = 9;
  localparam int SOBEL_GX[TAPS] = '{-1, 0, 1, -2, 0, 2, -1, 0, 1};
  localparam int SOBEL_GY[TAPS] = '{-1, -2, -1, 0, 0, 0, 1, 2, 1};

  function automatic int sum_eu_kernel();
    int s;
    s = 0;
    for (int i = 0; i < TAPS; i++) s += int'(eu_kernel[i]);
    return s;
  endfunction

  function automatic int sum_taps(input int k[TAPS]);
    int s;
    s = 0;
    for (int i = 0; i < TAPS; i++) s += k[i];
    return s;
  endfunction

  // Same as convolution_unit: divide by (1+sf) or sf, optional abs, clamp to 8 bits
  function automatic int scale_clamp(input int acc, input int sf, input bit abs_out);
    int s;
    s = (sf >= 0) ? acc / (1 + sf) : acc / sf;
    if (abs_out && s < 0) s = -s;
    if (s < 0) return 0;
    if (s > 255) return 255;
    return s;
  endfunction

  // Same as magnitude_unit: max + min*3/8, saturated to 8 bits
  function automatic int alpha_beta(input int gx, input int gy);
    int mx, mn, t;
    mx = (gx > gy) ? gx : gy;
    mn = (gx > gy) ? gy : gx;
    t  = mx + (mn >> 2) + (mn >> 3);
    return (t > 255) ? 255 : t;
  endfunction

  function automatic logic [23:0] golden_pt(input logic [23:0] pix, input bit gs, input bit thr,
                                            input logic [23:0] scale, input logic [7:0] thrs);
    logic [7:0] r, g, b, c, t;
    int unsigned sum;

    if (!gs) return pix;

    r   = pix[7:0];
    g   = pix[15:8];
    b   = pix[23:16];
    sum = r * scale[7:0] + g * scale[15:8] + b * scale[23:16];
    c   = (sum >= 65536) ? 8'hFF : sum[15:8];

    if (thr) begin
      t = (c > thrs) ? 8'hFF : 8'h00;
      return {t, t, t};
    end

    return {c, c, c};
  endfunction

  // Full pipeline golden: point stage followed by the execution stage
  function automatic logic [31:0] golden_pixel(input logic [31:0] pix, input bit gs, input bit thr,
                                               input logic [23:0] scale, input logic [7:0] thrs);
    logic [23:0] pt;
    int v[3];
    int o[3];
    int gx, gy;

    pt = golden_pt(pix[23:0], gs, thr, scale, thrs);
    for (int ch = 0; ch < 3; ch++) begin
      v[ch] = int'(pt[ch*8+:8]);
      if (eu_conv) begin
        o[ch] = scale_clamp(v[ch] * sum_eu_kernel(), int'(eu_scale), 1'b0);
      end else if (eu_sobel) begin
        gx    = scale_clamp(v[ch] * sum_taps(SOBEL_GX), int'(eu_scale), 1'b1);
        gy    = scale_clamp(v[ch] * sum_taps(SOBEL_GY), int'(eu_scale), 1'b1);
        o[ch] = alpha_beta(gx, gy);
      end else begin
        o[ch] = v[ch];
      end
    end

    return {8'h00, 8'(o[2]), 8'(o[1]), 8'(o[0])};
  endfunction

  // ---------------------------------------------------------------------------
  // Control: force the (undriven in the wrapper) controller inputs
  // ---------------------------------------------------------------------------
  task automatic force_defaults();
    force `TC.start_transform = 1'b0;
    force `TC.en_gs = 1'b0;
    force `TC.en_thrs = 1'b0;
    force `TC.en_conv = 1'b0;
    force `TC.en_sobel = 1'b0;
    force `TC.scaling_factor = '0;
    force `TC.image_width = '0;
    force `TC.image_height = '0;
    force `TC.gs_scaling = '0;
    force `TC.thrs_setpoint = '0;
  endtask

  // Static: force targets cannot take automatic task arguments
  // Pack eu_kernel taps into the flat kernel port: tap i at bits [i*8 +: 8]
  function automatic logic [TAPS*8-1:0] pack_eu_kernel();
    logic [TAPS*8-1:0] p;
    for (int i = 0; i < TAPS; i++) p[i*8+:8] = eu_kernel[i];
    return p;
  endfunction

  task drive_config(input int width, input int height, input bit gs, input bit thr,
                    input logic [23:0] scale, input logic [7:0] thrs);
    force `TC.image_width = 11'(width);
    force `TC.image_height = 11'(height);
    force `TC.en_gs = gs;
    force `TC.en_thrs = thr;
    force `TC.gs_scaling = scale;
    force `TC.thrs_setpoint = thrs;
    // Execution-stage inputs. Forced directly on the transform_ctrl instance.
    force `TC.en_conv = eu_conv;
    force `TC.en_sobel = eu_sobel;
    force `TC.scaling_factor = eu_scale;
    force `TC.kernel = pack_eu_kernel();
  endtask

  task automatic set_eu(input bit conv, input bit sobel, input logic signed [15:0] sf);
    eu_conv  = conv;
    eu_sobel = sobel;
    eu_scale = sf;
  endtask

  // Kernel presets (tap order does not matter under the placeholder window)
  task automatic set_kernel(input int id);
    case (id)
      0: eu_kernel = '{default: 8'sd1};  // sum = 9
      1: eu_kernel = '{default: -8'sd1};  // sum = -9
      2:
      eu_kernel = '{8'sd2, -8'sd1, 8'sd2, -8'sd1, 8'sd4, -8'sd1, 8'sd2, -8'sd1, 8'sd2};  // sum = 8
      default: eu_kernel = '{default: '0};
    endcase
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
  // Control: force the (undriven in the wrapper) controller inputs
  // ---------------------------------------------------------------------------
  task automatic force_defaults();
    force `TC.start_transform = 1'b0;
    force `TC.en_gs = 1'b0;
    force `TC.en_thrs = 1'b0;
    force `TC.en_conv = 1'b0;
    force `TC.en_sobel = 1'b0;
    force `TC.scaling_factor = '0;
    force `TC.image_width = '0;
    force `TC.image_height = '0;
    force `TC.gs_scaling = '0;
    force `TC.thrs_setpoint = '0;
  endtask

  // Static: force targets cannot take automatic task arguments
  // Pack eu_kernel taps into the flat kernel port: tap i at bits [i*8 +: 8]
  function automatic logic [TAPS*8-1:0] pack_eu_kernel();
    logic [TAPS*8-1:0] p;
    for (int i = 0; i < TAPS; i++) p[i*8+:8] = eu_kernel[i];
    return p;
  endfunction

  task drive_config(input int width, input int height, input bit gs, input bit thr,
                    input logic [23:0] scale, input logic [7:0] thrs);
    force `TC.image_width = 11'(width);
    force `TC.image_height = 11'(height);
    force `TC.en_gs = gs;
    force `TC.en_thrs = thr;
    force `TC.gs_scaling = scale;
    force `TC.thrs_setpoint = thrs;
    // Execution-stage inputs. Forced directly on the transform_ctrl instance.
    force `TC.en_conv = eu_conv;
    force `TC.en_sobel = eu_sobel;
    force `TC.scaling_factor = eu_scale;
    force `TC.kernel = pack_eu_kernel();
  endtask

  task automatic set_eu(input bit conv, input bit sobel, input logic signed [15:0] sf);
    eu_conv  = conv;
    eu_sobel = sobel;
    eu_scale = sf;
  endtask

  // Kernel presets (tap order does not matter under the placeholder window)
  task automatic set_kernel(input int id);
    case (id)
      0: eu_kernel = '{default: 8'sd1};  // sum = 9
      1: eu_kernel = '{default: -8'sd1};  // sum = -9
      2:
      eu_kernel = '{8'sd2, -8'sd1, 8'sd2, -8'sd1, 8'sd4, -8'sd1, 8'sd2, -8'sd1, 8'sd2};  // sum = 8
      default: eu_kernel = '{default: '0};
    endcase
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
    set_eu(1'b0, 1'b0, '0);
    set_kernel(0);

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

    // Custom convolution (en_conv = 1). Placeholder window: output = clamp(scale(v * sum(K)))
    set_kernel(0);  // sum = 9
    set_eu(1'b1, 1'b0, 16'sd0);
    run_case("conv box sum=9 1x1", 1, 1, 0, 0, '0, '0);
    run_case("conv box sum=9 17x3", 17, 3, 0, 0, '0, '0);
    run_case("conv box sum=9 257x1", 257, 1, 0, 0, '0, '0);
    run_case("conv box sum=9 1000x2 (multi-row)", 1000, 2, 0, 0, '0, '0);
    set_eu(1'b1, 1'b0, 16'sd3);  // divide by 4, values above 255 saturate
    run_case("conv box scale +3 17x3", 17, 3, 0, 0, '0, '0);
    set_kernel(1);  // sum = -9
    set_eu(1'b1, 1'b0, 16'sd0);
    run_case("conv negative sum clamps to 0 17x3", 17, 3, 0, 0, '0, '0);
    set_eu(1'b1, 1'b0, -16'sd2);  // divide by -2: negative sum becomes positive
    run_case("conv negative sum, divisor -2 17x3", 17, 3, 0, 0, '0, '0);
    set_kernel(2);  // mixed signs, sum = 8
    set_eu(1'b1, 1'b0, 16'sd1);  // divide by 2
    run_case("conv mixed kernel scale +1 17x3", 17, 3, 0, 0, '0, '0);
    run_case("conv mixed kernel scale +1 256x1", 256, 1, 0, 0, '0, '0);

    // Convolution chained after the point stage
    set_kernel(0);
    set_eu(1'b1, 1'b0, 16'sd0);
    run_case("conv after greyscale 17x3", 17, 3, 1, 0, W_LUMA, 8'd0);
    run_case("conv after greyscale saturate 17x3", 17, 3, 1, 0, W_SAT, 8'd0);
    run_case("conv after threshold 17x3", 17, 3, 1, 1, W_LUMA, 8'd127);

    // Priority: en_conv overrides en_sobel
    set_eu(1'b1, 1'b1, 16'sd0);
    run_case("conv overrides sobel when both enabled 17x3", 17, 3, 0, 0, '0, '0);

    // Sobel (en_sobel = 1). Placeholder window: gradient sums are 0, so output is 0
    set_eu(1'b0, 1'b1, 16'sd0);
    run_case("sobel placeholder 17x3", 17, 3, 0, 0, '0, '0);
    run_case("sobel placeholder 1000x2 (multi-row)", 1000, 2, 0, 0, '0, '0);
    run_case("sobel after greyscale 17x3", 17, 3, 1, 0, W_LUMA, 8'd0);
    run_case("sobel after threshold 17x3", 17, 3, 1, 1, W_LUMA, 8'd127);

    // Back to bypass
    set_eu(1'b0, 1'b0, '0);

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

