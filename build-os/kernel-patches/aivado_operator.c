// SPDX-License-Identifier: GPL-2.0
/*
 * aivado_operator.c — minimal misc driver for the Aivado AI accelerator on the
 * BiRISC-V SoC. Gives userspace:
 *   - mmap of the accelerator CSR window  (PERIPH6 @ 0x96000000)  via offset 0
 *   - mmap of the accelerator MMIO window (PERIPH7 @ 0x97000000)  via offset 0x1000
 *   - mmap of a fixed DMA pool (DRAM @ 0x82000000, 4MB, OUTSIDE Linux's 32MB
 *     memory node, reachable by the accelerator's DMA master) via offset 0x10000+
 *   - ioctl(YACC_GET_DMA_PHYS) -> the DMA pool physical base address, which the
 *     user program writes into the accelerator's DMA address registers.
 *
 * All mappings are made UNCACHED (pgprot_noncached) so the CPU and the
 * accelerator DMA see the same data without manual cache maintenance.
 */
#include <linux/module.h>
#include <linux/miscdevice.h>
#include <linux/fs.h>
#include <linux/mm.h>
#include <linux/io.h>
#include <linux/uaccess.h>

#define YACC_CSR_PHYS   0x96000000UL   /* PERIPH6 CSR  */
#define YACC_MMIO_PHYS  0x97000000UL   /* PERIPH7 MMIO */
#define YACC_DMA_PHYS   0x84000000UL   /* DMA pool: right after kernel RAM (dts says 64MB → 0x84000000); MUST be past kernel RAM or Linux reclaims it */
#define YACC_DMA_SIZE   0x00400000UL   /* 4 MB */

/* mmap offset selectors (page-aligned) */
#define OFF_CSR    0x0000UL
#define OFF_MMIO   0x1000UL
#define OFF_DMA    0x10000UL

#define YACC_IOC_MAGIC 'Y'
#define YACC_GET_DMA_PHYS _IOR(YACC_IOC_MAGIC, 1, unsigned long)
#define YACC_GET_DMA_SIZE _IOR(YACC_IOC_MAGIC, 2, unsigned long)

static long yacc_ioctl(struct file *f, unsigned int cmd, unsigned long arg)
{
	unsigned long v;
	switch (cmd) {
	case YACC_GET_DMA_PHYS: v = YACC_DMA_PHYS; break;
	case YACC_GET_DMA_SIZE: v = YACC_DMA_SIZE; break;
	default: return -ENOTTY;
	}
	if (copy_to_user((void __user *)arg, &v, sizeof(v)))
		return -EFAULT;
	return 0;
}

static int yacc_mmap(struct file *f, struct vm_area_struct *vma)
{
	unsigned long off = vma->vm_pgoff << PAGE_SHIFT;
	unsigned long len = vma->vm_end - vma->vm_start;
	unsigned long phys;

	switch (off) {
	/* CSR: 4MB = 16 个控制窗口(窗口 = phys addr[21:18],每窗 0x40000;B4 起每个算子一个窗口,
	 * 共 10 个,超出 8 个)。用户态 sdk/linux/acc_operator.h 的 ACC_CSR_MAP_LEN 跟这里一致。
	 * 旧版只放 4KB(够到窗口 0)时,其他窗口的算子用户态够不着 → acc_demo 全断(2026-07-06 实测)。 */
	case OFF_CSR:  phys = YACC_CSR_PHYS;  if (len > 0x400000) return -EINVAL; break;
	case OFF_MMIO: phys = YACC_MMIO_PHYS; if (len > 0x1000) return -EINVAL; break;
	case OFF_DMA:  phys = YACC_DMA_PHYS;  if (len > YACC_DMA_SIZE) return -EINVAL; break;
	default: return -EINVAL;
	}

	/* uncached so CPU writes are visible to the accelerator DMA immediately */
	vma->vm_page_prot = pgprot_noncached(vma->vm_page_prot);
	if (remap_pfn_range(vma, vma->vm_start, phys >> PAGE_SHIFT, len,
			    vma->vm_page_prot))
		return -EAGAIN;
	return 0;
}

static const struct file_operations yacc_fops = {
	.owner          = THIS_MODULE,
	.unlocked_ioctl = yacc_ioctl,
	.mmap           = yacc_mmap,
	.llseek         = no_llseek,
};

static struct miscdevice yacc_dev = {
	.minor = MISC_DYNAMIC_MINOR,
	.name  = "aivado_operator",
	.fops  = &yacc_fops,
};

static int __init yacc_init(void)
{
	int r = misc_register(&yacc_dev);
	if (!r)
		pr_info("aivado_operator: /dev/aivado_operator ready (CSR %#lx MMIO %#lx DMA %#lx+%#lx)\n",
			YACC_CSR_PHYS, YACC_MMIO_PHYS, YACC_DMA_PHYS, YACC_DMA_SIZE);
	return r;
}

static void __exit yacc_exit(void)
{
	misc_deregister(&yacc_dev);
}

module_init(yacc_init);
module_exit(yacc_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Aivado AI accelerator userspace access (CSR/MMIO/DMA pool)");
