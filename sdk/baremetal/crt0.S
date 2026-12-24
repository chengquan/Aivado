#-----------------------------------------------------------------
# crt0.S —— 裸机启动代码。核复位后从 reset_vector(0x80000000)取指,
# 这里设好栈、清 .bss、调 main()。main 返回后停机(死循环)。
#
# 可选 trap 支持(算子 done 中断):默认关中断、纯轮询;
#   只有编译时传 -DIRQ_TRAP 才设 mtvec、开 trap 入口(配合 irq.h 的 USE_IRQ)。
#-----------------------------------------------------------------
    .section .text.init, "ax"
    .globl _start
_start:
#if defined(IRQ_TRAP) || defined(TRAP_DIAG)
    # 中断版 / 诊断版:设 mtvec 指向 trap 入口(direct 模式)。
    #   TRAP_DIAG:异常时进 diag_trap 打 mcause/mepc/mtval 后停机,不跳回 0x80000000 重启。
    la    t0, _trap_entry
    csrw  mtvec, t0
    csrw  mie, zero          # 先全关,irq_setup() 再开 MEIE
#else
    # 默认版:关中断(MIE/SIE),裸机用轮询
    csrw  mie, zero
#endif

    # 设置栈指针(链接脚本里 _stack_top)
    la    sp, _stack_top

    # 清 .bss
    la    t0, _bss_start
    la    t1, _bss_end
1:  bgeu  t0, t1, 2f
    sw    zero, 0(t0)
    addi  t0, t0, 4
    j     1b
2:

    # 调 main(argc=0, argv=0)
    li    a0, 0
    li    a1, 0
    call  main

    # main 返回后:死循环停机
hang:
    wfi
    j     hang

#if defined(IRQ_TRAP) && !defined(TRAP_DIAG)
#-----------------------------------------------------------------
# trap 入口:跳到 C 的 trap_handler(irq.h 里用 __attribute__((interrupt)) 定义,
#   自带现场保存/恢复 + mret)。mtvec direct 模式,这里只做跳转。
#-----------------------------------------------------------------
    .align 4
    .globl _trap_entry
_trap_entry:
    j     trap_handler
#endif

#ifdef TRAP_DIAG
#-----------------------------------------------------------------
# 诊断 trap 入口:异常时跳到 C 的 diag_trap()(打 mcause/mepc/mtval 后死循环停机)。
#   先把 sp 重置到【专用 trap 栈】——若原 fault 踩坏了 sp,diag_trap 的函数序言
#   (存 ra 到栈)会二次 fault → trap-in-trap 刷屏;换干净栈避免这一点。不 mret。
#-----------------------------------------------------------------
    .align 4
    .globl _trap_entry
_trap_entry:
    la    sp, _trap_stack_top   # 干净栈顶(独立于主栈)
    j     diag_trap

# 专用 trap 栈(1KB,.bss 里,独立于主栈)。
    .section .bss
    .align 4
_trap_stack:
    .space 1024
_trap_stack_top:
#endif
