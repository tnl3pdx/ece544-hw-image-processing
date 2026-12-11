/**
 * @file hip_tx_task.c
 * @brief UART transmit: frame encoding, banner, TX task.
 *
 * @author Sajida Sayyad
 *
 * @details
 * vTxTask is the only task that writes to the UART transmitter. Other tasks
 * queue fully encoded frames on xTxQueue.
 *
 * @note Assistance of AI tools from Anthropic Claude and OpenAI ChatGPT has been used in the development of this module.
 */

#include "hip_app.h"

/* -------------------------------------------------------------------------- */
/*  Boot banner (raw text, sent once before the scheduler starts)             */
/* -------------------------------------------------------------------------- */

#if UART_BOOT_BANNER
void uart_send_raw(const char *s)
{
    // Send each character of the raw string to the UART transmitter until the null terminator is reached
    while (*s != '\0') {
        XUartLite_SendByte(UART_BASEADDR, (uint8_t)*s);
        s++;
    }
}
#endif

/* -------------------------------------------------------------------------- */
/*  Frame encoding (transmit side)                                            */
/* -------------------------------------------------------------------------- */

/*
 * Build a wire frame from a type and payload, and queue it for the TX task.
 * Safe to call from any task.
 */
void queue_wire(uint8_t type, const uint8_t *payload, uint16_t len)
{
    wire_t   w;
    uint8_t  chk;
    uint16_t i;

    // Compute the initial checksum from the frame type and length
    chk = type ^ (uint8_t)(len & 0xFFu) ^ (uint8_t)(len >> 8);

    w.b[0] = FRAME_SYNC;
    w.b[1] = type;
    w.b[2] = (uint8_t)(len & 0xFFu);
    w.b[3] = (uint8_t)(len >> 8);

    for (i = 0; i < len; i++) {
        w.b[4u + i] = payload[i];
        chk ^= payload[i];
    }

    // Append the computed checksum to the end of the frame and set the total frame length
    w.b[4u + len] = chk;
    w.n = (uint16_t)(len + 5u);

    xQueueSend(xTxQueue, &w, portMAX_DELAY);
}

/* Send a RESPONSE frame: payload = [opcode][status]. */
void queue_response(uint8_t opcode, uint8_t status)
{
    uint8_t p[2];

    // Prepare the payload for the RESPONSE frame with the opcode and status
    p[0] = opcode;
    p[1] = status;
    queue_wire(FRAME_RESP, p, 2u);
}

/* -------------------------------------------------------------------------- */
/*  Task                                                                      */
/* -------------------------------------------------------------------------- */

/*
 * TX task: the only task that writes to the UART transmitter.
 * XUartLite_SendByte waits while the TX FIFO is full, so no bytes are lost.
 */
void vTxTask(void *pvParameters)
{
    wire_t   w;
    uint16_t i;

    (void)pvParameters;

    // Main loop: receive wire frames from the TX queue and send them over the UART transmitter
    for (;;) {
        xQueueReceive(xTxQueue, &w, portMAX_DELAY);
        for (i = 0; i < w.n; i++) {
            XUartLite_SendByte(UART_BASEADDR, w.b[i]);
        }
    }
}
