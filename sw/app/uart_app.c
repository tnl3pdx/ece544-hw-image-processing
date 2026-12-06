/* =============================================================================
 *  uart_app.c  -  ECE 544 Hardware Image Processor: UART / FreeRTOS application
 * =============================================================================
 *
 *  PURPOSE
 *  -------
 *  Runs on the MicroBlaze under FreeRTOS. It bridges the host PC (Python tool
 *  or PowerShell) and the image-processor hardware (HIP) over the UART
 *  (AXI UARTLite, 921600 8N1).
 *
 *  TASK ARCHITECTURE
 *  -----------------
 *    UART RX ISR -> xRxStream -> [vRxTask] parser -+-- COMMAND -> xCmdQueue  -> [vCmdTask]
 *                                                  +-- DATA    -> xDataQueue -> [vDataTask]
 *    [vCmdTask]  settings, frame control, FRAME_READ (sends the DATA reply)
 *    [vDataTask] stores RGB pixels into DDR for the current frame
 *    all replies -> xTxQueue -> [vTxTask] -> UART TX (the only UART writer)
 *
 *  FRAME FORMAT (both directions)
 *  ------------------------------
 *    | SYNC 0xA5 | TYPE | LEN_LO | LEN_HI | PAYLOAD (LEN bytes) | CHECKSUM |
 *    CHECKSUM = XOR of TYPE, LEN_LO, LEN_HI and every PAYLOAD byte.
 *    TYPE: 0x01 COMMAND, 0x02 DATA, 0x03 RESPONSE
 *
 *  COMMANDS (payload = [OPCODE][ARGS])
 *    0x01 PING            no args                    reply [01][00]
 *    0x10 SET_THRESHOLD   1 arg  (0..255)            reply [10][status]
 *    0x11 SET_RGB         3 args (R, G, B)           reply [11][status]
 *    0x13 SET_SIZE        4 args (W lo, W hi, H lo, H hi)
 *                         W 1..640, H 1..480         reply [13][status]
 *    0x14 FRAME_BEGIN     no args; starts a frame of the SET_SIZE size
 *                                                    reply [14][status]
 *    0x15 FRAME_PROCESS   no args; runs the HIP on the full frame
 *                                                    reply [15][status]
 *    0x16 FRAME_READ      4 args (pixel index 24-bit LE, count 1..63)
 *                         reply: DATA frame of 3*count bytes, or [16][status]
 *    0x17 SET_KERNEL      10 args (9 signed 3x3 coefficients, shift 0..7)
 *                                                    reply [17][status]
 *    0x18 SET_PIPELINE    1 arg  (pipeline byte)     reply [18][status]
 *                         bit0 pre grey, bit1 pre threshold, bits3:2 spatial
 *                         (0 none, 1 Sobel, 2 convolution), bit4 post grey,
 *                         bit5 post threshold. Bits 7:6, spatial 3, and post
 *                         stages with convolution are BAD_ARG.
 *                         Presets: 0x00 passthrough, 0x01 greyscale,
 *                         0x03 threshold, 0x04 Sobel, 0x08 convolution.
 *
 *  RESPONSE payload = [OPCODE][STATUS]
 *    STATUS 0x00 OK, 0x01 BAD_LENGTH, 0x02 UNKNOWN_OPCODE, 0x03 BAD_ARG,
 *           0x04 HW_ERROR (DMA failed or timed out, or done IRQ not wired),
 *           0x05 BAD_STATE (no frame begun, frame not full, or not processed)
 *    OPCODE 0x20 is used for DATA replies.
 *
 *  DATA payload = RGB pixels, 3 bytes each (R, G, B), 1..85 pixels.
 *    Accepted only between FRAME_BEGIN and FRAME_PROCESS.
 *    Reply: RESPONSE [0x20][status]. Pixels are stored in arrival order.
 *
 *  FRAME FLOW
 *    SET_SIZE -> FRAME_BEGIN -> DATA (repeat) -> FRAME_PROCESS -> FRAME_READ (repeat)
 *
 *  DATA PATH (HIP_DMA_ENABLE = 1)
 *  ------------------------------
 *    hip_store_pixels()  MicroBlaze -> FSL -> DMA S2MM -> DDR (input frame)
 *    FRAME_PROCESS       HIP reads DDR and writes the result at HIP_DST_OFFSET
 *    hip_read_pixels()   DDR (result) -> DMA MM2S -> FSL -> MicroBlaze
 *    Each pixel is one 32-bit word: R | G << 8 | B << 16.
 *
 *  BUILD-TIME SWITCHES (edit these, then Clean + Build)
 *  ----------------------------------------------------
 *    HIP_PRESENT       0: settings, size and kernel are stored, not written.
 *                      1: they are written to the HIP registers.
 *    HIP_DMA_ENABLE    0: pixel transfers fail, so frame commands return HW_ERROR.
 *                      1: pixel transfers use the AXI DMA.
 *    HIP_DONE_IRQ      0: FRAME_PROCESS returns HW_ERROR.
 *                      1: FRAME_PROCESS waits for the HIP done interrupt.
 *    UART_BOOT_BANNER  1: sends "ECE544 uart_app ready" once at startup.
 *
 *  UART ACCESS
 *  -----------
 *    RX: interrupt on INTC input UART_INTR_ID -> xRxStream -> vRxTask.
 *    TX: polled through xuartlite_l.h macros (waits while the TX FIFO is full).
 *
 *  INTERRUPTS
 *  ----------
 *    INTC input IDs are HIP_DONE_INTR_ID (HIP done) and UART_INTR_ID (UARTLite).
 *
 *  TIMING
 *  ------
 *    configTICK_RATE_HZ must be 1000 or higher.
 *
 *  CONCURRENCY
 *    xSettingsMutex protects the settings copy.
 *    xHwMutex serialises HIP register writes, DMA transfers and frame state.
 *    Lock order: take xSettingsMutex, release it, then take xHwMutex.
 *    Never hold both at once.
 * =============================================================================
 */

/* -------------------------------------------------------------------------- */
/*  Build-time switches                                                       */
/* -------------------------------------------------------------------------- */

#define HIP_PRESENT             1
#define HIP_DMA_ENABLE          1
#define HIP_DONE_IRQ            1
#define UART_BOOT_BANNER        1

/* -------------------------------------------------------------------------- */
/*  Includes                                                                  */
/* -------------------------------------------------------------------------- */

#include <stdint.h>
#include "FreeRTOS.h"
#include "task.h"
#include "queue.h"
#include "semphr.h"
#include "stream_buffer.h"
#include "xparameters.h"
#include "xstatus.h"
#include "xil_exception.h"
#include "xuartlite_l.h"
#include "MBWB_HIP.h"

#if HIP_DMA_ENABLE
#include "xaxidma.h"
#include "mb_interface.h"
#endif

/* -------------------------------------------------------------------------- */
/*  Hardware constants                                                        */
/* -------------------------------------------------------------------------- */

#define UART_BASEADDR           XPAR_AXI_UARTLITE_0_BASEADDR

/* INTC input IDs: HIP done and UARTLite. */
#define HIP_DONE_INTR_ID        2u
#define UART_INTR_ID            3u

/* DMA and FSL settings (used only when HIP_DMA_ENABLE is 1). */
#define HIP_DDR_ADDR            0x80000000U   /* DDR base as seen by the DMA */
#define HIP_FSL_ID              0
#define DMA_TIMEOUT_LOOPS       1000000UL
#define HIP_DONE_TIMEOUT_MS     2000u

/* Frame limits. Must match MAX_IMAGE_WIDTH/HEIGHT in scripts/gen_bd.tcl. */
#define IMG_MAX_WIDTH           640u
#define IMG_MAX_HEIGHT          480u
#define RX_STREAM_BYTES         256u

/* DDR offsets (bytes from HIP_DDR_ADDR). Input frame at 0, result at HIP_DST_OFFSET. */
#define HIP_SRC_OFFSET          0x00000000U
#define HIP_DST_OFFSET          MBWB_HIP_OUT_OFFSET

/* -------------------------------------------------------------------------- */
/*  Protocol constants                                                        */
/* -------------------------------------------------------------------------- */

#define FRAME_SYNC              0xA5u
#define FRAME_CMD               0x01u
#define FRAME_DATA              0x02u
#define FRAME_RESP              0x03u

#define MAX_PAYLOAD             256u
#define WIRE_MAX                (MAX_PAYLOAD + 5u)  /* sync+type+len(2)+payload+chk */

#define OP_PING                 0x01u
#define OP_SET_THRESHOLD        0x10u
#define OP_SET_RGB              0x11u
#define OP_SET_PIPELINE         0x18u
#define OP_SET_SIZE             0x13u
#define OP_FRAME_BEGIN          0x14u
#define OP_FRAME_PROCESS        0x15u
#define OP_FRAME_READ           0x16u
#define OP_SET_KERNEL           0x17u
#define OP_DATA                 0x20u   /* pseudo-opcode for DATA replies */

#define ST_OK                   0x00u
#define ST_BAD_LENGTH           0x01u
#define ST_UNKNOWN_OPCODE       0x02u
#define ST_BAD_ARG              0x03u
#define ST_HW_ERROR             0x04u
#define ST_BAD_STATE            0x05u

#define PIXEL_BYTES             3u
#define DATA_MAX_PIXELS         85u    /* 255 bytes, fits MAX_PAYLOAD */
#define READ_MAX_PIXELS         63u    /* 189-byte reply */
#define KERNEL_COEFFS           9u

/* Pipeline byte uses the HIP OPS layout (see MBWB_HIP.h). */
#define PIPE_VALID_BITS         (MBWB_HIP_OPS_PRE_GREY | MBWB_HIP_OPS_PRE_THRESH | \
                                 MBWB_HIP_OPS_SPATIAL_MASK | MBWB_HIP_OPS_POST_GREY | \
                                 MBWB_HIP_OPS_POST_THRESH)
#define PIPE_SPATIAL_RESERVED   3u
#define PIPE_PASSTHROUGH        0x00u

/* -------------------------------------------------------------------------- */
/*  Task configuration                                                        */
/* -------------------------------------------------------------------------- */

#define TASK_STACK_WORDS        1024u
#define PRIO_RX                 3u   /* must keep up with incoming bytes */
#define PRIO_CMD                2u
#define PRIO_DATA               2u
#define PRIO_TX                 2u

#define CMD_QUEUE_LEN           4u
#define DATA_QUEUE_LEN          4u
#define TX_QUEUE_LEN            8u

/* -------------------------------------------------------------------------- */
/*  Types                                                                     */
/* -------------------------------------------------------------------------- */

/* A complete, checksum-verified frame (payload only). */
typedef struct {
    uint8_t  type;
    uint16_t len;
    uint8_t  data[MAX_PAYLOAD];
} frame_t;

/* A fully encoded frame ready to be written to the UART byte by byte. */
typedef struct {
    uint16_t n;                 /* number of valid bytes in b[] */
    uint8_t  b[WIRE_MAX];
} wire_t;

/* Image-processing settings. Written by vCmdTask, read by the frame code. */
typedef struct {
    uint8_t  threshold;
    uint8_t  rgb[3];            /* R, G, B weights */
    uint8_t  pipeline;          /* pipeline byte, see SET_PIPELINE */
    uint16_t width;
    uint16_t height;
} hip_settings_t;

/* Frame state. Guarded by xHwMutex. */
typedef struct {
    uint8_t  open;              /* FRAME_BEGIN accepted; pixels may arrive */
    uint8_t  processed;         /* FRAME_PROCESS finished OK */
    uint32_t pixels_in;         /* pixels stored in DDR so far */
} frame_state_t;

/* Frame-parser states. */
typedef enum {
    PS_SYNC,
    PS_TYPE,
    PS_LEN_LO,
    PS_LEN_HI,
    PS_PAYLOAD,
    PS_CHECKSUM
} parse_state_t;

typedef struct {
    parse_state_t state;
    uint8_t       type;
    uint8_t       len_lo;
    uint8_t       calc;         /* running XOR checksum */
    uint16_t      len;
    uint16_t      idx;
    frame_t       frame;        /* filled in when a complete frame is found */
} parser_t;

/* -------------------------------------------------------------------------- */
/*  Global objects                                                            */
/* -------------------------------------------------------------------------- */

static QueueHandle_t     xCmdQueue;
static QueueHandle_t     xDataQueue;
static QueueHandle_t     xTxQueue;
static StreamBufferHandle_t xRxStream;      /* UART ISR -> RX task, raw bytes */
static SemaphoreHandle_t xSettingsMutex;
static SemaphoreHandle_t xHwMutex;

#if HIP_DONE_IRQ
static SemaphoreHandle_t xHipDoneSem;   /* given by the HIP done ISR */
#endif

#if HIP_DMA_ENABLE
static XAxiDma           xDma;
#endif

static frame_state_t     xFrame;            /* guarded by xHwMutex */
static hip_settings_t    xSettings = { 128u, { 1u, 1u, 1u }, PIPE_PASSTHROUGH, 0u, 0u };

/* Counts frames dropped because a queue was full, and RX bytes lost to a full stream. */
static volatile uint32_t ulDroppedFrames = 0;
static volatile uint32_t ulRxDropped = 0;

/* Task prototypes */
static void vRxTask(void *pvParameters);
static void vCmdTask(void *pvParameters);
static void vDataTask(void *pvParameters);
static void vTxTask(void *pvParameters);

/* -------------------------------------------------------------------------- */
/*  HIP access                                                                */
/* -------------------------------------------------------------------------- */

/* Pipeline byte is valid if it has no reserved bits, spatial is not 3, and convolution has no post stage. */
static uint8_t pipeline_valid(uint8_t b)
{
    uint8_t spatial = (uint8_t)((b & MBWB_HIP_OPS_SPATIAL_MASK) >> MBWB_HIP_OPS_SPATIAL_SHIFT);

    if ((b & ~PIPE_VALID_BITS) != 0u || spatial == PIPE_SPATIAL_RESERVED) {
        return 0u;
    }
    if (spatial == MBWB_HIP_SPATIAL_CONVOLUTION &&
        (b & (MBWB_HIP_OPS_POST_GREY | MBWB_HIP_OPS_POST_THRESH)) != 0u) {
        return 0u;
    }
    return 1u;
}

static void pipeline_from_byte(uint8_t b, MBWB_HIP_Settings_t *p)
{
    p->pre_point  = (MBWB_HIP_Point_t)(b & (MBWB_HIP_OPS_PRE_GREY | MBWB_HIP_OPS_PRE_THRESH));
    p->spatial    = (MBWB_HIP_Spatial_t)((b & MBWB_HIP_OPS_SPATIAL_MASK) >> MBWB_HIP_OPS_SPATIAL_SHIFT);
    p->post_point = (MBWB_HIP_Point_t)((b & (MBWB_HIP_OPS_POST_GREY | MBWB_HIP_OPS_POST_THRESH)) >> 4U);
}

/*
 * Write the settings and image size to the HIP through the driver.
 * Caller must hold xHwMutex.
 */
static void hip_write_settings(const hip_settings_t *s)
{
#if HIP_PRESENT
    MBWB_HIP_Settings_t hs;

    pipeline_from_byte(s->pipeline, &hs);
    hs.threshold = s->threshold;
    hs.rgb[0]    = s->rgb[0];
    hs.rgb[1]    = s->rgb[1];
    hs.rgb[2]    = s->rgb[2];
    (void)MBWB_HIP_WriteSettings(&hs);
    (void)MBWB_HIP_SetImageSize(s->width, s->height);
#else
    (void)s;   /* HIP not in the bitstream yet: keep settings, skip the write */
#endif
}

/*
 * Copy the current settings and write them to the HIP.
 * Takes both mutexes, in order: settings first, then hardware.
 */
static void hip_apply_current_settings(void)
{
    hip_settings_t snap;

    xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
    snap = xSettings;
    xSemaphoreGive(xSettingsMutex);

    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    hip_write_settings(&snap);
    xSemaphoreGive(xHwMutex);
}

#if HIP_DMA_ENABLE

/* Set up the AXI DMA in simple (non-scatter-gather) polled mode. */
static int hip_dma_init(void)
{
    XAxiDma_Config *cfg;

    cfg = XAxiDma_LookupConfig((UINTPTR)MBWB_DMA_BASEADDR);
    if (cfg == NULL) {
        return XST_FAILURE;
    }

    if (XAxiDma_CfgInitialize(&xDma, cfg) != XST_SUCCESS) {
        return XST_FAILURE;
    }

    if (XAxiDma_HasSg(&xDma)) {
        return XST_FAILURE;          /* scatter-gather is not supported here */
    }

    XAxiDma_IntrDisable(&xDma, XAXIDMA_IRQ_ALL_MASK, XAXIDMA_DEVICE_TO_DMA);
    XAxiDma_IntrDisable(&xDma, XAXIDMA_IRQ_ALL_MASK, XAXIDMA_DMA_TO_DEVICE);

    return XST_SUCCESS;
}

/* Wait for a DMA channel to go idle, or give up after DMA_TIMEOUT_LOOPS. */
static int hip_dma_wait(int direction)
{
    uint32_t t;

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
static int hip_store_pixels(uint32_t pixel_index, const uint8_t *rgb, uint16_t npix)
{
    uint32_t nbytes = (uint32_t)npix * 4u;
    uint32_t i;
    uint32_t w;

    if (npix == 0u) {
        return XST_FAILURE;
    }

    if (XAxiDma_SimpleTransfer(&xDma, (UINTPTR)(HIP_DDR_ADDR + HIP_SRC_OFFSET + 4u * pixel_index),
                               nbytes, XAXIDMA_DEVICE_TO_DMA) != XST_SUCCESS) {
        return XST_FAILURE;
    }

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

    return hip_dma_wait(XAXIDMA_DEVICE_TO_DMA);
}

/*
 * READ: read npix result pixels from DDR at HIP_DST_OFFSET + 4 * pixel_index
 * and unpack them to RGB bytes. Caller must hold xHwMutex.
 */
static int hip_read_pixels(uint32_t pixel_index, uint8_t *rgb, uint16_t npix)
{
    uint32_t nbytes = (uint32_t)npix * 4u;
    uint32_t i;
    uint32_t w;

    if (npix == 0u) {
        return XST_FAILURE;
    }

    if (XAxiDma_SimpleTransfer(&xDma, (UINTPTR)(HIP_DDR_ADDR + HIP_DST_OFFSET + 4u * pixel_index),
                               nbytes, XAXIDMA_DMA_TO_DEVICE) != XST_SUCCESS) {
        return XST_FAILURE;
    }

    for (i = 0u; i < (uint32_t)npix; i++) {
        getfsl(w, HIP_FSL_ID);
        rgb[3u * i]      = (uint8_t)(w);
        rgb[3u * i + 1u] = (uint8_t)(w >> 8);
        rgb[3u * i + 2u] = (uint8_t)(w >> 16);
    }

    return hip_dma_wait(XAXIDMA_DMA_TO_DEVICE);
}

#endif /* HIP_DMA_ENABLE */

#if !HIP_DMA_ENABLE
/* DMA disabled: pixel transfers always fail, so frame commands return HW_ERROR. */
static int hip_store_pixels(uint32_t pixel_index, const uint8_t *rgb, uint16_t npix)
{
    (void)pixel_index;
    (void)rgb;
    (void)npix;
    return XST_FAILURE;
}

static int hip_read_pixels(uint32_t pixel_index, uint8_t *rgb, uint16_t npix)
{
    (void)pixel_index;
    (void)rgb;
    (void)npix;
    return XST_FAILURE;
}
#endif

#if HIP_DONE_IRQ
/* HIP done interrupt: clear the latched IRQ and wake the waiting frame command. */
static void hip_done_isr(void *ref)
{
    BaseType_t woken = pdFALSE;

    (void)ref;
    MBWB_HIP_ClearIrq();
    xSemaphoreGiveFromISR(xHipDoneSem, &woken);
    portYIELD_FROM_ISR(woken);
}

/* Start the HIP on the stored frame and wait for done. Caller must hold xHwMutex. */
static int hip_run_frame(void)
{
    (void)xSemaphoreTake(xHipDoneSem, 0);      /* drop any stale done */

    if (MBWB_HIP_Start() != MBWB_HIP_OK) {
        return XST_FAILURE;
    }
    if (xSemaphoreTake(xHipDoneSem, pdMS_TO_TICKS(HIP_DONE_TIMEOUT_MS)) != pdTRUE) {
        return XST_FAILURE;
    }
    return XST_SUCCESS;
}
#else
static int hip_run_frame(void)
{
    return XST_FAILURE;   /* no done interrupt: frame processing is unavailable */
}
#endif

#if HIP_PRESENT
/* Load a 3x3 kernel and its scale shift. Caller must hold xHwMutex. */
static int hip_set_kernel(const uint8_t *coeffs, uint8_t shift)
{
    if (MBWB_HIP_SetKernelSize(3u) != MBWB_HIP_OK) {
        return XST_FAILURE;
    }
    if (MBWB_HIP_SetKernelScale(shift) != MBWB_HIP_OK) {
        return XST_FAILURE;
    }
    return (MBWB_HIP_LoadKernel((const s8 *)coeffs, KERNEL_COEFFS) == MBWB_HIP_OK) ? XST_SUCCESS : XST_FAILURE;
}
#else
static int hip_set_kernel(const uint8_t *coeffs, uint8_t shift)
{
    (void)coeffs;
    (void)shift;
    return XST_FAILURE;
}
#endif

/*
 * UART RX interrupt: move every received byte into the stream buffer.
 * Bytes are dropped (and counted) only if the RX task falls far behind.
 */
static void uart_rx_isr(void *ref)
{
    BaseType_t woken = pdFALSE;
    uint8_t    b;

    (void)ref;
    while (!XUartLite_IsReceiveEmpty(UART_BASEADDR)) {
        b = XUartLite_RecvByte(UART_BASEADDR);
        if (xStreamBufferSendFromISR(xRxStream, &b, 1u, &woken) != 1u) {
            ulRxDropped++;
        }
    }
    portYIELD_FROM_ISR(woken);
}

/* -------------------------------------------------------------------------- */
/*  Boot banner (raw text, sent once before the scheduler starts)             */
/* -------------------------------------------------------------------------- */

#if UART_BOOT_BANNER
static void uart_send_raw(const char *s)
{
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
static void queue_wire(uint8_t type, const uint8_t *payload, uint16_t len)
{
    wire_t   w;
    uint8_t  chk;
    uint16_t i;

    chk = type ^ (uint8_t)(len & 0xFFu) ^ (uint8_t)(len >> 8);

    w.b[0] = FRAME_SYNC;
    w.b[1] = type;
    w.b[2] = (uint8_t)(len & 0xFFu);
    w.b[3] = (uint8_t)(len >> 8);

    for (i = 0; i < len; i++) {
        w.b[4u + i] = payload[i];
        chk ^= payload[i];
    }

    w.b[4u + len] = chk;
    w.n = (uint16_t)(len + 5u);

    xQueueSend(xTxQueue, &w, portMAX_DELAY);
}

/* Send a RESPONSE frame: payload = [opcode][status]. */
static void queue_response(uint8_t opcode, uint8_t status)
{
    uint8_t p[2];

    p[0] = opcode;
    p[1] = status;
    queue_wire(FRAME_RESP, p, 2u);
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
    switch (p->state) {

    case PS_SYNC:
        if (b == FRAME_SYNC) {
            p->state = PS_TYPE;
        }
        break;

    case PS_TYPE:
        p->type  = b;
        p->calc  = b;
        p->state = PS_LEN_LO;
        break;

    case PS_LEN_LO:
        p->len_lo = b;
        p->calc  ^= b;
        p->state  = PS_LEN_HI;
        break;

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

    case PS_PAYLOAD:
        p->frame.data[p->idx++] = b;
        p->calc ^= b;
        if (p->idx >= p->len) {
            p->state = PS_CHECKSUM;
        }
        break;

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

    if (f->type == FRAME_CMD) {
        sent = xQueueSend(xCmdQueue, f, 0);
    } else if (f->type == FRAME_DATA) {
        sent = xQueueSend(xDataQueue, f, 0);
    }

    if (sent != pdPASS) {
        ulDroppedFrames++;
    }
}

/* -------------------------------------------------------------------------- */
/*  Tasks                                                                     */
/* -------------------------------------------------------------------------- */

/* Under SDT the FreeRTOS port owns the AXI INTC, so ISRs are installed through its API. */
static void setup_interrupts(void)
{
    BaseType_t rc;

#if HIP_DONE_IRQ
    rc = xPortInstallInterruptHandler(HIP_DONE_INTR_ID,
                                      (XInterruptHandler)hip_done_isr, NULL);
    configASSERT(rc == pdPASS);
    vPortEnableInterrupt(HIP_DONE_INTR_ID);
#endif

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
static void vRxTask(void *pvParameters)
{
    static parser_t xParser;     /* static: keeps the parser buffer off the stack */
    uint8_t         b;

    setup_interrupts(); // Setup interrupts for system

    (void)pvParameters;
    xParser.state = PS_SYNC;

    for (;;) {
        if (xStreamBufferReceive(xRxStream, &b, 1u, portMAX_DELAY) == 1u) {
            if (parser_feed(&xParser, b)) {
                route_frame(&xParser.frame);
            }
        }
    }
}

/* Copy the current settings under xSettingsMutex. */
static void settings_snapshot(hip_settings_t *snap)
{
    xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
    *snap = xSettings;
    xSemaphoreGive(xSettingsMutex);
}

/* SET_SIZE: args are W lo, W hi, H lo, H hi. Any change drops the frame in progress. */
static uint8_t cmd_set_size(const uint8_t *a)
{
    uint16_t w = (uint16_t)(a[0] | ((uint16_t)a[1] << 8));
    uint16_t h = (uint16_t)(a[2] | ((uint16_t)a[3] << 8));

    if (w == 0u || w > IMG_MAX_WIDTH || h == 0u || h > IMG_MAX_HEIGHT) {
        return ST_BAD_ARG;
    }

    xSemaphoreTake(xSettingsMutex, portMAX_DELAY);
    xSettings.width  = w;
    xSettings.height = h;
    xSemaphoreGive(xSettingsMutex);

    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    xFrame.open      = 0u;
    xFrame.processed = 0u;
    xFrame.pixels_in = 0u;
    xSemaphoreGive(xHwMutex);

    hip_apply_current_settings();
    return ST_OK;
}

/* FRAME_BEGIN: start a new frame of the current size. */
static uint8_t cmd_frame_begin(void)
{
    hip_settings_t snap;

    settings_snapshot(&snap);
    if (snap.width == 0u || snap.height == 0u) {
        return ST_BAD_ARG;           /* SET_SIZE has not been sent */
    }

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

    settings_snapshot(&snap);

    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    if (!xFrame.open || xFrame.processed ||
        xFrame.pixels_in != (uint32_t)snap.width * snap.height) {
        status = ST_BAD_STATE;
    } else {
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

    settings_snapshot(&snap);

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

    if (status == ST_OK) {
        queue_wire(FRAME_DATA, rgb, (uint16_t)(count * PIXEL_BYTES));
    } else {
        queue_response(OP_FRAME_READ, status);
    }
}

/* SET_KERNEL: args are 9 signed coefficients, then the scale shift (0..7). */
static uint8_t cmd_set_kernel(const uint8_t *a)
{
    uint8_t status;

    if (a[KERNEL_COEFFS] > 7u) {
        return ST_BAD_ARG;
    }

    xSemaphoreTake(xHwMutex, portMAX_DELAY);
    status = (hip_set_kernel(a, a[KERNEL_COEFFS]) == XST_SUCCESS) ? ST_OK : ST_HW_ERROR;
    xSemaphoreGive(xHwMutex);
    return status;
}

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

    settings_snapshot(&snap);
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
 * COMMAND task: applies settings changes and sends a RESPONSE for every
 * command, including unknown opcodes and bad lengths.
 */
static void vCmdTask(void *pvParameters)
{
    frame_t f;
    uint8_t op;
    uint8_t status;
    uint8_t replied;

    (void)pvParameters;

    for (;;) {
        xQueueReceive(xCmdQueue, &f, portMAX_DELAY);

        op      = 0u;
        status  = ST_OK;
        replied = 0u;

        if (f.len < 1u) {
            status = ST_BAD_LENGTH;
        } else {
            op = f.data[0];

            switch (op) {

            case OP_PING:
                if (f.len != 1u) {
                    status = ST_BAD_LENGTH;
                }
                break;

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

            case OP_SET_SIZE:
                if (f.len != 5u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                status = cmd_set_size(&f.data[1]);
                break;

            case OP_FRAME_BEGIN:
                if (f.len != 1u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                status = cmd_frame_begin();
                break;

            case OP_FRAME_PROCESS:
                if (f.len != 1u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                status = cmd_frame_process();
                break;

            case OP_FRAME_READ:
                if (f.len != 5u) {
                    status = ST_BAD_LENGTH;
                    break;
                }
                replied = 1u;        /* cmd_frame_read sends its own reply */
                cmd_frame_read(&f.data[1]);
                break;

            case OP_SET_KERNEL:
                if (f.len != 11u) {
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

/*
 * DATA task: stores each pixel chunk into the current frame and replies
 * with RESPONSE [0x20][status].
 */
static void vDataTask(void *pvParameters)
{
    frame_t f;

    (void)pvParameters;

    for (;;) {
        xQueueReceive(xDataQueue, &f, portMAX_DELAY);
        queue_response(OP_DATA, data_store(f.data, f.len));
    }
}

/*
 * TX task: the only task that writes to the UART transmitter.
 * XUartLite_SendByte waits while the TX FIFO is full, so no bytes are lost.
 */
static void vTxTask(void *pvParameters)
{
    wire_t   w;
    uint16_t i;

    (void)pvParameters;

    for (;;) {
        xQueueReceive(xTxQueue, &w, portMAX_DELAY);
        for (i = 0; i < w.n; i++) {
            XUartLite_SendByte(UART_BASEADDR, w.b[i]);
        }
    }
}

/* -------------------------------------------------------------------------- */
/*  Application entry point                                                   */
/* -------------------------------------------------------------------------- */

int main(void)
{
#if HIP_DMA_ENABLE
    int status;

    status = hip_dma_init();
    configASSERT(status == XST_SUCCESS);
    (void)status;
#endif

    xCmdQueue      = xQueueCreate(CMD_QUEUE_LEN,  sizeof(frame_t));
    xDataQueue     = xQueueCreate(DATA_QUEUE_LEN, sizeof(frame_t));
    xTxQueue       = xQueueCreate(TX_QUEUE_LEN,   sizeof(wire_t));
    xSettingsMutex = xSemaphoreCreateMutex();
    xHwMutex       = xSemaphoreCreateMutex();

    configASSERT(xCmdQueue);
    configASSERT(xDataQueue);
    configASSERT(xTxQueue);
    configASSERT(xSettingsMutex);
    configASSERT(xHwMutex);

    xRxStream = xStreamBufferCreate(RX_STREAM_BYTES, 1u);
    configASSERT(xRxStream);

#if HIP_DONE_IRQ
    xHipDoneSem = xSemaphoreCreateBinary();
    configASSERT(xHipDoneSem);
#endif

    /* Push the default settings and size to the HIP. */
    hip_apply_current_settings();

#if UART_BOOT_BANNER
    /* Raw text, sent before any task runs. Contains no 0xA5, so the parser
       on the PC side skips it. */
    uart_send_raw("\r\nECE544 uart_app ready\r\n");
#endif

    configASSERT(xTaskCreate(vRxTask,   "RX",   TASK_STACK_WORDS, NULL, PRIO_RX,   NULL) == pdPASS);
    configASSERT(xTaskCreate(vCmdTask,  "CMD",  TASK_STACK_WORDS, NULL, PRIO_CMD,  NULL) == pdPASS);
    configASSERT(xTaskCreate(vDataTask, "DATA", TASK_STACK_WORDS, NULL, PRIO_DATA, NULL) == pdPASS);
    configASSERT(xTaskCreate(vTxTask,   "TX",   TASK_STACK_WORDS, NULL, PRIO_TX,   NULL) == pdPASS);

    vTaskStartScheduler();

    /* Only reached if the scheduler could not start (heap too small). */
    for (;;) {
    }
}