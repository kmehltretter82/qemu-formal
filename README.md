# qemu-formal

Formal models of QEMU internals, with guest programs that reproduce what the
models find. TLA+ for now.

Each directory covers one issue or patch series:

| Directory | Topic |
|---|---|
| [`4669-store-guard/`](4669-store-guard/) | MTTCG stale TBs after cross-modifying code ([#4669](https://gitlab.com/qemu-project/qemu/-/issues/4669)) and the STORE_GUARD fix series |

## Running the TLA+ models

The models need TLC from the [TLA+ tools](https://github.com/tlaplus/tlaplus/releases)
(`tla2tools.jar`) and Java 11 or later:

```sh
JAR=/path/to/tla2tools.jar 4669-store-guard/tla/run-tlc.sh
tools/trace-diff.py 4669-store-guard/tla/results/<configuration>.log
```

`tools/ab-bin.py` runs one QEMU command line many times, pinned to host CPUs,
and writes one JSON line per run. `tools/ab-summary.py` counts the runs.

The published results were produced with TLC 2026.12.16.022133 (rev 7c00e6c),
`tla2tools.jar` SHA-256
`b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7`,
on OpenJDK 21.

## License

GPL-2.0-or-later, as QEMU. The guest tests reuse code from Alex Bennée's
tests in the #4669 series. Each file names its source.
