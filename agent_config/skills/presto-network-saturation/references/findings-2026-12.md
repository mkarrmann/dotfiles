# Baseline measurements, December 2026

Use these to sanity-check a new measurement, not as current truth. Windows are 24 h around 2026-12-07/08 unless noted.

## Host link (dedicated), 1-minute averages

| Cluster | NIC | Receive, % of line rate: p50 / p99 / max | Host-minutes ≥90% | Host CPU |
|---|---|---|---|---|
| gtn1_batch_bgm_5 | 50G | 66 / 95 / 100 | 14.5% | ~32% |
| ftw6_batch_bgm_12 | 50G | 61 / 95 / 98 | 8.7% | ~31% |
| gaz1_batch_t2trn_3 | 100G | 28 / 92 / 97 | 2.4% | ~29% |
| pnb5_adhoc_t10_4 (CPU-bound control) | 25G/12.5G | 25 / 66 / 88 | 0% | ~81% |

A 58-cluster sample: https://artifacts.internalmeta.com/a/1481430500771703. All 9 sampled BGM batch clusters spent ≥1% of host-minutes at ≥80% receive; 1 of 23 adhoc T10 clusters did.

## Bursts on the host's switch port (gtn1_batch_bgm_5)

- ECN marks in 96% of port-minutes; 11–12% of packets to the workers were marked.
- Every port reached its queue ceiling (16.6 MB) at least once. 43% of near-full-queue minutes had 1-minute load under 70%. Caveat: counted per minute without merging repeated watermark readings or using a ±1-minute load window, so it may be inflated; recompute with the SKILL.md §3 recipe.
- Median ECN-marked fraction by own 1-minute load: 4.1% (10–20%), 9.7% (60–70%), 17.4% (90–100%). Same-minute comparison across hosts: +1.9 points per +10% of own load (BGM); about 0 on T2 TRN.
- Millisampler 10 ms p95 ≥90% of line rate in 98% of captures when the minute averaged 90–100%, 62% at 80–90%, 20% at 70–80% (not checked for the ODS repeat-per-minute issue).
- Smoothed RTT 1.20 ms vs minimum 0.36 ms on sampled flows into workers (≈0.85 ms queueing).
- Loss 3.5e-6, except 4 downlinks that never mark ECN and carried 85% of drops (0.10–0.18% loss): rsw004.p103 eth1/12/3, rsw001.p077 eth1/2/3, rsw037.p099 eth1/18/3, rsw025.p096 eth1/16/3.

## Work waits on the link (gtn1_batch_bgm_5, reads with client CPU < 50%)

| Own NIC load | WS read p50 / p99 (ms) | Storage-server p50 (ms) | Exchange request p99 (ms) |
|---|---|---|---|
| <50% | 15 / 224 | 7.6 | 19 |
| 80–90% | 29 / 321 | 12.6 | 27 |
| ≥90% | 41 / 723 | 5.1 | 65 |

Server time rose (7.6 → 12.6 ms) and then fell (5.1 ms) across buckets; the client-side residual grew throughout (median gap 7 → 16 → 36 ms). `queue_wait_us` (the WS client's own admission-control delay) was not separated out.

Host receive path in ≥90% minutes: no host-sent pause frames, PCIe-overflow drops ≤0.0044% of packets, TCP retransmits ~1–2/s. The busiest NIC-interrupt core averaged 81–93% busy, but that is a 4-minute average and can hide pegged bursts. Evidence package: https://artifacts.internalmeta.com/a/1622648489183030.

## What the received bytes are (gtn1_batch_bgm_5, 3.86 GB/s per host)

| Part | % of host receive bytes |
|---|---|
| WS requested bytes (`read_block.success`) | 55.5 |
| WS bytes beyond the request (reconstruction 4.8, other 4.1) | 8.9 |
| Shuffle payload | 27.9 |
| TCP/IPv6/Ethernet headers | 6.1 |
| Other Presto RPCs | 0.4 |
| Host daemons | 0.02 |
| Unexplained | ~1.1 |

By sender (fbflow): 69.4% from WS hosts (storage_service 38.2, hypernode 27.4, cross-region freeproxy 3.8), 30.4% from Presto workers. ftw6 by counters: 53% WS, 36% shuffle, 11% other (headers, amplification). gaz1 T2 TRN: shuffle 48%.

## Shared links

- gtn1_batch_bgm_5 (292 racks, 1-minute counters): RSW uplink utilization peaked at ≤32% in either direction. ECN on the RSW uplinks (traffic leaving the rack) was ~58,000× lower than on the workers' host ports. Traffic entering the rack queues at the FSW ports instead; those were checked on one sample rack only (7.7e4 ECN marks/day, no discards). Presto ≈12% of traffic between gtn buildings, ≈5% of backbone traffic into gtn; aggregation-to-backbone links had zero congestion drops.
- ftw6_batch_bgm_12: 43 of 167 racks with 8×100G uplinks peaked above 50% (max 81%). On rsw031.p061.f01.ftw6 (6 Presto workers from 5 clusters, 2 of 8 uplinks out), ECN on the FSW ports into the rack tracked Presto's traffic (corr 0.73 vs 0.47 for others); Presto was 56% of bytes into the rack. One day, correlational.
- Scan scripts: https://artifacts.internalmeta.com/a/1114504964922116.

## Shuffle CPU (Strobelight, % of worker CPU)

| | Prestissimo batch | Prestissimo adhoc (interactive) | Axel (thin sample) |
|---|---|---|---|
| Encode (sending side) | 7.9 | 4.75 (mostly allocator lock contention) | 1.4 |
| Decode (receiving side) | 2.7 | 1.4 | 0.9 |
| Shuffle TLS, innermost frame | 3.5–5 | ~2.6 | not measured this way |
| Page checksum | 0.73 | 0.36 | 0 (Axel doesn't checksum) |

Shuffle compression was off fleet-wide (Velox `shuffle_compression_codec` default `none`). Opt-in ZSTD queries got 5.5–6.3× (two workloads). PrestoPage is ~1.5× (median) smaller than the deserialized Velox vectors; the saving comes from layout (16-byte string headers → 4-byte offsets, no slots for nulls, 8-byte timestamps), not compression.
