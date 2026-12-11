/**
 * @file hip_hw.c
 * @brief HIP register access, DMA pixel transfers, done interrupt.
 *
 * @author Sajida Sayyad
 *
 * @details
 * Functions here touch the image-processor hardware. Callers hold xHwMutex
 * unless noted in the function comment.
 *
 * @note Assistance of AI tools from Anthropic Claude and OpenAI ChatGPT has been used in the development of this module.
 */

#include "hip_app.h"

#if HIP_DMA_ENABLE
#include "mb_interface.h"
#endif

/* -------------------------------------------------------------------------- */
/*  HIP access                                                                */
/* -------------------------------------------------------------------------- */

static void pipeline_from_byte(uint8_t b, MBWB_HIP_Settings_t *p)
{
    // Extract the pre-point, spatial, and post-point pipeline settings from the byte.
    p->pre_point  = (MBWB_HIP_Point_t)(b & (MBWB_HIP_OPS_PRE_GREY | MBWB_HIP_OPS_PRE_THRESH));
    p->spatial    = (MBWB_HIP_Spatial_t)((b & MBWB_HIP_OPS_SPATIAL_MASK) >> MBWB_HIP_OPS_SPATIAL_SHIFT);
    p->post_point = (MBWB_HIP_Point_t)((b & (MBWB_HIP_OPS_POST_GREY | MBWB_HIP_OPS_POST_THRESH)) >> 4U);
}

/*
 * Write the settings and image size to the HIP through the driver.
 * Caller must hold xHwMutex.
 */
void hip_write_settings(const hip_settings_t *s)
{
#if HIP_PRESENT
    MBWB_HIP_Settings_t hs;

    // Convert the pipeline byte into the hardware settings structure
    pipeline_from_byte(s->pipeline, &hs);

    // Copy the remaining settings into the hardware structure
    hs.threshold = s->threshold;
    hs.rgb[0]    = s->rgb[0];
    hs.rgb[1]    = s->rgb[1];
    hs.rgb[2]    = s->rgb[2];

    // Write the settings to the hardware
    (void)MBWB_HIP_WriteSettings(&hs);
    (void)MBWB_HIP_SetImageSize(s->width, s->height);
#else
    (void)s;   /* HIP not in the bitstream yet: keep settings, skip the write */
#endif
}

/*
 * Copy the current settings and write them to the HIP
 * Takes both mutexes, in order: settings first, then hardware
 */
void hip_apply_current_settings(void)
{
    hip_settings_t snap;

    // Take mutex for settings first, then copy the current settings into snap
    xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
    snap = xSettings;
    xSemaphoreGive(xSettingsMutex);

    // Take mutex for hardware next, then apply the copied settings
    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    hip_write_settings(&snap);
    xSemaphoreGive(xHwMutex);
}

#if HIP_DMA_ENABLE

/* Set up the AXI DMA in simple (non-scatter-gather) polled mode. */
int hip_dma_init(void)
{
    XAxiDma_Config *cfg;

    // Look up the DMA configuration for the given base address
    cfg = XAxiDma_LookupConfig((UINTPTR)MBWB_DMA_BASEADDR);
    if (cfg == NULL) {
        return XST_FAILURE;
    }

    // Initialize the DMA with the retrieved configuration
    if (XAxiDma_CfgInitialize(&xDma, cfg) != XST_SUCCESS) {
        return XST_FAILURE;
    }

    // Check if the DMA is in scatter-gather mode, which is not supported here
    if (XAxiDma_HasSg(&xDma)) {
        return XST_FAILURE;          /* scatter-gather is not supported here */
    }

    // Disable all DMA interrupts for both directions
    XAxiDma_IntrDisable(&xDma, XAXIDMA_IRQ_ALL_MASK, XAXIDMA_DEVICE_TO_DMA);
    XAxiDma_IntrDisable(&xDma, XAXIDMA_IRQ_ALL_MASK, XAXIDMA_DMA_TO_DEVICE);

    return XST_SUCCESS;
}

/* Wait for a DMA channel to go idle, or give up after DMA_TIMEOUT_LOOPS. */
static int hip_dma_wait(int direction)
{
    uint32_t t;

    // Set up a simple transfer for the S2MM channel to write the pixel data to DDR
    for (t = 0; t < DMA_TIMEOUT_LOOPS; t++) {
        if (!XAxiDma_Busy(&xDma, direction)) {
            return XST_SUCCESS;
        }
    }
    return XST_FAILURE;
}

/*
 * STORE: write npix RGB pixels into DDR at HIP_DDR_ADDR + HIP_SRC_OFFSET + 4 * pixel_index.
 *   1. arm S2MM (DMA writes what comes out of the HIP into DDR)
 *   2. push one 32-bit word per pixel over FSL, TLAST on the last
 *   3. wait for S2MM to finish
 * Each word is R | G << 8 | B << 16. Caller must hold xHwMutex.
 */
int hip_store_pixels(uint32_t pixel_index, const uint8_t *rgb, uint16_t npix)
{
    uint32_t nbytes = (uint32_t)npix * 4u;
    uint32_t i;
    uint32_t w;

    // Return failure if no pixels are requested
    if (npix == 0u) {
        return XST_FAILURE;
    }

    // Arm the S2MM channel for the transfer
    if (XAxiDma_SimpleTransfer(&xDma, (UINTPTR)(HIP_DDR_ADDR + HIP_SRC_OFFSET + 4u * pixel_index),
                               nbytes, XAXIDMA_DEVICE_TO_DMA) != XST_SUCCESS) {
        return XST_FAILURE;
    }

    // Push each pixel over FSL, marking the last one with TLAST
    for (i = 0u; i < (uint32_t)npix; i++) {
        w = ((uint32_t)rgb[3u * i])           |
            ((uint32_t)rgb[3u * i + 1u] << 8) |
            ((uint32_t)rgb[3u * i + 2u] << 16);

        if (i == (uint32_t)npix - 1u) {
            cputfsl(w, HIP_FSL_ID);      /* TLAST = 1 */
        } else {
            putfsl(w, HIP_FSL_ID);       /* TLAST = 0 */
        }
    }

    // Wait for the S2MM channel to finish the transfer
    return hip_dma_wait(XAXIDMA_DEVICE_TO_DMA);
}

/*
 * READ: read npix result pixels from DDR at HIP_DST_OFFSET + 4 * pixel_index
 * and unpack them to RGB bytes. Caller must hold xHwMutex.
 *   1. arm MM2S (DMA reads from DDR into the HIP)
 *   2. pull one 32-bit word per pixel over FSL, TLAST on the last
 *   3. wait for MM2S to finish
 * Each word is R | G << 8 | B << 16.
 */
int hip_read_pixels(uint32_t pixel_index, uint8_t *rgb, uint16_t npix)
{
    uint32_t nbytes = (uint32_t)npix * 4u;
    uint32_t i;
    uint32_t w;

    // Return failure if no pixels are requested
    if (npix == 0u) {
        return XST_FAILURE;
    }

    // Arm the MM2S channel for the transfer
    if (XAxiDma_SimpleTransfer(&xDma, (UINTPTR)(HIP_DDR_ADDR + HIP_DST_OFFSET + 4u * pixel_index),
                               nbytes, XAXIDMA_DMA_TO_DEVICE) != XST_SUCCESS) {
        return XST_FAILURE;
    }

    // Pull each pixel over FSL, marking the last one with TLAST
    for (i = 0u; i < (uint32_t)npix; i++) {
        getfsl(w, HIP_FSL_ID);
        rgb[3u * i]      = (uint8_t)(w);
        rgb[3u * i + 1u] = (uint8_t)(w >> 8);
        rgb[3u * i + 2u] = (uint8_t)(w >> 16);
    }

    // Wait for the MM2S channel to finish the transfer
    return hip_dma_wait(XAXIDMA_DMA_TO_DEVICE);
}

#endif /* HIP_DMA_ENABLE */

#if !HIP_DMA_ENABLE
/* DMA disabled: pixel transfers always fail, so frame commands return HW_ERROR. */
int hip_store_pixels(uint32_t pixel_index, const uint8_t *rgb, uint16_t npix)
{
    (void)pixel_index;
    (void)rgb;
    (void)npix;
    return XST_FAILURE;
}

int hip_read_pixels(uint32_t pixel_index, uint8_t *rgb, uint16_t npix)
{
    (void)pixel_index;
    (void)rgb;
    (void)npix;
    return XST_FAILURE;
}
#endif

#if HIP_DONE_IRQ
/* HIP done interrupt: clear the latched IRQ and wake the waiting frame command. */
void hip_done_isr(void *ref)
{
    BaseType_t woken = pdFALSE;

    (void)ref;
    MBWB_HIP_ClearIrq();    // Clear Interrupt in the HIP
    xSemaphoreGiveFromISR(xHipDoneSem, &woken); // Wake the waiting frame command
    portYIELD_FROM_ISR(woken);
}

/* Start the HIP on the stored frame and wait for done. Caller must hold xHwMutex. */
int hip_run_frame(void)
{
    (void)xSemaphoreTake(xHipDoneSem, 0);      /* drop any stale done */

    // Start the HIP on the stored frame
    if (MBWB_HIP_Start() != MBWB_HIP_OK) {
        return XST_FAILURE;
    }

    // Wait for the HIP done interrupt
    if (xSemaphoreTake(xHipDoneSem, pdMS_TO_TICKS(HIP_DONE_TIMEOUT_MS)) != pdTRUE) {
        return XST_FAILURE;
    }
    return XST_SUCCESS;
}
#else
int hip_run_frame(void)
{
    return XST_FAILURE;   /* no done interrupt: frame processing is unavailable */
}
#endif

#if HIP_PRESENT
/* Load a 3x3 kernel and its scaling factor. Caller must hold xHwMutex. */
int hip_set_kernel(const uint8_t *coeffs, int16_t scale)
{
    // Set the kernel size to 3x3
    if (MBWB_HIP_SetKernelSize(3u) != MBWB_HIP_OK) {
        return XST_FAILURE;
    }

    // Set the kernel scaling factor
    if (MBWB_HIP_SetKernelScale(scale) != MBWB_HIP_OK) {
        return XST_FAILURE;
    }

    // Load the kernel coefficients into the hardware
    return (MBWB_HIP_LoadKernel((const s8 *)coeffs, KERNEL_COEFFS) == MBWB_HIP_OK) ? XST_SUCCESS : XST_FAILURE;
}
#else
int hip_set_kernel(const uint8_t *coeffs, int16_t scale)
{
    (void)coeffs;
    (void)scale;
    return XST_FAILURE;
}
#endif
