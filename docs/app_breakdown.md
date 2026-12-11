# HIP Application Breakdown (sw/app)

This document describes the FreeRTOS application that runs on the MicroBlaze.
It bridges the host PC and the HIP over UART. The protocol is specified in the
`@details` block of [hip_app.h](../sw/app/hip_app.h). The HIP register layout is
in [register_map.md](register_map.md), and the driver it uses is in
[driver_api.md](driver_api.md).

## Source files

| File | Role |
|------|------|
| [hip_app.h](../sw/app/hip_app.h) | Protocol spec, constants, types, shared globals, prototypes |
| [hip_app.c](../sw/app/hip_app.c) | Global objects and `main()` |
| [hip_rx_task.c](../sw/app/hip_rx_task.c) | UART RX ISR, frame parser, frame routing, `vRxTask` |
| [hip_cmd_task.c](../sw/app/hip_cmd_task.c) | Command dispatch and frame commands, `vCmdTask` |
| [hip_data_task.c](../sw/app/hip_data_task.c) | DATA pixel storage, `vDataTask` |
| [hip_tx_task.c](../sw/app/hip_tx_task.c) | Frame encoding, boot banner, `vTxTask` (only UART writer) |
| [hip_hw.c](../sw/app/hip_hw.c) | HIP register access, DMA transfers, done ISR, kernel load |

## Task architecture

```
UART RX ISR -> xRxStream -> [vRxTask] parser --+-- COMMAND -> xCmdQueue  -> [vCmdTask]
                                               +-- DATA    -> xDataQueue -> [vDataTask]

[vCmdTask]   settings, frame control, FRAME_READ (sends its own DATA reply)
[vDataTask]  stores RGB pixels into DDR for the current frame
all replies  -> xTxQueue -> [vTxTask] -> UART TX
```

| Task | Priority | Stack (words) | Input | Output |
|------|----------|---------------|-------|--------|
| `vRxTask` (RX) | 3 | 1024 | `xRxStream` | `xCmdQueue`, `xDataQueue` |
| `vCmdTask` (CMD) | 2 | 1024 | `xCmdQueue` | `xTxQueue` (RESPONSE, FRAME_READ DATA) |
| `vDataTask` (DATA) | 2 | 1024 | `xDataQueue` | `xTxQueue` (RESPONSE `[0x20][status]`) |
| `vTxTask` (TX) | 2 | 1024 | `xTxQueue` | UART |

RX runs at the highest priority so it keeps up with incoming bytes.

### Queues and buffers

| Object | Type | Size | Purpose |
|--------|------|------|---------|
| `xRxStream` | stream buffer | 256 bytes | UART ISR to RX task, raw bytes |
| `xCmdQueue` | queue of `frame_t` | 4 | Checksum-valid COMMAND frames |
| `xDataQueue` | queue of `frame_t` | 4 | Checksum-valid DATA frames |
| `xTxQueue` | queue of `wire_t` | 8 | Fully encoded frames for UART TX |
| `xHipDoneSem` | binary semaphore | 1 | Given by the HIP done ISR |

`frame_t` holds up to 256 payload bytes. `wire_t` holds up to 261 encoded bytes.

### Locks

| Mutex | Protects |
|-------|----------|
| `xSettingsMutex` | `xSettings` (the host-requested configuration) |
| `xHwMutex` | Frame state `xFrame`, HIP register writes, DMA transfers, kernel load |

Lock order is settings first, then hardware. Take `xSettingsMutex`, copy or
change the settings, release it, and only then take `xHwMutex`. Never hold both
at once. `hip_apply_current_settings()` follows this order.

### Diagnostic counters

| Counter | Incremented when |
|---------|------------------|
| `ulRxDropped` | The RX stream is full and the ISR drops a byte |
| `ulDroppedFrames` | A complete frame cannot be queued, or has a type the host may not send (only COMMAND and DATA are routed) |

## Frame format

Both directions use the same frame:

```
| SYNC 0xA5 | TYPE | LEN_LO | LEN_HI | PAYLOAD (LEN bytes) | CHECKSUM |
```

- `CHECKSUM` is the XOR of TYPE, LEN_LO, LEN_HI, and every PAYLOAD byte.
- `TYPE`: `0x01` COMMAND, `0x02` DATA, `0x03` RESPONSE.
- `LEN` is at most 256 (`MAX_PAYLOAD`). A larger length drops the frame.

The parser recovers from any error. It returns to SYNC, and the next `0xA5`
starts a new frame. A bad checksum drops the frame silently, with no reply.

## Command reference

COMMAND payload is `[OPCODE][ARGS]`. Every command except FRAME_READ gets a
RESPONSE payload of `[OPCODE][STATUS]`.

| Opcode | Name | Args | Length | Effect |
|--------|------|------|--------|--------|
| `0x01` | PING | none | 1 | Responsiveness check. Reply `[01][00]`. |
| `0x10` | SET_THRESHOLD | threshold (0..255) | 2 | Stores the threshold and writes it to the HIP. |
| `0x11` | SET_RGB | R, G, B | 4 | Stores the RGB weights and writes them to the HIP. |
| `0x13` | SET_SIZE | W lo, W hi, H lo, H hi | 5 | Requires W 1..640, H 1..480. Stores the size, drops any frame in progress, and writes the size to the HIP. |
| `0x14` | FRAME_BEGIN | none | 1 | Opens a frame of the current SET_SIZE size. |
| `0x15` | FRAME_PROCESS | none | 1 | Writes the current settings and runs the HIP on the stored frame. Waits for the done interrupt. |
| `0x16` | FRAME_READ | pixel index (24-bit LE), count (1..63) | 5 | Sends `count` result pixels as a DATA frame. On error sends `[16][status]` instead. |
| `0x17` | SET_KERNEL | 9 signed coefficients, 2-byte scale (LE) | 12 | Loads a 3x3 kernel and its scale into the HIP. |
| `0x18` | SET_PIPELINE | pipeline byte | 2 | Stores the pipeline byte and writes it to the HIP. |

Any other opcode gets `[opcode][0x02]` (UNKNOWN_OPCODE). An empty COMMAND
payload gets `[00][0x01]`.

### Pipeline byte

| Bit | Meaning |
|-----|---------|
| 0 | Pre-stage greyscale |
| 1 | Pre-stage threshold |
| 3:2 | Spatial stage: 0 none, 1 Sobel, 2 convolution, 3 invalid |
| 4 | Post-stage greyscale |
| 5 | Post-stage threshold |
| 7:6 | Must be 0 |

Presets: `0x00` passthrough, `0x01` greyscale, `0x03` threshold, `0x04` Sobel,
`0x08` convolution. A byte with reserved bits or spatial 3 is `BAD_ARG`.

### Status codes

| Value | Name | Meaning |
|-------|------|---------|
| `0x00` | OK | Success |
| `0x01` | BAD_LENGTH | Payload length wrong for this opcode |
| `0x02` | UNKNOWN_OPCODE | Opcode not recognized |
| `0x03` | BAD_ARG | Argument out of range |
| `0x04` | HW_ERROR | DMA failed or timed out, kernel load failed, or the done interrupt did not arrive |
| `0x05` | BAD_STATE | No frame open, frame not full, frame not processed, or frame already processed |

## Frame flow

```
SET_SIZE -> FRAME_BEGIN -> DATA (repeat) -> FRAME_PROCESS -> FRAME_READ (repeat)
```

- **FRAME_BEGIN** opens the frame and resets the pixel count. It needs a
  non-zero size from SET_SIZE.
- **DATA** is accepted only while the frame is open and not yet processed. It is
  1 to 85 RGB pixels per frame (3 bytes each). The reply is `[20][status]`.
  Pixels are stored in arrival order. A chunk that would go past the frame size
  gets `BAD_ARG`.
- **FRAME_PROCESS** requires exactly `width * height` pixels stored. It writes
  the settings and runs the HIP.
- **FRAME_READ** requires a processed frame. The reply is a DATA frame of
  `3 * count` bytes with no opcode prefix.

Maximum frame: 640 x 480 pixels.

## Data path (`HIP_DMA_ENABLE = 1`)

```
hip_store_pixels()  MicroBlaze -> FSL -> DMA S2MM -> DDR (input frame)
FRAME_PROCESS       HIP reads DDR and writes the result at HIP_DST_OFFSET
hip_read_pixels()   DDR (result) -> DMA MM2S -> FSL -> MicroBlaze
```

- DDR base is `HIP_DDR_ADDR` (0x80000000). The input frame is at offset 0. The
  result is at `HIP_DST_OFFSET` (0x00200000).
- Each pixel is one 32-bit word: `R | G << 8 | B << 16`.
- DMA runs in simple (non-scatter-gather) polled mode. `hip_dma_init` fails if
  the DMA has scatter-gather.

## Build-time switches

Set in [hip_app.h](../sw/app/hip_app.h). Change them, then clean and rebuild.

| Switch | `0` | `1` |
|--------|-----|-----|
| `HIP_PRESENT` | Settings, size, and kernel are stored, not written to the HIP | They are written to the HIP registers |
| `HIP_DMA_ENABLE` | Pixel transfers fail, so frame commands return `HW_ERROR` | Pixel transfers use the AXI DMA |
| `HIP_DONE_IRQ` | FRAME_PROCESS returns `HW_ERROR` | FRAME_PROCESS waits for the done interrupt |
| `UART_BOOT_BANNER` | No banner | A boot banner is sent once at startup |

Other constants of note:

- `HIP_DONE_TIMEOUT_MS` is 2000 ms. `DMA_TIMEOUT_LOOPS` is 1000000 polls.
- Interrupt IDs: `HIP_DONE_INTR_ID` = 2, `UART_INTR_ID` = 3.
- `UART_BASEADDR` is `XPAR_AXI_UARTLITE_0_BASEADDR`. The link is 921600 8N1.
- `configTICK_RATE_HZ` must be 1000 or higher.

## Default state

`xSettings` starts as threshold 128, RGB (1, 1, 1), pipeline `0x00`
(passthrough), and width and height 0. The width and height stay 0 until
SET_SIZE is received, so FRAME_BEGIN fails until then.

## Startup sequence (`main`)

1. Initialize the DMA (`hip_dma_init`) if `HIP_DMA_ENABLE`.
2. Create the three queues, two mutexes, and the RX stream buffer.
3. Create the HIP done semaphore if `HIP_DONE_IRQ`.
4. Push the default settings to the HIP with `hip_apply_current_settings()`.
5. Send the boot banner if `UART_BOOT_BANNER`.
6. Create the four tasks and start the scheduler.

The banner text sent is `"\r\nECE544 hip_app Ready!\r\n"`. It contains no `0xA5`,
so the host parser skips it.

## Function reference

### hip_app.c

| Function | Description |
|----------|-------------|
| `int main(void)` | Startup sequence above. Does not return once the scheduler starts. |

### hip_rx_task.c

| Function | Description |
|----------|-------------|
| `static void uart_rx_isr(void *ref)` | Drains the UART RX FIFO into `xRxStream`. Counts bytes lost to a full stream in `ulRxDropped`. |
| `static int parser_feed(parser_t *p, uint8_t b)` | One step of the frame state machine (SYNC, TYPE, LEN_LO, LEN_HI, PAYLOAD, CHECKSUM). Returns 1 when a checksum-valid frame is in `p->frame`. |
| `static void route_frame(const frame_t *f)` | Sends COMMAND frames to `xCmdQueue` and DATA frames to `xDataQueue`, without blocking. Any other type, or a full queue, increments `ulDroppedFrames`. |
| `static void setup_interrupts(void)` | Installs and enables the done ISR (if `HIP_DONE_IRQ`) and the UART ISR, then enables UARTLite interrupts. |
| `void vRxTask(void *pvParameters)` | Calls `setup_interrupts()`, then feeds each received byte into the parser and routes complete frames. |

### hip_cmd_task.c

| Function | Description |
|----------|-------------|
| `static uint8_t pipeline_valid(uint8_t b)` | Returns 0 if the pipeline byte has reserved bits set or spatial 3. |
| `static void settings_snapshot(hip_settings_t *snap)` | Copies `xSettings` under `xSettingsMutex`. |
| `static uint8_t cmd_set_size(const uint8_t *a)` | Validates and stores the size, drops the frame in progress under `xHwMutex`, then writes the size to the HIP. Returns a status. |
| `static uint8_t cmd_frame_begin(void)` | Opens a frame of the current size. `BAD_ARG` if the size is 0. |
| `static uint8_t cmd_frame_process(void)` | Checks the frame is full and not processed. Writes the settings and runs the HIP. Marks the frame processed on success. |
| `static void cmd_frame_read(const uint8_t *a)` | Reads `count` pixels from the result and queues a DATA frame. Queues a RESPONSE on error. |
| `static uint8_t cmd_set_kernel(const uint8_t *a)` | Builds the 2-byte scale from the payload and calls `hip_set_kernel` under `xHwMutex`. |
| `void vCmdTask(void *pvParameters)` | Dispatches each COMMAND by opcode, checks the payload length, and queues a RESPONSE unless `cmd_frame_read` already sent one. |

### hip_data_task.c

| Function | Description |
|----------|-------------|
| `static uint8_t data_store(const uint8_t *rgb, uint16_t len)` | Checks length, frame state, and capacity. Stores the chunk with `hip_store_pixels` and advances `pixels_in`. Returns a status. |
| `void vDataTask(void *pvParameters)` | Stores each DATA frame and queues `[0x20][status]`. |

### hip_tx_task.c

| Function | Description |
|----------|-------------|
| `void uart_send_raw(const char *s)` | Writes a NUL-terminated string to UART, with no framing. Used only for the boot banner. |
| `void queue_wire(uint8_t type, const uint8_t *payload, uint16_t len)` | Encodes a frame (sync, type, length, payload, checksum) and sends it to `xTxQueue`. Safe from any task. |
| `void queue_response(uint8_t opcode, uint8_t status)` | Queues a RESPONSE frame with payload `[opcode][status]`. |
| `void vTxTask(void *pvParameters)` | Takes encoded frames from `xTxQueue` and writes them byte by byte to UART. |

### hip_hw.c

| Function | Description |
|----------|-------------|
| `static void pipeline_from_byte(uint8_t b, MBWB_HIP_Settings_t *p)` | Converts the pipeline byte into the driver settings struct. |
| `void hip_write_settings(const hip_settings_t *s)` | Writes threshold, RGB, OPS, and size to the HIP through the driver. Return values from the driver are ignored. Caller holds `xHwMutex`. |
| `void hip_apply_current_settings(void)` | Copies `xSettings` under the settings mutex, then calls `hip_write_settings` under `xHwMutex`. |
| `int hip_dma_init(void)` | Looks up and initializes the AXI DMA. Fails if the DMA has scatter-gather. Disables DMA interrupts. (`HIP_DMA_ENABLE` only.) |
| `static int hip_dma_wait(int direction)` | Polls the DMA channel until idle, or fails after `DMA_TIMEOUT_LOOPS`. (`HIP_DMA_ENABLE` only.) |
| `int hip_store_pixels(uint32_t pixel_index, const uint8_t *rgb, uint16_t npix)` | Arms S2MM at the input frame, pushes the pixels over FSL, and waits. Caller holds `xHwMutex`. Stub returns failure when DMA is disabled. |
| `int hip_read_pixels(uint32_t pixel_index, uint8_t *rgb, uint16_t npix)` | Arms MM2S at the result frame, pulls the pixels over FSL, unpacks them, and waits. Caller holds `xHwMutex`. Stub returns failure when DMA is disabled. |
| `void hip_done_isr(void *ref)` | Clears the done latch and gives `xHipDoneSem`. (`HIP_DONE_IRQ` only.) |
| `int hip_run_frame(void)` | Starts the HIP and waits up to `HIP_DONE_TIMEOUT_MS` for the done semaphore. Returns failure when `HIP_DONE_IRQ` is 0. Caller holds `xHwMutex`. |
| `int hip_set_kernel(const uint8_t *coeffs, int16_t scale)` | Sets kernel size 3, sets the scale, and loads 9 coefficients through the driver. Caller holds `xHwMutex`. Stub returns failure when `HIP_PRESENT` is 0. |

## Known issues and stale comments

The stale comments listed in earlier revisions of this page have been fixed in
the code. The items below are behavior issues that remain.

1. **Silent busy drops.** `hip_write_settings` and `hip_apply_current_settings`
   ignore the driver's `ERR_BUSY`. A threshold, RGB, or size change sent during
   processing is lost, and the host gets `OK`. See the busy note in
   [driver_api.md](driver_api.md).
2. **`hip_app.h` data-path note.** It says "Pixels are stored in arrival order."
   That holds, but `xFrame.pixels_in` is advanced only after a successful DMA
   transfer, so a failed chunk can be retried at the same index.

## Host-side test

[uart_test.py](../sw/tools/uart_test.py) speaks this protocol from a PC. Use it
to exercise the frame format and commands against a running board. The HIP
pipeline results still need hardware or simulation checks.

## Related

- [register_map.md](register_map.md): HIP registers that the driver writes.
- [driver_api.md](driver_api.md): driver functions called by `hip_hw.c`.
