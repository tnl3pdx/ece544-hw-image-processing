/**
 * @file hip_transform_ctrl_slave_lite_v1_0_S00_AXI.v
 * @brief AXI slave interface for HIP transform control.
 * @author Original: Xilinx Inc. Modified by: Sajida Sayyad
 *
 * @details
 * This module implements the AXI slave interface for the HIP transform control,
 * handling read and write transactions with the MicroBlaze peripheral interface.
 * The Microblaze communicates with the HIP transform control through this AXI slave interface.
 *
 * Register Map (byte offset):
 * 0x00 : CTRL       (RW)   [0] START (pulse), [1] SOFT_RESET (pulse), [4:2] ALGORITHM
 * 0x04 : THRESHOLD  (RW)   [7:0] unsigned threshold value
 * 0x08 : RGB        (RW)   [7:0] R, [15:8] G, [23:16] B greyscale weights	(8-bit Q0.8 fixed-point)
 * 0x0C : STATUS     (RO)   [0] BUSY, [1] DONE, [2] ERROR, [3] KERNEL_ACK
 * 0x10 : IMG_WIDTH  (RW)   image width in pixels
 * 0x14 : IMG_HEIGHT (RW)   image height in pixels
 * 0x18 : KSIZE      (RW)   [3:0] kernel size in pixels
 * 0x1C : KSCALE     (RW)   [15:0], signed kernel scale
 * 0x20 : KIDX       (RW)   [4:0] index of the next coefficient
 * 0x24 : KDATA      (RW)   [7:0] signed coefficient at KIDX; a write stores it and advances KIDX
 * 0x28 : reserved           reads 0
 * 0x2C : reserved           reads 0
 * 0x30 : IRQ        (RW1C) [0] done pending, write 1 to clear
 * 0x34 : OPS        (RW)   pipeline select; bit 31 = custom pipeline
 * 0x38 : scratch    (RW)   general-purpose storage, not used by HIP logic
 * 0x3C : scratch    (RW)   general-purpose storage, not used by HIP logic
 *
 * @note Assistance of AI tools from Anthropic Claude has been used in the development of this module.
 *
 */

`timescale 1 ns / 1 ps

    module hip_transform_ctrl_slave_lite_v1_0_S00_AXI #
    (
        // Users to add parameters here

        // User parameters ends
        // Do not modify the parameters beyond this line

        // Width of S_AXI data bus
        parameter integer C_S_AXI_DATA_WIDTH    = 32,
        // Width of S_AXI address bus
        parameter integer C_S_AXI_ADDR_WIDTH    = 6
    )
    (
        // Users to add ports here
        // HIP core interface (the glue in the wrapper connects these)
        input wire  core_busy,               // 1 while the controller is working
        input wire  core_done,               // 1-cycle pulse when a transform finishes
        input wire  core_error,              // error flag from the core (always 0 for now)
        output wire start_pulse,             // 1-cycle START pulse from CTRL bit 0
        output wire soft_reset,              // 1-cycle SOFT_RESET pulse from CTRL bit 1
        output wire [2:0] algorithm,         // operation select from CTRL bits 4:2
        output wire [7:0] threshold,         // THRESHOLD value
        output wire [23:0] rgb,              // RGB register, greyscale weights
        output wire [31:0] img_width,        // WIDTH register
        output wire [31:0] img_height,       // HEIGHT register
        output wire [3:0] kernel_size,       // KSIZE register
                output wire [15:0] kernel_scale,     // KSCALE register, signed -32768..32767
        output wire [8*25-1:0] kernel_flat,  // all 25 kernel coefficients packed
        output wire irq,                     // interrupt, held until cleared at 0x30
        output wire [31:0] pipe_ops,         // OPS register at 0x34, custom pipeline select

        // User ports ends
        // Do not modify the ports beyond this line

        // Global Clock Signal
        input wire  S_AXI_ACLK,
        // Global Reset Signal. This Signal is Active LOW
        input wire  S_AXI_ARESETN,
        // Write address (issued by master, acceped by Slave)
        input wire [C_S_AXI_ADDR_WIDTH-1 : 0] S_AXI_AWADDR,
        // Write channel Protection type.
        input wire [2 : 0] S_AXI_AWPROT,
        // Write address valid.
        input wire  S_AXI_AWVALID,
        // Write address ready.
        output wire  S_AXI_AWREADY,
        // Write data (issued by master, acceped by Slave)
        input wire [C_S_AXI_DATA_WIDTH-1 : 0] S_AXI_WDATA,
        // Write strobes.
        input wire [(C_S_AXI_DATA_WIDTH/8)-1 : 0] S_AXI_WSTRB,
        // Write valid.
        input wire  S_AXI_WVALID,
        // Write ready.
        output wire  S_AXI_WREADY,
        // Write response.
        output wire [1 : 0] S_AXI_BRESP,
        // Write response valid.
        output wire  S_AXI_BVALID,
        // Response ready.
        input wire  S_AXI_BREADY,
        // Read address (issued by master, acceped by Slave)
        input wire [C_S_AXI_ADDR_WIDTH-1 : 0] S_AXI_ARADDR,
        // Protection type.
        input wire [2 : 0] S_AXI_ARPROT,
        // Read address valid.
        input wire  S_AXI_ARVALID,
        // Read address ready.
        output wire  S_AXI_ARREADY,
        // Read data (issued by slave)
        output wire [C_S_AXI_DATA_WIDTH-1 : 0] S_AXI_RDATA,
        // Read response.
        output wire [1 : 0] S_AXI_RRESP,
        // Read valid.
        output wire  S_AXI_RVALID,
        // Read ready.
        input wire  S_AXI_RREADY
    );

    // AXI4LITE signals
    reg [C_S_AXI_ADDR_WIDTH-1 : 0] axi_awaddr;
    reg axi_awready;
    reg axi_wready;
    reg [1 : 0] axi_bresp;
    reg axi_bvalid;
    reg [C_S_AXI_ADDR_WIDTH-1 : 0] axi_araddr;
    reg  axi_arready;
    reg [1 : 0] axi_rresp;
    reg axi_rvalid;

    // Example-specific design signals
    localparam integer ADDR_LSB = (C_S_AXI_DATA_WIDTH/32) + 1;
    localparam integer OPT_MEM_ADDR_BITS = 3;

    //-- Signals for user logic register space example
    //-- Number of Slave Registers 16
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg0;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg1;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg2;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg3;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg4;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg5;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg6;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg7;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg8;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg9;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg10;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg11;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg12;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg13;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg14;
    reg [C_S_AXI_DATA_WIDTH-1:0]    slv_reg15;
    integer     byte_index;

    // I/O Connections assignments
    assign S_AXI_AWREADY    = axi_awready;
    assign S_AXI_WREADY    = axi_wready;
    assign S_AXI_BRESP    = axi_bresp;
    assign S_AXI_BVALID    = axi_bvalid;
    assign S_AXI_ARREADY    = axi_arready;
    assign S_AXI_RRESP    = axi_rresp;
    assign S_AXI_RVALID    = axi_rvalid;

    //State machine varibles
    reg [1:0] state_write;
    reg [1:0] state_read;

    //State machine local parameters
    localparam Idle = 2'b00,Raddr = 2'b10,Rdata = 2'b11 ,Waddr = 2'b10, Wdata = 2'b11;

    // AXI4-Lite write channel. AW and W are accepted together, the address is
    // latched with its data beat, and slv_reg_wren fires only on that joint handshake.
    // (Replaces the template FSM, whose WREADY never deasserted, so a write beat could
    // land on a stale address or repeat.)
    reg aw_en;
    wire slv_reg_wren = axi_wready && S_AXI_WVALID && axi_awready && S_AXI_AWVALID;

	// AXI4-Lite write address handshake and control logic
    always @(posedge S_AXI_ACLK) begin
        if (S_AXI_ARESETN == 1'b0) begin
            axi_awready <= 1'b0;
            aw_en       <= 1'b1;
        end else begin
            if (~axi_awready && S_AXI_AWVALID && S_AXI_WVALID && aw_en) begin
                axi_awready <= 1'b1;
                aw_en       <= 1'b0;
            end else if (S_AXI_BREADY && axi_bvalid) begin
                aw_en       <= 1'b1;
                axi_awready <= 1'b0;
            end else begin
                axi_awready <= 1'b0;
            end
        end
    end

	// AXI4-Lite write address latching
    always @(posedge S_AXI_ACLK) begin
        if (S_AXI_ARESETN == 1'b0)
            axi_awaddr <= 0;
        else if (~axi_awready && S_AXI_AWVALID && S_AXI_WVALID && aw_en)
            axi_awaddr <= S_AXI_AWADDR;
    end

	// AXI4-Lite write data handshake and control logic
    always @(posedge S_AXI_ACLK) begin
        if (S_AXI_ARESETN == 1'b0)
            axi_wready <= 1'b0;
        else if (~axi_wready && S_AXI_WVALID && S_AXI_AWVALID && aw_en)
            axi_wready <= 1'b1;
        else
            axi_wready <= 1'b0;
    end

	// AXI4-Lite write response generation
    always @(posedge S_AXI_ACLK) begin
        if (S_AXI_ARESETN == 1'b0) begin
            axi_bvalid <= 1'b0;
            axi_bresp  <= 2'b0;
        end else if (axi_awready && S_AXI_AWVALID && ~axi_bvalid && axi_wready && S_AXI_WVALID) begin
            axi_bvalid <= 1'b1;
            axi_bresp  <= 2'b0;
        end else if (S_AXI_BREADY && axi_bvalid) begin
            axi_bvalid <= 1'b0;
        end
    end

    // Implement memory mapped register select and write logic generation (template)
    always @( posedge S_AXI_ACLK )
    begin
      if ( S_AXI_ARESETN == 1'b0 )
        begin
          slv_reg0 <= 0;
          slv_reg1 <= 0;
          slv_reg2 <= 0;
          slv_reg3 <= 0;
          slv_reg4 <= 0;
          slv_reg5 <= 0;
          slv_reg6 <= 0;
          slv_reg7 <= 0;
          slv_reg8 <= 0;
          slv_reg9 <= 0;
          slv_reg10 <= 0;
          slv_reg11 <= 0;
          slv_reg12 <= 0;
          slv_reg13 <= 0;
          slv_reg14 <= 0;
          slv_reg15 <= 0;
        end
      else begin
		// Write to slave registers on valid write enable signal
        if (slv_reg_wren)
          begin
            case ( axi_awaddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] )
              4'h0:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg0[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'h1:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg1[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'h2:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg2[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'h3:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg3[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'h4:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg4[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'h5:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg5[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'h6:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg6[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'h7:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg7[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'h8:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg8[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'h9:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg9[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'hA:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg10[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'hB:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg11[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'hC:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg12[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'hD:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg13[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'hE:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg14[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              4'hF:
                for ( byte_index = 0; byte_index <= (C_S_AXI_DATA_WIDTH/8)-1; byte_index = byte_index+1 )
                  if ( S_AXI_WSTRB[byte_index] == 1 ) begin
                    slv_reg15[(byte_index*8) +: 8] <= S_AXI_WDATA[(byte_index*8) +: 8];
                  end
              default : begin
                          slv_reg0 <= slv_reg0;
                          slv_reg1 <= slv_reg1;
                          slv_reg2 <= slv_reg2;
                          slv_reg3 <= slv_reg3;
                          slv_reg4 <= slv_reg4;
                          slv_reg5 <= slv_reg5;
                          slv_reg6 <= slv_reg6;
                          slv_reg7 <= slv_reg7;
                          slv_reg8 <= slv_reg8;
                          slv_reg9 <= slv_reg9;
                          slv_reg10 <= slv_reg10;
                          slv_reg11 <= slv_reg11;
                          slv_reg12 <= slv_reg12;
                          slv_reg13 <= slv_reg13;
                          slv_reg14 <= slv_reg14;
                          slv_reg15 <= slv_reg15;
                        end
            endcase
          end
      end
    end

    // Implement read state machine (template, unchanged)
    always @(posedge S_AXI_ACLK)
      begin
        if (S_AXI_ARESETN == 1'b0)
          begin
            axi_arready <= 1'b0;
            axi_rvalid <= 1'b0;
            axi_rresp <= 1'b0;
            state_read <= Idle;
          end
        else
          begin
            case(state_read)
              Idle:
                begin
                  if (S_AXI_ARESETN == 1'b1)
                    begin
                      state_read <= Raddr;
                      axi_arready <= 1'b1;
                    end
                  else state_read <= state_read;
                end
              Raddr:
                begin
                  if (S_AXI_ARVALID && S_AXI_ARREADY)
                    begin
                      state_read <= Rdata;
                      axi_araddr <= S_AXI_ARADDR;
                      axi_rvalid <= 1'b1;
                      axi_arready <= 1'b0;
                    end
                  else state_read <= state_read;
                end
              Rdata:
                begin
                  if (S_AXI_RVALID && S_AXI_RREADY)
                    begin
                      axi_rvalid <= 1'b0;
                      axi_arready <= 1'b1;
                      state_read <= Raddr;
                    end
                  else state_read <= state_read;
                end
             endcase
          end
      end

    // ---- HIP user logic ----
    // Word index map (byte address / 4):
    //   0 CTRL  1 THRESHOLD  2 RGB  3 STATUS(RO)  4 WIDTH  5 HEIGHT
    //   6 KSIZE 7 KSCALE     8 KIDX 9 KDATA       10 unused 11 unused
    //   12 (0x30) IRQ  13 (0x34) OPS
    // slv_reg_wren is defined with the write handshake above
    // word index of the current write (live address if AWVALID, else latched)
    wire [3:0] wr_idx = axi_awaddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB];

    // START is one-cycle and ignored while busy; SOFT_RESET is accepted while busy
    reg start_r;   // START flop
    reg soft_r;    // SOFT_RESET flop

	// START and SOFT_RESET flops for control register bits
    always @(posedge S_AXI_ACLK) begin
        if (S_AXI_ARESETN == 1'b0) begin
            start_r <= 1'b0;
            soft_r  <= 1'b0;
        end else begin
            start_r <= slv_reg_wren && (wr_idx == 4'd0) && S_AXI_WSTRB[0] && S_AXI_WDATA[0] && !core_busy;  // CTRL bit 0
            soft_r  <= slv_reg_wren && (wr_idx == 4'd0) && S_AXI_WSTRB[0] && S_AXI_WDATA[1];  // CTRL bit 1
        end
    end

	// START and SOFT_RESET pulse outputs
    assign start_pulse = start_r;
    assign soft_reset  = soft_r;

    // Settings driven to the core
    assign algorithm    = slv_reg0[4:2];      // CTRL bits 4:2
    assign threshold    = slv_reg1[7:0];      // THRESHOLD bits 7:0
    assign rgb          = slv_reg2[23:0];     // RGB bits 23:0
    assign img_width    = slv_reg4;           // WIDTH
    assign img_height   = slv_reg5;           // HEIGHT
    assign kernel_size  = slv_reg6[3:0];      // KSIZE bits 3:0
    assign kernel_scale = slv_reg7[15:0];     // KSCALE bits 15:0, signed two's complement
    assign pipe_ops     = slv_reg13;          // OPS register, word 13 (0x34), read back through the mux below
    reg              kack;                    // 1 once a coefficient has been written

	// IRQ latch
    reg irq_r;                                // stored interrupt flag
    assign irq = irq_r;                       // interrupt output

	// IRQ register write and clear logic
	always @(posedge S_AXI_ACLK) begin
        if (S_AXI_ARESETN == 1'b0)
            irq_r <= 1'b0;                    // reset clears it
        else if (core_done)
            irq_r <= 1'b1;                    // finished transform sets it (wins over a clear)
        else if (slv_reg_wren && (wr_idx == 4'd12) && S_AXI_WSTRB[0] && S_AXI_WDATA[0])
            irq_r <= 1'b0;                    // writing 1 to bit 0 at 0x30 clears it
    end

    // STATUS, read only; DONE is sticky and follows irq_r until cleared at 0x30
    wire [31:0] status_word = {28'd0, kack, core_error, irq_r, core_busy};

    // Convolution kernel storage, 25 signed 8-bit coefficients
    reg signed [7:0] kreg [0:24];             // Storage for the 25 kernel coefficients
    reg [4:0]        kidx;                    // Index of the next coefficient to write

    integer          k;                       // Reset loop counter

    wire wr_kidx = slv_reg_wren && (wr_idx == 4'd8);                  // Write to KIDX
    wire wr_kdat = slv_reg_wren && (wr_idx == 4'd9) && !core_busy;    // Write to KDATA, not while busy

	// Kernel write logic: KIDX sets the index, KDATA writes the coefficient at that index
	// Allows for custom sized kernels by writing coefficients individually
    always @(posedge S_AXI_ACLK) begin
        if (S_AXI_ARESETN == 1'b0) begin
            kidx <= 5'd0;
            kack <= 1'b0;
            for (k = 0; k < 25; k = k + 1)
                kreg[k] <= 8'sd0;             // clear all coefficients
        end else begin
            if (wr_kidx) begin
                kidx <= S_AXI_WDATA[4:0];     // Set the index from the write data
                kack <= 1'b0;                 // Clear the acknowledge flag
            end
            if (wr_kdat && kidx < 25) begin
                kreg[kidx] <= S_AXI_WDATA[7:0];   // Store the coefficient
                if (kidx < 24)
                    kidx <= kidx + 5'd1;          // Advance to the next slot
                kack <= 1'b1;                     // Set the acknowledge flag
            end
        end
    end

    genvar g;                                 // Loop variable for generate block
    generate                                  // Pack the kernel coefficients into a flat vector
        for (g = 0; g < 25; g = g + 1) begin : g_kernel
            assign kernel_flat[8*g +: 8] = kreg[g];   // Pack coefficient g into bits [8g +: 8]
        end
    endgenerate

    // KDATA read-back, coefficient at kidx, sign-extended (0 if out of range)
    wire [31:0] kdat_rd = (kidx < 25) ? {{24{kreg[kidx][7]}}, kreg[kidx]} : 32'd0;

    // Read mux
    // CTRL reads back with START/SOFT_RESET as 0; indices 10 and 11 return 0; index 12 returns the IRQ bit
    assign S_AXI_RDATA =
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'h0)  ? {slv_reg0[31:2], 2'b00} :    // CTRL register read-back, with START/SOFT_RESET as 0
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'h1)  ? slv_reg1 :                   // Read-back of THRESHOLD register
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'h2)  ? slv_reg2 :                   // Read-back of RGB weights
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'h3)  ? status_word :                // Read-back of status signals
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'h4)  ? slv_reg4 :                   // Read-back of image width
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'h5)  ? slv_reg5 :                   // Read-back of image height
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'h6)  ? slv_reg6 :                   // Read-back of kernel size
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'h7)  ? slv_reg7 :                   // Read-back of kernel scale
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'h8)  ? {27'd0, kidx} :              // Read-back of kernel index
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'h9)  ? kdat_rd :                    // Read-back of kernel data
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'hA)  ? 32'd0 :                      // Reserved, returns 0
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'hB)  ? 32'd0 :                      // Reserved, returns 0
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'hC)  ? {31'd0, irq_r} :             // Read-back of IRQ status
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'hD)  ? slv_reg13 :                  // Read-back of Operation Selection
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'hE)  ? slv_reg14 :                  // Read-back of register 14
        (axi_araddr[ADDR_LSB+OPT_MEM_ADDR_BITS:ADDR_LSB] == 4'hF)  ? slv_reg15 : 32'd0;           // Read-back of register 15
    // End HIP user logic

    // User logic ends

    endmodule
