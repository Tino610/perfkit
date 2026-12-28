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
zig-out/bin/perfkit run --work-units 10000 --work-unit records -v -- ./my_app
```

### Efficiency metrics

Use `--work-units N` to specify the number of work units processed and `--work-unit NAME` to label the unit (e.g., `records`, `requests`). With `-v`, perfkit prints derived efficiency metrics:

- **Throughput**: work units per second
- **CPU/Operation**: CPU time per work unit
- **I/O/Operation**: logical I/O bytes per work unit

```bash
zig-out/bin/perfkit run --work-units 10000 --work-unit requests -v -- ./server
# [requests] throughput: 5000.00 requests/s, CPU/op: 0.000200 s, I/O/op: 1024.0 B
```

### Extended metrics (verbose mode)

With `-v`, perfkit also prints additional diagnostic metrics beyond the CSV fields:

#### CPU Scheduling

- **Threads**: number of threads in the target process
- **Thread CPU total**: sum of CPU time across all threads
- **Sched**: running time, runqueue wait time, and schedule count (from `/proc/PID/schedstat`, may be unavailable depending on kernel config)

#### I/O Performance

- **IOPS**: read/write operations per second (derived from `syscr`/`syscw` and wall time)

#### Memory

- **Memory growth**: change in RSS from initial to peak sample
- **VmSwap**: swap usage (from `/proc/PID/status`)

```bash
zig-out/bin/perfkit run -v -- ./my_app
# ...
#   threads: 4
#   thread CPU total: 0.0950 s
#   sched: running 0.0500 s, runqueue wait 0.0010 s, sched count 150
#   IOPS: read 40650.00/s, write 16260.00/s
#   memory growth: +1024 KiB
#   VmSwap: 512 KiB
```

#### Strace syscall summary (with `--strace-io`)

When using `--strace-io`, the full report highlights key syscalls with call counts, total time, average latency, and errors:

- **futex**: lock contention indicator
- **read/write**: I/O syscall latency
- **fsync/fdatasync**: sync operation latency
- **mmap/open**: memory mapping and file access

Use `--strace-detail` for per-call latency statistics (min/avg/max) using `strace -T`. This has higher overhead but provides detailed latency distribution:

```bash
zig-out/bin/perfkit run --strace-detail -v -- ./my_app
# ...
# [Strace Syscall Summary]
#   futex: calls=100, total=0.5000 s, avg=5000.00 us, min=100.00 us, max=15000.00 us
#   read: calls=200, total=0.1000 s, avg=500.00 us, min=50.00 us, max=2000.00 us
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

#### Automatic bottleneck diagnosis

The analyzer automatically detects performance bottlenecks and categorizes them:

| Category | Detection criteria | Example suggestion |
|----------|-------------------|-------------------|
| **CPU Bound** | High parallelism (user/wall >= 0.8x) with high IPC (>= 1.0) | Compute-bound workload |
| **Memory Bound** | High LLC miss rate (>= 10%) with major faults (>= 100), or high page-fault/TLB pressure | Consider THP/HugePages |
| **I/O Bound** | Many small reads/writes (syscr/syscw >= 10K, avg < 16KB), or write amplification | Larger buffers, batching |
| **Lock Contention** | High sys CPU share (>= 20%) | Check hot syscalls, use --strace-io |
| **Scheduling Contention** | High involuntary context switches (>= 1000), or instructions dropped but wall unchanged | Preemption noise or CPU oversubscription |

Diagnostics appear in the `[Automatic diagnosis hints]` section of analysis output.

## CSV format

The collector writes **82 fields in a stable order**. The header is checked before appending, and existing files with a different header are rejected. Older or partial CSV files with recognized column names can also be read for analysis.

In addition to the original 73 fields, the following efficiency and scheduling metrics are now included:

| Field | Description |
|-------|-------------|
| `work_units` | Number of work units processed (from `--work-units`) |
| `work_unit` | Unit name (from `--work-unit`) |
| `runqueue_wait_ns` | CPU runqueue wait time from schedstat |
| `sched_running_ns` | CPU running time from schedstat |
| `sched_count` | Number of times scheduled on CPU |
| `thread_count` | Number of threads in target process |
| `thread_cpu_us` | Total CPU time across all threads (microseconds) |
| `vm_swap_kb` | Swap usage in KiB |
| `memory_growth_kb` | Memory growth from initial to peak RSS (KiB) |

## Process and metric behavior

- Warmup and measured rounds use the same isolated executor and cleanup path.
- PID start time and process-group identity are checked before signaling.
- Background descendants are waited for a bounded period and then forcibly cleaned up.
- Timeout and interruption handling covers the executor and its descendant tree.
- procfs sampling covers memory, VMA, and block-I/O delay information.
- CPU, memory, logical/physical I/O, hardware-counter, tracepoint, and strace fields are recorded when available.
- Optional `--work-units` / `--work-unit` derive throughput, CPU-per-operation, and I/O-per-operation efficiency metrics.
- Thread count, per-thread CPU time, scheduler runqueue wait, VmSwap, and memory growth are sampled during execution and recorded in CSV for historical analysis and A/B comparison.
- Verbose mode additionally shows IOPS derived from syscall counts.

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
