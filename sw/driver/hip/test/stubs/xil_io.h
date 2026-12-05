#ifndef XIL_IO_H
#define XIL_IO_H

#include "xil_types.h"

/* Implemented in test_MBWB_HIP.c as a fake register file. */
u32  Xil_In32(UINTPTR addr);
void Xil_Out32(UINTPTR addr, u32 value);

#endif