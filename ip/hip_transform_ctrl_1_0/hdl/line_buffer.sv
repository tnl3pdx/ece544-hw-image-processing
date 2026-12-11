/**
 * @file line_buffer.sv
 * @brief Line Buffer Module
 * @author Waylon Cude
 *
 * @details
 * Single-line buffer. Write side and read side are independent so that one
 * line can be written while the same buffer is (harmlessly) being read, and so
 * a buffer that is being written never loses a read pointer update.
 *
 *  - write:  stores wr_data at wr_ptr while the buffer is not full. Writes to a
 *            full buffer are ignored (the owner must `clear` it first).
 *  - clear:  rewinds both pointers, freeing the buffer for a new line.
 *  - read:   while held high, streams out one pixel per cycle starting from
 *            the first one. rd_data is registered, so the first pixel shows up
 *            one cycle after read goes high. The read pointer stops at the
 *            write pointer, and rewinds whenever read is low.
 *
 * @note Assistance of AI tools from Anthropic Claude has been used in the development of this module.
 */

module line_buffer #(
    parameter int DATA_WIDTH = 24,
    parameter int IMAGE_WIDTH_BITS = 11
) (
    input logic clk,
    input logic rst_n,
    input logic write,
    input logic read,
    // freezes the read side (pointer and rd_data) without rewinding it
    input logic hold,

    input logic [IMAGE_WIDTH_BITS-1:0] width,

    input  logic [DATA_WIDTH-1:0] wr_data,
    output logic [DATA_WIDTH-1:0] rd_data,

    input  logic clear,
    output logic full,
    output logic empty

);

  logic [IMAGE_WIDTH_BITS-1:0] rd_ptr;
  logic [IMAGE_WIDTH_BITS-1:0] wr_ptr;

  logic [DATA_WIDTH-1:0] data[(1 << IMAGE_WIDTH_BITS) - 1:0];

  assign full  = wr_ptr >= width;
  assign empty = rd_ptr == wr_ptr;

  // write side
  always_ff @(posedge clk) begin
    if (!rst_n || clear) begin
      wr_ptr <= '0;
    end else if (write && !full) begin
      wr_ptr <= wr_ptr + 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (write && !full && !clear) data[wr_ptr] <= wr_data;
  end

  // read side
  always_ff @(posedge clk) begin
    if (!rst_n || clear || !read) begin
      rd_ptr <= '0;
    end else if (!empty && !hold) begin
      rd_ptr <= rd_ptr + 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (read && !empty && !hold) rd_data <= data[rd_ptr];
  end

endmodule
