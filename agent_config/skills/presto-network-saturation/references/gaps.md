# What can't be measured cleanly today, and what would fix it

| Missing | Why | What would close it |
|---|---|---|
| Whether link saturation slows queries | Scan IO wait (`ioWaitWallNanos`, `storageReadWallNanos`) exists only as operator runtime stats in `di.presto_query_operator_stats_inc_archive`, summed over every host of a stage, so it can't be joined to one host's link load | Export per-task (so per-host), per-minute counters for scan IO wait, like the existing `velox.exchange_data_time_ms`. Or log per-task Velox stats with hostname and timestamps (Scuba `velox_task_stats_logs` exists; only xstream uses it) |
| Fleet-wide shuffle compression ratio | Compression is off; the ratio is known only for a few opt-in queries | A canary on a subset (`exchange_compression_codec`; the counters already exist). Or "shadow" compression: compress a small sample of pages off the critical path without sending them, and record ratio and CPU per codec |
| Per-host-minute storage bytes | `wsclient.*` bytes exist only at job level | A per-task counter of WS bytes read |
| Shuffle vs storage share of sub-second congestion | Both share the same switch queues (mostly silver) | Check DSCP per traffic type in fbflow (if they differ, per-queue watermarks separate them). Or sample `TCP_INFO` (RTT, delivery rate, retransmits) on exchange connections and export it per minute |
| Broadcast vs hash shuffle share of bytes | Not recorded per operator | A PartitionedOutput runtime stat for output kind, with bytes |
