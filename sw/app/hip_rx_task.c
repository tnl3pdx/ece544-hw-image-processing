/**
 * @file hip_rx_task.c
 * @brief UART receive path: ISR, frame parser, RX task.
 *
 * @author Sajida Sayyad
 *
 * @details
 * The UART RX interrupt moves bytes into xRxStream. vRxTask parses them into
 * frames and routes each complete frame to the command or data queue.
 *
 * @note Assistance of AI tools from Anthropic Claude and OpenAI ChatGPT has been used in the development of this module.
 */

#include "hip_app.h"

/* -------------------------------------------------------------------------- */
/*  Interrupt service                                                         */
/* -------------------------------------------------------------------------- */

/*
 * UART RX interrupt: move every received byte into the stream buffer.
 * Bytes are dropped (and counted) only if the RX task falls far behind.
 */
static void uart_rx_isr(void *ref)
{
    BaseType_t woken = pdFALSE;
    uint8_t    b;

    (void)ref;

    // Continuously read bytes from the UART RX FIFO and push them into the stream buffer
    while (!XUartLite_IsReceiveEmpty(UART_BASEADDR)) {
        b = XUartLite_RecvByte(UART_BASEADDR);
        if (xStreamBufferSendFromISR(xRxStream, &b, 1u, &woken) != 1u) {
            ulRxDropped++;
        }
    }
    portYIELD_FROM_ISR(woken);
}

/* -------------------------------------------------------------------------- */
/*  Frame parsing (receive side)                                              */
/* -------------------------------------------------------------------------- */

/*
 * Feed one received byte into the parser.
 * Returns 1 when a complete, checksum-valid frame is ready in p->frame.
 *
 * Errors drop the current frame and return to PS_SYNC. The next 0xA5 starts a
 * new frame, so the parser recovers without a reset.
 */
static int parser_feed(parser_t *p, uint8_t b)
{
    // Parser state machine: handle each byte according to the current state
    switch (p->state) {

    // PS_SYNC: waiting for the frame sync byte (0xA5)
    case PS_SYNC:
        if (b == FRAME_SYNC) {
            p->state = PS_TYPE;
        }
        break;

    // PS_TYPE: received the frame type byte
    case PS_TYPE:
        p->type  = b;
        p->calc  = b;
        p->state = PS_LEN_LO;
        break;

    // PS_LEN_LO: received the low byte of the payload length
    case PS_LEN_LO:
        p->len_lo = b;
        p->calc  ^= b;
        p->state  = PS_LEN_HI;
        break;

    // PS_LEN_HI: received the high byte of the payload length
    case PS_LEN_HI:
        p->calc ^= b;
        p->len = (uint16_t)(p->len_lo | ((uint16_t)b << 8));
        if (p->len > MAX_PAYLOAD) {
            p->state = PS_SYNC;          /* impossible length: drop */
            break;
        }
        p->idx   = 0;
        p->state = (p->len == 0u) ? PS_CHECKSUM : PS_PAYLOAD;
        break;

    // PS_PAYLOAD: receiving payload bytes
    case PS_PAYLOAD:
        p->frame.data[p->idx++] = b;
        p->calc ^= b;
        if (p->idx >= p->len) {
            p->state = PS_CHECKSUM;
        }
        break;

    // PS_CHECKSUM: received the checksum byte, validate the frame
    case PS_CHECKSUM:
        p->state = PS_SYNC;
        if (b == p->calc) {
            p->frame.type = p->type;
            p->frame.len  = p->len;
            return 1;
        }
        /* Bad checksum: drop the frame. */
        break;

    default:
        p->state = PS_SYNC;
        break;
    }

    return 0;
}

/* Route a complete frame to the right queue. Never blocks the RX task. */
static void route_frame(const frame_t *f)
{
    BaseType_t sent = pdFAIL;

    // Route the frame to the appropriate queue based on its type
    if (f->type == FRAME_CMD) {
        sent = xQueueSend(xCmdQueue, f, 0);
    } else if (f->type == FRAME_DATA) {
        sent = xQueueSend(xDataQueue, f, 0);
    }

    // If the frame was not sent to any queue, count it as a dropped frame
    if (sent != pdPASS) {
        ulDroppedFrames++;
    }
}

/* -------------------------------------------------------------------------- */
/*  Tasks                                                                     */
/* -------------------------------------------------------------------------- */

static void setup_interrupts(void)
{
    BaseType_t rc;

#if HIP_DONE_IRQ
    // Install and enable the HIP_DONE interrupt handler if configured
    rc = xPortInstallInterruptHandler(HIP_DONE_INTR_ID,
                                      (XInterruptHandler)hip_done_isr, NULL);
    configASSERT(rc == pdPASS);
    vPortEnableInterrupt(HIP_DONE_INTR_ID);
#endif

    // Install and enable the UART RX interrupt handler
    rc = xPortInstallInterruptHandler(UART_INTR_ID,
                                      (XInterruptHandler)uart_rx_isr, NULL);
    configASSERT(rc == pdPASS);
    vPortEnableInterrupt(UART_INTR_ID);

    XUartLite_EnableIntr(UART_BASEADDR);
}

/*
 * RX task: takes bytes from the UART RX stream (filled by uart_rx_isr) and
 * feeds them into the parser. Blocks until a byte arrives.
 */
void vRxTask(void *pvParameters)
{
    static parser_t xParser;     /* static: keeps the parser buffer off the stack */
    uint8_t         b;

    setup_interrupts(); // Setup interrupts for system

    (void)pvParameters;
    xParser.state = PS_SYNC;

    // Main loop: receive bytes from the UART RX stream and feed them into the parser
    for (;;) {
        if (xStreamBufferReceive(xRxStream, &b, 1u, portMAX_DELAY) == 1u) {
            if (parser_feed(&xParser, b)) {
                route_frame(&xParser.frame);
            }
        }
    }
}
