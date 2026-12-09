/**
 * @file    MBWB_HIP.h
 * @brief   Driver API for the Hardware Image Processor (HIP) control registers.
 *
 * Register offsets must match hip_transform_ctrl_slave_lite_v1_0_S00_AXI.v.
 */

#ifndef MBWB_HIP_H
#define MBWB_HIP_H

#include "xil_types.h"
#include "xparameters.h"

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------- */
/*  Platform base addresses (from xparameters.h)                              */
/* -------------------------------------------------------------------------- */

#define MBWB_HIP_BASEADDR          XPAR_HIP_DATAPATH_HIP_TRANSFORM_CTRL_0_BASEADDR
#define MBWB_DMA_BASEADDR          XPAR_XAXIDMA_0_BASEADDR

/* Build-time maximum; must match MAX_IMAGE_WIDTH/HEIGHT in scripts/gen_bd.tcl. */
#define MBWB_HIP_MAX_WIDTH         640U
#define MBWB_HIP_MAX_HEIGHT        480U

/* IMAGE_OFFSET = clog2(MAX_W+1) + clog2(MAX_H+1) + 2 (transform_ctrl.sv) = 10 + 9 + 2. */
#define MBWB_HIP_IMAGE_OFFSET      21U
#define MBWB_HIP_OUT_OFFSET        (1UL << MBWB_HIP_IMAGE_OFFSET)   /* 0x00200000 */

/* -------------------------------------------------------------------------- */
/*  Register offsets                                                          */
/* -------------------------------------------------------------------------- */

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
#define MBWB_HIP_REG_IRQ           0x30U   /* bit0 latched done, write 1 to clear */
#define MBWB_HIP_REG_OPS           0x34U   /* custom pipeline select, see MBWB_HIP_OPS_* */

/* -------------------------------------------------------------------------- */
/*  Bit fields                                                                */
/* -------------------------------------------------------------------------- */

#define MBWB_HIP_CTRL_START        (1U << 0)
#define MBWB_HIP_CTRL_SOFT_RESET   (1U << 1)
#define MBWB_HIP_CTRL_ALGO_SHIFT   2U
#define MBWB_HIP_CTRL_ALGO_MASK    (0x7U << MBWB_HIP_CTRL_ALGO_SHIFT)

#define MBWB_HIP_STATUS_BUSY       (1U << 0)
#define MBWB_HIP_STATUS_DONE       (1U << 1)
#define MBWB_HIP_STATUS_ERROR      (1U << 2)
#define MBWB_HIP_STATUS_KERNEL_ACK (1U << 3)

#define MBWB_HIP_IRQ_PENDING       (1U << 0)

#define MBWB_HIP_OPS_CUSTOM        (1U << 31)  /* 1 = OPS pipeline, 0 = CTRL.ALGORITHM preset */
#define MBWB_HIP_OPS_PRE_GREY      (1U << 0)
#define MBWB_HIP_OPS_PRE_THRESH    (1U << 1)
#define MBWB_HIP_OPS_SPATIAL_SHIFT 2U
#define MBWB_HIP_OPS_SPATIAL_MASK  (0x3U << MBWB_HIP_OPS_SPATIAL_SHIFT)
#define MBWB_HIP_OPS_POST_GREY     (1U << 4)
#define MBWB_HIP_OPS_POST_THRESH   (1U << 5)

#define MBWB_HIP_KERNEL_MAX        25U      /* 5x5 storage */
#define MBWB_HIP_KSIZE_MAX_SHIFT   4U       /* KERNEL_SIZE bits 7:4: largest size the build convolves */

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
    MBWB_HIP_ALGO_GREYSCALE   = 1,   /* greyscale */
    MBWB_HIP_ALGO_THRESHOLD   = 2,   /* greyscale, then threshold at THRESHOLD */
    MBWB_HIP_ALGO_SOBEL       = 3,   /* Sobel edge magnitude */
    MBWB_HIP_ALGO_CONVOLUTION = 4    /* 3x3 convolution */
} MBWB_HIP_Algo_t;

/* Spatial stage of a custom pipeline; at most one is active. */
typedef enum {
    MBWB_HIP_SPATIAL_NONE        = 0,
    MBWB_HIP_SPATIAL_SOBEL       = 1,
    MBWB_HIP_SPATIAL_CONVOLUTION = 2
} MBWB_HIP_Spatial_t;

/* Point operation of one stage; THRESH thresholds each RGB channel unless GREY is also set. */
typedef enum {
    MBWB_HIP_POINT_NONE        = 0,
    MBWB_HIP_POINT_GREY        = 1,
    MBWB_HIP_POINT_THRESH      = 2,
    MBWB_HIP_POINT_GREY_THRESH = 3
} MBWB_HIP_Point_t;

/* Full HIP configuration: threshold, RGB weights, and the custom pipeline (OPS). */
typedef struct {
    u8                 threshold;    /* 0..255 */
    u8                 rgb[3];       /* R, G, B weights */
    MBWB_HIP_Point_t   pre_point;    /* before the spatial stage */
    MBWB_HIP_Spatial_t spatial;
    MBWB_HIP_Point_t   post_point;   /* after the spatial stage */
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
/*  Interrupt                                                                 */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_IsIrqPending(void);
void MBWB_HIP_ClearIrq(void);

/* -------------------------------------------------------------------------- */
/*  Control                                                                   */
/* -------------------------------------------------------------------------- */

int  MBWB_HIP_Start(void);
int  MBWB_HIP_SoftReset(void);

/* -------------------------------------------------------------------------- */
/*  Settings                                                                  */
/* -------------------------------------------------------------------------- */

/* Struct helpers edit the settings struct only; MBWB_HIP_WriteSettings applies it. */
int  MBWB_HIP_Settings_SetAlgorithm(MBWB_HIP_Settings_t *s, MBWB_HIP_Algo_t algorithm);
int  MBWB_HIP_Settings_SetThreshold(MBWB_HIP_Settings_t *s, u8 threshold);
int  MBWB_HIP_Settings_SetRGB(MBWB_HIP_Settings_t *s, u8 r, u8 g, u8 b);

u8   MBWB_HIP_GetThreshold(void);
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

int  MBWB_HIP_SetKernelSize(u32 n);     /* 3, or 5 when the hardware supports it */
u32  MBWB_HIP_GetKernelSize(void);
u32  MBWB_HIP_GetKernelSizeMax(void);  /* 3 or 5, from the KERNEL_SIZE register */
int  MBWB_HIP_SetKernelScale(s16 scale); /* −32768 to 32767 */
s16  MBWB_HIP_GetKernelScale(void);     /* returns saved scale */
int  MBWB_HIP_LoadKernel(const s8 *coeffs, u32 count);

#ifdef __cplusplus
}
#endif

#endif /* MBWB_HIP_H */
