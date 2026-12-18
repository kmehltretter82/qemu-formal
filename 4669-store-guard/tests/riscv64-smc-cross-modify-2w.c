/*
 * Cross-modifying code with two writers (review variant of the #4669 test).
 *
 * Harts 0 and 1 take turns: the writer of round n waits until round n-1
 * is published, stores the new instruction, executes FENCE.I and
 * publishes n.  After hart 0's store has invalidated the page's TBs, the
 * page is no longer write-protected for code, but hart 1's TLB entry can
 * still carry TLB_NOTDIRTY from the readers' last translation.  Hart 1's
 * store then goes through notdirty_write(), sees DIRTY_MEMORY_CODE dirty
 * and skips the invalidation; a reader that protects the page and reads
 * the old instruction before that store lands keeps a stale TB (H7).
 *
 * Harts 2..NCPUS-1 are readers, as in the original test.
 *
 * Hart 0 owns a page of code holding "lui a0, n; ret". For each round
 * it stores a new n, executes FENCE.I and publishes n with a
 * store-release. The other harts load-acquire the published value v,
 * execute FENCE.I and call the page. Once v has been observed the
 * modification has completed, so the call must return at least v; a
 * smaller value means a stale translation of the old instruction ran.
 *
 * Loaded with -bios, so every hart starts at _start in M-mode with
 * translation off. Expects -smp NCPUS.
 *
 * Derived from tests/tcg/riscv64/smc-cross-modify.c by Alex Bennée,
 * from "[PATCH 9/9] tests/tcg: add testcases for bug #4669"
 * <20261217232203.679653-10-alex.bennee@linaro.org>.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <stdint.h>
#include <stdbool.h>
#include <minilib.h>

#ifndef NCPUS
#define NCPUS           4
#endif
#define ROUNDS          100000  /* must fit in lui's 20-bit immediate */
#ifndef DELAY_LOOPS
#define DELAY_LOOPS     0       /* writer pause after each publish */
#endif
#define BOOT_TIMEOUT    100000000

#define LUI_A0(imm)     (((uint32_t)(imm) << 12) | (10 << 7) | 0x37)
#define RET             0x00008067u

/* from Linux's include/linux/stringify.h */
#define __stringify_1(x...) #x
#define __stringify(x...)   __stringify_1(x)

#define STACK_SIZE 4096
uint8_t stacks[NCPUS][STACK_SIZE] __attribute__((aligned(16)));

/*
 * A page of its own, outside any other code or data. Initialised in the
 * image because the readers may call it before hart 0 gets going.
 */
uint32_t code_page[1024] __attribute__((aligned(4096), section(".data"))) = {
    LUI_A0(0), RET
};

static uint32_t online;
static uint32_t go;
static uint32_t published;
static uint32_t finished[NCPUS];
static uint64_t calls[NCPUS];
static uint64_t stale_calls[NCPUS];
static uint32_t stale_rounds[NCPUS];
static uint32_t first_stale[NCPUS];

void hart_main(uint64_t hart);
int writer_main(void);

/*
 * Each hart gets its own stack and calls hart_main(mhartid). Harts
 * beyond NCPUS park.
 */
asm(".text\n"
    ".option push\n"
    ".option norvc\n"
    ".global _start\n"
    "_start:\n"
    "    lla t0, trap\n"
    "    csrw mtvec, t0\n"
    "    csrr a0, mhartid\n"
    "    li t0, " __stringify(NCPUS) "\n"
    "    bgeu a0, t0, 2f\n"
    "    lla sp, stacks\n"
    "    addi t0, a0, 1\n"
    "    slli t0, t0, 12\n"
    "    add sp, sp, t0\n"
    "    call hart_main\n"
    "2:  wfi\n"
    "    j 2b\n"
    /* any trap is a failure; the stack may be unusable so exit directly */
    ".balign 4\n"
    "trap:\n"
    "    li a0, 2\n"
    "    j _exit\n"
    /* exit code in a0 */
    ".global _exit\n"
    "_exit:\n"
    "    lla a1, semiargs\n"
    "    li t0, 0x20026\n"           /* ADP_Stopped_ApplicationExit */
    "    sd t0, 0(a1)\n"
    "    sd a0, 8(a1)\n"
    "    li a0, 0x20\n"              /* TARGET_SYS_EXIT_EXTENDED */
    "    .balign 16\n"
    "    slli zero, zero, 0x1f\n"
    "    ebreak\n"
    "    srai zero, zero, 0x7\n"
    "    j .\n"
    /* character in a0 */
    ".global __sys_outc\n"
    "__sys_outc:\n"
    "    addi sp, sp, -16\n"
    "    sb a0, 0(sp)\n"
    "    mv a1, sp\n"
    "    li a0, 0x03\n"              /* SYS_WRITEC */
    "    .balign 16\n"
    "    slli zero, zero, 0x1f\n"
    "    ebreak\n"
    "    srai zero, zero, 0x7\n"
    "    addi sp, sp, 16\n"
    "    ret\n"
    ".option pop\n"
    ".pushsection .data\n"
    ".balign 16\n"
    "semiargs:\n"
    "    .space 16\n"
    ".popsection\n");

void _exit(int code) __attribute__((noreturn));

static void reader_main(uint32_t cpu)
{
    uint64_t (*fn)(void) = (uint64_t (*)(void))code_page;
    uint32_t v, last_stale = 0;

    do {
        uint64_t r;

        v = __atomic_load_n(&published, __ATOMIC_ACQUIRE);
        asm volatile("fence.i" : : : "memory");
        r = fn() >> 12;
        calls[cpu]++;
        if (r < v) {
            stale_calls[cpu]++;
            if (v != last_stale) {
                stale_rounds[cpu]++;
                last_stale = v;
            }
            if (!first_stale[cpu]) {
                first_stale[cpu] = v;
            }
        }
    } while (v < ROUNDS);

    __atomic_store_n(&finished[cpu], 1, __ATOMIC_RELEASE);
}

/* Hart me writes rounds me+1, me+3, ...; the other writer takes the rest. */
static void write_rounds(uint32_t me)
{
    for (uint32_t n = 1 + me; n <= ROUNDS; n += 2) {
        while (__atomic_load_n(&published, __ATOMIC_ACQUIRE) != n - 1) {
        }
        __atomic_store_n(&code_page[0], LUI_A0(n), __ATOMIC_RELAXED);
        asm volatile("fence.i" : : : "memory");
        __atomic_store_n(&published, n, __ATOMIC_RELEASE);
        for (uint32_t spin = 0; spin < DELAY_LOOPS; spin++) {
            asm volatile("" : : : "memory");
        }
    }
}

int writer_main(void)
{
    uint32_t readers, done, total_rounds = 0;
    uint64_t total_calls = 0, total_stale = 0;

    for (uint32_t spin = 0;
         __atomic_load_n(&online, __ATOMIC_ACQUIRE) < NCPUS - 1; spin++) {
        if (spin > BOOT_TIMEOUT) {
            ml_printf("FAIL: only %d of %d harts came up\n",
                      __atomic_load_n(&online, __ATOMIC_ACQUIRE) + 1, NCPUS);
            return 1;
        }
    }
    readers = NCPUS - 2;
    ml_printf("%d harts, 2 writers, %d readers, %d rounds, delay %d\n",
              NCPUS, readers, ROUNDS, DELAY_LOOPS);
    __atomic_store_n(&go, 1, __ATOMIC_RELEASE);

    write_rounds(0);

    do {
        done = 0;
        for (uint32_t cpu = 2; cpu < NCPUS; cpu++) {
            done += __atomic_load_n(&finished[cpu], __ATOMIC_ACQUIRE);
        }
    } while (done < readers);

    for (uint32_t cpu = 2; cpu < NCPUS; cpu++) {
        ml_printf("hart%d: %ld calls, %ld stale in %d rounds (first at %d)\n",
                  cpu, calls[cpu], stale_calls[cpu], stale_rounds[cpu],
                  first_stale[cpu]);
        total_calls += calls[cpu];
        total_stale += stale_calls[cpu];
        total_rounds += stale_rounds[cpu];
    }

    if (total_stale) {
        ml_printf("FAIL: %ld of %ld calls ran stale code (%d rounds)\n",
                  total_stale, total_calls, total_rounds);
        return 1;
    }
    ml_printf("PASS\n");
    return 0;
}

void hart_main(uint64_t hart)
{
    if (hart == 0) {
        _exit(writer_main());
    }
    __atomic_fetch_add(&online, 1, __ATOMIC_RELEASE);
    if (hart == 1) {
        while (!__atomic_load_n(&go, __ATOMIC_ACQUIRE)) {
        }
        write_rounds(1);
    } else {
        reader_main(hart);
    }
    for (;;) {
        asm volatile("wfi");
    }
}
