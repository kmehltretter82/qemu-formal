/*
 * Review test for the #4669 series (H1): STORE_GUARD keeps a code page
 * locked across a store that continues into MMIO, and the MMIO half takes
 * the BQL.  A BQL holder that writes guest RAM in the same page waits for
 * that page lock.
 *
 *  - CODE_PAGE is the last RAM page below the VGA window at 0xa0000.
 *  - CPU3 keeps executing a TB at the start of CODE_PAGE, so the page
 *    stays write-protected for code.
 *  - CPU1 stores 8 bytes at CODE_PAGE + 0xffc: four land in CODE_PAGE
 *    (notdirty_write() locks the page), four in the VGA window
 *    (do_st_mmio_leN() takes the BQL).
 *  - CPU2 runs fw_cfg DMA reads into CODE_PAGE + 0x800 through I/O port
 *    0x514; the port write handler holds the BQL while
 *    invalidate_and_set_dirty() -> tb_invalidate_phys_range() locks the
 *    page.
 *
 * With the series the two orders can meet and QEMU hangs; the test then
 * never prints PASS.  Run with -smp 4.
 *
 * The AP start-up code is from tests/tcg/x86_64/system/smc-cross-modify.c
 * by Alex Bennée, "[PATCH 9/9] tests/tcg: add testcases for bug #4669"
 * <20261217232203.679653-10-alex.bennee@linaro.org>.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <stdint.h>
#include <stdbool.h>
#include <minilib.h>

#define NCPUS           4
#define BOOT_TIMEOUT    100000000

#define CODE_PAGE       0x9f000ul
#define CROSS_ADDR      (CODE_PAGE + 0xffc)
#define DMA_TARGET      (CODE_PAGE + 0x800)
#define WRITER_STORES   2000000
#define DMA_ROUNDS      200000

#define FW_CFG_CTL      0x510
#define FW_CFG_DATA     0x511
#define FW_CFG_DMA_HI   0x514
#define FW_CFG_DMA_LO   0x518
#define FW_CFG_ID       0x01
#define FW_CFG_DMA_CTL_ERROR  0x01
#define FW_CFG_DMA_CTL_READ   0x02
#define FW_CFG_DMA_CTL_SELECT 0x08

#define TRAMPOLINE      0x8000  /* SIPI vector 0x08 */
#define LAPIC_BASE      0xfee00000ul
#define LAPIC_SVR       0x0f0
#define LAPIC_ICR_LO    0x300
#define LAPIC_ICR_HI    0x310
#define ICR_ALL_BUT_SELF (3 << 18)
#define ICR_INIT        (5 << 8)
#define ICR_STARTUP     (6 << 8)
#define ICR_ASSERT      (1 << 14)
#define ICR_BUSY        (1 << 12)

#define STACK_SIZE 4096
uint8_t ap_stacks[NCPUS][STACK_SIZE] __attribute__((aligned(16)));
uint64_t ap_cr3;

void ap_main(uint32_t cpu);

/*
 * AP start-up. ap_tramp..ap_tramp_end is copied to TRAMPOLINE and runs
 * in real mode; ap_gdtr is inside it so it can be addressed with DS=0.
 * The GDT itself can live anywhere in the first 4GB.
 */
asm(".section .text\n"
    ".code16\n"
    ".global ap_tramp, ap_tramp_end\n"
    "ap_tramp:\n"
    "    cli\n"
    "    xorw %ax, %ax\n"
    "    movw %ax, %ds\n"
    "    lgdtl " "(ap_gdtr - ap_tramp + 0x8000)\n"
    "    movl %cr0, %eax\n"
    "    orl $1, %eax\n"
    "    movl %eax, %cr0\n"
    "    ljmpl $0x08, $ap_start32\n"
    "    .balign 8\n"
    "ap_gdtr:\n"
    "    .short ap_gdt_end - ap_gdt - 1\n"
    "    .long ap_gdt\n"
    "ap_tramp_end:\n"
    ".code32\n"
    "ap_start32:\n"
    "    movl $0x10, %eax\n"
    "    movl %eax, %ds\n"
    "    movl %eax, %es\n"
    "    movl %eax, %ss\n"
    "    movl %cr4, %eax\n"
    "    btsl $5, %eax\n"                  /* PAE */
    "    movl %eax, %cr4\n"
    "    movl $0xc0000080, %ecx\n"          /* EFER */
    "    rdmsr\n"
    "    btsl $8, %eax\n"                  /* LME */
    "    wrmsr\n"
    "    movl ap_cr3, %eax\n"
    "    movl %eax, %cr3\n"
    "    movl %cr0, %eax\n"
    "    btsl $31, %eax\n"                 /* PG */
    "    movl %eax, %cr0\n"
    "    ljmp $0x18, $ap_start64\n"
    ".code64\n"
    "ap_start64:\n"
    "    movl $1, %eax\n"
    "    cpuid\n"
    "    shrl $24, %ebx\n"                 /* initial APIC ID */
    "    movl %ebx, %edi\n"
    "    leaq 1(%rbx), %rax\n"
    "    shlq $12, %rax\n"
    "    leaq ap_stacks(%rax), %rsp\n"
    "    call ap_main\n"
    "1:  cli\n"
    "    hlt\n"
    "    jmp 1b\n"
    ".section .data\n"
    ".balign 16\n"
    "ap_gdt:\n"
    "    .quad 0\n"
    "    .quad 0x00cf9b000000ffff\n"        /* 0x08: 32-bit code */
    "    .quad 0x00cf93000000ffff\n"        /* 0x10: data */
    "    .quad 0x00af9b000000ffff\n"        /* 0x18: 64-bit code */
    "ap_gdt_end:\n"
    ".section .text\n");

extern uint8_t ap_tramp[], ap_tramp_end[];

static void lapic_write(uint32_t reg, uint32_t val)
{
    *(volatile uint32_t *)(LAPIC_BASE + reg) = val;
}

static uint32_t lapic_read(uint32_t reg)
{
    return *(volatile uint32_t *)(LAPIC_BASE + reg);
}

static void send_ipi(uint32_t lo)
{
    lapic_write(LAPIC_ICR_HI, 0);
    lapic_write(LAPIC_ICR_LO, lo);
    while (lapic_read(LAPIC_ICR_LO) & ICR_BUSY) {
        asm volatile("pause");
    }
}

static void start_aps(void)
{
    uint8_t *dst = (uint8_t *)TRAMPOLINE;

    for (uint8_t *src = ap_tramp; src < ap_tramp_end; src++) {
        *dst++ = *src;
    }
    asm volatile("mov %%cr3, %0" : "=r" (ap_cr3));

    lapic_write(LAPIC_SVR, lapic_read(LAPIC_SVR) | 0x100);
    send_ipi(ICR_ALL_BUT_SELF | ICR_INIT | ICR_ASSERT);
    for (int i = 0; i < 2; i++) {
        send_ipi(ICR_ALL_BUT_SELF | ICR_STARTUP | (TRAMPOLINE >> 12));
    }
}


static uint32_t online;
static uint32_t stop;
static uint64_t writer_done, dma_done, dma_errors, reader_calls;

struct fw_cfg_dma {
    uint32_t control;
    uint32_t length;
    uint64_t address;
} __attribute__((packed, aligned(16)));
static struct fw_cfg_dma dma;

static inline void outl(uint16_t port, uint32_t v)
{
    asm volatile("outl %0, %w1" : : "a" (v), "Nd" (port) : "memory");
}

static inline void outw(uint16_t port, uint16_t v)
{
    asm volatile("outw %0, %w1" : : "a" (v), "Nd" (port) : "memory");
}

static inline uint8_t inb(uint16_t port)
{
    uint8_t v;

    asm volatile("inb %w1, %0" : "=a" (v) : "Nd" (port) : "memory");
    return v;
}

static uint32_t fw_cfg_id(void)
{
    uint32_t id = 0;

    outw(FW_CFG_CTL, FW_CFG_ID);
    for (int i = 0; i < 4; i++) {
        id |= (uint32_t)inb(FW_CFG_DATA) << (8 * i);
    }
    return id;
}

static void writer(void)
{
    for (uint64_t i = 0; i < WRITER_STORES; i++) {
        asm volatile("movq %0, (%1)" : : "r" (i), "r" (CROSS_ADDR) : "memory");
        __atomic_store_n(&writer_done, i + 1, __ATOMIC_RELAXED);
    }
}

static void dma_loop(void)
{
    for (uint64_t i = 0; i < DMA_ROUNDS; i++) {
        dma.control = __builtin_bswap32(FW_CFG_DMA_CTL_SELECT |
                                        FW_CFG_DMA_CTL_READ);  /* key 0 */
        dma.length = __builtin_bswap32(4);
        dma.address = __builtin_bswap64(DMA_TARGET);
        outl(FW_CFG_DMA_HI, 0);
        outl(FW_CFG_DMA_LO, __builtin_bswap32((uint32_t)(uintptr_t)&dma));
        if (__builtin_bswap32(__atomic_load_n(&dma.control, __ATOMIC_ACQUIRE))
            & FW_CFG_DMA_CTL_ERROR) {
            dma_errors++;
        }
        __atomic_store_n(&dma_done, i + 1, __ATOMIC_RELAXED);
    }
}

static void reader(void)
{
    uint32_t (*fn)(void) = (uint32_t (*)(void))CODE_PAGE;

    while (!__atomic_load_n(&stop, __ATOMIC_ACQUIRE)) {
        fn();
        __atomic_store_n(&reader_calls, reader_calls + 1, __ATOMIC_RELAXED);
    }
}

void ap_main(uint32_t cpu)
{
    __atomic_fetch_add(&online, 1, __ATOMIC_RELEASE);
    switch (cpu) {
    case 1:
        writer();
        break;
    case 2:
        dma_loop();
        break;
    default:
        reader();
        break;
    }
}

int main(void)
{
    volatile uint8_t *code = (volatile uint8_t *)CODE_PAGE;
    uint32_t id = fw_cfg_id();
    uint64_t last_w = 0, last_d = 0;

    ml_printf("fw_cfg id 0x%x (DMA %s)\n", id, (id & 2) ? "yes" : "no");
    if (!(id & 2)) {
        ml_printf("SKIP: no fw_cfg DMA\n");
        return 0;
    }
    /* mov $1, %eax; ret */
    code[0] = 0xb8; code[1] = 1; code[2] = 0; code[3] = 0; code[4] = 0;
    code[5] = 0xc3;

    start_aps();
    for (uint32_t spin = 0;
         __atomic_load_n(&online, __ATOMIC_ACQUIRE) < NCPUS - 1; spin++) {
        if (spin > BOOT_TIMEOUT) {
            ml_printf("FAIL: only %d of %d CPUs came up\n",
                      __atomic_load_n(&online, __ATOMIC_ACQUIRE) + 1, NCPUS);
            return 1;
        }
    }
    ml_printf("%d CPUs: writer, dma, reader\n", NCPUS);

    while (__atomic_load_n(&writer_done, __ATOMIC_RELAXED) < WRITER_STORES ||
           __atomic_load_n(&dma_done, __ATOMIC_RELAXED) < DMA_ROUNDS) {
        uint64_t w = __atomic_load_n(&writer_done, __ATOMIC_RELAXED);
        uint64_t d = __atomic_load_n(&dma_done, __ATOMIC_RELAXED);

        if (w >= last_w + WRITER_STORES / 10 || d >= last_d + DMA_ROUNDS / 10) {
            ml_printf("progress: %ld stores, %ld dma\n", w, d);
            last_w = w;
            last_d = d;
        }
    }
    __atomic_store_n(&stop, 1, __ATOMIC_RELEASE);
    ml_printf("%ld stores, %ld dma (%ld errors), %ld reader calls\n",
              writer_done, dma_done, dma_errors, reader_calls);
    ml_printf("PASS\n");
    return 0;
}
