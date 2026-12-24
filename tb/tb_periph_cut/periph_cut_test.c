//-----------------------------------------------------------------
// periph_cut_test.c —— 裁掉 SPI / GPIO(+define+DISABLE_SPI / DISABLE_GPIO,GUI 导出的选项)之后,CPU 读写
//   这两个口不挂死:读回 0,写丢掉。每次访问之前先碰一次 UART,让 axi4_lite_tap 记住的「上一次的口」是别的口。
//
//  soc.v 在这两个口上的应答必须晚握手一拍:tap 按握手时锁存的口号路由应答,组合 tie-off(BVALID / RVALID
//   和握手同一拍)的应答会走上一次访问的口而丢掉 —— 第一次读 GPIO 就挂死(仿真里打不出「gpio read」)。
//   末行「PERIPHCUT PASS」或「PERIPHCUT FAIL」。
//-----------------------------------------------------------------
#include "../../sdk/baremetal/bm.h"

int main(void)
{
    volatile uint32_t *gpio = (volatile uint32_t *)GPIO_BASE;
    volatile uint32_t *spi  = (volatile uint32_t *)SPI_BASE;
    uint32_t g, s;
    int bad = 0;

    uart_puts("\nperiph_cut: start\n");
    g = gpio[GPIO_INPUT / 4];        uart_puts("gpio read ");  uart_puthex(g); uart_puts("\n"); bad |= (g != 0);
    gpio[GPIO_OUTPUT / 4] = 0x5au;   uart_puts("gpio write\n");
    g = gpio[GPIO_OUTPUT / 4];       uart_puts("gpio read ");  uart_puthex(g); uart_puts("\n"); bad |= (g != 0);
    s = spi[SPI_SR / 4];             uart_puts("spi read ");   uart_puthex(s); uart_puts("\n"); bad |= (s != 0);
    spi[SPI_CR / 4] = SPI_CR_ENABLE; uart_puts("spi write\n");
    gpio[GPIO_OUTPUT / 4] = 0xa5u;                               // 两个裁掉的口背靠背
    spi[SPI_DTR / 4] = 0x33u;
    s = spi[SPI_DRR / 4];            uart_puts("spi read ");   uart_puthex(s); uart_puts("\n"); bad |= (s != 0);
    uart_puts(bad ? "PERIPHCUT FAIL\n" : "PERIPHCUT PASS\n");
    sim_exit(bad);
    return 0;
}
