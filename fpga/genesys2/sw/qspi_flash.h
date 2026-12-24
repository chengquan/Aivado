// qspi_flash.h —— qspi_lite(@0x95000000)最小驱动:单线命令,W25Q/S25FL 通用子集
//   寄存器:CMD 0x00 / ADDR 0x04 / LEN 0x08 / CTRL 0x0C / STATUS 0x10 /
//          WDATA 0x14(push) / RDATA 0x18(pop) / FIFOCNT 0x1C
//   CTRL 位:[0]go [1]has_addr [2]has_data [3]is_write
//   只用两家 flash 共同的祖传命令:03h 读 / 05h RDSR / 06h WREN / 02h 页编程 / D8h 扇区擦
#ifndef QSPI_FLASH_H
#define QSPI_FLASH_H

#define QSPI_BASE   0x95000000u
#define QR(off)     (*(volatile unsigned int *)(QSPI_BASE + (off)))
#define Q_CMD       QR(0x00)
#define Q_ADDR      QR(0x04)
#define Q_LEN       QR(0x08)
#define Q_CTRL      QR(0x0C)
#define Q_STATUS    QR(0x10)
#define Q_WDATA     QR(0x14)
#define Q_RDATA     QR(0x18)
#define Q_FIFOCNT   QR(0x1C)

#define QC_GO       0x1u
#define QC_ADDR     0x2u
#define QC_DATA     0x4u
#define QC_WRITE    0x8u

static inline void q_wait_done(void) { while (!(Q_STATUS & 0x2u)) {} }

// 03h 连续读 n 字节到 dst(分小块,边收边 pop,不撑爆 RX FIFO)
static inline void qflash_read(unsigned int off, unsigned char *dst, unsigned int n)
{
    while (n) {
        unsigned int chunk = n > 64u ? 64u : n;
        Q_CMD = 0x03; Q_ADDR = off; Q_LEN = chunk;
        Q_CTRL = QC_GO | QC_ADDR | QC_DATA;
        for (unsigned int i = 0; i < chunk; i++) {
            while (!(Q_FIFOCNT & 0xFFu)) {}      // 等 RX 有字节
            dst[i] = (unsigned char)Q_RDATA;
        }
        q_wait_done();
        dst += chunk; off += chunk; n -= chunk;
    }
}

static inline unsigned char qflash_rdsr(void)
{
    Q_CMD = 0x05; Q_LEN = 1; Q_CTRL = QC_GO | QC_DATA;
    while (!(Q_FIFOCNT & 0xFFu)) {}
    unsigned char sr = (unsigned char)Q_RDATA;
    q_wait_done();
    return sr;
}

static inline void qflash_wip_wait(void) { while (qflash_rdsr() & 0x1u) {} }

static inline void qflash_wren(void)
{
    Q_CMD = 0x06; Q_CTRL = QC_GO;
    q_wait_done();
}

// D8h 擦除 off 所在扇区(W25Q=64KB;S25FL256S 按颗粒型号 64/256KB,多擦无害)
static inline void qflash_erase(unsigned int off)
{
    qflash_wren();
    Q_CMD = 0xD8; Q_ADDR = off; Q_CTRL = QC_GO | QC_ADDR;
    q_wait_done();
    qflash_wip_wait();
}

// 02h 页编程(n ≤ 256 且不跨页)
static inline void qflash_program_page(unsigned int off, const unsigned char *src, unsigned int n)
{
    qflash_wren();
    Q_CMD = 0x02; Q_ADDR = off; Q_LEN = n;
    Q_CTRL = QC_GO | QC_ADDR | QC_DATA | QC_WRITE;
    for (unsigned int i = 0; i < n; i++) {
        while (((Q_FIFOCNT >> 8) & 0xFFu) >= 60u) {}   // TX FIFO 留余量
        Q_WDATA = src[i];
    }
    q_wait_done();
    qflash_wip_wait();
}

#endif
