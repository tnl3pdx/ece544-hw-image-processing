# HIP Transform Controller: Hardware Register Map

This document describes the AXI4-Lite control registers of the HIP transform
controller. The source of truth is the RTL in
[hip_transform_ctrl_slave_lite_v1_0_S00_AXI.v](../ip/hip_transform_ctrl_1_0/hdl/hip_transform_ctrl_slave_lite_v1_0_S00_AXI.v).
The driver offsets in [MBWB_HIP.h](../sw/driver/hip/include/MBWB_HIP.h) match it.

## Addressing

- The register block is 32-bit wide and uses 6-bit byte addresses (`0x00`–`0x3C`).
- Register index = byte address / 4 (`addr[5:2]`). Bits `[1:0]` of the address are ignored.
- Every register is accessed as a full 32-bit word.

## Register summary

| Offset | Name       | Access | Description                                              |
|--------|------------|--------|----------------------------------------------------------|
| 0x00   | CTRL       | RW     | START / SOFT_RESET pulses, ALGORITHM select              |
| 0x04   | THRESHOLD  | RW     | Threshold value `[7:0]`                                  |
| 0x08   | RGB        | RW     | Greyscale weights R, G, B                                |
| 0x0C   | STATUS     | RO     | BUSY, DONE, ERROR, KERNEL_ACK                            |
| 0x10   | IMG_WIDTH  | RW     | Image width in pixels                                    |
| 0x14   | IMG_HEIGHT | RW     | Image height in pixels                                   |
| 0x18   | KSIZE      | RW     | Kernel size `[3:0]`                                      |
| 0x1C   | KSCALE     | RW     | Signed kernel scale `[15:0]`                             |
| 0x20   | KIDX       | RW     | Index of the next kernel coefficient `[4:0]`             |
| 0x24   | KDATA      | RW     | Kernel coefficient at KIDX `[7:0]` (signed)              |
| 0x28   | reserved   | RO     | Reads 0                                                  |
| 0x2C   | reserved   | RO     | Reads 0                                                  |
| 0x30   | IRQ        | RW1C   | Done interrupt latch, bit 0                              |
| 0x34   | OPS        | RW     | Custom pipeline select; bit 31 enables the pipeline      |
| 0x38   | scratch    | RW     | General-purpose storage, not used by HIP logic           |
| 0x3C   | scratch    | RW     | General-purpose storage, not used by HIP logic           |

All registers clear to 0 on reset.

## Bit fields

### 0x00 CTRL

| Bits   | Name        | Access | Description                                                         |
|--------|-------------|--------|---------------------------------------------------------------------|
| 0      | START       | W1 pulse | Starts processing. Self-clearing; ignored while busy.             |
| 1      | SOFT_RESET  | W1 pulse | Resets the core. Accepted while busy.                             |
| 4:2    | ALGORITHM   | RW     | Preset algorithm select, used when OPS bit 31 is 0                  |
| 31:5   | —           | RW     | Stored, not used                                                    |

START and SOFT_RESET read back as 0. Only write strobe `WSTRB[0]` is used for these bits.

Presets for ALGORITHM: 0 passthrough, 1 greyscale, 2 threshold, 3 Sobel, 4 convolution.

### 0x0C STATUS (read only)

| Bit | Name       | Description                                                  |
|-----|------------|--------------------------------------------------------------|
| 0   | BUSY       | Core is processing a frame                                   |
| 1   | DONE       | Sticky. Follows IRQ bit 0; cleared by writing 1 to IRQ      |
| 2   | ERROR      | Core error flag                                              |
| 3   | KERNEL_ACK | Set by a KDATA write; cleared by a KIDX write               |

### 0x30 IRQ

| Bit | Name    | Access | Description                                                              |
|-----|---------|--------|--------------------------------------------------------------------------|
| 0   | PENDING | RW1C   | Set when the core finishes. Write 1 to clear. A done event wins over a clear in the same cycle. |

The `irq` output of the IP is held high until this bit is cleared.

### 0x34 OPS (pipeline select)

| Bits  | Name           | Description                                                          |
|-------|----------------|----------------------------------------------------------------------|
| 31    | CUSTOM         | 1 = use the pipeline fields below. 0 = use CTRL.ALGORITHM preset.    |
| 0     | PRE_GREY       | Greyscale before the spatial stage                                   |
| 1     | PRE_THRESH     | Threshold before the spatial stage                                   |
| 3:2   | SPATIAL        | 0 none, 1 Sobel, 2 convolution. 3 is invalid.                        |
| 4     | POST_GREY      | Greyscale after the spatial stage                                    |
| 5     | POST_THRESH    | Threshold after the spatial stage                                    |

The app and driver always set bit 31, so the CTRL.ALGORITHM preset is not used through the driver.

## Kernel loading

The 3x3 convolution kernel is loaded through KIDX and KDATA:

1. Write KSIZE = 3.
2. Write KSCALE with the signed scale.
3. Write KIDX = 0.
4. For each coefficient, write a signed 8-bit value to KDATA. Each write stores the value at KIDX and increments KIDX (up to index 24).
5. After each KDATA write, STATUS.KERNEL_ACK is 1.

Notes from the RTL:

- Storage holds 25 signed 8-bit coefficients (indices 0–24).
- Only the first nine are used for a 3x3 kernel. The driver writes them in the order given by the caller.
- KDATA reads back the coefficient at KIDX, sign-extended to 32 bits. It reads 0 when KIDX is 25 or higher.
- A KDATA write while the core is busy is ignored.
- KIDX and KDATA ignore `WSTRB` and use the full 32-bit `WDATA`.

## Write and read behavior

- Writes to IMG_WIDTH, IMG_HEIGHT, THRESHOLD, RGB, KSIZE, KSCALE, and OPS use byte strobes.
- Reads of reserved addresses 0x28 and 0x2C return 0.
- Reads of 0x38 and 0x3C return the stored scratch value. They are not reserved.

## Driver offsets

The driver defines these offsets in [MBWB_HIP.h](../sw/driver/hip/include/MBWB_HIP.h):

```c
#define MBWB_HIP_REG_CTRL          0x00U
#define MBWB_HIP_REG_THRESHOLD     0x04U
#define MBWB_HIP_REG_RGB           0x08U
#define MBWB_HIP_REG_STATUS        0x0CU
#define MBWB_HIP_REG_IMG_WIDTH     0x10U
#define MBWB_HIP_REG_IMG_HEIGHT    0x14U
#define MBWB_HIP_REG_KERNEL_SIZE   0x18U
#define MBWB_HIP_REG_KERNEL_SCALE  0x1CU
#define MBWB_HIP_REG_KERNEL_INDEX  0x20U
#define MBWB_HIP_REG_KERNEL_DATA   0x24U
#define MBWB_HIP_REG_IRQ           0x30U
#define MBWB_HIP_REG_OPS           0x34U
```

The IP's Xilinx-generated driver, [hip_transform_ctrl.h](../ip/hip_transform_ctrl_1_0/drivers/hip_transform_ctrl_v1_0/src/hip_transform_ctrl.h), defines `SLV_REGn` offsets by number only. Use `MBWB_HIP.h` for named access.
