/**
 * @file    MBWB_HIP.c
 * @brief   Driver implementation for the HIP control registers.
 */

#include "MBWB_HIP.h"
#include "xil_io.h"

/* -------------------------------------------------------------------------- */
/*  Low-level access                                                          */
/* -------------------------------------------------------------------------- */

/* Read a 32-bit register at MBWB_HIP_BASEADDR + offset. */
u32 MBWB_HIP_ReadReg(u32 offset)
{
    return Xil_In32((UINTPTR)(MBWB_HIP_BASEADDR + offset));
}

/* Write a 32-bit register at MBWB_HIP_BASEADDR + offset. */
void MBWB_HIP_WriteReg(u32 offset, u32 value)
{
    Xil_Out32((UINTPTR)(MBWB_HIP_BASEADDR + offset), value);
}

/* -------------------------------------------------------------------------- */
/*  Status                                                                    */
/* -------------------------------------------------------------------------- */

/* Raw STATUS register (live BUSY, DONE, ERROR, KERNEL_ACK). */
u32 MBWB_HIP_GetStatus(void)
{
    return MBWB_HIP_ReadReg(MBWB_HIP_REG_STATUS);
}

/* Nonzero while the core reports BUSY. */
int MBWB_HIP_IsBusy(void)
{
    return (MBWB_HIP_GetStatus() & MBWB_HIP_STATUS_BUSY) != 0U;
}

/* Poll BUSY up to max_polls times. OK once idle, ERR_TIMEOUT otherwise. */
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
/*  Control                                                                   */
/* -------------------------------------------------------------------------- */

/* Set the point operation (CTRL bits 4:2). Other CTRL bits are written as 0. */
int MBWB_HIP_SetAlgorithm(MBWB_HIP_PointOp_t op)
{
    if ((u32)op > (u32)MBWB_HIP_POINT_THRESHOLD) {
        return MBWB_HIP_ERR_ARG;
    }
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_CTRL,
                      ((u32)op << MBWB_HIP_CTRL_ALGO_SHIFT) & MBWB_HIP_CTRL_ALGO_MASK);
    return MBWB_HIP_OK;
}

/* Convolution is not connected in hardware yet, so reject it for now. */
int MBWB_HIP_SetConvolution(MBWB_HIP_ConvOp_t op)
{
    (void)op;
    return MBWB_HIP_ERR_ARG;
}

/* Pulse START, keeping the current point operation. The slave ignores it
 * while the core is busy. BUSY rises one clock after START, so polling
 * IsBusy() right after Start() can still read 0. */
int MBWB_HIP_Start(void)
{
    u32 algo;

    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    algo = MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL) & MBWB_HIP_CTRL_ALGO_MASK;
    MBWB_HIP_WriteReg(MBWB_HIP_REG_CTRL, algo | MBWB_HIP_CTRL_START);
    return MBWB_HIP_OK;
}

/* Pulse SOFT_RESET, keeping the current point operation. */
int MBWB_HIP_SoftReset(void)
{
    u32 algo;

    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    algo = MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL) & MBWB_HIP_CTRL_ALGO_MASK;
    MBWB_HIP_WriteReg(MBWB_HIP_REG_CTRL, algo | MBWB_HIP_CTRL_SOFT_RESET);
    return MBWB_HIP_OK;
}

/* -------------------------------------------------------------------------- */
/*  Interrupt                                                                 */
/* -------------------------------------------------------------------------- */

/* Nonzero if the done IRQ latch is set (bit 0 of 0x30). */
u32 MBWB_HIP_GetIrq(void)
{
    return MBWB_HIP_ReadReg(MBWB_HIP_REG_IRQ) & MBWB_HIP_IRQ_PENDING;
}

/* Clear the done IRQ latch by writing 1 to bit 0 (write-1-to-clear). */
void MBWB_HIP_ClearIrq(void)
{
    MBWB_HIP_WriteReg(MBWB_HIP_REG_IRQ, MBWB_HIP_IRQ_PENDING);
}

/* -------------------------------------------------------------------------- */
/*  Settings                                                                  */
/* -------------------------------------------------------------------------- */

/* Set the threshold (0..255). */
int MBWB_HIP_SetThreshold(u8 threshold)
{
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_THRESHOLD, (u32)threshold);
    return MBWB_HIP_OK;
}

/* Read the threshold back. */
u8 MBWB_HIP_GetThreshold(void)
{
    return (u8)(MBWB_HIP_ReadReg(MBWB_HIP_REG_THRESHOLD) & 0xFFU);
}

/* Pack R, G, B into the RGB register: R bits 7:0, G 15:8, B 23:16. */
int MBWB_HIP_SetRGB(u8 r, u8 g, u8 b)
{
    u32 v;

    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    v = (u32)r | ((u32)g << 8) | ((u32)b << 16);
    MBWB_HIP_WriteReg(MBWB_HIP_REG_RGB, v);
    return MBWB_HIP_OK;
}

/* Unpack the RGB register into r, g, b. */
void MBWB_HIP_GetRGB(u8 *r, u8 *g, u8 *b)
{
    u32 v = MBWB_HIP_ReadReg(MBWB_HIP_REG_RGB);

    *r = (u8)(v & 0xFFU);
    *g = (u8)((v >> 8) & 0xFFU);
    *b = (u8)((v >> 16) & 0xFFU);
}

/* Write point operation, threshold, and RGB from a settings struct. */
int MBWB_HIP_WriteSettings(const MBWB_HIP_Settings_t *s)
{
    int rc;

    if (s == NULL) {
        return MBWB_HIP_ERR_ARG;
    }
    rc = MBWB_HIP_SetAlgorithm(s->point_op);
    if (rc != MBWB_HIP_OK) {
        return rc;
    }
    rc = MBWB_HIP_SetThreshold(s->threshold);
    if (rc != MBWB_HIP_OK) {
        return rc;
    }
    return MBWB_HIP_SetRGB(s->rgb[0], s->rgb[1], s->rgb[2]);
}

/* Read point operation, threshold, and RGB into a settings struct. */
void MBWB_HIP_ReadSettings(MBWB_HIP_Settings_t *s)
{
    u32 ctrl = MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL);

    s->point_op  = (MBWB_HIP_PointOp_t)((ctrl & MBWB_HIP_CTRL_ALGO_MASK)
                                        >> MBWB_HIP_CTRL_ALGO_SHIFT);
    s->threshold = MBWB_HIP_GetThreshold();
    MBWB_HIP_GetRGB(&s->rgb[0], &s->rgb[1], &s->rgb[2]);
}

/* -------------------------------------------------------------------------- */
/*  Image size                                                                */
/* -------------------------------------------------------------------------- */

/* Set the image width and height in pixels. */
int MBWB_HIP_SetImageSize(u32 width, u32 height)
{
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_IMG_WIDTH, width);
    MBWB_HIP_WriteReg(MBWB_HIP_REG_IMG_HEIGHT, height);
    return MBWB_HIP_OK;
}

/* Read the image width and height. */
void MBWB_HIP_GetImageSize(u32 *width, u32 *height)
{
    *width  = MBWB_HIP_ReadReg(MBWB_HIP_REG_IMG_WIDTH);
    *height = MBWB_HIP_ReadReg(MBWB_HIP_REG_IMG_HEIGHT);
}

/* -------------------------------------------------------------------------- */
/*  Convolution kernel                                                        */
/* -------------------------------------------------------------------------- */

/* Set the kernel size (1, 3, or 5). */
int MBWB_HIP_SetKernelSize(u32 n)
{
    if (n != 1U && n != 3U && n != 5U) {
        return MBWB_HIP_ERR_ARG;
    }
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_KERNEL_SIZE, n);
    return MBWB_HIP_OK;
}

/* Read the kernel size (bits 3:0). */
u32 MBWB_HIP_GetKernelSize(void)
{
    return MBWB_HIP_ReadReg(MBWB_HIP_REG_KERNEL_SIZE) & 0xFU;
}

/* Set the kernel scale as a power-of-2 shift (0..7). 0 = divide by 1,
 * 3 = divide by 8, 7 = divide by 128. */
int MBWB_HIP_SetKernelScale(u32 shift)
{
    if (shift > 7U) {
        return MBWB_HIP_ERR_ARG;
    }
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_KERNEL_SCALE, shift);
    return MBWB_HIP_OK;
}

/* Read the kernel scale shift (bits 2:0). */
u32 MBWB_HIP_GetKernelScale(void)
{
    return MBWB_HIP_ReadReg(MBWB_HIP_REG_KERNEL_SCALE) & 0x7U;
}

/* Load coefficients into the hardware kernel store. count must equal
 * kernel_size * kernel_size. The index starts at 0 and advances after each
 * KERNEL_DATA write. KERNEL_ACK is checked after each write. */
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

    /* Start at index 0. */
    MBWB_HIP_WriteReg(MBWB_HIP_REG_KERNEL_INDEX, 0U);

    for (i = 0U; i < count; i++) {
        /* Sign-extend the 8-bit coefficient; the slave keeps the low 8 bits. */
        MBWB_HIP_WriteReg(MBWB_HIP_REG_KERNEL_DATA, (u32)(s32)coeffs[i]);

        if ((MBWB_HIP_GetStatus() & MBWB_HIP_STATUS_KERNEL_ACK) == 0U) {
            return MBWB_HIP_ERR_TIMEOUT;
        }
    }
    return MBWB_HIP_OK;
}