/**
 * @file hip_data_task.c
 * @brief DATA task: stores incoming RGB pixels for the frame.
 *
 * @author Sajida Sayyad
 *
 * @details
 * vDataTask takes checksum-valid DATA frames from xDataQueue, writes each
 * chunk into the current frame, and queues a RESPONSE [0x20][status].
 *
 * @note Assistance of AI tools from Anthropic Claude and OpenAI ChatGPT has been used in the development of this module.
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

    // Validate the length of the incoming data chunk
    if (len == 0u || (len % PIXEL_BYTES) != 0u || len > DATA_MAX_PIXELS * PIXEL_BYTES) {
        return ST_BAD_LENGTH;
    }

    // Calculate the number of pixels in the incoming data chunk
    npx = (uint16_t)(len / PIXEL_BYTES);

    // Take the settings mutex and snapshot the current settings
    xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
    snap = xSettings;
    xSemaphoreGive(xSettingsMutex);

    // Calculate the maximum number of pixels for the current frame based on the snapshot settings
    npx_max = (uint32_t)snap.width * snap.height;

    // Take the hardware mutex and attempt to store the pixels in the current frame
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

    // Main loop: receive DATA frames and store their pixel chunks
    for (;;) {
        xQueueReceive(xDataQueue, &f, portMAX_DELAY);
        queue_response(OP_DATA, data_store(f.data, f.len));
    }
}
