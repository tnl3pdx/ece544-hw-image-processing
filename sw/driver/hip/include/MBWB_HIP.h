/**
 * @file    MBWB_HIP.h
 * @brief   Driver API for the Hardware Image Processor (HIP) control registers.
 *
 * Register offsets must match hip_transform_ctrl_slave_lite_v1_0_S00_AXI.v.
 * MBWB_HIP_BASEADDR is a placeholder until Vivado assigns the address; then
 * replace it with the XPAR_ define from xparameters.h.
 */

#ifndef MBWB_HIP_H
#define MBWB_HIP_H

#include "xil_types.h"
#include "MBWB_HW.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/*  Base address and register offsets (byte offsets from the base)            */
/* -------------------------------------------------------------------------- */

/* Placeholder: MMIO base plus the HIP window. Replace after XSA export. */
#define MBWB_HIP_BASEADDR          (MBWB_MMIO_BASEADDR + 0x00020000U)

#define MBWB_HIP_REG_CTRL          0x00U  /* W: START bit 0, SOFT_RESET bit 1, ALGORITHM bits 4:2 */
#define MBWB_HIP_REG_THRESHOLD     0x04U  /* RW: threshold, bits 7:0 */
#define MBWB_HIP_REG_RGB           0x08U  /* RW: greyscale weights, R 7:0, G 15:8, B 23:16 */
#define MBWB_HIP_REG_STATUS        0x0CU  /* RO: BUSY, DONE, ERROR, KERNEL_ACK */
#define MBWB_HIP_REG_IMG_WIDTH     0x10U  /* RW: image width in pixels */
#define MBWB_HIP_REG_IMG_HEIGHT    0x14U  /* RW: image height in pixels */
#define MBWB_HIP_REG_KERNEL_SIZE   0x18U  /* RW: kernel size, bits 3:0 (1, 3, or 5) */
#define MBWB_HIP_REG_KERNEL_SCALE  0x1CU  /* RW: kernel scale shift, bits 2:0. Result divides by 2^shift */
#define MBWB_HIP_REG_KERNEL_INDEX  0x20U  /* RW: index of the next coefficient, bits 4:0 */
#define MBWB_HIP_REG_KERNEL_DATA   0x24U  /* W: write a coefficient at KERNEL_INDEX */
#define MBWB_HIP_REG_IRQ           0x30U  /* RW: bit 0 = done latch, write 1 to clear */

/* -------------------------------------------------------------------------- */
/*  Bit fields                                                                */
/* -------------------------------------------------------------------------- */

#define MBWB_HIP_CTRL_START        (1U << 0)   /* write 1 to start a transform (self-clearing) */
#define MBWB_HIP_CTRL_SOFT_RESET   (1U << 1)   /* write 1 to soft reset the core */
#define MBWB_HIP_CTRL_ALGO_SHIFT   2U          /* ALGORITHM field starts at bit 2 */
#define MBWB_HIP_CTRL_ALGO_MASK    (0x7U << MBWB_HIP_CTRL_ALGO_SHIFT)

#define MBWB_HIP_STATUS_BUSY       (1U << 0)   /* transform in progress */
#define MBWB_HIP_STATUS_DONE       (1U << 1)   /* transform finished (live) */
#define MBWB_HIP_STATUS_ERROR      (1U << 2)   /* error from the core (always 0 for now) */
#define MBWB_HIP_STATUS_KERNEL_ACK (1U << 3)   /* set after a KERNEL_DATA write */

#define MBWB_HIP_IRQ_PENDING       (1U << 0)   /* IRQ latch: set when a transform finishes */

#define MBWB_HIP_KERNEL_MAX        25U         /* hardware stores up to 5x5 coefficients */

/* -------------------------------------------------------------------------- */
/*  Return codes                                                              */
/* -------------------------------------------------------------------------- */

#define MBWB_HIP_OK                0
#define MBWB_HIP_ERR_ARG         (-1)   /* bad argument */
#define MBWB_HIP_ERR_BUSY        (-2)   /* core is busy; try again after it finishes */
#define MBWB_HIP_ERR_TIMEOUT     (-3)   /* polling gave up */

/* -------------------------------------------------------------------------- */
/*  Types                                                                     */
/* -------------------------------------------------------------------------- */

/* Point operations: CTRL ALGORITHM = 0..2. Implemented in hardware. */
typedef enum {
    MBWB_HIP_POINT_PASSTHROUGH = 0,   /* no change to pixels */
    MBWB_HIP_POINT_GREYSCALE   = 1,   /* greyscale (en_gs) */
    MBWB_HIP_POINT_THRESHOLD   = 2    /* binary threshold (en_thrs) */
} MBWB_HIP_PointOp_t;

/* Convolution operations: CTRL ALGORITHM = 3..4. Reserved, not in hardware yet. */
typedef enum {
    MBWB_HIP_CONV_SOBEL       = 3,
    MBWB_HIP_CONV_CONVOLUTION = 4
} MBWB_HIP_ConvOp_t;

/* Settings the firmware keeps (matches uart_app.c's hip_settings_t). */
typedef struct {
    u8                threshold;      /* 0..255 */
    u8                rgb[3];         /* R, G, B weights */
    MBWB_HIP_PointOp_t point_op;      /* 0..2 */
} MBWB_HIP_Settings_t;

/* -------------------------------------------------------------------------- */
/*  Low-level access                                                          */
/* -------------------------------------------------------------------------- */

u32  MBWB_HIP_ReadReg(u32 offset);              /* read a register at offset */
void MBWB_HIP_WriteReg(u32 offset, u32 value);  /* write a register at offset */

/* -------------------------------------------------------------------------- */
/*  Status                                                                    */
/* -------------------------------------------------------------------------- */

u32  MBWB_HIP_GetStatus(void);                  /* raw STATUS register */
int  MBWB_HIP_IsBusy(void);                     /* nonzero while BUSY is set */
int  MBWB_HIP_WaitNotBusy(u32 max_polls);       /* poll BUSY; ERR_TIMEOUT if still busy */

/* -------------------------------------------------------------------------- */
/*  Control                                                                   */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_SetAlgorithm(MBWB_HIP_PointOp_t op);   /* set CTRL bits 4:2, 0..2 */
int  MBWB_HIP_SetConvolution(MBWB_HIP_ConvOp_t op);  /* ERR_ARG until hardware supports it */
int  MBWB_HIP_Start(void);                           /* pulse START */
int  MBWB_HIP_SoftReset(void);                       /* pulse SOFT_RESET */

/* -------------------------------------------------------------------------- */
/*  Interrupt                                                                 */
/* -------------------------------------------------------------------------- */

u32  MBWB_HIP_GetIrq(void);                     /* nonzero if the done IRQ is latched */
void MBWB_HIP_ClearIrq(void);                   /* write 1 to IRQ bit 0 to clear it */

/* -------------------------------------------------------------------------- */
/*  Settings                                                                  */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_SetThreshold(u8 threshold);
u8   MBWB_HIP_GetThreshold(void);
int  MBWB_HIP_SetRGB(u8 r, u8 g, u8 b);
void MBWB_HIP_GetRGB(u8 *r, u8 *g, u8 *b);
int  MBWB_HIP_WriteSettings(const MBWB_HIP_Settings_t *s);  /* point op, threshold, RGB */
void MBWB_HIP_ReadSettings(MBWB_HIP_Settings_t *s);

/* -------------------------------------------------------------------------- */
/*  Image size                                                                */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_SetImageSize(u32 width, u32 height);
void MBWB_HIP_GetImageSize(u32 *width, u32 *height);

/* -------------------------------------------------------------------------- */
/*  Convolution kernel (stored in hardware, not used by the datapath yet)     */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_SetKernelSize(u32 n);       /* accepts 1, 3, 5 */
u32  MBWB_HIP_GetKernelSize(void);
int  MBWB_HIP_SetKernelScale(u32 shift);  /* 0..7: divide by 2^shift (1, 2, 4, ... 128) */
u32  MBWB_HIP_GetKernelScale(void);
int  MBWB_HIP_LoadKernel(const s8 *coeffs, u32 count);  /* count must equal size*size */

#ifdef __cplusplus
}
#endif

#endif /* MBWB_HIP_H */