# #4669: stale TBs after cross-modifying code, and the STORE_GUARD series

QEMU issue [#4669](https://gitlab.com/qemu-project/qemu/-/issues/4669): with
MTTCG, a vCPU can keep running a translation of code that another vCPU has
already overwritten. Alex Bennée posted a fix series on 2026-12-17:
[`[PATCH 0/9] accel/tcg: attempt to fix TB invalidation for #4669`](https://lore.kernel.org/qemu-devel/20261217232203.679653-1-alex.bennee@linaro.org/).
The models here describe the locking of that series (v1, base 8465b64f4f8c,
tip fba0e96) and of the code before it.

## Models

| Module | What it describes |
|---|---|
| `SmcSinglePage.tla` | One code page, one writer vCPU that stores a new instruction and then publishes it, two reader vCPUs that look up or translate the TB and run it. |
| `SmcCrossPage.tla` | A store that crosses from code page P0 into code page P1 with a lower physical index, so P1 can only be try-locked, plus a third vCPU translating other code in P1. |
| `SmcBqlDeadlock.tla` | A store that crosses from a RAM code page into MMIO, and a device that holds the BQL and writes the same RAM page (DMA). |

Each configuration switches on the parts of the series or the hypothesis it
checks:

| Switch | Meaning |
|---|---|
| `GUARD` | Patch 5: STORE_GUARD keeps a code page locked from the invalidation in `notdirty_write()` until the store has landed. |
| `PROTECT_EARLY` | Patch 6: the page is write-protected for code in `tb_lock_page0()`, before the translator reads it. |
| `SPLIT_FAST` | H4: the fast path's TLB check and its host store are two steps. |
| `STALE_NOTDIRTY` | H7: a writer's TLB entry still has TLB_NOTDIRTY although the page is no longer protected for code, so `notdirty_write()` tests DIRTY_MEMORY_CODE without the page lock and skips the invalidation. |
| `CHECK_UNDER_LOCK` | Candidate fix for H7: take the page lock before testing DIRTY_MEMORY_CODE. |
| `REVALIDATE` | Candidate fix for H2: after `page_collection_reset_and_relock()` has dropped and retaken the held pages, invalidate them again. |

Invariants:

- `NoStaleTB`: once the writer has published, no TB with the old instruction
  exists.
- `NoStaleExec`: no reader that saw the publication ran the old instruction.
- `ProtectedWhileTB`: a TB of the page exists only while the page is
  write-protected for code.
- For `SmcBqlDeadlock`, TLC's own deadlock check (every process waiting).

## Results

TLC 2026.12.16.022133 (rev 7c00e6c), `-workers 2`. Every configuration ran to
the end of its state space or to its first violation. A rerun from these files
gave the same verdicts and the same state counts for the complete runs.

| Configuration | Models | Result |
|---|---|---|
| `single-1-baseline` | before the series | NoStaleTB violated, trace of 8 states |
| `single-1b-protect-early-only` | patch 6 without patch 5 | NoStaleTB violated, 14 states |
| `single-2-guard-only` | patch 5 without patch 6 | NoStaleTB violated, 8 states |
| `single-3-series` | patches 5 and 6 | no error in 10,954 distinct states |
| `single-4-series-H4-split-fast` | series, two-step fast path | NoStaleTB violated, 9 states |
| `single-5-series-H7-stale-notdirty` | series, stale TLB_NOTDIRTY | NoStaleTB violated, 11 states |
| `single-6-fix-check-under-lock` | series + H7 fix | no error in 10,497 distinct states |
| `cross-1-baseline` | before the series | NoStaleTB violated, 12 states |
| `cross-2-series-H2` | series, relock window | NoStaleTB violated, 16 states |
| `cross-3-fix-revalidate` | series + H2 fix | no error in 1,291 distinct states |
| `bql-1-baseline` | before the series | no deadlock in 78 distinct states |
| `bql-2-series-H1` | series | deadlock, trace of 7 states |

`tla/traces/` has each counterexample, one line per step: the action and
the variables it changed. Example, `single-5-series-H7-stale-notdirty`: the
writer finds the page unprotected and skips the invalidation (`WTest`), a
reader protects the page and reads the old word (`TLock`, `TRead`), then the
store and the publication land (`WStore`, `WPublish`), and the reader links a
TB with the old word (`TLink`).

To rerun: `JAR=/path/to/tla2tools.jar tla/run-tlc.sh`, and
`../tools/trace-diff.py tla/results/<configuration>.log` for a short trace.

## Guest tests

Built against a QEMU source tree `$Q` for minilib, the linker scripts and the
x86 boot code, the same way as QEMU's `tests/tcg` system tests.

### `tests/x86_64-store-guard-bql.c` (H1)

CPU 3 keeps running code at 0x9f000. CPU 1 stores 8 bytes at 0x9fffc, 4 into
RAM and 4 into the VGA window at 0xa0000. CPU 2 loops fw_cfg DMA reads into
0x9f800.

```sh
x86_64-linux-gnu-gcc tests/x86_64-store-guard-bql.c -o h1.test -static \
  -Wall -Werror -O0 -g -fno-strict-aliasing -fno-stack-protector -nostdlib \
  -ffreestanding -Wa,--noexecstack -I $Q/tests/tcg/minilib \
  $Q/tests/tcg/minilib/printf.c $Q/tests/tcg/x86_64/system/boot.S \
  -Wl,-T $Q/tests/tcg/x86_64/system/kernel.ld -Wl,-melf_x86_64 \
  -Wl,--no-warn-rwx-segments -Wl,--build-id=none -lgcc
qemu-system-x86_64 -smp 4 -display none -device isa-debugcon,chardev=stdio \
  -chardev stdio,id=stdio -device isa-debug-exit,iobase=0xf4,iosize=0x4 \
  -kernel h1.test
```

| QEMU | Runs | Result |
|---|---|---|
| base 8465b64f4f8c | 20 | 20 PASS, about 5 s each |
| patches 1-5 (470530b5) | 5 | 5 hung |
| series tip fba0e96 | 20 | 20 hung |

A run counted as hung when QEMU was still running after 60 s. gdb then showed
one vCPU waiting for the BQL in `do_st_mmio_leN()` while its STORE_GUARD held
the page lock, and another vCPU holding the BQL in the fw_cfg DMA handler and
spinning in `page_lock()`. SIGTERM does not end such a QEMU.

### `tests/riscv64-smc-cross-modify-2w.c` (H7, preliminary)

Two writer harts take turns, so the writer of a round can hold a TLB entry
with a stale TLB_NOTDIRTY bit. With the series, 3 of 200 runs reported stale
results when each 4-vCPU guest was pinned to 2 host CPUs (arm64 host). This
is still under test and not yet reported upstream.

### `tests/riscv64-smc-cross-modify-nofencei.c` (control)

The series' RISC-V test with the readers' FENCE.I removed. The ISA then
allows stale instruction fetches. On an instruction-accurate RISC-V simulator
that runs the harts in turn, this control reports stale results in almost
every call, while the original test and the two-writer test report none.
That shows the tests can detect stale fetches and that their protocol is
correct for the ISA.

```sh
riscv64-linux-gnu-gcc tests/riscv64-smc-cross-modify-2w.c -o 2w.test -static \
  -Wall -Werror -O2 -g -fno-strict-aliasing -fno-stack-protector -nostdlib \
  -ffreestanding -Wa,--noexecstack -Wl,-T $Q/tests/tcg/riscv64/semihost.ld \
  -I $Q/tests/tcg/minilib $Q/tests/tcg/minilib/printf.c
qemu-system-riscv64 -smp 4 -M virt -display none -serial stdio -semihosting \
  -bios 2w.test
```

## Limits

- TLC checks every state of a small model within fixed bounds: one or two
  pages, at most two readers, up to three iterations. A violation is a concrete
  interleaving of the model. "No error" holds for that model and those
  bounds. It is not a proof that QEMU's C code is correct, and the model can
  differ from the code in ways that matter.
- The models reduce the TLB to the writer's TLB_NOTDIRTY bit and leave out
  RCU, the TB hash table and TB chaining. The BQL appears only in
  `SmcBqlDeadlock`.
- The guest tests ran on x86_64 and arm64 Linux hosts with gcc-built QEMU.
  H1 was tested on the x86_64 `pc` machine only.

## Provenance

The models, scripts and tests were written with the help of an LLM (Claude)
during a review of the series, and reviewed before publication.
