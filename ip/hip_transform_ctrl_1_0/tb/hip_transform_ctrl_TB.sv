`timescale 1ns / 1ps

// Full-system bench for hip_transform_ctrl.
//
// Self-contained (no VIP). The S00 AXI-Lite slave is configured with a
// register-level master. The M00 AXI4 master is serviced by a burst memory
// model with optional random back-pressure on W and R.
//
// Per run the bench checks:
//   - every input word is read exactly once
//   - every output word is written exactly once, and nothing else is written
//   - WLAST / RLAST agree with AWLEN / ARLEN
//   - output pixels match a 2D golden model:
//       pre point stage -> spatial stage -> post point stage,
//       mirror-101 borders (reflected again when the image is narrower than the window),
//       row-major 3x3 or 5x5 kernel (tap 0 = top-left), Sobel always 3x3,
//       convolution scaling as in the RTL (|acc| >> floor(log2(|sf|+1)),
//       sign flipped when sf < 0, negative results clamp to 0),
//       Sobel magnitude on unclamped gradients, greyscale = clamp(sum >> 8),
//       threshold = value > THRESHOLD ? 0xFF : 0x00 (per channel without greyscale).
//
// Presets (CTRL.ALGORITHM) map to pipelines; custom pipelines use the OPS register (0x34).
// The post point stage works after every spatial stage, convolution included.

module hip_transform_ctrl_TB;

  // ---------------- Parameters ----------------
  localparam int MAX_PIX = 64 * 48;
  int W = 9;
  int H = 7;
  int NPIX = W * H;
  localparam logic [31:0] BASE     = 32'h4000_0000;   // C_M00_AXI_TARGET_SLAVE_BASE_ADDR default
  localparam int          OUT_W    = (1 << 21) >> 2;  // output word base: 1 << IMAGE_OFFSET (21)
  localparam int          POLL_MAX = 20000;

  // S00 register byte offsets
  localparam logic [ 5:0] A_CTRL   = 6'h00;
  localparam logic [ 5:0] A_THRS   = 6'h04;
  localparam logic [ 5:0] A_RGB    = 6'h08;
  localparam logic [ 5:0] A_STAT   = 6'h0C;
  localparam logic [ 5:0] A_WIDTH  = 6'h10;
  localparam logic [ 5:0] A_HEIGHT = 6'h14;
  localparam logic [ 5:0] A_KSIZE  = 6'h18;
  localparam logic [ 5:0] A_KSCALE = 6'h1C;
  localparam logic [ 5:0] A_KIDX   = 6'h20;
  localparam logic [ 5:0] A_KDATA  = 6'h24;
  localparam logic [ 5:0] A_IRQ    = 6'h30;
  localparam logic [ 5:0] A_OPS    = 6'h34;

  // ---------------- Clock and reset ----------------
  logic axi_aclk = 1'b0;
  logic axi_aresetn = 1'b0;
  always #5 axi_aclk = ~axi_aclk;

  // ---------------- S00 AXI-Lite master signals ----------------
  logic [ 5:0] s_awaddr = '0;
  logic [ 2:0] s_awprot = '0;
  logic        s_awvalid = 1'b0;
  wire         s_awready;
  logic [31:0] s_wdata = '0;
  logic [ 3:0] s_wstrb = 4'hF;
  logic        s_wvalid = 1'b0;
  wire         s_wready;
  wire  [ 1:0] s_bresp;
  wire         s_bvalid;
  logic        s_bready = 1'b1;
  logic [ 5:0] s_araddr = '0;
  logic [ 2:0] s_arprot = '0;
  logic        s_arvalid = 1'b0;
  wire         s_arready;
  wire  [31:0] s_rdata;
  wire  [ 1:0] s_rresp;
  wire         s_rvalid;
  logic        s_rready = 1'b1;

  // ---------------- M00 AXI4 signals ----------------
  wire  [31:0] m_awaddr;
  wire  [ 7:0] m_awlen;
  wire         m_awvalid;
  wire  [31:0] m_wdata;
  wire         m_wlast;
  wire         m_wvalid;
  wire  [31:0] m_araddr;
  wire  [ 7:0] m_arlen;
  wire         m_arvalid;
  wire         m_bready;
  wire         m_rready;
  logic        m_wready = 1'b0;
  logic        m_bvalid = 1'b0;
  logic        m_rvalid = 1'b0;
  logic [31:0] m_rdata = '0;
  logic        m_rlast = 1'b0;

  // ---------------- DUT ----------------
  hip_transform_ctrl #(
      .MAX_IMAGE_WIDTH (640),
      .MAX_IMAGE_HEIGHT(480)
  ) dut (
      .int_done(),
      .axi_aclk(axi_aclk),
      .axi_aresetn(axi_aresetn),

      .s00_axi_awaddr (s_awaddr),
      .s00_axi_awprot (s_awprot),
      .s00_axi_awvalid(s_awvalid),
      .s00_axi_awready(s_awready),
      .s00_axi_wdata  (s_wdata),
      .s00_axi_wstrb  (s_wstrb),
      .s00_axi_wvalid (s_wvalid),
      .s00_axi_wready (s_wready),
      .s00_axi_bresp  (s_bresp),
      .s00_axi_bvalid (s_bvalid),
      .s00_axi_bready (s_bready),
      .s00_axi_araddr (s_araddr),
      .s00_axi_arprot (s_arprot),
      .s00_axi_arvalid(s_arvalid),
      .s00_axi_arready(s_arready),
      .s00_axi_rdata  (s_rdata),
      .s00_axi_rresp  (s_rresp),
      .s00_axi_rvalid (s_rvalid),
      .s00_axi_rready (s_rready),

      .m00_axi_awid(),
      .m00_axi_awaddr(m_awaddr),
      .m00_axi_awlen(m_awlen),
      .m00_axi_awsize(),
      .m00_axi_awburst(),
      .m00_axi_awlock(),
      .m00_axi_awcache(),
      .m00_axi_awprot(),
      .m00_axi_awqos(),
      .m00_axi_awuser(),
      .m00_axi_awvalid(m_awvalid),
      .m00_axi_awready(1'b1),
      .m00_axi_wdata(m_wdata),
      .m00_axi_wstrb(),
      .m00_axi_wlast(m_wlast),
      .m00_axi_wuser(),
      .m00_axi_wvalid(m_wvalid),
      .m00_axi_wready(m_wready),
      .m00_axi_bid(1'b0),
      .m00_axi_bresp(2'b00),
      .m00_axi_bvalid(m_bvalid),
      .m00_axi_bready(m_bready),
      .m00_axi_arid(),
      .m00_axi_araddr(m_araddr),
      .m00_axi_arlen(m_arlen),
      .m00_axi_arsize(),
      .m00_axi_arburst(),
      .m00_axi_arlock(),
      .m00_axi_arcache(),
      .m00_axi_arprot(),
      .m00_axi_arqos(),
      .m00_axi_aruser(),
      .m00_axi_arvalid(m_arvalid),
      .m00_axi_arready(1'b1),
      .m00_axi_rid(1'b0),
      .m00_axi_rdata(m_rdata),
      .m00_axi_rresp(2'b00),
      .m00_axi_rlast(m_rlast),
      .m00_axi_rvalid(m_rvalid),
      .m00_axi_rready(m_rready)
  );

  // ---------------- Memory model state ----------------
  logic [31:0] mem[int];  // word-indexed, offset from BASE
  int wr_cnt[int];  // writes per word
  int rd_cnt[int];  // reads per word
  logic [31:0] aw_addr_q[$];
  int aw_len_q[$];
  logic [31:0] ar_addr_q[$];
  int ar_len_q[$];
  bit wr_active = 1'b0;
  int wr_left = 0;
  logic [31:0] wr_addr = '0;
  int b_cnt = 0;
  bit rd_active = 1'b0;
  int rd_rem = 0;
  logic [31:0] rd_addr = '0;
  int pres_key = 0;
  int rd_beats = 0;
  int wr_beats = 0;
  int proto_errs = 0;
  int total_errs = 0;
  bit bp_en = 1'b0;  // random back-pressure on W and R

  // ---------------- Golden model state ----------------
  logic [23:0] img_in[0:MAX_PIX-1];
  logic [23:0] exp_px[0:MAX_PIX-1];
  int kt[0:24];  // row-major kernel taps, KS*KS used
  int KS = 3;     // kernel size of the run, 3 or 5
  int gs_w[0:2] = '{77, 150, 29};  // RGB weights, R first (rgb register bytes)
  int SGX[0:8] = '{-1, 0, 1, -2, 0, 2, -1, 0, 1};
  int SGY[0:8] = '{-1, -2, -1, 0, 0, 0, 1, 2, 1};

  // Pipeline under test (set by run_pipe): pre point stage, spatial stage, post point stage
  int g_pre_gs, g_pre_thr, g_spat, g_post_gs, g_post_thr, g_thr;

  // ---------------- Golden functions ----------------
  // log2 of the divisor the RTL uses: floor(log2(sf+1)) for sf >= 0, floor(log2(-sf)) for sf < 0
  function automatic int sh_of(input int sf);
    int m, k;
    m = (sf >= 0) ? sf + 1 : -sf;
    k = 0;
    while ((m >> (k + 1)) != 0) k++;
    return k;
  endfunction

  // RTL scaling: magnitude shifted right, sign flipped when sf < 0
  function automatic int scale_mag(input int acc, input int sf);
    int r;
    bit neg;
    r   = ((acc < 0) ? -acc : acc) >> sh_of(sf);
    neg = (acc < 0) ^ (sf < 0);
    return neg ? -r : r;
  endfunction

  // mirror-101 index, reflected repeatedly (numpy "reflect"); one sample maps to itself
  function automatic int mirror(input int i, input int n);
    int p;
    if (n == 1) return 0;
    p = 2 * (n - 1);
    i = i % p;
    if (i < 0) i += p;
    return (i > n - 1) ? p - i : i;
  endfunction

  // Point stage on one pixel: greyscale (clamp(sum >> 8)) then threshold, or threshold alone per channel
  function automatic logic [23:0] point_px(input int gs, input int thr_en, input int thr,
                                           input logic [23:0] v);
    logic [23:0] o;
    int c, s, gray;
    o = v;
    if (gs) begin
      s = 0;
      for (c = 0; c < 3; c++) s += int'(v[8*c+:8]) * gs_w[c];
      gray = (s >= 65536) ? 255 : (s >> 8);
      o = {gray[7:0], gray[7:0], gray[7:0]};
      if (thr_en) o = (gray > thr) ? 24'hFF_FF_FF : 24'h00_00_00;
    end else if (thr_en) begin
      for (c = 0; c < 3; c++) o[8*c+:8] = (int'(v[8*c+:8]) > thr) ? 8'hFF : 8'h00;
    end
    return o;
  endfunction

  // Pre-stage output at (x, y), mirror-101 addressed
  function automatic logic [23:0] pre_px(input int x, input int y);
    return point_px(g_pre_gs, g_pre_thr, g_thr, img_in[mirror(y, H)*W+mirror(x, W)]);
  endfunction

  // Channel c of the pre-stage output at (x, y), the spatial stage input
  function automatic int px_at(input int x, input int y, input int c);
    logic [23:0] v;
    v = pre_px(x, y);
    return int'(v[8*c+:8]);
  endfunction

  // n x n window sum around (x, y), k row-major
  function automatic int win_sum(input int x, input int y, input int c, input int k[0:24],
                                 input int n);
    int s, h;
    s = 0;
    h = n / 2;
    for (int dy = -h; dy <= h; dy++)
    for (int dx = -h; dx <= h; dx++) s += k[(dy+h)*n+(dx+h)] * px_at(x + dx, y + dy, c);
    return s;
  endfunction

  // Full pipeline output at (x, y): pre point stage -> spatial stage -> post point stage
  function automatic logic [23:0] golden_px(input int x, input int y, input int sf);
    logic [23:0] o;
    int c, acc, gx, gy, ax, ay, mx, mn, t;
    int kf[0:24];
    int sgx[0:24], sgy[0:24];
    o = '0;
    sgx = '{default: 0};
    sgy = '{default: 0};
    for (int i = 0; i < 9; i++) begin
      sgx[i] = SGX[i];
      sgy[i] = SGY[i];
    end
    case (g_spat)
      1: begin
        for (c = 0; c < 3; c++) begin
          gx = scale_mag(win_sum(x, y, c, sgx, 3), sf);
          gy = scale_mag(win_sum(x, y, c, sgy, 3), sf);
          ax = (gx < 0) ? -gx : gx;
          ay = (gy < 0) ? -gy : gy;
          mx = (ax > ay) ? ax : ay;
          mn = (ax > ay) ? ay : ax;
          t = mx + (mn >> 2) + (mn >> 3);
          o[8*c+:8] = (t > 255) ? 8'd255 : t[7:0];
        end
      end
      2: begin
        kf = '{default: 0};
        for (int i = 0; i < KS * KS; i++)
        kf[i] = kt[KS*KS-1-i];  // true convolution: kernel flipped 180 degrees
        for (c = 0; c < 3; c++) begin
          acc = scale_mag(win_sum(x, y, c, kf, KS), sf);
          o[8*c+:8] = (acc < 0) ? 8'd0 : (acc > 255) ? 8'd255 : acc[7:0];
        end
      end
      default: o = pre_px(x, y);
    endcase
    return point_px(g_post_gs, g_post_thr, g_thr, o);
  endfunction

  // OPS register value for a custom pipeline (bit 31 = custom)
  function automatic logic [31:0] ops_of(input int pre_gs, input int pre_thr, input int spat,
                                         input int post_gs, input int post_thr);
    return 32'h8000_0000 | 32'(pre_gs) | (32'(pre_thr) << 1) | (32'(spat) << 2) |
           (32'(post_gs) << 4) | (32'(post_thr) << 5);
  endfunction

  // ---------------- AXI-Lite master tasks ----------------
  task automatic axil_write(input logic [5:0] addr, input logic [31:0] data);
    bit aw_ok, w_ok;
    aw_ok = 1'b0;
    w_ok  = 1'b0;
    @(negedge axi_aclk);
    s_awaddr  = addr;
    s_awvalid = 1'b1;
    s_wdata   = data;
    s_wstrb   = 4'hF;
    s_wvalid  = 1'b1;
    while (!(aw_ok && w_ok)) begin
      @(posedge axi_aclk);
      if (s_awvalid && s_awready) aw_ok = 1'b1;
      if (s_wvalid && s_wready) w_ok = 1'b1;
      @(negedge axi_aclk);
      if (aw_ok) s_awvalid = 1'b0;
      if (w_ok) s_wvalid = 1'b0;
    end
    // bready is held high, so the response is taken on the edge bvalid is seen
    @(posedge axi_aclk);
    while (!s_bvalid) @(posedge axi_aclk);
  endtask

  task automatic axil_read(input logic [5:0] addr, output logic [31:0] data);
    @(negedge axi_aclk);
    s_araddr  = addr;
    s_arvalid = 1'b1;
    @(posedge axi_aclk);
    while (!s_arready) @(posedge axi_aclk);
    @(negedge axi_aclk);
    s_arvalid = 1'b0;
    @(posedge axi_aclk);
    while (!s_rvalid) @(posedge axi_aclk);
    data = s_rdata;
  endtask

  // ---------------- AXI4 M00 burst memory model ----------------
  // AW and AR ready are tied high. W ready is high only while a burst is open
  // or an AW is queued. R is presented from the AR queue, honouring RREADY.
  always @(posedge axi_aclk) begin
    if (!axi_aresetn) begin
      aw_addr_q.delete();
      aw_len_q.delete();
      ar_addr_q.delete();
      ar_len_q.delete();
      wr_active = 1'b0;
      wr_left   = 0;
      b_cnt     = 0;
      rd_active = 1'b0;
      rd_rem    = 0;
      m_wready <= 1'b0;
      m_bvalid <= 1'b0;
      m_rvalid <= 1'b0;
      m_rlast  <= 1'b0;
    end else begin
      // ---- AW ----
      if (m_awvalid) begin
        aw_addr_q.push_back(m_awaddr - BASE);
        aw_len_q.push_back(int'(m_awlen));
      end

      // ---- W ----
      if (m_wvalid && m_wready) begin
        if (!wr_active && aw_addr_q.size() == 0) begin
          $display("  PROTO: W beat with no AW at %0t", $time);
          proto_errs++;
        end else begin
          if (!wr_active) begin
            wr_addr   = aw_addr_q.pop_front();
            wr_left   = aw_len_q.pop_front() + 1;
            wr_active = 1'b1;
          end
          mem[int'(wr_addr >> 2)]    = m_wdata;
          wr_cnt[int'(wr_addr >> 2)] = wr_cnt[int'(wr_addr >> 2)] + 1;
          wr_beats = wr_beats + 1;
          wr_addr  = wr_addr + 32'd4;
          wr_left  = wr_left - 1;
          if (m_wlast != (wr_left == 0)) begin
            $display("  PROTO: WLAST mismatch at beat %0d, %0t", wr_beats, $time);
            proto_errs++;
          end
          if (wr_left == 0) begin
            wr_active = 1'b0;
            b_cnt     = b_cnt + 1;
          end
        end
      end

      // ---- B ----
      if (m_bvalid && m_bready) b_cnt = b_cnt - 1;
      m_bvalid <= (b_cnt > 0);

      // ---- AR ----
      if (m_arvalid) begin
        ar_addr_q.push_back(m_araddr - BASE);
        ar_len_q.push_back(int'(m_arlen));
      end

      // ---- R: consume the presented beat ----
      if (m_rvalid && m_rready) begin
        rd_cnt[pres_key] = rd_cnt[pres_key] + 1;
        rd_beats = rd_beats + 1;
        if (rd_rem == 0) begin
          rd_active = 1'b0;
        end else begin
          rd_rem  = rd_rem - 1;
          rd_addr = rd_addr + 32'd4;
        end
      end

      // ---- R: present the next beat when the output register is free ----
      if (!m_rvalid || m_rready) begin
        if (!rd_active && ar_addr_q.size() > 0) begin
          rd_addr   = ar_addr_q.pop_front();
          rd_rem    = ar_len_q.pop_front();
          rd_active = 1'b1;
        end
        if (rd_active && !(bp_en && (($urandom % 3) == 0))) begin
          pres_key = int'(rd_addr >> 2);
          m_rdata  <= mem.exists(pres_key) ? mem[pres_key] : 32'hDEAD_BEEF;
          m_rlast  <= (rd_rem == 0);
          m_rvalid <= 1'b1;
        end else begin
          m_rvalid <= 1'b0;
        end
      end

      // ---- W ready for next edge ----
      m_wready <= (aw_addr_q.size() > 0 || wr_active) && !(bp_en && (($urandom % 3) == 0));
    end
  end

  // Sets the image size, then fills img_in and preloads the input words into memory.
  task automatic load_image(input int w, input int h);
    W    = w;
    H    = h;
    NPIX = w * h;
    for (int i = 0; i < NPIX; i++) begin
      img_in[i] = 24'($urandom);
      mem[i]    = {8'h00, img_in[i]};
    end
  endtask

  // ---------------- One transform run ----------------
  // alg:  0 passthrough, 1 greyscale, 2 greyscale + threshold, 3 sobel, 4 convolution (CTRL preset)
  // ksel: 0 none, 1 gaussian 16 (sf=15), 2 sharpen (sf=0), 3 distinct taps (orientation),
  //       5x5: 4 gaussian 256 (sf=255), 5 distinct taps 1..25 (orientation), 6 signed mix
  // thrs: THRESHOLD register value
  task automatic run_case(input string name, input int alg, input int ksel, input int sf,
                          input bit bp, input int thrs = 0);
    run_pipe(name, 32'd0, alg, (alg == 1 || alg == 2), (alg == 2),
             (alg == 3) ? 1 : (alg == 4) ? 2 : 0, 0, 0, ksel, sf, bp, thrs);
  endtask

  // ops = 0 uses the CTRL preset (alg); otherwise ops is the OPS register value.
  // spat: 0 none, 1 sobel, 2 convolution.
  task automatic run_pipe(input string name, input logic [31:0] ops, input int alg,
                          input int pre_gs, input int pre_thr, input int spat, input int post_gs,
                          input int post_thr, input int ksel, input int sf, input bit bp,
                          input int thrs);
    int errs, proto0, shown, n, x, y, p;
    bit irq_ok;
    logic [31:0] rd, got;

    errs       = 0;
    shown      = 0;
    proto0     = proto_errs;

    g_pre_gs   = pre_gs;
    g_pre_thr  = pre_thr;
    g_spat     = spat;
    g_post_gs  = post_gs;
    g_post_thr = post_thr;
    g_thr      = thrs;

    kt = '{default: 0};
    KS = (ksel >= 4) ? 5 : 3;
    case (ksel)
      1: kt[0:8] = '{1, 2, 1, 2, 4, 2, 1, 2, 1};
      2: kt[0:8] = '{0, -1, 0, -1, 5, -1, 0, -1, 0};
      3: kt[0:8] = '{1, 2, 3, 4, 5, 6, 7, 8, 9};
      4: kt = '{1, 4, 6, 4, 1, 4, 16, 24, 16, 4, 6, 24, 36, 24, 6, 4, 16, 24, 16, 4, 1, 4, 6, 4, 1};
      5: for (int i = 0; i < 25; i++) kt[i] = i + 1;
      6: kt = '{-3, 0, 2, -1, 1, 5, -2, 0, 7, -4, 0, 3, 9, -128, 127, 1, -6, 4, 0, -1, 2, 0, -5, 8, -2};
      default: ;
    endcase

    for (y = 0; y < H; y++) for (x = 0; x < W; x++) exp_px[y*W+x] = golden_px(x, y, sf);

    // clear per-run observation state (core is idle here)
    for (p = 0; p < NPIX; p++) mem.delete(OUT_W + p);
    wr_cnt.delete();
    rd_cnt.delete();
    rd_beats = 0;
    wr_beats = 0;
    bp_en    = bp;

    // program registers
    axil_write(A_THRS, 32'(thrs));
    axil_write(A_RGB, 32'(gs_w[0]) | (32'(gs_w[1]) << 8) | (32'(gs_w[2]) << 16));
    axil_write(A_WIDTH, 32'(W));
    axil_write(A_HEIGHT, 32'(H));
    axil_write(A_KSIZE, 32'(KS));
    axil_write(A_KSCALE, 32'(sf));
    axil_write(A_OPS, ops);
    if (ksel != 0) begin
      axil_write(A_KIDX, 32'd0);
      for (int i = 0; i < KS * KS; i++) axil_write(A_KDATA, 32'(kt[i]));
    end
    axil_read(A_KSIZE, rd);
    if (rd[7:0] != {4'd5, 4'(KS)}) begin
      $display("  [%s] KSIZE read back %h, expected max 5 and size %0d", name, rd[7:0], KS);
      errs++;
    end

    // IRQ must be low before START
    axil_read(A_IRQ, rd);
    if (rd[0]) begin
      $display("  [%s] IRQ set before START", name);
      errs++;
    end

    // start: CTRL bit0 = START, bits 4:2 = algorithm
    axil_write(A_CTRL, (32'(alg) << 2) | 32'h1);

    // wait for the done interrupt
    irq_ok = 1'b0;
    for (n = 0; n < POLL_MAX && !irq_ok; n++) begin
      axil_read(A_IRQ, rd);
      irq_ok = rd[0];
    end
    if (!irq_ok) begin
      $display("  [%s] timeout waiting for IRQ", name);
      errs++;
    end

    // IRQ and sticky STATUS DONE must hold until cleared
    if (irq_ok) begin
      repeat (50) @(posedge axi_aclk);
      axil_read(A_IRQ, rd);
      if (!rd[0]) begin
        $display("  [%s] IRQ dropped before clear", name);
        errs++;
      end
      axil_read(A_STAT, rd);
      if (!rd[1]) begin
        $display("  [%s] STATUS DONE not set with IRQ", name);
        errs++;
      end
    end

    axil_write(A_IRQ, 32'h1);  // write-1-to-clear
    repeat (300) @(posedge axi_aclk);  // let any stray transactions show up

    axil_read(A_STAT, rd);
    if (rd[0]) begin
      $display("  [%s] core still busy after IRQ", name);
      errs++;
    end
    if (rd[1]) begin
      $display("  [%s] STATUS DONE still set after IRQ clear", name);
      errs++;
    end
    axil_read(A_IRQ, rd);
    if (rd[0]) begin
      $display("  [%s] IRQ still set after clear", name);
      errs++;
    end

    // exactly-once and value checks
    for (p = 0; p < NPIX; p++) begin
      x = p % W;
      y = p / W;
      if (rd_cnt[p] != 1) begin
        errs++;
        if (shown < 8) begin
          $display("  [%s] input word %0d read %0d times", name, p, rd_cnt[p]);
          shown++;
        end
      end
      if (wr_cnt[OUT_W+p] != 1) begin
        errs++;
        if (shown < 8) begin
          $display("  [%s] output (%0d,%0d) written %0d times", name, x, y, wr_cnt[OUT_W+p]);
          shown++;
        end
      end else begin
        got = mem[OUT_W+p];
        if (got[23:0] !== exp_px[p]) begin
          errs++;
          if (shown < 8) begin
            $display("  [%s] pixel (%0d,%0d): got %h expected %h", name, x, y, got[23:0],
                     exp_px[p]);
            shown++;
          end
        end
      end
    end
    if (rd_beats != NPIX) begin
      $display("  [%s] total read beats %0d, expected %0d", name, rd_beats, NPIX);
      errs++;
    end
    if (wr_beats != NPIX) begin
      $display("  [%s] total write beats %0d, expected %0d", name, wr_beats, NPIX);
      errs++;
    end
    errs += proto_errs - proto0;
    total_errs += errs;

    $display("[%s] bp=%0d : %s (errors=%0d, reads=%0d, writes=%0d)", name, bp,
             (errs == 0) ? "PASS" : "FAIL", errs, rd_beats, wr_beats);
  endtask

  // ---------------- SOFT_RESET while a transform is running ----------------
  // Starts a run under back-pressure, writes SOFT_RESET mid-run, and checks that the
  // core goes idle without raising the done interrupt.
  task automatic soft_reset_case(input string name, input int alg);
    logic [31:0] rd;
    bit busy_seen, idle_ok, irq_clear;
    int errs, n;

    errs  = 0;
    bp_en = 1'b1;
    axil_write(A_THRS, 32'd128);
    axil_write(A_RGB, 32'(gs_w[0]) | (32'(gs_w[1]) << 8) | (32'(gs_w[2]) << 16));
    axil_write(A_WIDTH, 32'(W));
    axil_write(A_HEIGHT, 32'(H));
    axil_write(A_KSIZE, 32'd3);
    axil_write(A_KSCALE, 32'd0);
    axil_write(A_OPS, 32'd0);
    axil_write(A_CTRL, (32'(alg) << 2) | 32'h1);

    busy_seen = 1'b0;
    for (n = 0; n < POLL_MAX && !busy_seen; n++) begin
      axil_read(A_STAT, rd);
      busy_seen = rd[0];
    end
    repeat (500) @(posedge axi_aclk);
    axil_write(A_CTRL, (32'(alg) << 2) | 32'h2);  // SOFT_RESET, CTRL bit 1

    idle_ok = 1'b0;
    for (n = 0; n < POLL_MAX && !idle_ok; n++) begin
      axil_read(A_STAT, rd);
      idle_ok = !rd[0];
    end
    axil_read(A_IRQ, rd);
    irq_clear = !rd[0];


    if (!busy_seen) begin
      $display("  [%s] core never went busy", name);
      errs++;
    end
    if (!idle_ok) begin
      $display("  [%s] core still busy after SOFT_RESET", name);
      errs++;
    end
    if (!irq_clear) begin
      $display("  [%s] done IRQ raised, reset landed after completion", name);
      errs++;
    end
    total_errs += errs;
    $display("[%s] : %s (errors=%0d)", name, (errs == 0) ? "PASS" : "FAIL", errs);
  endtask

  // ---------------- Stimulus ----------------
  int small_w[] = '{1, 2, 2, 3, 4, 5, 1, 6};
  int small_h[] = '{1, 2, 5, 3, 2, 1, 4, 3};

  initial begin : stimulus
    load_image(9, 7);

    repeat (10) @(posedge axi_aclk);
    #1 axi_aresetn = 1'b1;
    repeat (5) @(posedge axi_aclk);

    run_case("passthrough", 0, 0, 0, 1'b0);
    run_case("passthrough", 0, 0, 0, 1'b1);
    run_case("greyscale", 1, 0, 0, 1'b0);
    run_case("greyscale", 1, 0, 0, 1'b1);
    run_case("threshold 128", 2, 0, 0, 1'b0, 128);
    run_case("threshold 128", 2, 0, 0, 1'b1, 128);
    run_case("threshold 0", 2, 0, 0, 1'b0, 0);
    run_case("sobel sf=0", 3, 0, 0, 1'b0);
    run_case("sobel sf=0", 3, 0, 0, 1'b1);
    run_case("sobel sf=3", 3, 0, 3, 1'b0);
    run_case("conv gauss sf=15", 4, 1, 15, 1'b0);
    run_case("conv gauss sf=15", 4, 1, 15, 1'b1);
    run_case("conv sharpen sf=0", 4, 2, 0, 1'b0);
    run_case("conv sharpen sf=0", 4, 2, 0, 1'b1);
    run_case("conv orientation sf=63", 4, 3, 63, 1'b0);

    // custom pipelines: pre point, spatial, post point
    run_pipe("pre thr only", ops_of(0, 1, 0, 0, 0), 0, 0, 1, 0, 0, 0, 0, 0, 1'b0, 128);
    run_pipe("pre grey+thr, conv", ops_of(1, 1, 2, 0, 0), 0, 1, 1, 2, 0, 0, 1, 15, 1'b0, 128);
    run_pipe("pre grey, sobel", ops_of(1, 0, 1, 0, 0), 0, 1, 0, 1, 0, 0, 0, 3, 1'b1, 0);
    run_pipe("sobel, post thr", ops_of(0, 0, 1, 0, 1), 0, 0, 0, 1, 0, 1, 0, 0, 1'b0, 128);
    run_pipe("sobel, post grey+thr", ops_of(0, 0, 1, 1, 1), 0, 0, 0, 1, 1, 1, 0, 0, 1'b1, 128);
    run_pipe("conv sharpen, post grey+thr", ops_of(0, 0, 2, 1, 1), 0, 0, 0, 2, 1, 1, 2, 0, 1'b0,
             128);
    run_pipe("conv gauss, post thr", ops_of(0, 0, 2, 0, 1), 0, 0, 0, 2, 0, 1, 1, 15, 1'b1, 100);
    run_pipe("conv gauss, post grey", ops_of(0, 0, 2, 1, 0), 0, 0, 0, 2, 1, 0, 1, 15, 1'b0, 0);
    run_pipe("pre grey, sobel, post thr", ops_of(1, 0, 1, 0, 1), 0, 1, 0, 1, 0, 1, 0, 0, 1'b0, 128);
    run_pipe("pre grey+thr, sobel, post grey", ops_of(1, 1, 1, 1, 0), 0, 1, 1, 1, 1, 0, 0, 0, 1'b0,
             100);
    run_pipe("pre thr, conv gauss", ops_of(0, 1, 2, 0, 0), 0, 0, 1, 2, 0, 0, 1, 15, 1'b0, 100);
    run_pipe("pre grey, post thr", ops_of(1, 0, 0, 0, 1), 0, 1, 0, 0, 0, 1, 0, 0, 1'b0, 128);
    run_case("greyscale after custom", 1, 0, 0, 1'b0);

    load_image(64, 48);
    run_case("conv gauss 64x48", 4, 1, 15, 1'b1);
    run_pipe("64x48 pre thr, sobel, post grey", ops_of(0, 1, 1, 1, 0), 0, 0, 1, 1, 1, 0, 0, 0, 1'b1,
             90);
    run_pipe("64x48 conv sharpen, post thr", ops_of(0, 0, 2, 0, 1), 0, 0, 0, 2, 0, 1, 2, 0, 1'b1,
             128);

    // 5x5 kernels (KSIZE 5)
    run_case("5x5 gauss 64x48", 4, 4, 255, 1'b1);
    run_case("5x5 orientation 64x48", 4, 5, 255, 1'b0);
    run_pipe("5x5 signed, post grey+thr 64x48", ops_of(0, 0, 2, 1, 1), 0, 0, 0, 2, 1, 1, 6, 3,
             1'b1, 60);
    run_pipe("pre grey, 5x5 gauss, post thr 64x48", ops_of(1, 0, 2, 0, 1), 0, 1, 0, 2, 0, 1, 4,
             255, 1'b0, 128);
    load_image(9, 7);
    run_case("5x5 orientation 9x7", 4, 5, 255, 1'b1);
    run_case("5x5 signed 9x7", 4, 6, -4, 1'b0);
    run_case("3x3 sharpen after 5x5", 4, 2, 0, 1'b0);

    // images smaller than the window: borders reflect more than once
    foreach (small_w[i]) begin
      load_image(small_w[i], small_h[i]);
      run_case($sformatf("5x5 orientation %0dx%0d", small_w[i], small_h[i]), 4, 5, 255, 1'b1);
      run_case($sformatf("5x5 signed %0dx%0d", small_w[i], small_h[i]), 4, 6, 7, 1'b0);
      run_case($sformatf("3x3 orientation %0dx%0d", small_w[i], small_h[i]), 4, 3, 63, 1'b0);
      run_case($sformatf("sobel %0dx%0d", small_w[i], small_h[i]), 3, 0, 0, 1'b1);
    end
    load_image(64, 48);

    soft_reset_case("soft reset sobel 64x48", 3);
    run_case("after soft reset sobel", 3, 0, 0, 1'b1);
    run_case("after soft reset passthrough", 0, 0, 0, 1'b0);

    $display("RESULT: %s (total errors=%0d, protocol errors=%0d)",
             (total_errs == 0 && proto_errs == 0) ? "PASS" : "FAIL", total_errs, proto_errs);
    $finish;
  end

  // Global watchdog
  initial begin : watchdog
    #100_000_000;
    $display("RESULT: FAIL (global timeout)");
    $finish;
  end

endmodule
