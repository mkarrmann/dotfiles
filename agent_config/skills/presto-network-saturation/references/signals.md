# Signals and commands, by resource

All ODS commands: `meta ods.metric query -e '<entity>' -k '<key>[,<key2>,...]' --start-time=<unix> --end-time=<unix> [-o csv|json] [--rows]`. Comma-separated keys work. ODS keeps 1-minute data for about a day, so pull it promptly. `meta ods.metric resolve` defaults to `--limit=50`: raise it, or take entity lists from query results.

Placeholders: `<env>` = cluster name (`gtn1_batch_bgm_5`); `<rg>` = its first three letters (`gtn`).

## Host (dedicated to one worker)

- Hosts of a cluster: entity `twhosts(tsp_<rg>/presto/<env>.worker)`, e.g. `twhosts(tsp_gtn/presto/gtn1_batch_bgm_5.worker)`.
- Receive and send load (1 min): `dyno.network.eth0.rx_bytes`, `dyno.network.eth0.tx_bytes` (bytes/s); line rate `dyno.network.host.limit_bps` (`-t latest`). Utilization = bytes/s × 8 ÷ limit_bps.
- Packets and MTU: `dyno.network.eth0.rx_packets`, `eth0.config.mtu`.
- CPU: `system.cpu-util-pct`, `dyno.cpu_cores_logical_total`.
- Receive path (about 4-minute cadence): `system.rx-stat-discard.rate` (Broadcom NIC drops), `system.rx-discards-phy.rate` (Mellanox; reads 0 on Broadcom), `system.pci-buf-overflow.rate`, `system.rx-out-of-buffer.rate`, `system.tx-pause-frames.rate` (pause frames sent by the host), `system.net-sirq-max` (busiest core in network softirq), `system.net-cpu-busy-max` (busiest NIC-interrupt core), `system.nic-rss-squeeze.rate`, `system.net.tcp.rxmits_per_s`, `dyno.mem_bw_util_total_percent`. Warning thresholds: `www/flib/intern/site/x/programmable_runbook/synmon/HostStatsAnalyser.php`.
- Host platform and NIC: Scuba `fenicstats` columns `model_name`, `nic_model`. One task per host: fenicstats `tw_stacked_task_count = 1`, or `meta tupperware.host resolve --hostname=<h>`.
- Busy-% counters (`net-cpu-busy-max`, `net-sirq-max`) are 4-minute averages: they can hide pegged bursts. Rule out the receive path with the event counters (pause frames, out-of-buffer, PCIe overflow, RSS squeeze, discards).

## Presto task and job counters

- Tasks: entity `tsp_<rg>/presto/<env>.worker/<task_id>`; all tasks: `regex(tsp_<rg>/presto/<env>.worker/[0-9]+$)`. Task → host: `meta tupperware.job tasks --job=tsp_<rg>/presto/<env>.worker --limit=1000 -o json`.
- Task keys: `tw.net.rx.bps`, `tw.net.rx.pps` (container network, bits/s), `presto_cpp.velox.exchange_data_bytes.sum.60` (shuffle payload received), `presto_cpp.presto_cpp.http_server_resp_bytes.sum.60` (shuffle served), `presto_cpp.presto_cpp.exchange.request.duration.p50.60` / `.p99.60` (ms; includes waiting for the producer).
- Job entity (`tsp_<rg>/presto/<env>.worker`): `presto_cpp.*` and `tw.*` values there are AVERAGES over tasks. `wsclient.*` keys exist only here and are SUMS:
  - `wsclient.blockio.read_block.success.bytes.sum.60`: WS bytes requested.
  - `wsclient.op.storage_svc_read_chunk.size.sum.60`, `wsclient.op.storage_svc_fast_read_chunk.size.sum.60`, `wsclient.op.read_block.size.sum.60` (cross-region via freeproxy): chunk-level bytes, close to wire bytes.
  - `wsclient.blockio.read.reconstructions*`: erasure-coding reconstruction reads.
  - `wsclient.blockio.admission_control.rx.current_rate_bytes_per_sec.avg.60`: the WS client's read rate limiter (targets 90% of the NIC, floor 50%).
- Per-request WS reads: Scuba `warm_storage_ss_client`, filter `client_tw_job='tsp_<rg>/presto/<env>.worker'`, `op_name IN ('STORAGE_SVC_FAST_READ_CHUNK','STORAGE_SVC_READ_CHUNK')`. Columns: `net_util`, `cpu_util` (the client's own samplers), `duration_us`, `server_thrift_call_time_us`, `queue_wait_us`, `io_size`, `is_reconstruction`, `result`.
- Operator stats (Hive `di.presto_query_operator_stats_inc_archive`, partitioned `ds`, `ts`): `operator_type`, `raw_input_data_size_bytes` (ExchangeOperator: wire page bytes), `output_data_size_bytes` (PartitionedOutput: serialized bytes), `in_region_bytes_read`, `x_region_bytes_read`, `runtime_stats` JSON (keys prefixed `<Operator>.<planNodeId>.`, e.g. `ioWaitWallNanos`, `storageReadWallNanos`, `shuffleCompressionKind`, `compressedBytes`). Extract with `REGEXP_EXTRACT(runtime_stats, '\.compressedBytes"[^}]*"sum" : (\d+)', 1)`.

## Switch port facing the host (dedicated queue, shared buffer)

- Host → RSW and port: Scuba `fenicstats`, filter `tw_handle = 'tsp_<rg>/presto/<env>.worker'`, columns `rack_switch_name` (strip `.tfbnw.net` for ODS), `rack_switch_interface`, `rack_switch_model`, `parent_asset_tag` (shared-NIC siblings share it). Its RSW counter columns are 5-minute and often null: take counters from ODS.
- ODS entity: the switch name, e.g. `rsw005.p108.f01.gtn3`. Keys:
  - `fboss.agent.<port>.out_bytes.sum.60` (bytes per 60 s), `out_unicast_pkts`, `out_ecn_counter`, `wred_dropped_packets`, `out_congestion_discards`, `out_discards`, `out_pause_frames`.
  - `fboss.agent.buffer_watermark_ucast.<port>.queue2.silver.p100.60` and `queue1.bronze` (worker traffic is mostly silver). Observed per-queue ceilings: 16.6 MB on DCS-7060DX4 and Wedge400, 6.14 MB on Wedge400C (inferred from identical peaks across ports, not read from config). The same reading often appears in two adjacent minutes: merge before counting.
  - `fboss.agent.port.<port>.speed`, `fboss.agent.<port>.up`; switch-wide buffer `fboss.agent.buffer_watermark_device.p100.60`.
  - Query only the host's port keys (comma-separated `-k`). A regex over all ports is large (one switch's watermark keys: ~0.7 MB per hour of JSON), so write it to a file: `meta ods.category query -e <switch> -k 'fboss\.agent\.eth[0-9]+/.*\.out_ecn_counter\.sum\.60' --key-regex --hours=24 --output=json > out.json`.

## Millisampler (host, sub-second)

- ODS host key `tcpeventd.millisampler.eth0.rxbyt_s.p95`: p95 of 10 ms bins over one 20 s capture (bytes/s). A new capture lands about every 11 minutes, and the key repeats the last capture's value every minute: keep one value per capture.
- Scuba `microburst` (about 5 h retention), filter `shost`: one row per capture and `sampling_frequency` (10 kHz / 1 kHz / 100 Hz). Rate = `ingress_bytes_p95 × sampling_frequency`. 100 µs bins read above line rate (packet batching): use 1 ms and 10 ms. `ingress_ecn_mark_rate_permill` is parts per million despite its name, and is valid only in 10 kHz rows (it overflows otherwise).
- Raw bins (about a week, on host): Network Debug UI (`bunnylol netdebug <host>`), Synchronized Millisampler.

## Shared links

- RSW uplinks: `meta fim.circuits fbnet --devices=<rsw> --view=detail` (desired circuits = uplinks). On an FSW or SSW add `--limit=500` to get both ends of each link (roles `RACK`, `FAB_SSW_SRVPOD`). Type F switches (`rsw*.pNNN.mNNN.*`) use logical port names: take the highest-speed ports.
- Direction: traffic into a rack queues at the FSW port facing the RSW; traffic out queues at the RSW uplink port.
- Drained links shrink capacity: `meta ticketing.ticket.drain status --device=<dev>`; port `.up`.
- Backbone: entity `metroid(device_site=<site>,circuit_role=EB_REGIONAL)` key `FBNet:interface.output_util`; per-class `*_congestion_drops_bps`; loss `netnorad(scope=global,dest_metro=<site>)` key `loss.avg`. Howto: wiki `PENetworkDataCenter/PE_Network_DC_Topology/Howto/Investigate_Congestion_and_Packet_Loss_Howto`.
- Presto cross-region bytes: M360 ME11283214; on the backbone they count against Warm Storage's entitlement (`warmstorage_clientproxy`).

## fbflow (who sends the bytes)

- Scuba `fbflow` (about 5 days), Hive `infrastructure.scuba_fbflow` (about 30 days). Records are exported by the SENDER only: filter `dhost` or `dstTwJobHandle` for traffic into a host or job. Metric: `-a sumratemin -c bps` (average bits/s). Bytes are L2 including headers.
- Into a worker job by sender: `meta scuba.dataset query -d fbflow -a sumratemin -c bps -w '[{"column":"dstTwJobHandle","op":"eq","values":["tsp_gtn/presto/gtn1_batch_bgm_5.worker"]}]' -g srcTwJobHandle`.
- Into a rack: `drack=<dc>.0001.<pod>.<rsw index>` and `interrack=1`; out of a rack: `srack=...` and `interrack=1`. Group by `dst_task_handler`/`src_task_handler` or `dst_oncall`/`src_oncall`.
- Other useful fields: `scope` (intra-rack up to inter-region), `interdc`, `interprefixregion`, `dscp`, `ecn`, `is_retransmit`, `srtt`, `mss`, `tls_version`, `sport`.

## Strobelight (CPU)

See `cpu-attribution.md` for how to classify samples. Query basics:
- Scuba `strobelight_services`, filter `event='cycles' AND run_mode='REGULAR' AND binary_name='presto_server'` plus a `tw_job` regex such as `'[a-z]+[0-9]+_batch_(bgm|t2trn)_.*'`. Use `SUM(weight)`.
- Flag pattern for cheap aggregates: `IF(SIZE(REGEXP_FILTER_ARRAY(stack, '.*<re>.*')) > 0, 1, 0)`. Seven days of batch ran unsampled in about 30 s. These flags are inclusive ("anywhere on the stack"): use them only for frames that call nothing interesting, and do innermost-frame attribution offline.
- Uniform subsample: `timestamp_ns % 10 = 0`. Pull stacks with `meta scuba.dataset sql --output=json` and classify locally.
