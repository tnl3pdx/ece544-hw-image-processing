/**
 * @file    MBWB_HIP.h
 * @brief   Driver API for the Hardware Image Processor (HIP) control registers.
 *
 * Register offsets must match hip_transform_ctrl_slave_lite_v1_0_S00_AXI.v.
 * The base address comes from MBWB_HIP_BASEADDR below. Once Vivado assigns the
 * address, replace it with the XPAR_ define from xparameters.h.
 */

#ifndef MBWB_HIP_H
#define MBWB_HIP_H

#include "xil_types.h"
#include "MBWB_HW.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/*  Base address and register offsets                                         */
/* -------------------------------------------------------------------------- */

#define MBWB_HIP_BASEADDR          (MBWB_MMIO_BASEADDR + 0x00020000U)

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
#define MBWB_HIP_REG_SRC_ADDR      0x28U
#define MBWB_HIP_REG_DST_ADDR      0x2CU

/* -------------------------------------------------------------------------- */
/*  Bit fields                                                                */
/* -------------------------------------------------------------------------- */

#define MBWB_HIP_CTRL_START        (1U << 0)
#define MBWB_HIP_CTRL_SOFT_RESET   (1U << 1)
#define MBWB_HIP_CTRL_ALGO_SHIFT   2U
#define MBWB_HIP_CTRL_ALGO_MASK    (0x7U << MBWB_HIP_CTRL_ALGO_SHIFT)
#define MBWB_HIP_CTRL_MODE_SHIFT   5U
#define MBWB_HIP_CTRL_MODE_MASK    (0x7U << MBWB_HIP_CTRL_MODE_SHIFT)

#define MBWB_HIP_STATUS_BUSY       (1U << 0)
#define MBWB_HIP_STATUS_DONE       (1U << 1)
#define MBWB_HIP_STATUS_ERROR      (1U << 2)
#define MBWB_HIP_STATUS_KERNEL_ACK (1U << 3)

#define MBWB_HIP_KERNEL_MAX        25U      /* 5x5 */

/* MODE values */
#define MBWB_HIP_MODE_POINT_STREAM 0U       /* point operations through the stream */
#define MBWB_HIP_MODE_CONV_JOB     1U       /* convolution: DDR source to DDR destination */

/* -------------------------------------------------------------------------- */
/*  Return codes                                                              */
/* -------------------------------------------------------------------------- */

#define MBWB_HIP_OK                0
#define MBWB_HIP_ERR_ARG         (-1)
#define MBWB_HIP_ERR_BUSY        (-2)
#define MBWB_HIP_ERR_TIMEOUT     (-3)

/* -------------------------------------------------------------------------- */
/*  Types                                                                     */
/* -------------------------------------------------------------------------- */

typedef enum {
    MBWB_HIP_ALGO_PASSTHROUGH = 0,
    MBWB_HIP_ALGO_GREYSCALE   = 1,   /* reserved: passes data through for now */
    MBWB_HIP_ALGO_THRESHOLD   = 2,
    MBWB_HIP_ALGO_SOBEL       = 3,   /* reserved */
    MBWB_HIP_ALGO_CONVOLUTION = 4    /* reserved */
} MBWB_HIP_Algo_t;

/* Settings used by the firmware (matches uart_app.c's hip_settings_t). */
typedef struct {
    u8              threshold;       /* 0..255 */
    u8              rgb[3];          /* R, G, B weights */
    MBWB_HIP_Algo_t algorithm;       /* 0..4 */
} MBWB_HIP_Settings_t;

/* -------------------------------------------------------------------------- */
/*  Low-level access                                                          */
/* -------------------------------------------------------------------------- */

u32  MBWB_HIP_ReadReg(u32 offset);
void MBWB_HIP_WriteReg(u32 offset, u32 value);

/* -------------------------------------------------------------------------- */
/*  Status                                                                    */
/* -------------------------------------------------------------------------- */

u32  MBWB_HIP_GetStatus(void);
int  MBWB_HIP_IsBusy(void);
int  MBWB_HIP_WaitNotBusy(u32 max_polls);

/* -------------------------------------------------------------------------- */
/*  Control                                                                   */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_SetAlgorithm(MBWB_HIP_Algo_t algorithm);
int  MBWB_HIP_Start(void);
int  MBWB_HIP_SoftReset(void);

/* -------------------------------------------------------------------------- */
/*  Settings                                                                  */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_SetThreshold(u8 threshold);
u8   MBWB_HIP_GetThreshold(void);
int  MBWB_HIP_SetRGB(u8 r, u8 g, u8 b);
void MBWB_HIP_GetRGB(u8 *r, u8 *g, u8 *b);
int  MBWB_HIP_WriteSettings(const MBWB_HIP_Settings_t *s);
void MBWB_HIP_ReadSettings(MBWB_HIP_Settings_t *s);

/* -------------------------------------------------------------------------- */
/*  Image size                                                                */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_SetImageSize(u32 width, u32 height);
void MBWB_HIP_GetImageSize(u32 *width, u32 *height);

/* -------------------------------------------------------------------------- */
/*  Convolution kernel                                                        */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_SetKernelSize(u32 n);     /* accepts 1, 3, 5 */
u32  MBWB_HIP_GetKernelSize(void);
int  MBWB_HIP_SetKernelScale(u32 shift); /* 0..7 */
u32  MBWB_HIP_GetKernelScale(void);
int  MBWB_HIP_LoadKernel(const s8 *coeffs, u32 count);

/* -------------------------------------------------------------------------- */
/*  Job (DDR) registers                                                       */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_SetMode(u32 mode);
u32  MBWB_HIP_GetMode(void);
int  MBWB_HIP_SetSrcAddr(u32 byte_offset);
u32  MBWB_HIP_GetSrcAddr(void);
int  MBWB_HIP_SetDstAddr(u32 byte_offset);
u32  MBWB_HIP_GetDstAddr(void);

#ifdef __cplusplus
}
#endif

#endif /* MBWB_HIP_H */