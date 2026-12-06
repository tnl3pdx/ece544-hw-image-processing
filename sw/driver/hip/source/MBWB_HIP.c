/**
 * @file    MBWB_HIP.c
 * @brief   Driver implementation for the HIP control registers.
 */

#include "MBWB_HIP.h"
#include "xil_io.h"

/* -------------------------------------------------------------------------- */
/*  Low-level access                                                          */
/* -------------------------------------------------------------------------- */

u32 MBWB_HIP_ReadReg(u32 offset)
{
    return Xil_In32((UINTPTR)(MBWB_HIP_BASEADDR + offset));
}

void MBWB_HIP_WriteReg(u32 offset, u32 value)
{
    Xil_Out32((UINTPTR)(MBWB_HIP_BASEADDR + offset), value);
}

/* -------------------------------------------------------------------------- */
/*  Status                                                                    */
/* -------------------------------------------------------------------------- */

u32 MBWB_HIP_GetStatus(void)
{
    return MBWB_HIP_ReadReg(MBWB_HIP_REG_STATUS);
}

int MBWB_HIP_IsBusy(void)
{
    return (MBWB_HIP_GetStatus() & MBWB_HIP_STATUS_BUSY) != 0U;
}

int MBWB_HIP_WaitNotBusy(u32 max_polls)
{
    u32 i;

    for (i = 0U; i < max_polls; i++) {
        if (!MBWB_HIP_IsBusy()) {
            return MBWB_HIP_OK;
        }
    }
    return MBWB_HIP_ERR_TIMEOUT;
}

/* -------------------------------------------------------------------------- */
/*  Interrupt                                                                 */
/* -------------------------------------------------------------------------- */

int MBWB_HIP_IsIrqPending(void)
{
    return (MBWB_HIP_ReadReg(MBWB_HIP_REG_IRQ) & MBWB_HIP_IRQ_PENDING) != 0U;
}

void MBWB_HIP_ClearIrq(void)
{
    MBWB_HIP_WriteReg(MBWB_HIP_REG_IRQ, MBWB_HIP_IRQ_PENDING);
}

/* -------------------------------------------------------------------------- */
/*  Control                                                                   */
/* -------------------------------------------------------------------------- */

/* Builds OPS from the pipeline fields; ERR_ARG if the pipeline is invalid. */
static int settings_to_ops(const MBWB_HIP_Settings_t *s, u32 *ops)
{
    if ((u32)s->pre_point > (u32)MBWB_HIP_POINT_GREY_THRESH ||
        (u32)s->post_point > (u32)MBWB_HIP_POINT_GREY_THRESH ||
        (u32)s->spatial > (u32)MBWB_HIP_SPATIAL_CONVOLUTION) {
        return MBWB_HIP_ERR_ARG;
    }
    /* Convolution excludes the post point stage (the hardware gates it off). */
    if (s->spatial == MBWB_HIP_SPATIAL_CONVOLUTION && s->post_point != MBWB_HIP_POINT_NONE) {
        return MBWB_HIP_ERR_ARG;
    }
    *ops = MBWB_HIP_OPS_CUSTOM
         | (u32)s->pre_point
         | (((u32)s->spatial << MBWB_HIP_OPS_SPATIAL_SHIFT) & MBWB_HIP_OPS_SPATIAL_MASK)
         | ((u32)s->post_point << 4U);
    return MBWB_HIP_OK;
}

int MBWB_HIP_Start(void)
{
    u32 ctrl;

    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    /* Keep the current algorithm; START is self-clearing in hardware. */
    ctrl = MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL) & MBWB_HIP_CTRL_ALGO_MASK;
    MBWB_HIP_WriteReg(MBWB_HIP_REG_CTRL, ctrl | MBWB_HIP_CTRL_START);
    return MBWB_HIP_OK;
}

int MBWB_HIP_SoftReset(void)
{
    u32 ctrl;

    /* Accepted while busy: hardware resets the core once the AXI master is idle. */
    /* Keep the current algorithm. */
    ctrl = MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL) & MBWB_HIP_CTRL_ALGO_MASK;
    MBWB_HIP_WriteReg(MBWB_HIP_REG_CTRL, ctrl | MBWB_HIP_CTRL_SOFT_RESET);
    return MBWB_HIP_OK;
}

/* -------------------------------------------------------------------------- */
/*  Settings                                                                  */
/* -------------------------------------------------------------------------- */

int MBWB_HIP_Settings_SetAlgorithm(MBWB_HIP_Settings_t *s, MBWB_HIP_Algo_t algorithm)
{
    if (s == NULL || (u32)algorithm > (u32)MBWB_HIP_ALGO_CONVOLUTION) {
        return MBWB_HIP_ERR_ARG;
    }
    /* Fills the pipeline fields that the CTRL.ALGORITHM preset selects in hardware. */
    if (algorithm == MBWB_HIP_ALGO_GREYSCALE) {
        s->pre_point = MBWB_HIP_POINT_GREY;
    } else if (algorithm == MBWB_HIP_ALGO_THRESHOLD) {
        s->pre_point = MBWB_HIP_POINT_GREY_THRESH;
    } else {
        s->pre_point = MBWB_HIP_POINT_NONE;
    }
    if (algorithm == MBWB_HIP_ALGO_SOBEL) {
        s->spatial = MBWB_HIP_SPATIAL_SOBEL;
    } else if (algorithm == MBWB_HIP_ALGO_CONVOLUTION) {
        s->spatial = MBWB_HIP_SPATIAL_CONVOLUTION;
    } else {
        s->spatial = MBWB_HIP_SPATIAL_NONE;
    }
    s->post_point = MBWB_HIP_POINT_NONE;
    return MBWB_HIP_OK;
}

int MBWB_HIP_Settings_SetThreshold(MBWB_HIP_Settings_t *s, u8 threshold)
{
    if (s == NULL) {
        return MBWB_HIP_ERR_ARG;
    }
    s->threshold = threshold;
    return MBWB_HIP_OK;
}

u8 MBWB_HIP_GetThreshold(void)
{
    return (u8)(MBWB_HIP_ReadReg(MBWB_HIP_REG_THRESHOLD) & 0xFFU);
}

int MBWB_HIP_Settings_SetRGB(MBWB_HIP_Settings_t *s, u8 r, u8 g, u8 b)
{
    if (s == NULL) {
        return MBWB_HIP_ERR_ARG;
    }
    s->rgb[0] = r;
    s->rgb[1] = g;
    s->rgb[2] = b;
    return MBWB_HIP_OK;
}

void MBWB_HIP_GetRGB(u8 *r, u8 *g, u8 *b)
{
    u32 v = MBWB_HIP_ReadReg(MBWB_HIP_REG_RGB);

    *r = (u8)(v & 0xFFU);
    *g = (u8)((v >> 8) & 0xFFU);
    *b = (u8)((v >> 16) & 0xFFU);
}

int MBWB_HIP_WriteSettings(const MBWB_HIP_Settings_t *s)
{
    u32 ops;
    int rc;

    if (s == NULL) {
        return MBWB_HIP_ERR_ARG;
    }
    rc = settings_to_ops(s, &ops);
    if (rc != MBWB_HIP_OK) {
        return rc;
    }
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_THRESHOLD, (u32)s->threshold);
    MBWB_HIP_WriteReg(MBWB_HIP_REG_RGB,
                      (u32)s->rgb[0] | ((u32)s->rgb[1] << 8) | ((u32)s->rgb[2] << 16));
    MBWB_HIP_WriteReg(MBWB_HIP_REG_OPS, ops);
    return MBWB_HIP_OK;
}

void MBWB_HIP_ReadSettings(MBWB_HIP_Settings_t *s)
{
    u32 ops = MBWB_HIP_ReadReg(MBWB_HIP_REG_OPS);

    s->threshold   = MBWB_HIP_GetThreshold();
    MBWB_HIP_GetRGB(&s->rgb[0], &s->rgb[1], &s->rgb[2]);
    s->pre_point  = (MBWB_HIP_Point_t)(ops & (MBWB_HIP_OPS_PRE_GREY | MBWB_HIP_OPS_PRE_THRESH));
    s->spatial    = (MBWB_HIP_Spatial_t)((ops & MBWB_HIP_OPS_SPATIAL_MASK) >> MBWB_HIP_OPS_SPATIAL_SHIFT);
    s->post_point = (MBWB_HIP_Point_t)((ops & (MBWB_HIP_OPS_POST_GREY | MBWB_HIP_OPS_POST_THRESH)) >> 4U);
}

/* -------------------------------------------------------------------------- */
/*  Image size                                                                */
/* -------------------------------------------------------------------------- */

int MBWB_HIP_SetImageSize(u32 width, u32 height)
{
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_IMG_WIDTH, width);
    MBWB_HIP_WriteReg(MBWB_HIP_REG_IMG_HEIGHT, height);
    return MBWB_HIP_OK;
}

void MBWB_HIP_GetImageSize(u32 *width, u32 *height)
{
    *width  = MBWB_HIP_ReadReg(MBWB_HIP_REG_IMG_WIDTH);
    *height = MBWB_HIP_ReadReg(MBWB_HIP_REG_IMG_HEIGHT);
}

/* -------------------------------------------------------------------------- */
/*  Convolution kernel                                                        */
/* -------------------------------------------------------------------------- */

int MBWB_HIP_SetKernelSize(u32 n)
{
    if (n != 3U) {                      /* only 3x3 is implemented in the RTL */
        return MBWB_HIP_ERR_ARG;
    }
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_KERNEL_SIZE, n);
    return MBWB_HIP_OK;
}

u32 MBWB_HIP_GetKernelSize(void)
{
    return MBWB_HIP_ReadReg(MBWB_HIP_REG_KERNEL_SIZE) & 0xFU;
}

int MBWB_HIP_SetKernelScale(u32 shift)
{
    if (shift > 7U) {
        return MBWB_HIP_ERR_ARG;
    }
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    /* The RTL divides by (KERNEL_SCALE + 1), so store 2^shift - 1. */
    MBWB_HIP_WriteReg(MBWB_HIP_REG_KERNEL_SCALE, (1U << shift) - 1U);
    return MBWB_HIP_OK;
}

u32 MBWB_HIP_GetKernelScale(void)
{
    u32 v = MBWB_HIP_ReadReg(MBWB_HIP_REG_KERNEL_SCALE) & 0xFFFFU;
    u32 shift;

    for (shift = 0U; shift <= 7U; shift++) {
        if (v == ((1U << shift) - 1U)) {
            return shift;
        }
    }
    return 0xFFFFFFFFU;                 /* not a value the driver writes */
}

int MBWB_HIP_LoadKernel(const s8 *coeffs, u32 count)
{
    u32 i;
    u32 n;

    if (coeffs == NULL || count == 0U || count > MBWB_HIP_KERNEL_MAX) {
        return MBWB_HIP_ERR_ARG;
    }
    n = MBWB_HIP_GetKernelSize();
    if (count != n * n) {
        return MBWB_HIP_ERR_ARG;
    }
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }

    /* Start at index 0; the index then advances after each data write. */
    MBWB_HIP_WriteReg(MBWB_HIP_REG_KERNEL_INDEX, 0U);

    for (i = 0U; i < count; i++) {
        MBWB_HIP_WriteReg(MBWB_HIP_REG_KERNEL_DATA, (u32)(s32)coeffs[i]);

        /* KERNEL_ACK is set by each KDATA write and cleared by a KIDX write (RTL). */
        if ((MBWB_HIP_GetStatus() & MBWB_HIP_STATUS_KERNEL_ACK) == 0U) {
            return MBWB_HIP_ERR_TIMEOUT;
        }
    }
    return MBWB_HIP_OK;
}
