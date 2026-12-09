# CPU cost of moving shuffle data (Strobelight)

Source: Scuba `strobelight_services`, `service_id='presto/presto'`, `event='cycles'`, `run_mode='REGULAR'`. `binary_name` is `presto_server` for Prestissimo and for most Axel deltoid jobs, `axel_server` for the rest of Axel. Continuous profiling samples only a few hosts per job per day (2–15), so pool samples by cluster class (`tw_job` regex such as `'[a-z]+[0-9]+_batch_(bgm|t2trn)_.*'`). Use `SUM(weight)`.

## Attribute by innermost recognized frame

Walk each stack from the leaf toward the root, and assign the sample to the first frame that matches an ordered list of patterns (most specific first). Example order: page checksum (`computeChecksum|folly::crc32`) → compression (`ZSTD_|LZ4_`) → TLS crypto and record layer → serializer append/flush → deserializer → allocator → kernel TCP → proxygen. The leaf itself (`stack[SIZE(stack)-1]`) is often memcpy, malloc or kernel code; it says how CPU is spent, not on whose behalf. A working classifier and its pattern list: https://artifacts.internalmeta.com/a/2395181051325623 (method: https://artifacts.internalmeta.com/a/1476433461128122).

Restrict to the right threads:
- `HTTPSrvIO*`, `HTTPSrvCpu*`: Prestissimo serving shuffle pages.
- `ExchangeIO*`, `ExchangeCPU*`: Prestissimo fetching shuffle pages.
- `Driver*`: operators, including PartitionedOutput (encode) and Exchange (decode).
- `HcWorker_*`: the Warm Storage client.

## "Any frame on the stack matches" over-counts

- **TLS.** Fizz hands decrypted data to the application by calling its read callback (`xplat/fizz/protocol/AsyncFizzBase.cpp`, `readCallback_->readBufferAvailable(std::move(data))`), and it calls the kernel on writes. So "`fizz::` anywhere" also counts HTTP/2 parsing, exchange callbacks and kernel TCP. AES patterns (`aesni`, `aes_gcm`, `EVP_*`) also match non-TLS AES-GCM on query threads (about 2% of Driver samples have broken stacks rooted at `_aesni_ctr32_ghash_6x`, probably scan-side decryption); shuffle TLS uses ChaCha20-Poly1305. In Dec 2026 the inclusive query gave 7.5% "TLS" on batch, while crypto plus record layer on shuffle threads was 3.5–5%.
- **PartitionedOutput** stacks include table-scan decode of lazy columns (`initializeInput` → `loadedVector()`); operator stats move that CPU to TableScan. Require a serializer frame to count "serialization".
- **Allocations inside serializer frames** count as serialization. On adhoc T10, about 70% of PartitionedOutput time was contention on the MmapAllocator size-class lock; fixing the allocator, not the encoder, is the lever there.
- **Name collisions**: `crc32` also matches Velox hashing (`velox::simd::crc32U64`). Spill also uses the Presto serializer: exclude `Spill|SerializedPageFile`.
- **Whole-process buckets** (TLS, kernel copies) overlap each other and include storage traffic, which is most received bytes. Don't add them, and don't call them shuffle cost.

## Related facts

- The page checksum is opt-in through a listener (`velox/serializers/PrestoSerializerSerializationUtils.h`, `if (listener) { codecMask = getCodecMarker(); }`). Prestissimo installs one (`PrestoServer.cpp` `enableChecksum()`); Axel does not.
- Shuffle compression is one setting at two layers: Prestissimo session property `exchange_compression_codec` maps to Velox query config `shuffle_compression_codec` (default `none`). When it's on, PartitionedOutput reports runtime stats `compressionInputBytes`, `compressedBytes` and `compressionSkippedBytes`.
