/* =============================================================================
 *  hip_app.h  -  ECE 544 Hardware Image Processor: UART / FreeRTOS application
 * =============================================================================
 *
 *  SOURCE FILES
 *  ------------
 *    hip_app.c        main(), global objects
 *    hip_hw.c         HIP and DMA access
 *    hip_rx_task.c    UART RX interrupt setup, parser, frame routing
 *    hip_cmd_task.c   command task (settings, frame control, FRAME_READ)
 *    hip_data_task.c  DATA task (pixel storage)
 *    hip_tx_task.c    TX task (only UART writer), frame encoding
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
 *    0x17 SET_KERNEL      11 args (9 signed 3x3 coefficients, 2-byte scale)
 *                         or 27 args (25 signed 5x5 coefficients, 2-byte scale);
 *                         5x5 replies ST_BAD_ARG on a 3x3-only HIP build
 *                                                    reply [17][status]
 *    0x18 SET_PIPELINE    1 arg  (pipeline byte)     reply [18][status]
 *                         bit0 pre grey, bit1 pre threshold, bits3:2 spatial
 *                         (0 none, 1 Sobel, 2 convolution), bit4 post grey,
 *                         bit5 post threshold. Bits 7:6 and spatial 3 are
 *                         BAD_ARG.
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

#ifndef HIP_APP_H
#define HIP_APP_H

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

// Frame types: sync - 0xA5, command - 0x01, data - 0x02, response - 0x03
#define FRAME_SYNC              0xA5u
#define FRAME_CMD               0x01u
#define FRAME_DATA              0x02u
#define FRAME_RESP              0x03u

// Maximum payload and wire size
#define MAX_PAYLOAD             256u
#define WIRE_MAX                (MAX_PAYLOAD + 5u)  /* sync+type+len(2)+payload+chk */

// Command Opcodes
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
#define KERNEL_COEFFS_3X3       9u
#define KERNEL_COEFFS_5X5       25u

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
/*  Global objects (defined in hip_app.c)                                     */
/* -------------------------------------------------------------------------- */

extern QueueHandle_t        xCmdQueue;
extern QueueHandle_t        xDataQueue;
extern QueueHandle_t        xTxQueue;
extern StreamBufferHandle_t xRxStream;      /* UART ISR -> RX task, raw bytes */
extern SemaphoreHandle_t    xSettingsMutex;
extern SemaphoreHandle_t    xHwMutex;

#if HIP_DONE_IRQ
extern SemaphoreHandle_t    xHipDoneSem;    /* given by the HIP done ISR */
#endif

#if HIP_DMA_ENABLE
extern XAxiDma              xDma;
#endif

extern frame_state_t        xFrame;         /* guarded by xHwMutex */
extern hip_settings_t       xSettings;      /* guarded by xSettingsMutex */

/* Diagnostic counters: frames dropped on a full queue, RX bytes lost to a full stream. */
extern volatile uint32_t    ulDroppedFrames;
extern volatile uint32_t    ulRxDropped;

/* -------------------------------------------------------------------------- */
/*  Tasks (hip_rx_task.c, hip_cmd_task.c, hip_data_task.c, hip_tx_task.c)    */
/* -------------------------------------------------------------------------- */

void vRxTask(void *pvParameters);
void vCmdTask(void *pvParameters);
void vDataTask(void *pvParameters);
void vTxTask(void *pvParameters);

/* -------------------------------------------------------------------------- */
/*  HIP and DMA access (hip_hw.c)                                             */
/* -------------------------------------------------------------------------- */

void hip_write_settings(const hip_settings_t *s);
void hip_apply_current_settings(void);
int  hip_store_pixels(uint32_t pixel_index, const uint8_t *rgb, uint16_t npix);
int  hip_read_pixels(uint32_t pixel_index, uint8_t *rgb, uint16_t npix);
int  hip_run_frame(void);
int  hip_set_kernel(const uint8_t *coeffs, uint32_t size, int16_t scale);
uint32_t hip_kernel_size_max(void);

#if HIP_DMA_ENABLE
int  hip_dma_init(void);
#endif

#if HIP_DONE_IRQ
void hip_done_isr(void *ref);
#endif

/* -------------------------------------------------------------------------- */
/*  Frame encoding and UART transmit (hip_tx_task.c)                          */
/* -------------------------------------------------------------------------- */

void queue_wire(uint8_t type, const uint8_t *payload, uint16_t len);
void queue_response(uint8_t opcode, uint8_t status);

#if UART_BOOT_BANNER
void uart_send_raw(const char *s);
#endif

#endif /* HIP_APP_H */
