/**
 * @file hip_cmd_task.c
 * @brief COMMAND task: settings, frame control, FRAME_READ.
 *
 * @author Sajida Sayyad
 *
 * @details
 * vCmdTask takes checksum-valid COMMAND frames from xCmdQueue, applies them,
 * and queues a RESPONSE for every command. FRAME_READ sends its own DATA reply.
 *
 * @note Assistance of AI tools from Anthropic Claude and OpenAI ChatGPT has been used in the development of this module.
 */

#include "hip_app.h"

/* -------------------------------------------------------------------------- */
/*  Settings validation and snapshot                                          */
/* -------------------------------------------------------------------------- */

/* Pipeline byte is valid if it has no reserved bits and spatial is not 3. */
static uint8_t pipeline_valid(uint8_t b)
{
    uint8_t spatial = (uint8_t)((b & MBWB_HIP_OPS_SPATIAL_MASK) >> MBWB_HIP_OPS_SPATIAL_SHIFT);

    // Validate the incoming data chunk length and calculate the number of pixels
    if ((b & ~PIPE_VALID_BITS) != 0u || spatial == PIPE_SPATIAL_RESERVED) {
        return 0u;
    }
    return 1u;
}

/* Copy the current settings under xSettingsMutex. */
static void settings_snapshot(hip_settings_t *snap)
{
    // Take the settings mutex and copy the current settings into snap
    xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
    *snap = xSettings;
    xSemaphoreGive(xSettingsMutex);
}

/* -------------------------------------------------------------------------- */
/*  Frame commands                                                            */
/* -------------------------------------------------------------------------- */

/* SET_SIZE: args are W lo, W hi, H lo, H hi. Any change drops the frame in progress. */
static uint8_t cmd_set_size(const uint8_t *a)
{
    uint16_t w = (uint16_t)(a[0] | ((uint16_t)a[1] << 8));
    uint16_t h = (uint16_t)(a[2] | ((uint16_t)a[3] << 8));

    // Drop the frame in progress if the size is changing
    if (w == 0u || w > IMG_MAX_WIDTH || h == 0u || h > IMG_MAX_HEIGHT) {
        return ST_BAD_ARG;
    }

    // Update the width and height in the settings structure
    xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
    xSettings.width  = w;
    xSettings.height = h;
    xSemaphoreGive(xSettingsMutex);

    // Drop the current frame in progress
    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    xFrame.open      = 0u;
    xFrame.processed = 0u;
    xFrame.pixels_in = 0u;
    xSemaphoreGive(xHwMutex);

    // Apply the current settings to the hardware
    hip_apply_current_settings();
    return ST_OK;
}

/* FRAME_BEGIN: start a new frame of the current size. */
static uint8_t cmd_frame_begin(void)
{
    hip_settings_t snap;

    // Snapshot the current settings to check if the frame size is valid
    settings_snapshot(&snap);
    if (snap.width == 0u || snap.height == 0u) {
        return ST_BAD_ARG;           /* SET_SIZE has not been sent */
    }

    // Open a new frame with the current settings
    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    xFrame.open      = 1u;
    xFrame.processed = 0u;
    xFrame.pixels_in = 0u;
    xSemaphoreGive(xHwMutex);
    return ST_OK;
}

/* FRAME_PROCESS: run the HIP on the full frame. */
static uint8_t cmd_frame_process(void)
{
    hip_settings_t snap;
    uint8_t        status = ST_OK;

    // Snapshot the current settings to check the frame size and prepare for processing
    settings_snapshot(&snap);

    // Take the hardware mutex and check if the frame is ready for processing
    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    if (!xFrame.open || xFrame.processed ||
        xFrame.pixels_in != (uint32_t)snap.width * snap.height) {
        status = ST_BAD_STATE;
    } else {
        // Write the current settings to the hardware and run the HIP on the frame
        hip_write_settings(&snap);
        if (hip_run_frame() == XST_SUCCESS) {
            xFrame.processed = 1u;
        } else {
            status = ST_HW_ERROR;
        }
    }
    xSemaphoreGive(xHwMutex);
    return status;
}

/* FRAME_READ: send count result pixels as a DATA frame, or a RESPONSE on error. */
static void cmd_frame_read(const uint8_t *a)
{
    uint8_t        rgb[PIXEL_BYTES * READ_MAX_PIXELS];
    hip_settings_t snap;
    uint32_t       index  = (uint32_t)a[0] | ((uint32_t)a[1] << 8) | ((uint32_t)a[2] << 16);
    uint8_t        count  = a[3];
    uint8_t        status = ST_OK;

    // Snapshot the current settings to check the frame size and prepare for reading pixels
    settings_snapshot(&snap);

    // Take the hardware mutex and attempt to read the requested pixels
    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    if (!xFrame.processed) {
        status = ST_BAD_STATE;
    } else if (count == 0u || count > READ_MAX_PIXELS ||
               index + count > (uint32_t)snap.width * snap.height) {
        status = ST_BAD_ARG;
    } else if (hip_read_pixels(index, rgb, count) != XST_SUCCESS) {
        status = ST_HW_ERROR;
    }
    xSemaphoreGive(xHwMutex);

    // Send the read pixels as a DATA frame if successful, otherwise send a RESPONSE with the error status
    if (status == ST_OK) {
        queue_wire(FRAME_DATA, rgb, (uint16_t)(count * PIXEL_BYTES));
    } else {
        queue_response(OP_FRAME_READ, status);
    }
}

/* SET_KERNEL: args are 9 signed coefficients, then the 2-byte integer scale */
static uint8_t cmd_set_kernel(const uint8_t *a)
{
    uint8_t status;
    int16_t scale;

    // Extract the 2-byte scale value from the command arguments
    scale = (int16_t)a[KERNEL_COEFFS] +
            ((int16_t)a[KERNEL_COEFFS+1] <<8);

    // Take the hardware mutex and set the kernel with the extracted scale and coefficients
    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    status = (hip_set_kernel(a, scale) == XST_SUCCESS) ? ST_OK : ST_HW_ERROR;
    xSemaphoreGive(xHwMutex);
    return status;
}

/* -------------------------------------------------------------------------- */
/*  Task                                                                      */
/* -------------------------------------------------------------------------- */

/*
 * COMMAND task: applies settings changes and sends a RESPONSE for every
 * command, including unknown opcodes and bad lengths.
 */
void vCmdTask(void *pvParameters)
{
    frame_t f;
    uint8_t op;
    uint8_t status;
    uint8_t replied;

    (void)pvParameters;

    // Main loop: receive command frames and process each command accordingly
    for (;;) {
        xQueueReceive(xCmdQueue, &f, portMAX_DELAY);

        op      = 0u;
        status  = ST_OK;
        replied = 0u;

        if (f.len < 1u) {
            // Command frame must have at least one byte for the opcode
            status = ST_BAD_LENGTH;
        } else {
            op = f.data[0];

            switch (op) {

            // PING command: used to check if the device is responsive
            case OP_PING:
                if (f.len != 1u) {
                    status = ST_BAD_LENGTH;
                }
                break;

            // SET_THRESHOLD command: sets the threshold value in the settings structure
            case OP_SET_THRESHOLD:
                if (f.len != 2u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
                xSettings.threshold = f.data[1];
                xSemaphoreGive(xSettingsMutex);
                hip_apply_current_settings();
                break;

            // SET_RGB command: sets the RGB values in the settings structure
            case OP_SET_RGB:
                if (f.len != 4u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
                xSettings.rgb[0] = f.data[1];
                xSettings.rgb[1] = f.data[2];
                xSettings.rgb[2] = f.data[3];
                xSemaphoreGive(xSettingsMutex);
                hip_apply_current_settings();
                break;

            // SET_PIPELINE command: sets the pipeline value in the settings structure
            case OP_SET_PIPELINE:
                if (f.len != 2u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                if (!pipeline_valid(f.data[1])) {
                    status = ST_BAD_ARG;
                    break;
                }
                xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
                xSettings.pipeline = f.data[1];
                xSemaphoreGive(xSettingsMutex);
                hip_apply_current_settings();
                break;

            // SET_SIZE command: sets the frame size in the settings structure
            case OP_SET_SIZE:
                if (f.len != 5u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                status = cmd_set_size(&f.data[1]);
                break;

            // FRAME_BEGIN command: signals the start of a new frame
            case OP_FRAME_BEGIN:
                if (f.len != 1u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                status = cmd_frame_begin();
                break;

            // FRAME_PROCESS command: processes the current frame with the HIP
            case OP_FRAME_PROCESS:
                if (f.len != 1u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                status = cmd_frame_process();
                break;

            // FRAME_READ command: reads pixels from the current frame
            case OP_FRAME_READ:
                if (f.len != 5u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                replied = 1u;        /* cmd_frame_read sends its own reply */
                cmd_frame_read(&f.data[1]);
                break;

            // SET_KERNEL command: sets the kernel parameters for the HIP
            case OP_SET_KERNEL:
                if (f.len != 12u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                status = cmd_set_kernel(&f.data[1]);
                break;

            default:
                status = ST_UNKNOWN_OPCODE;
                break;
            }
        }

        if (!replied) {
            queue_response(op, status);
        }
    }
}
