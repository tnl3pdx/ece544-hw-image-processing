# API Documentation: UART Firmware and HIP Driver

**Author:** Sajida Sayyad
**Scope:** the FreeRTOS UART application (`uart_app.c`) and the HIP driver (`MBWB_HIP.h` / `MBWB_HIP.c`). The transform controller, convolution unit, and DDR job logic are not covered here.
**Status:** implemented and tested unless marked otherwise.

## Part 1: UART protocol (PC to board)

### 1.1 Frame format

Every frame, in both directions:

| Field | Size | Value |
|---|---|---|
| SYNC | 1 byte | `0xA5` |
| TYPE | 1 byte | `0x01` COMMAND, `0x02` DATA, `0x03` RESPONSE |
| LEN_LO, LEN_HI | 2 bytes | Payload length, little-endian. 0 to 256. |
| PAYLOAD | LEN bytes | Content, defined by TYPE and opcode |
| CHECKSUM | 1 byte | XOR of TYPE, LEN_LO, LEN_HI, and every PAYLOAD byte |

Frames with a bad checksum or a length over 256 are dropped. The parser then waits for the next `0xA5`.

**Example, PING:** `A5 01 01 00 01 01`. Reply: `A5 03 02 00 01 00 00`.

### 1.2 Commands (TYPE 0x01)

| Opcode | Name | Payload | Length | Effect |
|---|---|---|---|---|
| 0x01 | PING | `01` | 1 | No change. Confirms the link. |
| 0x10 | SET_THRESHOLD | `10 t` | 2 | Stores threshold `t` (0 to 255). |
| 0x11 | SET_RGB | `11 R G B` | 4 | Stores RGB weights. |
| 0x12 | SET_ALGORITHM | `12 a` | 2 | Stores algorithm `a` (0 to 3). Values above 3 return BAD_ARG. |

Any other opcode returns UNKNOWN_OPCODE.

### 1.3 Responses (TYPE 0x03)

Payload is `[opcode][status]`, where opcode is the command being answered.

| Status | Name | Meaning |
|---|---|---|
| 0x00 | OK | Command accepted |
| 0x01 | BAD_LENGTH | Payload length wrong for this opcode |
| 0x02 | UNKNOWN_OPCODE | Opcode not defined |
| 0x03 | BAD_ARG | Argument out of range |
| 0x04 | HW_ERROR | DMA failed or timed out, or the done signal is not connected |

### 1.4 Data (TYPE 0x02)

- Request: payload is raw pixel bytes, up to 256 bytes per frame. When `HIP_DMA_ENABLE` is 1, the length must be non-zero and a multiple of 4.
- Reply: a DATA frame (TYPE 0x02) of the same length, holding the processed bytes.
- Error reply: RESPONSE with opcode `0x20` and status HW_ERROR (`0x04`) or BAD_LENGTH (`0x01`).

Larger images must be split into frames by the host.

### 1.5 Build switches (in `uart_app.c`)

| Switch | Current | Meaning |
|---|---|---|
| `HIP_PRESENT` | 0 | 1 writes settings to the HIP registers. 0 stores them in software only. |
| `HIP_DMA_ENABLE` | 1 | 1 sends data through FSL and the DMA. 0 returns data unchanged. |
| `HIP_DONE_IRQ` | 0 | 1 enables the done interrupt. Not connected yet, so 0. |
| `UART_BOOT_BANNER` | 1 | Sends `ECE544 uart_app ready` at startup. |

## Part 2: Firmware functions (`uart_app.c`)

These are internal to the firmware. Listed here so the interfaces are clear.

| Function | Input | Output | Purpose |
|---|---|---|---|
| `parser_feed(p, byte)` | parser state, one byte | 1 when a complete valid frame is ready | Builds frames from the byte stream |
| `route_frame(frame)` | frame | none | Sends COMMAND to the command queue, DATA to the data queue. Drops on full. |
| `queue_wire(type, payload, len)` | type, payload, length | none | Encodes a frame with checksum and queues it for transmit |
| `queue_response(opcode, status)` | opcode, status | none | Queues a 2-byte RESPONSE |
| `hip_write_settings(settings)` | settings struct | none | Writes threshold, RGB, algorithm to HIP registers (only when `HIP_PRESENT` is 1) |
| `hip_apply_current_settings()` | none | none | Copies stored settings and writes them to the HIP, under the hardware lock |
| `hip_store_chunk(src_offset, data, len)` | DDR offset, bytes, length (multiple of 4) | OK or XST_FAILURE | DMA S2MM: streams bytes into DDR through the HIP |
| `hip_read_result(dst_offset, out, len, wait_done)` | DDR offset, output buffer, length, wait flag | OK or XST_FAILURE | DMA MM2S: reads bytes back from DDR. `wait_done = 1` returns an error until the done interrupt exists. |
| `hip_process_chunk(data, len)` | bytes, length | OK or XST_FAILURE | Point-operation path: store, then read back at the same offset |

**Status of Part 2:** `hip_store_chunk` and `hip_read_result` are split as requested in PR #4. The point path passes on the board. `wait_done` is not usable until the done signal exists.

## Part 3: HIP driver API (`MBWB_HIP.h` / `MBWB_HIP.c`)

Used by the firmware or by test code to read and write the HIP control registers. The base address comes from Vivado's `XPAR_*` define once the packaged IP is in the block design. Until then, the header uses `0x80020000`.

### 3.1 Register offsets (control slave)

| Offset | Register | Access | Bits |
|---|---|---|---|
| 0x00 | CTRL | R/W | 0 START (pulse), 1 SOFT_RESET (pulse), 4:2 ALGORITHM (0 passthrough, 1 greyscale, 2 greyscale + threshold, 3 Sobel, 4 convolution), 7:5 reserved (write 0) |
| 0x04 | THRESHOLD | R/W | 7:0 |
| 0x08 | RGB | R/W | 7:0 R, 15:8 G, 23:16 B |
| 0x0C | STATUS | RO | 0 BUSY, 1 DONE (sticky, same as IRQ bit 0), 2 ERROR, 3 KERNEL_ACK |
| 0x10 | IMG_WIDTH | R/W | 31:0 |
| 0x14 | IMG_HEIGHT | R/W | 31:0 |
| 0x18 | KERNEL_SIZE | R/W | 3:0 size (3 or 5). 7:4 read only: largest size the build convolves (0 on older builds, meaning 3). |
| 0x1C | KERNEL_SCALE | R/W | 15:0 signed |
| 0x20 | KERNEL_INDEX | R/W | 4:0 |
| 0x24 | KERNEL_DATA | R/W | 7:0, signed. Index advances after each write. |
| 0x30 | IRQ | R/W1C | 0 PENDING. Set when a transform finishes. Write 1 to clear. |
| 0x34 | OPS | R/W | 31 CUSTOM (1 = use bits 5:0, 0 = CTRL.ALGORITHM preset). 0 PRE_GREY, 1 PRE_THRESH, 3:2 SPATIAL (0 none, 1 Sobel, 2 convolution, 3 reserved), 4 POST_GREY, 5 POST_THRESH. 30:6 reserved (write 0). |

START and SOFT_RESET read back as 0. Writes to START, SOFT_RESET, and KERNEL_DATA are ignored while BUSY is set.

### 3.2 Functions

| Function | Purpose | Returns |
|---|---|---|
| `MBWB_HIP_ReadReg(offset)` | Read a register | value |
| `MBWB_HIP_WriteReg(offset, value)` | Write a register | none |
| `MBWB_HIP_GetStatus()` | Read STATUS | status word |
| `MBWB_HIP_IsBusy()` | BUSY bit | 1 or 0 |
| `MBWB_HIP_WaitNotBusy(max_polls)` | Poll until not busy | OK or ERR_TIMEOUT |
| `MBWB_HIP_IsIrqPending()` | Read IRQ bit 0 | 1 or 0 |
| `MBWB_HIP_ClearIrq()` | Write 1 to IRQ bit 0 to clear it | none |
| `MBWB_HIP_SetAlgorithm(algo)` | Set ALGORITHM, 0 to 4, and clear OPS (CUSTOM = 0) so the preset is used. | OK, ERR_ARG, ERR_BUSY |
| `MBWB_HIP_SetPipeline(&p)` | Set OPS from `MBWB_HIP_Pipeline_t`: pre greyscale and threshold, one spatial stage (none, Sobel, convolution), post greyscale and threshold. | OK, ERR_ARG (NULL or spatial 3), ERR_BUSY |
| `MBWB_HIP_Start()` | Set START, keep algorithm | OK or ERR_BUSY |
| `MBWB_HIP_SoftReset()` | Set SOFT_RESET, keep algorithm | OK or ERR_BUSY |
| `MBWB_HIP_SetThreshold(t)` | Set THRESHOLD | OK or ERR_BUSY |
| `MBWB_HIP_GetThreshold()` | Read THRESHOLD | value |
| `MBWB_HIP_SetRGB(r, g, b)` | Set RGB weights | OK or ERR_BUSY |
| `MBWB_HIP_GetRGB(&r, &g, &b)` | Read RGB weights | none |
| `MBWB_HIP_WriteSettings(&s)` | Write all settings from a struct | OK, ERR_ARG, ERR_BUSY |
| `MBWB_HIP_ReadSettings(&s)` | Read all settings into a struct | none |
| `MBWB_HIP_SetImageSize(w, h)` | Set IMG_WIDTH and IMG_HEIGHT | OK or ERR_BUSY |
| `MBWB_HIP_GetImageSize(&w, &h)` | Read image size | none |
| `MBWB_HIP_SetKernelSize(n)` | Set KERNEL_SIZE. Accepts 3, or 5 when `MBWB_HIP_GetKernelSizeMax()` is 5. | OK, ERR_ARG, ERR_BUSY |
| `MBWB_HIP_GetKernelSize()` | Read KERNEL_SIZE | value |
| `MBWB_HIP_GetKernelSizeMax()` | Largest kernel the hardware convolves, from KERNEL_SIZE bits 7:4 | 3 or 5 |
| `MBWB_HIP_SetKernelScale(s)` | Set KERNEL_SCALE divisor to s if s<0. If s>=0 then sets divisor to s+1. Divisor is rounded down to closest power of 2.| OK, ERR_ARG, ERR_BUSY |
| `MBWB_HIP_GetKernelScale()` | Read s back from KERNEL_SCALE | s |
| `MBWB_HIP_LoadKernel(coeffs, count)` | Write n×n coefficients from index 0 | OK, ERR_ARG, ERR_BUSY, ERR_TIMEOUT |

### 3.3 Bus access behaviour

These points describe what software observes when it reads and writes the control registers over AXI4-Lite. They do not describe the internal bus state machine.

- Each register access is a single AXI4-Lite read or write transfer. The address is the register offset from the base in section 3.1.
- START (CTRL bit 0) takes effect one clock cycle after the write. The hardware sees a one-cycle pulse, and the bit reads back as 0.
- SOFT_RESET (CTRL bit 1) behaves the same way as START and also reads back as 0.
- Writes to START, SOFT_RESET, and KERNEL_DATA are ignored while BUSY is set. The bus transfer still completes normally, so the driver must check BUSY before writing.
- KERNEL_INDEX advances only on KERNEL_DATA writes, never on reads.
- KERNEL_DATA reads return the coefficient at the current KERNEL_INDEX, sign-extended to 32 bits. Reading does not change the index.
- STATUS reads return BUSY, ERROR, and KERNEL_ACK live. DONE follows IRQ bit 0, so it stays set until the IRQ is cleared. A write to offset 0x0C is accepted on the bus but does not change what is read back.
- IRQ (0x30) bit 0 is set by the controller when a transform finishes and stays set until software writes 1 to bit 0. START does not clear it. Writing 0 has no effect.
- Offsets 0x38 to 0x3C are not part of the map. Do not use them. They are storage left by the template and return whatever was last written there.

The transform controller's DDR transfers (AXI4 master, bursts) are not part of this interface and are documented separately by the transform controller owner.

### 3.4 Return codes

| Code | Value | Meaning |
|---|---|---|
| `MBWB_HIP_OK` | 0 | Success |
| `MBWB_HIP_ERR_ARG` | -1 | Argument out of range |
| `MBWB_HIP_ERR_BUSY` | -2 | HIP is busy, change refused |
| `MBWB_HIP_ERR_TIMEOUT` | -3 | Poll or write did not complete |

### 3.5 Limits and notes

- `MBWB_HIP_LoadKernel` depends on KERNEL_ACK, which is a placeholder in the current slave logic. Its behaviour may change.
- With CUSTOM set, the pipeline runs pre point stage, then spatial stage, then post point stage. Convolution excludes the spatial Sobel stage. The post stage works after any spatial stage, convolution included.
- Threshold without greyscale compares each R, G, B channel separately.
- SPATIAL value 3 is reserved. The hardware treats it as none, and the driver rejects it.
- `MBWB_HIP_ReadSettings` reports the last CTRL.ALGORITHM preset. While CUSTOM is set, that value does not describe the pipeline.
- ALGORITHM writes are not blocked while BUSY in the current slave logic. The driver checks BUSY before writing them.
- Algorithm 2 enables greyscale and threshold together, so threshold works without selecting algorithm 1. Output is 0x00 or 0xFF per channel. RGB holds the greyscale weights, so set them before use.
- The IP parameter KERNEL_SIZE (default 5) sets the largest kernel. With KERNEL_SIZE 5, a 5x5 kernel uses all 25 coefficients. A 3x3 kernel (KERNEL_SIZE register 3) uses coefficients 0 to 8, which the hardware places in the centre of the 5x5 window with zeros around it, so the result matches a 3x3 window. Sobel is always 3x3.
- Borders mirror without repeating the edge pixel (mirror-101). When the image is narrower than the window, the reflection repeats, as numpy's `reflect` mode does.
- UART `SET_KERNEL` (0x17) takes 9 coefficients and a 2-byte scale (length 12) for 3x3, or 25 coefficients and a 2-byte scale (length 28) for 5x5. A 5x5 kernel on a 3x3-only build returns BAD_ARG.

## Part 4: Test status

| Test | Result |
|---|---|
| UART protocol, 9 checks, on the board with DMA enabled | 9 of 9 pass |
| Firmware store and read split (point path), on the board | Pass |
| AXI4-Lite control slave, 23 checks in simulation | 23 of 23 pass |
| Driver host test, 26 checks against a simulated register file | 26 of 26 pass |
| Driver built into the Vitis project | Not yet done |
