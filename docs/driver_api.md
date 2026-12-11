# HIP Driver API (MBWB_HIP)

This document describes the software driver for the HIP transform controller.
The header is [MBWB_HIP.h](../sw/driver/hip/include/MBWB_HIP.h) and the
implementation is [MBWB_HIP.c](../sw/driver/hip/source/MBWB_HIP.c). The register
layout behind these calls is described in [register_map.md](register_map.md).

## Configuration

| Macro                    | Value / source                                   | Meaning                                        |
|--------------------------|--------------------------------------------------|------------------------------------------------|
| `MBWB_HIP_BASEADDR`      | `XPAR_HIP_DATAPATH_HIP_TRANSFORM_CTRL_0_BASEADDR` | Controller base address from `xparameters.h`   |
| `MBWB_DMA_BASEADDR`      | `XPAR_XAXIDMA_0_BASEADDR`                        | AXI DMA base address (used by the app)         |
| `MBWB_HIP_MAX_WIDTH`     | 640                                              | Build-time maximum width                       |
| `MBWB_HIP_MAX_HEIGHT`    | 480                                              | Build-time maximum height                      |
| `MBWB_HIP_IMAGE_OFFSET`  | 21                                               | Address bit where the output frame starts      |
| `MBWB_HIP_OUT_OFFSET`    | `1 << 21` (0x00200000)                           | Output frame offset from the input frame       |
| `MBWB_HIP_KERNEL_MAX`    | 25                                               | Kernel storage entries (5x5); only 3x3 is used |

The maximum size must match `MAX_IMAGE_WIDTH` and `MAX_IMAGE_HEIGHT` in the
block-design script. The driver does not check the image size against these
limits.

## Return codes

| Code                     | Value | Meaning                                                            |
|--------------------------|-------|--------------------------------------------------------------------|
| `MBWB_HIP_OK`            | 0     | Success                                                            |
| `MBWB_HIP_ERR_ARG`       | -1    | Null pointer, out-of-range value, or invalid pipeline              |
| `MBWB_HIP_ERR_BUSY`      | -2    | The core was busy, so the write was not made                       |
| `MBWB_HIP_ERR_TIMEOUT`   | -3    | `WaitNotBusy` ran out of polls, or `LoadKernel` saw no KERNEL_ACK  |

## Types

### `MBWB_HIP_Algo_t`

Single-algorithm presets used by `MBWB_HIP_Settings_SetAlgorithm`.

| Value                        | Meaning                                       |
|------------------------------|-----------------------------------------------|
| `MBWB_HIP_ALGO_PASSTHROUGH`  | No processing                                 |
| `MBWB_HIP_ALGO_GREYSCALE`    | Greyscale                                     |
| `MBWB_HIP_ALGO_THRESHOLD`    | Greyscale, then threshold at `threshold`      |
| `MBWB_HIP_ALGO_SOBEL`        | Sobel edge magnitude                          |
| `MBWB_HIP_ALGO_CONVOLUTION`  | 3x3 convolution                               |

### `MBWB_HIP_Point_t`

Point operation before or after the spatial stage.

| Value                       | Meaning                                                      |
|-----------------------------|--------------------------------------------------------------|
| `MBWB_HIP_POINT_NONE`       | Pass through                                                 |
| `MBWB_HIP_POINT_GREY`       | Greyscale using the RGB weights                              |
| `MBWB_HIP_POINT_THRESH`     | Threshold each RGB channel at `threshold`                    |
| `MBWB_HIP_POINT_GREY_THRESH`| Greyscale, then threshold                                    |

### `MBWB_HIP_Spatial_t`

| Value                         | Meaning                       |
|-------------------------------|-------------------------------|
| `MBWB_HIP_SPATIAL_NONE`       | No spatial stage              |
| `MBWB_HIP_SPATIAL_SOBEL`      | Sobel                         |
| `MBWB_HIP_SPATIAL_CONVOLUTION`| 3x3 convolution               |

At most one spatial stage is active.

### `MBWB_HIP_Settings_t`

| Field        | Type                 | Notes                                    |
|--------------|----------------------|------------------------------------------|
| `threshold`  | `u8`                 | 0..255                                   |
| `rgb[3]`     | `u8`                 | R, G, B weights                          |
| `pre_point`  | `MBWB_HIP_Point_t`   | Applied before the spatial stage         |
| `spatial`    | `MBWB_HIP_Spatial_t` | Spatial stage                            |
| `post_point` | `MBWB_HIP_Point_t`   | Applied after the spatial stage          |

The settings struct is a host-side copy. Nothing reaches the hardware until
`MBWB_HIP_WriteSettings` is called.

## Functions

### Low-level access

| Function | Behavior |
|----------|----------|
| `u32 MBWB_HIP_ReadReg(u32 offset)` | Reads the 32-bit register at `MBWB_HIP_BASEADDR + offset`. |
| `void MBWB_HIP_WriteReg(u32 offset, u32 value)` | Writes the 32-bit register at `MBWB_HIP_BASEADDR + offset`. |

Use the `MBWB_HIP_REG_*` offsets from the header. The register map is in
[register_map.md](register_map.md).

### Status

| Function | Behavior |
|----------|----------|
| `u32 MBWB_HIP_GetStatus(void)` | Returns the raw STATUS register. |
| `int MBWB_HIP_IsBusy(void)` | Returns nonzero while STATUS.BUSY is set. |
| `int MBWB_HIP_WaitNotBusy(u32 max_polls)` | Polls BUSY up to `max_polls` times. Returns `OK` or `ERR_TIMEOUT`. The limit counts loop iterations, not time. |

### Interrupt

| Function | Behavior |
|----------|----------|
| `int MBWB_HIP_IsIrqPending(void)` | Returns nonzero if the done latch (IRQ bit 0) is set. |
| `void MBWB_HIP_ClearIrq(void)` | Writes 1 to IRQ bit 0 to clear the done latch. |

### Control

| Function | Behavior |
|----------|----------|
| `int MBWB_HIP_Start(void)` | Pulses START. Returns `ERR_BUSY` if the core is busy. Keeps the current CTRL.ALGORITHM bits. |
| `int MBWB_HIP_SoftReset(void)` | Pulses SOFT_RESET. Accepted while busy; the hardware resets the core after the AXI master is idle. Keeps the current CTRL.ALGORITHM bits. |

START is self-clearing in hardware, so the driver never needs to clear it.

### Settings

| Function | Behavior |
|----------|----------|
| `int MBWB_HIP_Settings_SetAlgorithm(MBWB_HIP_Settings_t *s, MBWB_HIP_Algo_t algorithm)` | Sets `pre_point`, `spatial`, and `post_point` to match the preset. Leaves `threshold` and `rgb` unchanged. Returns `ERR_ARG` for a null pointer or an unknown value. |
| `int MBWB_HIP_Settings_SetThreshold(MBWB_HIP_Settings_t *s, u8 threshold)` | Edits the struct only. |
| `int MBWB_HIP_Settings_SetRGB(MBWB_HIP_Settings_t *s, u8 r, u8 g, u8 b)` | Edits the struct only. |
| `u8 MBWB_HIP_GetThreshold(void)` | Reads THRESHOLD `[7:0]`. |
| `void MBWB_HIP_GetRGB(u8 *r, u8 *g, u8 *b)` | Reads the RGB register into the three outputs. |
| `int MBWB_HIP_WriteSettings(const MBWB_HIP_Settings_t *s)` | Validates the pipeline, then writes THRESHOLD, RGB, and OPS. Returns `ERR_ARG` for an invalid pipeline and `ERR_BUSY` if the core is busy. Nothing is written in either case. |
| `void MBWB_HIP_ReadSettings(MBWB_HIP_Settings_t *s)` | Reads THRESHOLD, RGB, and OPS back into the struct. |

`MBWB_HIP_WriteSettings` builds OPS with bit 31 set, so the custom pipeline is
always used. The CTRL.ALGORITHM preset is never selected through this driver.
`MBWB_HIP_Settings_SetAlgorithm` is only a convenience for filling the struct.

An invalid pipeline is any point value above `GREY_THRESH`, or a spatial value
above `CONVOLUTION`.

### Image size

| Function | Behavior |
|----------|----------|
| `int MBWB_HIP_SetImageSize(u32 width, u32 height)` | Writes IMG_WIDTH and IMG_HEIGHT. Returns `ERR_BUSY` if the core is busy. The values are not range-checked. |
| `void MBWB_HIP_GetImageSize(u32 *width, u32 *height)` | Reads IMG_WIDTH and IMG_HEIGHT. |

### Convolution kernel

| Function | Behavior |
|----------|----------|
| `int MBWB_HIP_SetKernelSize(u32 n)` | Writes KSIZE. Only `n == 3` is accepted; anything else returns `ERR_ARG`. Returns `ERR_BUSY` if the core is busy. |
| `u32 MBWB_HIP_GetKernelSize(void)` | Reads KSIZE `[3:0]`. |
| `int MBWB_HIP_SetKernelScale(s16 scale)` | Writes KSCALE. The scale is a divisor that normalizes the convolution result. Returns `ERR_BUSY` if the core is busy. |
| `s16 MBWB_HIP_GetKernelScale(void)` | Reads KSCALE `[15:0]` as a signed value. |
| `int MBWB_HIP_LoadKernel(const s8 *coeffs, u32 count)` | Loads `count` coefficients (see below). |

#### `MBWB_HIP_LoadKernel`

1. Checks `coeffs != NULL`, `0 < count <= 25`, and `count == KSIZE * KSIZE`. Otherwise `ERR_ARG`.
2. Returns `ERR_BUSY` if the core is busy.
3. Writes KIDX = 0.
4. For each coefficient, writes KDATA. The hardware stores the value at KIDX and advances KIDX.
5. After each KDATA write, checks STATUS.KERNEL_ACK. If it is not set, returns `ERR_TIMEOUT` immediately.

With the 3x3 size used by the app, `count` is 9. Coefficients are in row-major
order. The mapping to the convolution unit is assumed from this order and is
not separately verified in the RTL.

The function name suggests a timeout, but the failure is a missing
acknowledgement. The function does not wait on BUSY.

## Busy behavior

Most setters check BUSY first and return `MBWB_HIP_ERR_BUSY` without writing
anything. The setters that do this are `WriteSettings`, `SetImageSize`,
`SetKernelSize`, `SetKernelScale`, `LoadKernel`, and `Start`.

The reads, `ClearIrq`, `SoftReset`, and the struct helpers do not check BUSY.

The application in `sw/app` ignores the return values of `WriteSettings`,
`SetImageSize`, and the settings writes. A change made while a frame is being
processed is dropped silently. Check the return value and retry, or make sure
the core is idle before writing.

## Usage example

```c
#include "MBWB_HIP.h"

static const s8 sobel_like[9] = { -1, 0, 1, -2, 0, 2, -1, 0, 1 };

int hip_configure_convolution(u32 width, u32 height)
{
    MBWB_HIP_Settings_t s = {0};
    int rc;

    MBWB_HIP_Settings_SetAlgorithm(&s, MBWB_HIP_ALGO_CONVOLUTION);
    MBWB_HIP_Settings_SetThreshold(&s, 128);
    MBWB_HIP_Settings_SetRGB(&s, 1, 1, 1);

    rc = MBWB_HIP_WriteSettings(&s);
    if (rc != MBWB_HIP_OK) return rc;

    rc = MBWB_HIP_SetImageSize(width, height);
    if (rc != MBWB_HIP_OK) return rc;

    rc = MBWB_HIP_SetKernelSize(3);
    if (rc != MBWB_HIP_OK) return rc;
    rc = MBWB_HIP_SetKernelScale(1);
    if (rc != MBWB_HIP_OK) return rc;

    rc = MBWB_HIP_LoadKernel(sobel_like, 9);
    if (rc != MBWB_HIP_OK) return rc;

    return MBWB_HIP_Start();
}
```

Wait for the done interrupt or poll `MBWB_HIP_IsIrqPending()` before reading
the output. Clear it with `MBWB_HIP_ClearIrq()` afterward.

## Related

- [register_map.md](register_map.md): register offsets, bit fields, and kernel loading sequence.
- [app_breakdown.md](app_breakdown.md): how the UART application uses this driver.
