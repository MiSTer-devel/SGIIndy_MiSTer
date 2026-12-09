# Main memory on SDRAM: what it would buy (measured, not built)

**Question (2026-12-09):** would main memory on a MiSTer SDRAM module, with
the frame buffer left in DDR3, make the machine faster? **Answer: 1–3 % on
CPU-bound work, ~6–10 % at best on fork-heavy work. Not worth an SDRAM
controller.**

## Why the split would be main memory on SDRAM

The display's scan-out needs several hundred MB/s, more than a 16-bit SDRAM
module delivers, so the frame buffer has to stay in DDR3. The CPU's traffic is
short line fills where latency matters, which is where SDRAM is good.

## What the counters say

No fit was needed. The beacon's performance words (21–39, 47–48;
[mister-integration.md](../reference/mister-integration.md#the-debug-beacon))
already count every main-memory read that reaches DDR3 after the L1 and the
128 KB L2, and its latency. The numbers are from the perfprobe runs of builds
57–59 on the board at .143 (`tests/out/hw/perf-b5x/perf.log`, local only).
Nothing on the memory path has changed since build 59.

| | |
|---|---|
| a RAM read, from the bridge taking it to its first word | 10.7–11.5 clocks |
| the same with no display words ahead of it (the bridge's own floor) | 9.3–9.7 clocks |
| the display's share of that | ~1.3 clocks |
| reads that reach DDR3, bzip2 (L2 misses) | ~217 k/s |

The CPU blocks on every read, so each clock removed from a read's latency is a
clock of wall time. What SDRAM could remove per read:

* **First word.** At 150 MHz (3x the core clock) with CL3, ACT + READ + four
  16-bit beats for the first 64-bit word is ~11 SDRAM clocks, about 4 core
  clocks, ~5 with the controller's registers. That is 4–6 clocks better than
  today's 9.5 + 1.3.
* **The rest of the line is slower.** Each further 64-bit word takes 1.33 core
  clocks instead of 1. A fill completes on its last word, so a 4-word line
  gives back ~1 clock, and a 12-word instruction burst ~4.
* **Writes are a wash.** Write bandwidth is ~5 MB/s even in bzip2. A posted
  write FIFO would hide SDRAM's slower line write, as the bridge hides
  DDR3's.

So the realistic saving is **~4 clocks per read**. 6 is optimistic. The
ceiling, every read free, is the whole 10.8.

| workload (build 59) | timed run | ceiling | 6 clocks/read | **4 clocks/read** |
|---|---:|---:|---:|---:|
| bzip2 -9 /unix | 75.2 s | 6 % | 3 % | **2 %** |
| perl loop | 11.4 s | 4 % | 2 % | **1 %** |
| `ls -lR` into the Console | 4.7 s | 8 % | 4 % | **3 %** |
| 60 x `/bin/ls` | 3.0 s | 17 % | 10 % | **6 %** |

The fork row is an overestimate: its counter window (28 s) also holds the
reads of the idle tail after the timed 3 s. The xterm and xdpyinfo windows
are mostly background X activity and are left out.

## Why it is small

The L2 already answers 84 % of instruction fills and about half of data fills
on chip. A fill that hits the L2 never touches DDR3, and those fills are most
of the fill time: fills are 5–13 % of wall time in these windows, and DDR3
read latency is a third of that. The rest of a fill is the core's own clocks,
which SDRAM does not touch.

## What it would cost

An SDRAM controller (refresh, byte masks, 4- and 12-word bursts, `ram_arb`'s
ordering), a few hundred to ~1,000 ALMs. DDR3 would still be needed as a
fallback for boards without a module, which costs more ALMs. A 32 MB module
would cap the machine at 32 MB. The HPS-side tools that read guest RAM
(`guestmem.py`, `irisbench_results.py`, the crash-dump recipe) would go blind.
Some 128 MB modules are two chips and need their own handling.

## Where the clocks are instead

The core's side of a fill (~7 clocks even on an L2 hit,
[cache-fill-latency.md](cache-fill-latency.md)) and TLB walks are each worth
more than everything SDRAM could save.
