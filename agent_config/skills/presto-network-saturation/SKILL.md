---
name: presto-network-saturation
description: >-
  Use when measuring or reasoning about network saturation for Presto, Prestissimo or Axel workers: NIC or link utilization, line rate, sub-second saturation (micro-bursts), switch (RSW) queues, ECN and packet loss, network-bound vs CPU-bound clusters, shuffle vs Warm Storage bytes, congestion on shared links (rack uplinks, fabric, backbone) and who causes it, and the CPU cost of moving shuffle data (serialization, TLS, kernel copies). Covers the topology and which resources are shared, which signal observes which queue at which time scale, detecting micro-saturation instead of inferring it from 1-minute averages, fbflow attribution, counter traps, and Strobelight CPU attribution. Trigger keywords: NIC saturation, network bound, microburst, ECN, queue watermark, incast, rx_bytes, shuffle bytes, warm storage read bytes, fbflow, millisampler, jumbo frames, TLS CPU, shuffle CPU.
---

# Measuring network saturation for Presto workers

References:
- `references/signals.md`: every key and command, by resource.
- `references/cpu-attribution.md`: the CPU cost of shuffle in Strobelight profiles.
- `references/gaps.md`: what can't be measured cleanly today, and what would fix it.
- `references/findings-2026-12.md`: measured baselines to compare against.

Placeholders used everywhere: `<env>` is the cluster name (e.g. `gtn1_batch_bgm_5`, `vll1_axel_bgm_1`); `<rg>` is its first three letters (`gtn`). Prestissimo and Axel workers are both Tupperware job `tsp_<rg>/presto/<env>.worker`.

## 1. Four questions before any number

A number is evidence only after you can say:

1. **Which physical resource**: host CPU, NIC chip, the host's link, the switch queue that feeds that link, rack uplinks, fabric, or backbone.
2. **Who shares it**: only this worker, or other services too.
3. **Which time scale**: a 1-minute (or longer) average, which shows sustained load, or a sub-second signal, which shows bursts.
4. **Which traffic and direction**: Warm Storage reads, shuffle, or other; received or sent.

Never switch resources, sharing domains, time scales or directions mid-argument. "The NIC", "the link" and "the switch port" are different statements; say which one you measured. This skill focuses on the receive direction, because that is where workers saturate (in Dec 2026, send-side p99 was 46–66% of line rate on batch).

## 2. Physical model: the receive path into a worker

Upstream to downstream:

1. **Senders**: Warm Storage (WS) storage nodes, and other workers.
2. **Fabric, shared by every service**: the sender's rack switch (RSW) → fabric switches (FSW, one per plane, 8 per pod) → spine switches (SSW) → for traffic between buildings, the regional aggregation layer → the receiver's pod.
3. **The receiver's RSW uplinks, shared by the rack**: 8 uplinks (200G each in gtn, 100G on some ftw6 racks), against about 46 hosts below. Count Presto workers per rack before assuming anything: gtn1_batch_bgm_5 has about one per rack, but an ftw6 rack had 6 from 5 clusters.
4. **RSW port → cable → NIC port: one pipe, dedicated to the host.** Over 24 h, the bytes the RSW port sends match the bytes the host receives within ±2%. Speeds: 50G on T1 Bergamo hosts (`HALFDOME_BRG_T1`, clusters `*_bgm_*`), 100G on T2 Turin (`SENTINELDOME_TUR_T2`, `*_t2trn_*`). Check the platform per cluster in Scuba `fenicstats`.
5. **NIC chip → PCIe → kernel (softirq, TCP) → process.** On Bergamo, one multi-host NIC chip serves two servers, each with its own 50G port; the other server runs other services. NIC-chip counters are therefore not worker-only.
6. **Host**: verify per cluster that each host runs exactly one Tupperware task, the worker (fenicstats `tw_stacked_task_count = 1`, or `meta tupperware.host resolve --hostname=<h>`). Only then do host counters measure the worker.

**Why the last hop saturates first, by design.** A worker pulls from hundreds of storage nodes and hundreds of workers at once (incast). Their combined instantaneous rate often exceeds the host's line rate even when the average does not. The excess waits in the RSW's egress queue for that port. Congestion control backs off on ECN marks, so loss stays near zero, and saturation shows up as queueing delay and back-pressure rather than drops.

**Where packets wait identifies the bottleneck.**
- Queue builds in the switch (ECN marks, watermark): the link is the limit.
- Packets pile up in the NIC (NIC discards, PCIe-overflow drops, pause frames sent by the host): the host's receive path is the limit.

## 3. Detecting micro-saturation

**Saturation is a queueing event, not an average.** A link is saturated whenever packets arrive faster than it drains, for however long that lasts. A 60% one-minute average is consistent with hitting line rate for hundreds of milliseconds many times per minute. So:
- Never conclude "not saturated" from averages.
- Never conclude "saturated" from an average near line rate without queue evidence.
- Apply the same rule to every averaged counter, not just link bytes. A 4-minute "busiest core 93% busy" can hide a pegged core, just as a 1-minute byte rate hides a full link.
- Measure the queue and its consequences directly, then relate them to the averages.

**Signals, by what they observe:**

| Signal | Observes | Resolution and limits | Attributable to |
|---|---|---|---|
| RSW egress queue watermark on the host's port | Peak queue occupancy since the last read. The switch tracks it continuously and clears it on read, so bursts of any length show | One peak per minute. Shows how full, not for how long. The same reading often appears in two adjacent minutes. The ceiling depends on the switch model and on other ports' use of the shared buffer | The host (dedicated port) |
| RSW port ECN marks ÷ packets | Share of packets that found that queue above the marking threshold | Per minute | The host |
| RSW port WRED drops, congestion discards | Loss at that queue | Per minute | The host |
| Millisampler (host, BPF) | Receive rate in 1 ms and 10 ms bins during one 20 s capture | One capture about every 11 minutes; the ODS key repeats the last capture's value every minute. 100 µs bins over-read | The host. Its ECN column counts marks from any hop |
| TCP RTT inflation (smoothed RTT minus minimum RTT) | Queueing delay along the path plus delay inside both hosts | Sampled flows | Not the host link alone |
| Request latency (WS reads, exchange requests) | Consequence: path, server and client queueing | Per request | Not the host link alone, until you subtract server time and client queue wait (§4) |

**Recipe** (commands in `references/signals.md`):
1. Map each worker host to its RSW and port (Scuba `fenicstats`).
2. Pull per-minute host receive bytes and the port's watermark, ECN, WRED and drop counters.
3. Clean the burst signals before counting them:
   - Watermark: divide by the switch model's ceiling, not the port's own maximum. Merge identical readings in adjacent minutes into one event, and give the event the maximum receive load over t±1 minute.
   - Millisampler: keep one value per capture. Use Scuba `microburst` (one row per capture), or drop repeated ODS values.
4. Bucket by 1-minute receive utilization. Per bucket, report the share of events with the queue ≥50% and ≥90% of the ceiling, the median ECN-marked fraction, and the share of millisampler captures whose 10 ms p95 is ≥90% of line rate. Bursts that happen in low-load buckets are the ones averages hide.
5. Attribute with a same-minute comparison across hosts: within one minute, do hosts with more of their own traffic get more ECN marks on their own port? This controls for time of day and fabric state.

**Do not use** `dyno.n_eth-bw-util-pct.1s.*` or anything built from per-second deltas of `/proc/net/dev`. NIC firmware refreshes those counters once per second (`stats-block-usecs` = 1,000,000), so a 1-second bucket sees 0, 1 or 2 refreshes: readings of 0× or 2× the true rate, topping out near 200%. The mean of the 1-second samples is just the 1-minute average.

## 4. Saturated is not the same as bottleneck

To claim the network limits the work, show all of these:

1. **The resource saturates**: queue evidence from §3 on the resource named in §1, not a 1-minute average.
2. **Work waits on it.** Per load bucket, use Scuba `warm_storage_ss_client` (reads with low client CPU): `duration_us − server_thrift_call_time_us − queue_wait_us` isolates network time. Confirm first whether `duration_us` includes `queue_wait_us`. Report `queue_wait_us` separately: the WS client's admission control (a rate limiter targeting 90% of the NIC, floor 50%) delays reads on purpose when the NIC is busy. Exchange request latency should rise too, but it includes waiting for the producer, so it only supports.
3. **The host's receive path is not the limit.** Use event counters, which catch bursts: pause frames sent by the host, `rx-out-of-buffer`, `pci-buf-overflow`, `nic-rss-squeeze`, NIC discards. Treat "busiest core % busy" as an average (§3). Use the thresholds in `HostStatsAnalyser.php` (path in `references/signals.md`).
4. **A control**: on a CPU-bound cluster (adhoc T10), latency tracks CPU, not the host's own NIC load. Its NICs differ (25G/12.5G), so compare patterns, not levels.
5. **Cause**: only an A/B test shows it, e.g. a shuffle-compression canary or a cap on scan concurrency. Without one, say "strongly supported, not proven".

Busy periods raise NIC load, CPU and storage load together. Prefer same-minute comparisons across hosts over comparisons across time.

## 5. Traffic attribution

- **Storage reads and shuffle are different traffic.** WS reads come from storage nodes across the fabric, partly cross-region through `ws.freeproxy`. They are already-compressed file data, paced by the WS client's admission control. Shuffle is worker to worker inside the cluster. Shuffle changes (compression, encoders, formats) can only touch shuffle bytes.
- **Best split: fbflow by sender job.** Sampled flow records, exported by the sender, counting wire bytes including headers.
- **Counter split, per job-minute** (WS bytes exist only at job level): shuffle payload from task counter `presto_cpp.velox.exchange_data_bytes`; WS bytes from job keys `wsclient.*`. Payload counters miss headers and WS read amplification, so they sum to roughly 84% of host bytes, not 100%.
- **Shared links**: split a link's bytes by job or oncall with fbflow. State the direction: traffic into a rack queues at the FSW port facing the RSW; traffic out of the rack queues at the RSW uplink. Presto causes congestion on a shared link only if (a) that link's queue, in that direction, shows congestion; (b) Presto is the largest contributor in congested intervals and its share rises with the signal; and (c) the signal falls when Presto's load falls.

## 6. Traps

- **Job-level ODS values**: `presto_cpp.*` and `tw.*` on the job entity are averages over tasks; `wsclient.*` there are sums.
- **Container vs host bytes**: `tw.net.rx.*` (container) counts headers once per GRO-merged packet; `dyno.network.eth0.rx_bytes` (host) counts them once per wire packet. A ~5% gap between the two is headers, not other daemons.
- **WS bytes**: `read_block.success` counts requested bytes. Wire bytes are about 1.16× that: erasure-coding reconstruction reads, plus reads rounded past the requested size.
- **Packet size**: check MSS in fbflow, not the configured MTU. In Dec 2026, hosts had MTU 5000 but 99.9% of bytes flowed in 1,500-byte packets, so headers were 6% of bytes.
- **NIC drop counters are vendor-specific**: Broadcom `system.rx-stat-discard.rate`; Mellanox `system.rx-discards-phy.rate`, which reads 0 on Broadcom.
- **Tasks move between hosts**: drop hosts whose task changed during the window before joining host and task data.
- **Timing skew**: switch and host counters are sampled at different points in the minute, so per-minute ratios spread 0.74–1.33 even on a dedicated port. Allow ±1 minute.
- **Operator stats**: `ExchangeOperator` `raw_input_data_size_bytes` is wire page bytes, but `input_data_size_bytes` is Velox `estimateFlatSize()` (buffer capacity; 0 for unloaded lazy vectors), so byte-weighted ratios from it are garbage. ExchangeOperator blocked time is not a network signal.
- **Axel**: same job naming and host signals, but its shuffle runs over Thrift (`getTaskResults`), not HTTP. Check which `presto_cpp.*` counters an Axel cluster actually reports before reusing a Prestissimo query.
- **Retention**: ODS 1-minute data about a day; Scuba `microburst` about 5 hours; Scuba `fbflow` about 5 days. Pull before analyzing.
