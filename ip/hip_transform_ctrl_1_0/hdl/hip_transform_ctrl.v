/**
 * @file hip_transform_ctrl.v
 * @brief AXI-based control module for HIP transform.
 * @author Original: Xilinx Inc. Modified by: Truong Le and Sajida Sayyad
 *
 * @details
 * This module provides an AXI-based interface for controlling the HIP transform.
 * It supports configuration through an AXI slave interface and data transfer
 * through an AXI master interface.
 *
 * @note Assistance of AI tools from Anthropic Claude and OpenAI ChatGPT has been used in the development of this module.
 *
 */

`timescale 1 ns / 1 ps

module hip_transform_ctrl #
    (
    // Users to add parameters here

    parameter integer MAX_IMAGE_WIDTH = 1920,
    parameter integer MAX_IMAGE_HEIGHT = 1080,
    parameter integer COLOR_BITS = 8,
    parameter integer COLORS = 3,
    parameter integer SCALING_BITS = 16,
    parameter integer KERNEL_SIZE = 3,

    // Parameters of Axi Slave Bus Interface S00_AXI
    parameter integer C_S00_AXI_DATA_WIDTH  = 32,
    parameter integer C_S00_AXI_ADDR_WIDTH  = 6,

    // Parameters of Axi Master Bus Interface M00_AXI
    parameter  C_M00_AXI_TARGET_SLAVE_BASE_ADDR = 32'h40000000,
    parameter integer C_M00_AXI_BURST_LEN       = 16,
    parameter integer C_M00_AXI_ID_WIDTH        = 1,
    parameter integer C_M00_AXI_ADDR_WIDTH      = 32,
    parameter integer C_M00_AXI_DATA_WIDTH      = 32,
    parameter integer C_M00_AXI_AWUSER_WIDTH    = 0,
    parameter integer C_M00_AXI_ARUSER_WIDTH    = 0,
    parameter integer C_M00_AXI_WUSER_WIDTH     = 0,
    parameter integer C_M00_AXI_RUSER_WIDTH     = 0,
    parameter integer C_M00_AXI_BUSER_WIDTH     = 0
)
(
    // Users to add ports here
    output wire int_done,
    // User ports ends
    // Do not modify the ports beyond this line

    // Common Ports
    input wire  axi_aclk,
    input wire  axi_aresetn,

    // Ports of Axi Slave Bus Interface S00_AXI
    input  wire [C_S00_AXI_ADDR_WIDTH-1 : 0] s00_axi_awaddr,
    input  wire [2 : 0] s00_axi_awprot,
    input  wire  s00_axi_awvalid,
    output wire  s00_axi_awready,
    input  wire [C_S00_AXI_DATA_WIDTH-1 : 0] s00_axi_wdata,
    input  wire [(C_S00_AXI_DATA_WIDTH/8)-1 : 0] s00_axi_wstrb,
    input  wire  s00_axi_wvalid,
    output wire  s00_axi_wready,
    output wire [1 : 0] s00_axi_bresp,
    output wire  s00_axi_bvalid,
    input  wire  s00_axi_bready,
    input  wire [C_S00_AXI_ADDR_WIDTH-1 : 0] s00_axi_araddr,
    input  wire [2 : 0] s00_axi_arprot,
    input  wire  s00_axi_arvalid,
    output wire  s00_axi_arready,
    output wire [C_S00_AXI_DATA_WIDTH-1 : 0] s00_axi_rdata,
    output wire [1 : 0] s00_axi_rresp,
    output wire  s00_axi_rvalid,
    input  wire  s00_axi_rready,

    // Ports of Axi Master Bus Interface M00_AXI
    output wire [C_M00_AXI_ID_WIDTH-1 : 0] m00_axi_awid,
    output wire [C_M00_AXI_ADDR_WIDTH-1 : 0] m00_axi_awaddr,
    output wire [7 : 0] m00_axi_awlen,
    output wire [2 : 0] m00_axi_awsize,
    output wire [1 : 0] m00_axi_awburst,
    output wire  m00_axi_awlock,
    output wire [3 : 0] m00_axi_awcache,
    output wire [2 : 0] m00_axi_awprot,
    output wire [3 : 0] m00_axi_awqos,
    output wire [C_M00_AXI_AWUSER_WIDTH-1 : 0] m00_axi_awuser,
    output wire  m00_axi_awvalid,
    input  wire  m00_axi_awready,
    output wire [C_M00_AXI_DATA_WIDTH-1 : 0] m00_axi_wdata,
    output wire [C_M00_AXI_DATA_WIDTH/8-1 : 0] m00_axi_wstrb,
    output wire  m00_axi_wlast,
    output wire [C_M00_AXI_WUSER_WIDTH-1 : 0] m00_axi_wuser,
    output wire  m00_axi_wvalid,
    input  wire  m00_axi_wready,
    input  wire [C_M00_AXI_ID_WIDTH-1 : 0] m00_axi_bid,
    input  wire [1 : 0] m00_axi_bresp,
    input  wire [C_M00_AXI_BUSER_WIDTH-1 : 0] m00_axi_buser,
    input  wire  m00_axi_bvalid,
    output wire  m00_axi_bready,
    output wire [C_M00_AXI_ID_WIDTH-1 : 0] m00_axi_arid,
    output wire [C_M00_AXI_ADDR_WIDTH-1 : 0] m00_axi_araddr,
    output wire [7 : 0] m00_axi_arlen,
    output wire [2 : 0] m00_axi_arsize,
    output wire [1 : 0] m00_axi_arburst,
    output wire  m00_axi_arlock,
    output wire [3 : 0] m00_axi_arcache,
    output wire [2 : 0] m00_axi_arprot,
    output wire [3 : 0] m00_axi_arqos,
    output wire [C_M00_AXI_ARUSER_WIDTH-1 : 0] m00_axi_aruser,
    output wire  m00_axi_arvalid,
    input  wire  m00_axi_arready,
    input  wire [C_M00_AXI_ID_WIDTH-1 : 0] m00_axi_rid,
    input  wire [C_M00_AXI_DATA_WIDTH-1 : 0] m00_axi_rdata,
    input  wire [1 : 0] m00_axi_rresp,
    input  wire  m00_axi_rlast,
    input  wire [C_M00_AXI_RUSER_WIDTH-1 : 0] m00_axi_ruser,
    input  wire  m00_axi_rvalid,
    output wire  m00_axi_rready
);

    function integer clogb2 (input integer bit_depth);
    begin
        for (clogb2 = 0; bit_depth > 0; clogb2 = clogb2 + 1)
            bit_depth = bit_depth >> 1;
    end
    endfunction

    // User Signals

    // C_TRANSACTIONS_NUM is the width of the index counter for
    // number of write or read transactions.
    localparam integer C_TRANSACTIONS_NUM = clogb2(C_M00_AXI_BURST_LEN-1);

    // Derived constants (COLOR_BITS, COLORS, KERNEL_SIZE, SCALING_BITS are module parameters above)
    localparam integer ARR_LEN           = KERNEL_SIZE * KERNEL_SIZE;   // Taps used by the core (9 for KERNEL_SIZE 3)
    localparam integer PL_DATA_WIDTH     = COLOR_BITS * COLORS;
    localparam integer IMAGE_WIDTH_BITS  = $clog2(MAX_IMAGE_WIDTH + 1);
    localparam integer IMAGE_HEIGHT_BITS = $clog2(MAX_IMAGE_HEIGHT + 1);

    // Master (AXI) interface wires
    wire start_w;
    wire [C_M00_AXI_DATA_WIDTH-1:0] w_data_bus;
    wire [C_TRANSACTIONS_NUM-1:0]   w_count_bus;
    wire [C_M00_AXI_DATA_WIDTH-1:0] w_offset_bus;
    wire w_slv_ready;
    wire w_data_valid;
    wire w_done;

    wire start_r;
    wire [C_M00_AXI_DATA_WIDTH-1:0] r_data_bus;
    wire [C_TRANSACTIONS_NUM-1:0]   r_count_bus;
    wire [C_M00_AXI_DATA_WIDTH-1:0] r_offset_bus;
    wire r_slv_valid;
    wire r_data_ready;
    wire r_done;

    // HIP core wires, carried between the slave user logic and the glue below
    wire        core_busy;
    wire        core_done;
    wire        core_error;
    wire        start_pulse;
    wire        soft_reset;
    wire        axi_busy;
    wire        core_rst_n;
    reg         soft_pend;
    wire [2:0]  algorithm;
    wire [7:0]  threshold;
    wire [23:0] rgb;
    wire [31:0] img_width;
    wire [31:0] img_height;
    wire [3:0]  kernel_size;
    wire [15:0] kernel_scale;
    wire [8*25-1:0] kernel_flat;
    wire        irq;
    wire [31:0] pipe_ops;

    // transform_ctrl wires driven by the glue logic
    wire start_transform;
    wire transform_busy;
    wire [IMAGE_WIDTH_BITS-1:0]  image_width;
    wire [IMAGE_HEIGHT_BITS-1:0] image_height;
    wire [PL_DATA_WIDTH-1:0]     gs_scaling;
    wire [COLOR_BITS-1:0]        thrs_setpoint;
    wire [SCALING_BITS-1:0]      scaling_factor;
    wire        en_gs;
    wire        en_thrs;
    wire        en_conv;
    wire        en_sobel;
    wire        en_gs_post;
    wire        en_thrs_post;
    wire signed [ARR_LEN*COLOR_BITS-1:0] kernel_taps;

    // Instantiation of Axi Bus Interface S00_AXI
    hip_transform_ctrl_slave_lite_v1_0_S00_AXI # (
        .C_S_AXI_DATA_WIDTH(C_S00_AXI_DATA_WIDTH),
        .C_S_AXI_ADDR_WIDTH(C_S00_AXI_ADDR_WIDTH)
    ) hip_transform_ctrl_slave_lite_v1_0_S00_AXI_inst (
        .S_AXI_ACLK(axi_aclk),
        .S_AXI_ARESETN(axi_aresetn),
        .S_AXI_AWADDR(s00_axi_awaddr),
        .S_AXI_AWPROT(s00_axi_awprot),
        .S_AXI_AWVALID(s00_axi_awvalid),
        .S_AXI_AWREADY(s00_axi_awready),
        .S_AXI_WDATA(s00_axi_wdata),
        .S_AXI_WSTRB(s00_axi_wstrb),
        .S_AXI_WVALID(s00_axi_wvalid),
        .S_AXI_WREADY(s00_axi_wready),
        .S_AXI_BRESP(s00_axi_bresp),
        .S_AXI_BVALID(s00_axi_bvalid),
        .S_AXI_BREADY(s00_axi_bready),
        .S_AXI_ARADDR(s00_axi_araddr),
        .S_AXI_ARPROT(s00_axi_arprot),
        .S_AXI_ARVALID(s00_axi_arvalid),
        .S_AXI_ARREADY(s00_axi_arready),
        .S_AXI_RDATA(s00_axi_rdata),
        .S_AXI_RRESP(s00_axi_rresp),
        .S_AXI_RVALID(s00_axi_rvalid),
        .S_AXI_RREADY(s00_axi_rready),

        // HIP user logic connections
        .core_busy(core_busy),
        .core_done(core_done),
        .core_error(core_error),
        .start_pulse(start_pulse),
        .soft_reset(soft_reset),
        .algorithm(algorithm),
        .threshold(threshold),
        .rgb(rgb),
        .img_width(img_width),
        .img_height(img_height),
        .kernel_size(kernel_size),
        .kernel_scale(kernel_scale),
        .kernel_flat(kernel_flat),
        .irq(irq),
        .pipe_ops(pipe_ops)
    );

    // Instantiation of Axi Bus Interface M00_AXI
    hip_transform_ctrl_master_full_v1_0_M00_AXI # (
        .C_M_TARGET_SLAVE_BASE_ADDR(C_M00_AXI_TARGET_SLAVE_BASE_ADDR),
        .C_M_AXI_BURST_LEN(C_M00_AXI_BURST_LEN),
        .C_M_AXI_ID_WIDTH(C_M00_AXI_ID_WIDTH),
        .C_M_AXI_ADDR_WIDTH(C_M00_AXI_ADDR_WIDTH),
        .C_M_AXI_DATA_WIDTH(C_M00_AXI_DATA_WIDTH),
        .C_M_AXI_AWUSER_WIDTH(C_M00_AXI_AWUSER_WIDTH),
        .C_M_AXI_ARUSER_WIDTH(C_M00_AXI_ARUSER_WIDTH),
        .C_M_AXI_WUSER_WIDTH(C_M00_AXI_WUSER_WIDTH),
        .C_M_AXI_RUSER_WIDTH(C_M00_AXI_RUSER_WIDTH),
        .C_M_AXI_BUSER_WIDTH(C_M00_AXI_BUSER_WIDTH)
    ) hip_transform_ctrl_master_full_v1_0_M00_AXI_inst (
        // Write Interface
        .start_w(start_w),
        .w_data_bus(w_data_bus),
        .w_count_bus(w_count_bus),
        .w_offset_bus(w_offset_bus),
        .w_slv_ready(w_slv_ready),
        .w_data_valid(w_data_valid),
        .w_done(w_done),

        // Read Interface
        .start_r(start_r),
        .r_data_bus(r_data_bus),
        .r_count_bus(r_count_bus),
        .r_offset_bus(r_offset_bus),
        .r_slv_valid(r_slv_valid),
        .r_data_ready(r_data_ready),
        .r_done(r_done),

        // AXI interface busy signal
        .axi_busy(axi_busy),          // Gates the core reset

        .M_AXI_ACLK(axi_aclk),
        .M_AXI_ARESETN(core_rst_n),   // Master follows the core reset so it restarts clean
        .M_AXI_AWID(m00_axi_awid),
        .M_AXI_AWADDR(m00_axi_awaddr),
        .M_AXI_AWLEN(m00_axi_awlen),
        .M_AXI_AWSIZE(m00_axi_awsize),
        .M_AXI_AWBURST(m00_axi_awburst),
        .M_AXI_AWLOCK(m00_axi_awlock),
        .M_AXI_AWCACHE(m00_axi_awcache),
        .M_AXI_AWPROT(m00_axi_awprot),
        .M_AXI_AWQOS(m00_axi_awqos),
        .M_AXI_AWUSER(m00_axi_awuser),
        .M_AXI_AWVALID(m00_axi_awvalid),
        .M_AXI_AWREADY(m00_axi_awready),
        .M_AXI_WDATA(m00_axi_wdata),
        .M_AXI_WSTRB(m00_axi_wstrb),
        .M_AXI_WLAST(m00_axi_wlast),
        .M_AXI_WUSER(m00_axi_wuser),
        .M_AXI_WVALID(m00_axi_wvalid),
        .M_AXI_WREADY(m00_axi_wready),
        .M_AXI_BID(m00_axi_bid),
        .M_AXI_BRESP(m00_axi_bresp),
        .M_AXI_BUSER(m00_axi_buser),
        .M_AXI_BVALID(m00_axi_bvalid),
        .M_AXI_BREADY(m00_axi_bready),
        .M_AXI_ARID(m00_axi_arid),
        .M_AXI_ARADDR(m00_axi_araddr),
        .M_AXI_ARLEN(m00_axi_arlen),
        .M_AXI_ARSIZE(m00_axi_arsize),
        .M_AXI_ARBURST(m00_axi_arburst),
        .M_AXI_ARLOCK(m00_axi_arlock),
        .M_AXI_ARCACHE(m00_axi_arcache),
        .M_AXI_ARPROT(m00_axi_arprot),
        .M_AXI_ARQOS(m00_axi_arqos),
        .M_AXI_ARUSER(m00_axi_aruser),
        .M_AXI_ARVALID(m00_axi_arvalid),
        .M_AXI_ARREADY(m00_axi_arready),
        .M_AXI_RID(m00_axi_rid),
        .M_AXI_RDATA(m00_axi_rdata),
        .M_AXI_RRESP(m00_axi_rresp),
        .M_AXI_RLAST(m00_axi_rlast),
        .M_AXI_RUSER(m00_axi_ruser),
        .M_AXI_RVALID(m00_axi_rvalid),
        .M_AXI_RREADY(m00_axi_rready)
    );

    // ---------------- HIP Glue ----------------

    // Core status back to the slave
    assign core_busy  = transform_busy;   // BUSY bit comes from the controller
    assign core_error = 1'b0;

    // SOFT_RESET is held pending and applied only when no AXI burst is outstanding
    always @(posedge axi_aclk) begin
        if (!axi_aresetn)         soft_pend <= 1'b0;
        else if (soft_reset)      soft_pend <= 1'b1;
        else if (!axi_busy)       soft_pend <= 1'b0;
    end

    // One-cycle core reset when a pending soft reset meets an idle AXI master
    assign core_rst_n = axi_aresetn & ~(soft_pend & ~axi_busy);

    // Interrupt: the latched IRQ flag from the slave (cleared by writing 1 to 0x30)
    assign int_done = irq;

    // Settings from the slave into transform_ctrl
    assign start_transform = start_pulse;               // START starts a transform

    // OPS bit 31 selects the custom pipeline; otherwise CTRL.ALGORITHM is the preset
    wire        pipe_custom = pipe_ops[31];

    // Determine the spatial operation based on the custom pipeline or the algorithm setting
    wire [1:0]  spatial     = pipe_custom ? pipe_ops[3:2] :
                              (algorithm == 3'd3) ? 2'd1 :
                              (algorithm == 3'd4) ? 2'd2 : 2'd0;   // 0 none, 1 sobel, 2 convolution, 3 none

    // Image and kernel settings to the core
    assign image_width     = img_width[IMAGE_WIDTH_BITS-1:0];          // low bits the controller uses
    assign image_height    = img_height[IMAGE_HEIGHT_BITS-1:0];        // low bits the controller uses
    assign gs_scaling      = rgb[PL_DATA_WIDTH-1:0];                   // RGB register as greyscale weights
    assign thrs_setpoint   = threshold;                                // THRESHOLD register
    assign scaling_factor  = kernel_scale;                             // full 16-bit signed KSCALE, passed straight through
    assign kernel_taps     = kernel_flat[ARR_LEN*COLOR_BITS-1:0];      // Core uses taps 0..8 (row-major 3x3)

    // Enable signals for the various processing stages
    assign en_gs           = pipe_custom ? pipe_ops[0] : (algorithm == 3'd1) || (algorithm == 3'd2); // Greyscale before the spatial stage
    assign en_thrs         = pipe_custom ? pipe_ops[1] : (algorithm == 3'd2);                        // Threshold before the spatial stage
    assign en_sobel        = (spatial == 2'd1);                        // Sobel select
    assign en_conv         = (spatial == 2'd2);                        // Convolution select, excludes sobel
    assign en_gs_post      = pipe_custom & pipe_ops[4];                // Greyscale after the spatial stage, custom only
    assign en_thrs_post    = pipe_custom & pipe_ops[5];                // Threshold after the spatial stage, custom only
    // ---------------- end HIP glue ----------------

    // ---------------- transform_ctrl ----------------
    transform_ctrl #(
        .AXI_DATA_WIDTH(C_M00_AXI_DATA_WIDTH),
        .AXI_BEATS(C_M00_AXI_BURST_LEN),
        .COLOR_BITS(COLOR_BITS),
        .COLORS(COLORS),
        .TRANSACTION_WIDTH(C_TRANSACTIONS_NUM),
        .KERNEL_SIZE(KERNEL_SIZE),
        .SCALING_BITS(SCALING_BITS),
        .MAX_IMAGE_WIDTH(MAX_IMAGE_WIDTH),
        .MAX_IMAGE_HEIGHT(MAX_IMAGE_HEIGHT)
    ) tc_inst (
        .clk(axi_aclk),
        .rst_n(core_rst_n),           // SOFT_RESET reaches the core here

        // Start signals from transform controller to AXI interface
        .start_w(start_w),
        .start_r(start_r),

        // Write interface
        .w_data_bus(w_data_bus),
        .w_count_bus(w_count_bus),
        .w_offset_bus(w_offset_bus),
        .w_slv_ready(w_slv_ready),
        .w_data_valid(w_data_valid),
        .w_done(w_done),

        // Read interface
        .r_data_bus(r_data_bus),
        .r_count_bus(r_count_bus),
        .r_offset_bus(r_offset_bus),
        .r_slv_valid(r_slv_valid),
        .r_data_ready(r_data_ready),
        .r_done(r_done),

        // Control signals for the transform operation
        .start_transform(start_transform),
        .en_gs(en_gs),
        .en_thrs(en_thrs),
        .en_conv(en_conv),
        .en_sobel(en_sobel),
        .en_gs_post(en_gs_post),
        .en_thrs_post(en_thrs_post),
        .transform_busy(transform_busy),
        .done_pulse(core_done),

        // Configuration Signals for the transform operation
        .image_width(image_width),
        .image_height(image_height),

        // Scaling factors for grayscale and threshold operations
        .gs_scaling(gs_scaling),
        .thrs_setpoint(thrs_setpoint),

        // Kernel Inputs
        .kernel(kernel_taps),
        .scaling_factor(scaling_factor)
    );

    // User logic ends

endmodule
