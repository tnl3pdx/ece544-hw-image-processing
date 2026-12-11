/**
 * @file fifo_param.sv
 * @brief Synchronous First-Word-Fall-Through (FWFT) Parameterized FIFO
 *
 * @author Original: chipverify.com Modified by: Truong Le
 *
 * @details
 * This module instantiates a synchronous FIFO adapted to be a First-Word-Fall-Through (FWFT) FIFO.
 * Original design sourced from chipverify.com/verilog/synchronous-fifo.
 *
 */

module fifo_param #(
    parameter int DATA_WIDTH = 24,
    parameter int FIFO_DEPTH = 16
) (
    // Clock and Reset
    input logic clk,
    input logic rst_n,

    // Enable Signals
    input logic wr_en,
    input logic rd_en,

    // Data In and Out
    input  logic [DATA_WIDTH-1:0] data_in,
    output logic [DATA_WIDTH-1:0] data_out,

    // Status Signals
    output logic empty,
    output logic full,
    output logic [$clog2(FIFO_DEPTH)-1:0] count
);

  logic [$clog2(FIFO_DEPTH)-1:0] wptr, rptr;
  logic [DATA_WIDTH-1:0] fifo[FIFO_DEPTH];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      wptr <= 0;
    end else begin
      if (wr_en & !full) begin
        fifo[wptr] <= data_in;
        wptr <= wptr + 1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rptr <= 0;
    end else begin
      if (rd_en & !empty) begin
        rptr <= rptr + 1;
      end
    end
  end

  assign data_out = fifo[rptr];

  assign full = (wptr + 1'b1) == rptr;
  assign empty = wptr == rptr;
  assign count = wptr - rptr;

endmodule : fifo_param
