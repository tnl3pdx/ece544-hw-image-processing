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
| 0x12 | SET_ALGORITHM | `12 a` | 2 | Stores algorithm `a` (0 to 3). Values above 3 return BAD_ARG. Value 3 (Sobel) is reserved and has no hardware operation yet. |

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

The firmware writes the HIP registers directly with `Xil_Out32`. It does not call the driver in `MBWB_HIP.c` yet.

## Part 3: HIP driver API (`MBWB_HIP.h` / `MBWB_HIP.c`)

Used by the firmware or by test code to read and write the HIP control registers. The base address comes from Vivado's `XPAR_*` define once the packaged IP is in the block design. Until then, the header uses `0x80020000` (`MBWB_MMIO_BASEADDR + 0x00020000`).

### 3.1 Register offsets (control slave)

| Offset | Register | Access | Bits |
|---|---|---|---|
| 0x00 | CTRL | W (START, SOFT_RESET); ALGORITHM readable | 0 START (pulse), 1 SOFT_RESET (pulse), 4:2 ALGORITHM |
| 0x04 | THRESHOLD | R/W | 7:0 |
| 0x08 | RGB | R/W | 7:0 R, 15:8 G, 23:16 B |
| 0x0C | STATUS | RO | 0 BUSY, 1 DONE, 2 ERROR, 3 KERNEL_ACK |
| 0x10 | IMG_WIDTH | R/W | 31:0 |
| 0x14 | IMG_HEIGHT | R/W | 31:0 |
| 0x18 | KERNEL_SIZE | R/W | 3:0 (1, 3, or 5) |
| 0x1C | KERNEL_SCALE | R/W | 2:0 shift. Result divides by 2^shift (0 to 7). |
| 0x20 | KERNEL_INDEX | R/W | 4:0 |
| 0x24 | KERNEL_DATA | R/W | 7:0, signed. Index advances after each write. |
| 0x30 | IRQ | R/W | 0 PENDING. Set when a transform finishes. Write 1 to clear. |

START and SOFT_RESET read back as 0. Writes to START, SOFT_RESET, and KERNEL_DATA are ignored while BUSY is set. Offsets 0x34 to 0x3C are not part of the map.

### 3.2 Functions

| Function | Purpose | Returns |
|---|---|---|
| `MBWB_HIP_ReadReg(offset)` | Read a register | value |
| `MBWB_HIP_WriteReg(offset, value)` | Write a register | none |
| `MBWB_HIP_GetStatus()` | Read STATUS | status word |
| `MBWB_HIP_IsBusy()` | BUSY bit | 1 or 0 |
| `MBWB_HIP_WaitNotBusy(max_polls)` | Poll until not busy | OK or ERR_TIMEOUT |
| `MBWB_HIP_SetAlgorithm(op)` | Set ALGORITHM from `MBWB_HIP_PointOp_t` (0 passthrough, 1 greyscale, 2 threshold) | OK, ERR_ARG, ERR_BUSY |
| `MBWB_HIP_SetConvolution(op)` | Convolution algorithms (3, 4). Not in hardware yet. | ERR_ARG |
| `MBWB_HIP_Start()` | Pulse START, keep algorithm | OK or ERR_BUSY |
| `MBWB_HIP_SoftReset()` | Pulse SOFT_RESET, keep algorithm | OK or ERR_BUSY |
| `MBWB_HIP_GetIrq()` | Read IRQ pending bit | nonzero if latched |
| `MBWB_HIP_ClearIrq()` | Write 1 to IRQ bit 0 | none |
| `MBWB_HIP_SetThreshold(t)` | Set THRESHOLD | OK or ERR_BUSY |
| `MBWB_HIP_GetThreshold()` | Read THRESHOLD | value |
| `MBWB_HIP_SetRGB(r, g, b)` | Set RGB weights | OK or ERR_BUSY |
| `MBWB_HIP_GetRGB(&r, &g, &b)` | Read RGB weights | none |
| `MBWB_HIP_WriteSettings(&s)` | Write algorithm, threshold, and RGB from a struct | OK, ERR_ARG, ERR_BUSY |
| `MBWB_HIP_ReadSettings(&s)` | Read all settings into a struct | none |
| `MBWB_HIP_SetImageSize(w, h)` | Set IMG_WIDTH and IMG_HEIGHT | OK or ERR_BUSY |
| `MBWB_HIP_GetImageSize(&w, &h)` | Read image size | none |
| `MBWB_HIP_SetKernelSize(n)` | Set KERNEL_SIZE. Accepts 1, 3, 5. | OK, ERR_ARG, ERR_BUSY |
| `MBWB_HIP_GetKernelSize()` | Read KERNEL_SIZE | value |
| `MBWB_HIP_SetKernelScale(shift)` | Set KERNEL_SCALE shift, 0 to 7 (divide by 2^shift) | OK, ERR_ARG, ERR_BUSY |
| `MBWB_HIP_GetKernelScale()` | Read KERNEL_SCALE shift | value |
| `MBWB_HIP_LoadKernel(coeffs, count)` | Write count coefficients from index 0. Count must equal size x size. | OK, ERR_ARG, ERR_BUSY, ERR_TIMEOUT |

### 3.3 Bus access behaviour

These points describe what software observes when it reads and writes the control registers over AXI4-Lite. They do not describe the internal bus state machine.

- Each register access is a single AXI4-Lite read or write transfer. The address is the register offset from the base in section 3.1.
- START (CTRL bit 0) takes effect one clock cycle after the write. The hardware sees a one-cycle pulse, and the bit reads back as 0.
- SOFT_RESET (CTRL bit 1) behaves the same way as START and also reads back as 0.
- Writes to START, SOFT_RESET, and KERNEL_DATA are ignored while BUSY is set. The bus transfer still completes normally, so the driver must check BUSY before writing.
- KERNEL_INDEX advances only on KERNEL_DATA writes, never on reads.
- KERNEL_DATA reads return the coefficient at the current KERNEL_INDEX, sign-extended to 32 bits. Reading does not change the index.
- STATUS reads return the live status bits. A write to offset 0x0C is accepted on the bus but does not change what is read back.
- The IRQ pending bit is set when a transform finishes. Writing 1 to bit 0 clears it.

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
- The KERNEL_SCALE meaning (shift, divide by 2^shift) follows the power-of-2 change from Truong's PR review. Puryfy's final convolution code will confirm it.
- `MBWB_HIP_SetAlgorithm` writes only the algorithm bits. START and SOFT_RESET are not set by it.
- `MBWB_HIP_Start` and `MBWB_HIP_SoftReset` keep the current algorithm, so pulsing one does not clear the other.
- `MBWB_HIP_SetKernelSize` accepts 1, 3, and 5. The hardware stores up to 25 coefficients.

## Part 4: Driver code explanation

### 4.1 Files

| File | Contents |
|---|---|
| `sw\driver\hip\include\MBWB_HIP.h` | Base address, register offsets, bit masks, return codes, the point-op and convolution enums, the settings struct, and all function prototypes |
| `sw\driver\hip\source\MBWB_HIP.c` | Implementation of every function in the header |
| `sw\driver\hip\test\test_MBWB_HIP.c` | Host test that runs the driver on the PC with a fake register array |
| `sw\driver\hip\test\stubs\` | Small replacement headers (`xil_types.h`, `xil_io.h`, `MBWB_HW.h`) so the driver compiles on Windows without Vitis |

### 4.2 How the driver accesses registers

- `MBWB_HIP_ReadReg(offset)` and `MBWB_HIP_WriteReg(offset, value)` are the only functions that touch hardware. They call `Xil_In32` and `Xil_Out32` at `MBWB_HIP_BASEADDR + offset`.
- Every other function calls these two. In the host test, the stubs replace `Xil_In32` and `Xil_Out32` with an array, so the same driver code runs on the PC.

### 4.3 Function-by-function explanation

| Function | How it works |
|---|---|
| `MBWB_HIP_GetStatus` | Reads STATUS and returns the whole word |
| `MBWB_HIP_IsBusy` | Reads STATUS and returns bit 0 (BUSY) |
| `MBWB_HIP_WaitNotBusy` | Checks BUSY up to `max_polls` times. Returns OK when idle, ERR_TIMEOUT otherwise. |
| `MBWB_HIP_SetAlgorithm` | Rejects values above 2 with ERR_ARG. Rejects the call with ERR_BUSY while BUSY is set. Otherwise writes CTRL with only the algorithm bits (4:2) set. |
| `MBWB_HIP_SetConvolution` | Returns ERR_ARG. Convolution algorithms are not in hardware yet. |
| `MBWB_HIP_Start` | Rejects with ERR_BUSY while busy. Reads the current algorithm bits, then writes CTRL with those bits plus START, so the algorithm is kept. |
| `MBWB_HIP_SoftReset` | Same as Start, but sets SOFT_RESET instead of START. |
| `MBWB_HIP_GetIrq` | Reads the IRQ register and returns bit 0 (pending) |
| `MBWB_HIP_ClearIrq` | Writes 1 to bit 0 of the IRQ register. The register is write-1-to-clear. |
| `MBWB_HIP_SetThreshold` / `GetThreshold` | Write or read the low 8 bits of THRESHOLD. Set is rejected while busy. |
| `MBWB_HIP_SetRGB` | Packs R into bits 7:0, G into 15:8, and B into 23:16, then writes RGB. Rejected while busy. |
| `MBWB_HIP_GetRGB` | Unpacks the RGB register into the three output bytes |
| `MBWB_HIP_WriteSettings` | Calls SetAlgorithm, SetThreshold, and SetRGB in that order. Stops and returns the first error. |
| `MBWB_HIP_ReadSettings` | Reads the algorithm bits from CTRL, the threshold, and the RGB values into the struct |
| `MBWB_HIP_SetImageSize` / `GetImageSize` | Write or read IMG_WIDTH and IMG_HEIGHT. Set is rejected while busy. |
| `MBWB_HIP_SetKernelSize` | Accepts only 1, 3, or 5. Rejected while busy. |
| `MBWB_HIP_GetKernelSize` | Reads KERNEL_SIZE and masks bits 3:0 |
| `MBWB_HIP_SetKernelScale` | Rejects shift values above 7 with ERR_ARG. Rejected while busy. Writes the shift to KERNEL_SCALE. The hardware divides by 2^shift. |
| `MBWB_HIP_GetKernelScale` | Reads KERNEL_SCALE and masks bits 2:0 |
| `MBWB_HIP_LoadKernel` | Checks the pointer, that count is 1 to 25, and that count equals size x size. Rejects while busy. Sets KERNEL_INDEX to 0, then writes each coefficient to KERNEL_DATA and checks KERNEL_ACK after each write. Returns ERR_TIMEOUT if ACK is missing. |

### 4.4 Rules the driver follows

- Every setter checks BUSY first and returns ERR_BUSY instead of writing.
- Bit fields are built with the shift and mask constants in the header, so the register layout is defined in one place.
- Start and SoftReset keep the algorithm bits, so a pulse does not change the operation.

### 4.5 Running the host test

```
cd N:\ece544\ece544-hw-image-processing\sw\driver\hip\test
gcc -std=c99 -Wall -Wextra -Werror -I..\include -I stubs ..\source\MBWB_HIP.c test_MBWB_HIP.c -o test_hip.exe
test_hip.exe
```

The test checks the algorithm bits, algorithm range, busy blocking, KERNEL_SCALE range, the IRQ latch, and the kernel load rules. A passing run prints every check as PASS and ends with `0 failure(s)`.

## Part 5: Test status

| Test | Result |
|---|---|
| UART protocol, 9 checks, on the board with DMA enabled | 9 of 9 pass |
| Firmware store and read split (point path), on the board | Pass |
| AXI4-Lite control slave, checks in simulation | All pass |
| Driver host test, checks against a simulated register file | 16 of 16 pass |
| `uart_app` builds in Vitis with the updated driver files copied in | Pass |
| Driver is called by the firmware | Not yet (firmware writes registers directly) |
| Done interrupt connected (`HIP_DONE_IRQ`) | Not yet |

## Change log

- Removed MODE, SRC_ADDR, and DST_ADDR and their functions. They are not in the current header or the slave.
- Added IRQ at 0x30 and the IRQ functions.
- Changed SetAlgorithm to take the point-op enum (0 to 2). Convolution algorithms are reserved.
- Changed KERNEL_SCALE to a power-of-2 shift (0 to 7).
- Updated the host test and test results.