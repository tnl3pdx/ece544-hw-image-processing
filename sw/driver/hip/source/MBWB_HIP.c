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
/*  Control                                                                   */
/* -------------------------------------------------------------------------- */

int MBWB_HIP_SetAlgorithm(MBWB_HIP_Algo_t algorithm)
{
    u32 ctrl;

    if ((u32)algorithm > (u32)MBWB_HIP_ALGO_CONVOLUTION) {
        return MBWB_HIP_ERR_ARG;
    }
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    /* Keep the MODE field; write only the ALGORITHM field. */
    ctrl = MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL) & MBWB_HIP_CTRL_MODE_MASK;
    MBWB_HIP_WriteReg(MBWB_HIP_REG_CTRL,
                      ctrl | (((u32)algorithm << MBWB_HIP_CTRL_ALGO_SHIFT) & MBWB_HIP_CTRL_ALGO_MASK));
    return MBWB_HIP_OK;
}

int MBWB_HIP_Start(void)
{
    u32 ctrl;

    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    /* Keep the current algorithm and mode; START is self-clearing in hardware. */
    ctrl = MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL) & (MBWB_HIP_CTRL_ALGO_MASK | MBWB_HIP_CTRL_MODE_MASK);
    MBWB_HIP_WriteReg(MBWB_HIP_REG_CTRL, ctrl | MBWB_HIP_CTRL_START);
    return MBWB_HIP_OK;
}

int MBWB_HIP_SoftReset(void)
{
    u32 ctrl;

    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    ctrl = MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL) & (MBWB_HIP_CTRL_ALGO_MASK | MBWB_HIP_CTRL_MODE_MASK);
    MBWB_HIP_WriteReg(MBWB_HIP_REG_CTRL, ctrl | MBWB_HIP_CTRL_SOFT_RESET);
    return MBWB_HIP_OK;
}

/* -------------------------------------------------------------------------- */
/*  Settings                                                                  */
/* -------------------------------------------------------------------------- */

int MBWB_HIP_SetThreshold(u8 threshold)
{
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_THRESHOLD, (u32)threshold);
    return MBWB_HIP_OK;
}

u8 MBWB_HIP_GetThreshold(void)
{
    return (u8)(MBWB_HIP_ReadReg(MBWB_HIP_REG_THRESHOLD) & 0xFFU);
}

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

void MBWB_HIP_GetRGB(u8 *r, u8 *g, u8 *b)
{
    u32 v = MBWB_HIP_ReadReg(MBWB_HIP_REG_RGB);

    *r = (u8)(v & 0xFFU);
    *g = (u8)((v >> 8) & 0xFFU);
    *b = (u8)((v >> 16) & 0xFFU);
}

int MBWB_HIP_WriteSettings(const MBWB_HIP_Settings_t *s)
{
    int rc;

    if (s == NULL) {
        return MBWB_HIP_ERR_ARG;
    }
    rc = MBWB_HIP_SetAlgorithm(s->algorithm);
    if (rc != MBWB_HIP_OK) {
        return rc;
    }
    rc = MBWB_HIP_SetThreshold(s->threshold);
    if (rc != MBWB_HIP_OK) {
        return rc;
    }
    return MBWB_HIP_SetRGB(s->rgb[0], s->rgb[1], s->rgb[2]);
}

void MBWB_HIP_ReadSettings(MBWB_HIP_Settings_t *s)
{
    u32 ctrl = MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL);

    s->algorithm = (MBWB_HIP_Algo_t)((ctrl & MBWB_HIP_CTRL_ALGO_MASK)
                                     >> MBWB_HIP_CTRL_ALGO_SHIFT);
    s->threshold = MBWB_HIP_GetThreshold();
    MBWB_HIP_GetRGB(&s->rgb[0], &s->rgb[1], &s->rgb[2]);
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
    if (n != 1U && n != 3U && n != 5U) {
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
    MBWB_HIP_WriteReg(MBWB_HIP_REG_KERNEL_SCALE, shift);
    return MBWB_HIP_OK;
}

u32 MBWB_HIP_GetKernelScale(void)
{
    return MBWB_HIP_ReadReg(MBWB_HIP_REG_KERNEL_SCALE) & 0x7U;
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

        /* Placeholder handshake: KERNEL_ACK is set by each data write. */
        if ((MBWB_HIP_GetStatus() & MBWB_HIP_STATUS_KERNEL_ACK) == 0U) {
            return MBWB_HIP_ERR_TIMEOUT;
        }
    }
    return MBWB_HIP_OK;
}

/* -------------------------------------------------------------------------- */
/*  Job (DDR) registers                                                       */
/* -------------------------------------------------------------------------- */

int MBWB_HIP_SetMode(u32 mode)
{
    u32 ctrl;

    if (mode > 7U) {
        return MBWB_HIP_ERR_ARG;
    }
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    /* Keep the algorithm; write the mode field. */
    ctrl = MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL) & MBWB_HIP_CTRL_ALGO_MASK;
    MBWB_HIP_WriteReg(MBWB_HIP_REG_CTRL,
                      ctrl | ((mode << MBWB_HIP_CTRL_MODE_SHIFT) & MBWB_HIP_CTRL_MODE_MASK));
    return MBWB_HIP_OK;
}

u32 MBWB_HIP_GetMode(void)
{
    return (MBWB_HIP_ReadReg(MBWB_HIP_REG_CTRL) & MBWB_HIP_CTRL_MODE_MASK)
           >> MBWB_HIP_CTRL_MODE_SHIFT;
}

int MBWB_HIP_SetSrcAddr(u32 byte_offset)
{
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_SRC_ADDR, byte_offset);
    return MBWB_HIP_OK;
}

u32 MBWB_HIP_GetSrcAddr(void)
{
    return MBWB_HIP_ReadReg(MBWB_HIP_REG_SRC_ADDR);
}

int MBWB_HIP_SetDstAddr(u32 byte_offset)
{
    if (MBWB_HIP_IsBusy()) {
        return MBWB_HIP_ERR_BUSY;
    }
    MBWB_HIP_WriteReg(MBWB_HIP_REG_DST_ADDR, byte_offset);
    return MBWB_HIP_OK;
}

u32 MBWB_HIP_GetDstAddr(void)
{
    return MBWB_HIP_ReadReg(MBWB_HIP_REG_DST_ADDR);
}