/* =============================================================================
 *  hip_data_task.c  -  DATA task: stores incoming RGB pixels for the frame
 * =============================================================================
 *  vDataTask takes checksum-valid DATA frames from xDataQueue, writes each
 *  chunk into the current frame, and queues a RESPONSE [0x20][status].
 * =============================================================================
 */

#include "hip_app.h"

/*
 * Store one DATA chunk of RGB pixels at the end of the current frame.
 * Returns the status for the DATA reply.
 */
static uint8_t data_store(const uint8_t *rgb, uint16_t len)
{
    hip_settings_t snap;
    uint32_t       npx_max;
    uint16_t       npx;
    uint8_t        status = ST_OK;

    if (len == 0u || (len % PIXEL_BYTES) != 0u || len > DATA_MAX_PIXELS * PIXEL_BYTES) {
        return ST_BAD_LENGTH;
    }
    npx = (uint16_t)(len / PIXEL_BYTES);

    xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
    snap = xSettings;
    xSemaphoreGive(xSettingsMutex);
    npx_max = (uint32_t)snap.width * snap.height;

    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    if (!xFrame.open || xFrame.processed) {
        status = ST_BAD_STATE;
    } else if (xFrame.pixels_in + npx > npx_max) {
        status = ST_BAD_ARG;
    } else if (hip_store_pixels(xFrame.pixels_in, rgb, npx) != XST_SUCCESS) {
        status = ST_HW_ERROR;
    } else {
        xFrame.pixels_in += npx;
    }
    xSemaphoreGive(xHwMutex);
    return status;
}

/*
 * DATA task: stores each pixel chunk into the current frame and replies
 * with RESPONSE [0x20][status].
 */
void vDataTask(void *pvParameters)
{
    frame_t f;

    (void)pvParameters;

    for (;;) {
        xQueueReceive(xDataQueue, &f, portMAX_DELAY);
        queue_response(OP_DATA, data_store(f.data, f.len));
    }
}
