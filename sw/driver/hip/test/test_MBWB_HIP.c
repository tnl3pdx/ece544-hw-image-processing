/* Host test for the HIP driver. Registers are a fake array, not real hardware. */
#include <stdio.h>
#include "MBWB_HIP.h"

#define TEST_BASE  0x80020000U   /* MBWB_HIP_BASEADDR with MBWB_MMIO_BASEADDR from stubs */

/* Register index = byte offset / 4. */
#define R_CTRL     0U
#define R_STATUS   3U
#define R_KSIZE    6U
#define R_KSCALE   7U
#define R_IRQ      12U

static u32 fake_regs[64];
static int failures = 0;

u32 Xil_In32(UINTPTR addr)
{
    return fake_regs[((u32)addr - TEST_BASE) / 4U];
}

void Xil_Out32(UINTPTR addr, u32 value)
{
    fake_regs[((u32)addr - TEST_BASE) / 4U] = value;
}

static void check(int ok, const char *name)
{
    if (ok) {
        printf("PASS: %s\n", name);
    } else {
        printf("FAIL: %s\n", name);
        failures++;
    }
}

int main(void)
{
    static const s8 coeffs9[9] = { 0, 1, 0, 1, -4, 1, 0, 1, 0 };

    /* Algorithm bits 4:2 */
    check(MBWB_HIP_SetAlgorithm(MBWB_HIP_POINT_THRESHOLD) == MBWB_HIP_OK,
          "set threshold algorithm returns OK");
    check(fake_regs[R_CTRL] == (2U << 2), "threshold writes 2 into bits 4:2");

    check(MBWB_HIP_SetAlgorithm(MBWB_HIP_POINT_GREYSCALE) == MBWB_HIP_OK,
          "set greyscale algorithm returns OK");
    check(fake_regs[R_CTRL] == (1U << 2), "greyscale writes 1 into bits 4:2");

    check(MBWB_HIP_SetAlgorithm((MBWB_HIP_PointOp_t)3) == MBWB_HIP_ERR_ARG,
          "algorithm 3 is rejected by point-op setter");

    /* Busy blocks writes */
    fake_regs[R_STATUS] = 0x1U;   /* BUSY */
    check(MBWB_HIP_SetAlgorithm(MBWB_HIP_POINT_PASSTHROUGH) == MBWB_HIP_ERR_BUSY,
          "SetAlgorithm returns BUSY while core is busy");
    fake_regs[R_STATUS] = 0x0U;

    /* KSCALE shift 0..7 */
    check(MBWB_HIP_SetKernelScale(7U) == MBWB_HIP_OK, "scale shift 7 accepted");
    check(fake_regs[R_KSCALE] == 7U, "scale shift 7 written to KSCALE");
    check(MBWB_HIP_GetKernelScale() == 7U, "GetKernelScale reads back 7");
    check(MBWB_HIP_SetKernelScale(8U) == MBWB_HIP_ERR_ARG, "scale shift 8 rejected");
    check(fake_regs[R_KSCALE] == 7U, "rejected scale leaves KSCALE unchanged");

    /* IRQ latch */
    fake_regs[R_IRQ] = 1U;
    check(MBWB_HIP_GetIrq() == 1U, "GetIrq sees pending bit");
    MBWB_HIP_ClearIrq();
    check(fake_regs[R_IRQ] == 1U, "ClearIrq writes 1 to bit 0");

    /* Kernel load: size 3 needs 9 coefficients */
    fake_regs[R_KSIZE] = 3U;
    fake_regs[R_STATUS] = MBWB_HIP_STATUS_KERNEL_ACK;
    check(MBWB_HIP_LoadKernel(coeffs9, 9U) == MBWB_HIP_OK,
          "LoadKernel with 9 coefficients returns OK");
    check(MBWB_HIP_LoadKernel(coeffs9, 8U) == MBWB_HIP_ERR_ARG,
          "LoadKernel with wrong count returns ERR_ARG");

    fake_regs[R_STATUS] = 0U;     /* no ACK: should time out */
    check(MBWB_HIP_LoadKernel(coeffs9, 9U) == MBWB_HIP_ERR_TIMEOUT,
          "LoadKernel without KERNEL_ACK returns TIMEOUT");

    printf("\n%d failure(s)\n", failures);
    return failures ? 1 : 0;
}