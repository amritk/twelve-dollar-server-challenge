# Hypotheses for 310,000 users

The entry holds 300,000 (#607). On the grader, 310,000 failed its 2-minute
probe on p99 only (3.08 s, p95 not flagged, 75% app CPU) and 320,000 failed
on p95/p99 (602 ms / 1.23 s, 77% app CPU). Across the 14 graded runs of #607
the p99 of failed probes clusters near 1.0–1.5 s and near 3.1–3.4 s, which
looks like TCP retransmission timers rather than queueing. None of this
reproduces on a rig without the box's interrupt load, so each hypothesis
below is a run to make on the replica.

## How to run one

On the server box, after `install.sh` and `build.sh`:

    hypo/probe.sh <label> [NAME=VALUE ...]

It serves a fresh copy of the seed database with `STATS=1` and the given
settings, and waits. Run the load from the other machine (the same k6
command the grader uses, at 310,000 users for the 2-minute probe), press
Enter, and it prints the kernel counters that moved, the CPU split of the
box, the server loop's worst pass, commit and write hold, and the
checkpointer's worst copy. Logs stay in `hypo/out/<label>/`. Run each label
at least twice, alternating with `base`: one run of this workload is noisy
(the same code has graded anywhere from 250,000 to 290,000).

## H0: baseline, to see what fails (`probe.sh base`)

Run this first; it decides which of the rest are worth running.

| If the output shows | Then |
|---|---|
| `softnet_dropped`, `TCPBacklogDrop` or `cpu_steal` rising, `RetransSegs` in the thousands, server `maxPassMs` small | Packets are lost below the server (H1). No setting here fixes it. |
| `ListenOverflows` / `ListenDrops` above 0 | The accept queue filled during the ramp (H2). |
| `maxPassMs` or `maxCommitMs` in the hundreds or thousands | The loop itself stalled (H3, H5, H7). |
| `walMaxMs` near 400 with `walExp` above 0, or checkpointer `maxFrames` near 65,536 | Write holds and the checkpointer (H3, H5). |
| `TCPMemoryPressures` or `PruneCalled` above 0 | Socket memory (H8). |
| none of these, `cpu_idle` near 0 | Plain CPU shortage (H4, H6). |

## H1: packets dropped below the application

Nothing to set. If H0 shows drops in softirq or steal time with the server
loop healthy, the limit is the box and the work stops here.

## H2: accept queue overflow during the ramp

    probe.sh pr4 PASS_ROUNDS=4

More waits a pass reach the listener sooner when the loop is behind. Worth
running only if H0 shows `ListenOverflows`.

## H3: write holds at the WAL restart

    probe.sh hold32k WAL_HOLD_FRAMES=32768 RESTART_FRAMES=32768
    probe.sh hold200 WAL_HOLD_MAX_MS=200

The first halves how often writes are held (about 65 MB more log); the
second caps a hold at 200 ms. Compare `walMaxMs`, total `walHolds` and
`walExp` and k6's p99 with `base`.

## H4: write window

    probe.sh win3 WRITE_WIN_MS=3
    probe.sh win8 WRITE_WIN_MS=8

5 ms took the entry from 290,000 to 300,000 on the grader. Locally 10 ms
saved no more commit time than 5 ms and cost tail latency; 8 and 3 bracket it.

## H5: checkpointer priority and cadence

    probe.sh nice5  CHECKPOINT_NICE=5
    probe.sh nice0  CHECKPOINT_NICE=0
    probe.sh ck500  CHECKPOINT_MS=500

19 to 10 moved the failed 300,000 probe from p95 1.18 s / p99 1.93 s to
316 ms / 1.02 s. Watch the checkpointer's `maxFrames` (it should stay near
17,000) and the server's `walExp` (it should stay 0).

## H6: larger passes

    probe.sh batch2 BATCH_US=2000 BATCH_MIN=128

Half as many passes, each with its fixed cost (a read transaction, a ring
enter per ring), for up to 1 ms more on a request. Expected gain under 1%.

## H7: the periodic heap trim

    probe.sh notrim TRIM_MS=0

`malloc_trim(0)` runs every 15 s in the serving loop. If `base` shows a
`maxPassMs` spike every 15 s, this removes it at the cost of some memory.

## H8: socket memory

    probe.sh rcv8k RCVBUF=8192

Only if H0 shows `TCPMemoryPressures` or `PruneCalled`.

## H9: more receive buffers a ring (needs a patched runtime)

On the replica at 320,000, receives ran out of provided buffers about 29,000
times during the ramp, with up to 5,556 connections parked at once. A parked
connection's request stays in the kernel's receive queue, where it holds a
whole 4 KiB page of TCP memory, and the box's `tcp_mem` puts pressure at
29,818 pages. The count is fixed in the runtime at 1,024 a ring.

`runtime-bufs-4096.patch` raises it to 4,096 (2 KiB each, so about 30 MB
more across 5 rings). It is for an experiment only: an entry must build with
stock Nish, so a result here is a case for a runtime option, not something
to submit.

    cd "$(npm root -g)/nish" && patch -p1 < <entry>/hypo/runtime-bufs-4096.patch
    cd <entry> && ./build.sh          # then run as `bufs4k`, against `base`
    cd "$(npm root -g)/nish" && patch -R -p1 < <entry>/hypo/runtime-bufs-4096.patch
    cd <entry> && ./build.sh          # back to stock

With the patch the entry passes the 42 checks and serves 300,000 users on a
local rig at the same latency. Compare `nobufs` and `parked_peak` in the
`uring-stats` line, the peak of `TCP: mem` in `/proc/net/sockstat`, and p99.

## Not here

An overload queue that serves newest-first once the backlog is deep was
built and measured (branch `claude/happy-mccarthy-2g21qt`). Under severe CPU
shortage it cut p95 from over 1 s to about 0.3 s but left the oldest
requests waiting 8–17 s, and under moderate shortage it was no better, so it
is not proposed.
