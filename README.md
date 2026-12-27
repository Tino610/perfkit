# perfkit

`perfkit` is a Linux performance collection and comparison tool written in Zig. It provides command execution, A/B comparison, CSV collection, process-tree cleanup, procfs sampling, and statistical analysis without an interpreter runtime or third-party package dependency.

## Requirements

- Zig **0.17.1**
- Linux on **x86_64**
- Optional external tools: `perf`, `strace`, `taskset`, and `bash` for `--shell`

The default build produces a **static `x86_64-linux-musl` executable**. It does not require glibc or a musl shared library on the target machine.

## Build and test

```bash
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe
zig build test -Dtarget=x86_64-linux-musl
```

The executable is written to `zig-out/bin/perfkit`. Verify that it is statically linked:

```bash
file zig-out/bin/perfkit
ldd zig-out/bin/perfkit
```

`ldd` should report `not a dynamic executable`.

## Commands

### Run a command

```bash
zig-out/bin/perfkit run [options] -- <command>
```

Examples:

```bash
zig-out/bin/perfkit run -- /bin/true
zig-out/bin/perfkit run -n 5 --warmup 1 -o perfkit.csv -- ./my_app
zig-out/bin/perfkit run --timeout 2 --strace-io -- ./my_app
```

### Compare two commands

```bash
zig-out/bin/perfkit compare \
  --a './my_app' \
  --b './my_app_new' \
  -n 5 -o perfkit.csv
```

Odd rounds run A then B; even rounds run B then A.

### Analyze a CSV

```bash
zig-out/bin/perfkit analyze perfkit.csv
zig-out/bin/perfkit analyze perfkit.csv --format md
zig-out/bin/perfkit analyze perfkit.csv --base before --target after
```

The analyzer supports median/min/max summaries, median changes, Mann–Whitney significance testing, verdicts, environment and perf-scope warnings, outliers, and table or Markdown output.

## CSV format

The collector writes **73 fields in a stable order**. The header is checked before appending, and existing files with a different header are rejected. Older or partial CSV files with recognized column names can also be read for analysis.

## Process and metric behavior

- Warmup and measured rounds use the same isolated executor and cleanup path.
- PID start time and process-group identity are checked before signaling.
- Background descendants are waited for a bounded period and then forcibly cleaned up.
- Timeout and interruption handling covers the executor and its descendant tree.
- procfs sampling covers memory, VMA, and block-I/O delay information.
- CPU, memory, logical/physical I/O, hardware-counter, tracepoint, and strace fields are recorded when available.

## Optional tools and privileges

`perf`, `strace`, `taskset`, and `bash --shell` remain optional external tools. Missing optional tools degrade according to the command-line option. `--drop-caches` requires root, clears the whole machine's page cache, and should only be used on an idle machine.

## Project layout

```text
build.zig          Zig build configuration
build.zig.zon      Package metadata
src/perfkit_main.zig       Entry point
src/perfkit_data.zig       Data, CSV, CLI and base I/O
src/perfkit_process.zig    Process execution and collectors
src/perfkit_analysis.zig   Statistics and reports
README.md          This document
```
