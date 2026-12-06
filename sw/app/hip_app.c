/* =============================================================================
 *  hip_app.c  -  Global objects and application entry point
 * =============================================================================
 *  Defines the shared objects declared in hip_app.h, then creates the queues,
 *  mutexes and tasks, and starts the FreeRTOS scheduler.
 * =============================================================================
 */

#include "hip_app.h"

/* -------------------------------------------------------------------------- */
/*  Global objects                                                            */
/* -------------------------------------------------------------------------- */

QueueHandle_t           xCmdQueue;
QueueHandle_t           xDataQueue;
QueueHandle_t           xTxQueue;
StreamBufferHandle_t    xRxStream;          /* UART ISR -> RX task, raw bytes */
SemaphoreHandle_t       xSettingsMutex;
SemaphoreHandle_t       xHwMutex;

#if HIP_DONE_IRQ
SemaphoreHandle_t       xHipDoneSem;        /* given by the HIP done ISR */
#endif

#if HIP_DMA_ENABLE
XAxiDma                 xDma;
#endif

frame_state_t           xFrame;             /* guarded by xHwMutex */
hip_settings_t          xSettings = { 128u, { 1u, 1u, 1u }, PIPE_PASSTHROUGH, 0u, 0u };

/* Counts frames dropped because a queue was full, and RX bytes lost to a full stream. */
volatile uint32_t       ulDroppedFrames = 0;
volatile uint32_t       ulRxDropped = 0;

/* -------------------------------------------------------------------------- */
/*  Application entry point                                                   */
/* -------------------------------------------------------------------------- */

int main(void)
{
#if HIP_DMA_ENABLE
    int status;

    // Initialize the HIP DMA engine
    status = hip_dma_init();
    configASSERT(status == XST_SUCCESS);
    (void)status;
#endif

    // Create queues and mutexes for command, data, and transmission handling
    xCmdQueue      = xQueueCreate(CMD_QUEUE_LEN,  sizeof(frame_t));
    xDataQueue     = xQueueCreate(DATA_QUEUE_LEN, sizeof(frame_t));
    xTxQueue       = xQueueCreate(TX_QUEUE_LEN,   sizeof(wire_t));
    xSettingsMutex = xSemaphoreCreateMutex();
    xHwMutex       = xSemaphoreCreateMutex();

    // Ensure all queues and mutexes were created successfully
    configASSERT(xCmdQueue);
    configASSERT(xDataQueue);
    configASSERT(xTxQueue);
    configASSERT(xSettingsMutex);
    configASSERT(xHwMutex);

    // Create and verify the RX stream buffer
    xRxStream = xStreamBufferCreate(RX_STREAM_BYTES, 1u);
    configASSERT(xRxStream);

#if HIP_DONE_IRQ
    // Create and verify the HIP done semaphore
    xHipDoneSem = xSemaphoreCreateBinary();
    configASSERT(xHipDoneSem);
#endif

    // Push the default settings and size to the HIP.
    hip_apply_current_settings();

#if UART_BOOT_BANNER
    // Banner Print. Contains no 0xA5, so the parser
    // on the PC side skips it.
    uart_send_raw("\r\nECE544 hip_app Ready!\r\n");
#endif

    // Create and start the main tasks
    configASSERT(xTaskCreate(vRxTask,   "RX",   TASK_STACK_WORDS, NULL, PRIO_RX,   NULL) == pdPASS);
    configASSERT(xTaskCreate(vCmdTask,  "CMD",  TASK_STACK_WORDS, NULL, PRIO_CMD,  NULL) == pdPASS);
    configASSERT(xTaskCreate(vDataTask, "DATA", TASK_STACK_WORDS, NULL, PRIO_DATA, NULL) == pdPASS);
    configASSERT(xTaskCreate(vTxTask,   "TX",   TASK_STACK_WORDS, NULL, PRIO_TX,   NULL) == pdPASS);

    vTaskStartScheduler();

    /* Only reached if the scheduler could not start (heap too small). */
    for (;;) {
    }
}
