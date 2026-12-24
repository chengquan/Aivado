//-----------------------------------------------------------------
// acc_operator.h — Linux userspace access to the Aivado accelerator via the
// /dev/aivado_operator misc driver (CSR/MMIO mmap + a fixed DMA pool in DRAM).
//
// The accelerator's DMA master uses ABSOLUTE physical addresses (no IOMMU), so
// data buffers must live in the driver's fixed DMA pool (phys = yacc_dma_phys).
// The CPU touches the same bytes through the mmapped virtual pointer
// (yacc_dma) at the same offsets; the accelerator gets the physical address.
//-----------------------------------------------------------------
#ifndef ACC_OPERATOR_H
#define ACC_OPERATOR_H
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/ioctl.h>

#define YACC_IOC_MAGIC 'Y'
#define YACC_GET_DMA_PHYS _IOR(YACC_IOC_MAGIC, 1, unsigned long)
#define YACC_GET_DMA_SIZE _IOR(YACC_IOC_MAGIC, 2, unsigned long)

#define OFF_CSR    0x0000UL
#define OFF_MMIO   0x1000UL
#define OFF_DMA    0x10000UL

// model_sw CSR offset (0=operator datapath, 1=MMIO buffer access)
// (拦截按 addr[11:0]==0x400 匹配,任意窗口的 0x400 都命中)
#define ACC_MODEL_SW  0x400u

// CSR 映射:每个算子一个 0x40000 的控制窗口,窗口号 = phys addr[21:18](最多 16 个窗口,4MB)。
//   窗口号 ACC_WIN_<算子> 在 acc_addr_map.h,各算子寄存器表在生成的 <算子>_csr.h(都跟裸机共用一份)。
//   这里把 acc_csr.h 的 ACC_CSR_ADDR 指到 mmap 出来的 yacc_csr,于是 GEMM_WR / CONVI8_DONE() ... 在用户态照样能用。
#define ACC_CSR_MAP_LEN 0x400000u     /* 16 窗 x 0x40000 = 4MB(驱动 aivado_operator.c 同一上限) */

static volatile uint32_t *yacc_csr;   // CSR base = window 0 (virtual)
static volatile uint8_t  *yacc_dma;   // DMA pool base   (virtual)
static unsigned long      yacc_dma_phys;  // DMA pool base (physical, for HW)
static unsigned long      yacc_dma_size;
static int                yacc_fd = -1;

// map everything; returns 0 on success
static int yacc_open(void)
{
    yacc_fd = open("/dev/aivado_operator", O_RDWR | O_SYNC);
    if (yacc_fd < 0) { perror("open /dev/aivado_operator"); return -1; }

    if (ioctl(yacc_fd, YACC_GET_DMA_PHYS, &yacc_dma_phys) < 0 ||
        ioctl(yacc_fd, YACC_GET_DMA_SIZE, &yacc_dma_size) < 0) {
        perror("ioctl"); return -1;
    }

    // 4MB:盖满 16 个控制窗口
    yacc_csr = (volatile uint32_t *)mmap(NULL, ACC_CSR_MAP_LEN, PROT_READ|PROT_WRITE,
                    MAP_SHARED, yacc_fd, OFF_CSR);
    if (yacc_csr == MAP_FAILED) { perror("mmap CSR"); return -1; }

    yacc_dma = (volatile uint8_t *)mmap(NULL, yacc_dma_size, PROT_READ|PROT_WRITE,
                    MAP_SHARED, yacc_fd, OFF_DMA);
    if (yacc_dma == MAP_FAILED) { perror("mmap DMA"); return -1; }

    return 0;
}

// CSR register access: acc_csr.h addresses window `win`, byte offset `off` from the mmapped base
#define ACC_CSR_ADDR(win, off)  ((uintptr_t)yacc_csr + (uintptr_t)(win) * ACC_WIN_SPAN + (off))
#include "../baremetal/examples/acc_csr.h"   // acc_csr_wr / rd / start / done + every <op>_csr.h

// translate a DMA-pool physical address into the CPU virtual pointer
static inline volatile void *dma_virt(unsigned long phys){
    return (volatile void *)(yacc_dma + (phys - yacc_dma_phys));
}

//============ IEEE-754 half <-> float (software, no HW FP needed) ============
typedef unsigned short u16;
static float half_to_float(u16 h){
    unsigned s=(h>>15)&1,e=(h>>10)&0x1f,m=h&0x3ff; float v;
    if(e==0){ v=(float)m/1024.0f; for(int i=0;i<14;i++) v/=2.0f; }
    else if(e==0x1f){ v=(m?0.0f:1e30f); }
    else { v=1.0f+(float)m/1024.0f; int ee=(int)e-15;
           if(ee>=0) for(int i=0;i<ee;i++) v*=2.0f; else for(int i=0;i<-ee;i++) v/=2.0f; }
    return s?-v:v;
}
static u16 float_to_half(float f){
    unsigned s=0; if(f<0){s=1;f=-f;} if(f==0.0f) return (u16)(s<<15);
    int e=0; while(f>=2.0f){f/=2.0f;e++;} while(f<1.0f){f*=2.0f;e--;}
    int exp=e+15; if(exp<=0) return (u16)(s<<15); if(exp>=31) return (u16)((s<<15)|(0x1f<<10));
    unsigned m=(unsigned)((f-1.0f)*1024.0f+0.5f); if(m>=1024){m=0;exp++;}
    return (u16)((s<<15)|((exp&0x1f)<<10)|(m&0x3ff));
}

#endif // ACC_OPERATOR_H
