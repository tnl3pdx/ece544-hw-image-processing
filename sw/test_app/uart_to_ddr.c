/*
 * UART <-> DDR datapath test (Vitis standalone app)
 *
 * Host protocol (little-endian, binary, over the AXI UARTLite):
 *   'W' <len:u32> <len bytes>  -> bytes are packed into 32-bit words and pushed
 *                                 to M0_AXIS (TLAST on last word); AXI DMA S2MM
 *                                 stores them in DDR. Reply: 'K'
 *   'R' <len:u32>              -> AXI DMA MM2S reads DDR into S0_AXIS; the app
 *                                 returns the <len> bytes over UART.
 * Errors reply 'E' <code:u8>. <len> must be a non-zero multiple of 4 and
 * <= MAX_BYTES.
 *
 * NOTE: No xil_printf is used after startup, since stdout shares this UART and
 * would corrupt the binary stream. The UARTLite baud rate (C_BAUDRATE in the
 * block design) must be 921600 to match the host script.
 */
#include "xparameters.h"
#include "xaxidma.h"
#include "xil_printf.h"
#include "xuartlite_l.h"
#include "mb_interface.h"

/* --- User Configuration ------------------------------------------------- */
#define DDR_TEST_ADDR   0x80000000U
/* Must be < 2^(AXI DMA "Width of Buffer Length Register"); 23 bits => 8 MiB */
#define MAX_BYTES       (4U * 1024U * 1024U)
#define AXIS_LINK_ID    0

#ifndef UART_BASEADDR
#ifdef XPAR_XUARTLITE_0_BASEADDR
#define UART_BASEADDR   XPAR_XUARTLITE_0_BASEADDR
#elif defined(XPAR_AXI_UARTLITE_0_BASEADDR)
#define UART_BASEADDR   XPAR_AXI_UARTLITE_0_BASEADDR
#else
#define UART_BASEADDR   0x40600000U
#endif
#endif
/* ------------------------------------------------------------------------ */

#define ERR_BAD_LEN     2
#define ERR_DMA         3

static XAxiDma AxiDma;

static inline u8 uart_rx(void)
{
    return XUartLite_RecvByte(UART_BASEADDR);
}

static inline void uart_tx(u8 b)
{
    XUartLite_SendByte(UART_BASEADDR, b);
}

static u32 uart_rx_u32(void)
{
    u32 v = 0;
    for (int i = 0; i < 4; i++) {
        v |= (u32)uart_rx() << (8 * i);
    }
    return v;
}

static void send_error(u8 code)
{
    uart_tx('E');
    uart_tx(code);
}

static int dma_init(void)
{
    XAxiDma_Config *CfgPtr;

#ifndef SDT
    CfgPtr = XAxiDma_LookupConfig(XPAR_AXIDMA_0_DEVICE_ID);
#else
    CfgPtr = XAxiDma_LookupConfig(XPAR_XAXIDMA_0_BASEADDR);
#endif
    if (!CfgPtr) {
        return XST_FAILURE;
    }
    if (XAxiDma_CfgInitialize(&AxiDma, CfgPtr) != XST_SUCCESS) {
        return XST_FAILURE;
    }
    if (XAxiDma_HasSg(&AxiDma)) {
        return XST_FAILURE;
    }
    XAxiDma_IntrDisable(&AxiDma, XAXIDMA_IRQ_ALL_MASK, XAXIDMA_DEVICE_TO_DMA);
    XAxiDma_IntrDisable(&AxiDma, XAXIDMA_IRQ_ALL_MASK, XAXIDMA_DMA_TO_DEVICE);
    return XST_SUCCESS;
}

/* UART -> M0_AXIS -> DMA S2MM -> DDR */
static void handle_write(u32 len)
{
    u32 words = len / 4U;

    /* Arm S2MM first so the stream has somewhere to go */
    if (XAxiDma_SimpleTransfer(&AxiDma, (UINTPTR)DDR_TEST_ADDR, len,
                               XAXIDMA_DEVICE_TO_DMA) != XST_SUCCESS) {
        /* Drain the payload so the host stays in sync */
        for (u32 i = 0; i < len; i++) {
            (void)uart_rx();
        }
        send_error(ERR_DMA);
        return;
    }

    for (u32 w = 0; w < words; w++) {
        u32 word = 0;
        for (int b = 0; b < 4; b++) {
            word |= (u32)uart_rx() << (8 * b);
        }
        if (w == words - 1U) {
            cputfsl(word, AXIS_LINK_ID);    /* TLAST = 1 */
        } else {
            putfsl(word, AXIS_LINK_ID);
        }
    }

    while (XAxiDma_Busy(&AxiDma, XAXIDMA_DEVICE_TO_DMA)) {
    }
    uart_tx('K');
}

/* DDR -> DMA MM2S -> S0_AXIS -> UART */
static void handle_read(u32 len)
{
    u32 words = len / 4U;

    if (XAxiDma_SimpleTransfer(&AxiDma, (UINTPTR)DDR_TEST_ADDR, len,
                               XAXIDMA_DMA_TO_DEVICE) != XST_SUCCESS) {
        send_error(ERR_DMA);
        return;
    }

    for (u32 w = 0; w < words; w++) {
        u32 word;
        getfsl(word, AXIS_LINK_ID);
        for (int b = 0; b < 4; b++) {
            uart_tx((u8)(word >> (8 * b)));
        }
    }

    while (XAxiDma_Busy(&AxiDma, XAXIDMA_DMA_TO_DEVICE)) {
    }
}

int main(void)
{
    if (dma_init() != XST_SUCCESS) {
        xil_printf("ERROR: AXI DMA init failed.\r\n");
        return XST_FAILURE;
    }

    xil_printf("UART_TO_DDR READY\r\n");

    while (1) {
        u8 cmd = uart_rx();

        if (cmd != 'W' && cmd != 'R') {
            /* Ignore stray bytes */
            continue;
        }

        u32 len = uart_rx_u32();
        if (len == 0 || (len & 3U) || len > MAX_BYTES) {
            send_error(ERR_BAD_LEN);
            continue;
        }

        if (cmd == 'W') {
            handle_write(len);
        } else {
            handle_read(len);
        }
    }

    return XST_SUCCESS;
}
