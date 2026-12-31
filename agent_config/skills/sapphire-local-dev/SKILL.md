---
name: sapphire-local-dev
description: >-
  Run a Sapphire (Presto-on-Spark) Java or Velox query yourself, agents included, and read its result. `sapphire-local` submits it as a Chronos job under a data project (`sapphire-submit.sh -x -a`), which is the only way an agent session can run the Sapphire driver. Covers checking the data project's table access first, cross-namespace reads and writes, pinning production or your own packages, Java vs Velox A/B, reading the result from Chronos, waiting without polling, session properties, per-operator stats, and debugging Java-vs-Velox mismatches. Use for ad-hoc Sapphire queries, verifier repros, replays of production Sapphire writes, and testing a custom presto.spark / presto_on_spark_cpp build.
allowed-tools: Bash
---

# Running Sapphire queries

## Overview

`sapphire-local` (next to this file) wraps `fbcode/fb_sapphire_cpp/scripts/sapphire-submit.sh`. By default it submits the query with `-x`: the script uploads the SQL to Manifold and registers a one-off Chronos job whose driver runs **as a data project**, not as you. Executors run on the regional `dw-<region>-spark` cluster either way.

**Agents must use this default.** When the driver runs in an agent session, Warm Storage refuses the expirations it sets on its temp directories (`AI agents are not allowed to set expiration times on directories`, `WSE_SECURITY_AUTHORIZATION_CHECK_DENY`). Never strip agent environment variables or otherwise hide the agent identity to get past that. `--devvm-driver` (the driver on this machine, as you) is for a person in a normal terminal who wants to attach a debugger or canary a config change locally.

Verified 2026-12-31 from an agent session (Velox and Java, production and custom packages, a scratch CTAS read back by the agent): see [the test runs](#verified-2026-12-31).

## TL;DR

```bash
S=<this skill's directory>/sapphire-local
$S access -a sapphire_velox ad_metrics.my_test_input          # every input; must exit 0
$S velox -a sapphire_velox -n ad_metrics -f /abs/q.sql        # prints x<instance id>; returns at once
$S extract x<instance id>                      # after it finishes: Rows block, query id, errors
```

Run it from inside an fbsource checkout (or have one at `~/fbsource`, `~/checkout*/fbsource` or `/data/users/<you>/fbsource`). Submitting takes about a minute; the job takes 5–10 min for a small query. Wait for it as below, never with a sleep loop.

### Where the script is

Metamate's skill catalog does not carry the script, only this file. Use, in order:

1. the `sapphire-local` next to this file, if there is one;
2. `~/dotfiles/agent_config/skills/sapphire-local-dev/sapphire-local` on Matt's devservers (CCO, FTW);
3. on a fresh container, `sapphire-submit.sh` directly, from `fbcode/` of an fbsource checkout:

```bash
cd <fbsource>/fbcode && bash fb_sapphire_cpp/scripts/sapphire-submit.sh --spark3 -x \
  -a test_sapphire_velox --security-group chronos_secgrp_test_sapphire_velox --oncall presto_batch \
  -n <ns> -f /abs/q.sql -j stable_cpp_fb34 -m NATIVE_EXECUTION_SPARK3_PROD -g SAPPHIRE_VELOX_SPARK3 \
  -s spill_enabled=true -s join_spill_enabled=true
```

   It prints `Launched chronos job instance: ...?q=x<id>`. When it finishes, `meta chronos.job describe --instance-id=<id> --show-children --output=json` names the driver instance (the first child, or `<id>` itself if there is none), and `meta chronos.job logs --instance-id=<driver> --type=stdout --no-limit` holds the `Rows:` block and `Query id:`. In a container, `whoami` is not your unixname, so the script uploads the SQL to `sapphire_velox_test_queries/tree/<container user>_tests`; that works only if that folder exists, so prefer copying the script from a devserver.

## Quick reference

| Task | Command |
| --- | --- |
| Velox, production package (worker bundled) | `sapphire-local velox -n <ns> -f <sql>` |
| Velox, pinned production release | `sapphire-local velox -n <ns> -f <sql> -j 1508` |
| Velox, your own Java + C++ builds | `sapphire-local velox -n <ns> -f <sql> -j <java> -c <cpp>` |
| Java | `sapphire-local java -n <ns> -f <sql>` |
| Both (Java, then Velox) | `sapphire-local ab -n <ns> -f <sql>` |
| Check table access of the run-as data project | `sapphire-local access -a <dp> ns.t1 ns.t2 +ns.out` |
| Result of a Chronos run | `sapphire-local extract x<id>` |
| Extra `sapphire-submit.sh` args | `sapphire-local velox ... -- -s hash_partition_count=64 -t max_split_size=64MB -e spark.foo=bar` |
| Print the command only | add `--dry-run` |

## Who runs the query: the data project

The Chronos job runs as `-a <data project>` (default `test_sapphire_velox`, secure group `chronos_secgrp_<dp>`, billing oncall `presto_batch`). **That data project, not you, reads the inputs and writes any output**, and its grants differ from yours. For example, on 2026-12-31 `test_sapphire_velox` could read `di.presto_query_statistics`, `instagram.dim_ig_users` and `ad_metrics.test_mkarrmann_*` but not `di.data_warehouse_query_log`, which Matt can.

- **Run `sapphire-local access -a <dp> <every input> [+<existing output>]` first, and submit only if it exits 0.** It checks two separate things, and both must pass:
  - **ACL:** table permissions (`meta dwpermission.hive check`).
  - **PRIVACY:** the Policy Zones data universe (XSU). `dwpermission` and `accessmate check-access` both say yes to tables this check refuses, so never rely on them alone.
- **`test_sapphire_velox` is `XSU_NONE`: it may only read tables labelled `NONE` (no user data).** Anything else fails with `Policy Zones failure: this access violates the XSU policy`.
- **For Matt's own test tables, use `-a sapphire_velox`.** Tables a person makes under their own login have no label (`UNKNOWN`), and a table gets its label from the data project that created it, so `test_sapphire_velox` is refused on them whatever they contain. `sapphire_velox` is `XSU_ALL`, which may read any universe. Matt approved it for his test runs on 2026-12-31. Limits:
  - Use it to read his test inputs and write new, uniquely named scratch tables. For anything else (replaying a production pipeline on production inputs, writing an existing table), ask him first.
  - It is not a super-user: table permissions still apply, and `access` can still say `DENIED`.
  - Tables it creates are labelled `XSU_ALL`, so `test_sapphire_velox` can't read them. Keep a chain of steps on one data project.
- **`access` covers tables only.** A query that loads files (e.g. an `FB_ASSIGN_TOP_K_CLUSTERS` codec on Manifold) also needs the data project on the bucket's `read` list: look for `DATA_PROJECT:<dp>` in `meta hipster.acl access --type=MANIFOLD --name=<namespace>/<bucket> --output=json` (namespace from `meta manifold.bucket describe`). If it is missing, the person asks a bucket maintainer for it; don't copy the file elsewhere. Try a 10-row query before the real one.
- **On a privacy denial, stop and tell the person.** Name the input table and the two universes. Don't retry, don't try further data projects, and don't change a label on your own.
- `meta pz-offline.flow inspect --fb-trace-id <id from the error>` can show the *output* table with `ubac_check_result` 22. That means "table doesn't exist yet" and is allowed. For the table that was refused, look at `active_xsu_violations` in `meta pz-offline.asset inspect-xsu --asset-xid asset://hive.table/<ns>/<input>`.
- To use another data project you are a member of, pass `-a <dp>` (and `--security-group` if its secure group is not `chronos_secgrp_<dp>`). Check membership with `meta amp.acl check-access --type=DATA_PROJECT --name=<dp> --action=users`.
- **Never pick `hive` or `presto` on your own.** They are warehouse super-users: they read tables the person cannot, and the privacy check skips them entirely; ask the person before using one for a run, and say why.
- A table the data project cannot read is a gap to report, not a reason to switch identities silently.

## Namespaces: reads and writes

Sapphire refuses cross-namespace queries: `Cross namespace queries are not allowed in this cluster. The query namespace is X, but the table namespace is Y`.

- **Write only into the job's namespace** (`-n`). A CTAS into `ad_metrics.t` needs `-n ad_metrics`.
- **Read other namespaces with link names**: `FROM "presto_query_statistics:di"`, not `FROM di.presto_query_statistics`. With a plain qualified name, Global Tetris Routing fails first with `GTR_TABLE_NOT_FOUND` (it looks the table up in the job's namespace); turning routing off (`-e wrapper.gtr.force.enabled=false`) only reaches the cross-namespace error.
- Scratch tables: `CREATE TABLE <ns>.tmp_<you>_<name> WITH (retention_days = 1, oncall = '<oncall>') AS ...`, with a unique name. `access_restriction = 'owners_only'` works; see the verified runs for who can read it back.

## Waiting and reading the result

`sapphire-local` returns as soon as Chronos accepts the job and prints `x<instance id>`. To be woken when it finishes, watch its state (see the `waiting-without-polling` skill), from the machine that will stay in the session:

```bash
meta signals.subscription create --name=sapphire-<id> --deliver-to=session:$AGENTCLOUD_SESSION_ID \
  --watch='chronos.job describe' --columns=state -- --instance-id=<id>
```

Then `sapphire-local extract x<id>`. It finds the instance that ran the driver (a child instance when Global Tetris Routing is on; the instance itself when it is off), downloads its stdout and stderr to `/tmp/sapphire_local_x<id>.*`, and prints:

- the last `Rows: N` block (all N rows; a CTAS prints the written row count),
- the Presto-on-Spark query id (`YYYYMMDD_HHMMSS_00000_xxxxx`), for `presto_queries`, operator stats and Spark Scuba,
- a failure reason: from the instance message for failures before the driver starts (e.g. `GTR_TABLE_NOT_FOUND`), else from the driver's stderr.

Results print one bracketed, comma-separated line per row:

```
Rows: 3
[b1_feed, 35180]
[b2_carousel_photo, 51789]
[b3_carousel_video, 3855]
```

For a CTAS, read the table afterwards with `presto` or `meta presto.query execute`.

## Packages

- **Velox default:** `-j stable_cpp_fb34` in `NATIVE_EXECUTION_SPARK3_PROD` mode, which runs the C++ worker that ships inside the `presto.spark` package, as production does. Production's hourly jobs report their version in Scuba `spark_app_metrics.sapphire_version` (e.g. `presto.spark:1508`); pass it as `-j 1508` to match.
- **Your own C++ build:** `-c <presto.presto_on_spark_cpp hash>` switches to `NATIVE_EXECUTION_SPARK3_DEV_TEST` with that worker. Pair it with the Java release it was built against (e.g. `-j 1508 -c <edge289 cpp>`). `presto_on_spark_cpp` ephemerals expire after about two weeks; `fbpkg versions presto.presto_on_spark_cpp | head` shows live ones. The old `-c prestissimo-deployed` tag no longer exists.
- **Java default:** `-j stable_fb34`. Use a `*_fb34` or `*-spark3` package; a Spark 2 build fails with `NoSuchMethodError: scala.collection.mutable.WrappedArray`.
- Pin exact hashes for comparisons: tags move.
- `sapphire-submit.sh` forces `spark.driver.memory=15g` after your flags. For a bigger driver, use a patched copy of the script (e.g. `~/scratch/smvs/full/sapphire-submit.patched.sh`); it supports `-x` too.

### Recipe: stock `presto.spark` + your Java patch (ephemeral fbpkg)

Used successfully 2026-10 for planner A/Bs on Sapphire Velox. Building a new directory needs the user's OK, per the new-environment rule. Remove it afterwards.

1. **Pick the stock pair you'll compare against, and pin it.** For example Java `presto.spark:3c9705239b9d46c4a780b79c8077bdac` with C++ `presto.presto_on_spark_cpp:1931c6d0e6f845a5badf36c52684c798`.
   - Tags such as `cpp-latest-sanity-passed-spark3` move, and once pointed at someone's personal Java build. Pin exact hashes.
   - Fetch the stock package (`fbpkg fetch presto.spark:<hash> -d <dir>`) and read the version its `launcher.jar` reports (e.g. `0.301-edge140-SNAPSHOT`).
2. **Export the source without touching any working copy.**
   - Run `sl archive -r <base rev> -I fbcode/github/presto-trunk -I fbcode/github/presto-facebook-trunk <dir>/src`, then `patch -p1` your diff.
   - Use your stack's base revision, i.e. roughly the stock build's.
3. **Stamp the stock version** so the launcher matches:
   - `mvn versions:set -DnewVersion=<ver> -DprocessAllModules=true -DgenerateBackupPoms=false` in both trees;
   - set `<dep.presto.version>` in `presto-facebook-trunk/pom.xml`.
4. **Build with JDK 17 and its own Maven repo** (`-Dmaven.repo.local=<dir>/m2`). Otherwise installing `<ver>` into `~/.m2` clobbers any other session's build of the same version.
   - `presto-trunk`: `mvn clean install -pl '!presto-docs'`.
   - `presto-facebook-trunk`: `mvn clean install -nsu -pl presto-facebook-spark-package -am`.
   - Flags for both: `-DskipTests -DskipUI -Dair.check.skip-all -Dspark-version=3 -Dlicense.report.skip=true -Dout-of-tree-build=true -Dout-of-tree-build-root=<dir>/oot/<repo> -s fbcode/javafoundations/mvn/src/main/resources/settings.xml -T 16`.
   - `MAVEN_OPTS="-Xms16g -Xmx16g -XX:+UseG1GC -Djava.net.preferIPv6Addresses=true -Dmaven.gitcommitid.skip=true"`.
5. **Assemble and publish the fbpkg.** Lay out a directory as `<pkg>/sapphire/{launcher.jar,lib,plugin}`, taken from your build (`presto-facebook-spark-package`'s output dir). Add `sapphire_cpp`, `bin` and `cron` from the fetched stock package. Then add `<pkg>/materialized_configs/presto.spark.fbpkg.materialized_JSON`:
   ```json
   {"paths": ["<pkg>/sapphire/bin", "<pkg>/sapphire/lib", "<pkg>/sapphire/cron", "<pkg>/sapphire/plugin", "<pkg>/sapphire/sapphire_cpp", "<pkg>/sapphire/launcher.jar"],
    "path_mapping": {"<pkg>/sapphire/bin": "bin", "<pkg>/sapphire/lib": "lib", "...": "same for each path"}}
   ```
   Publish from inside `<pkg>` with `fbpkg build presto.spark --configerator-path <pkg> -E --expire 7d --yes --json -m "<what this is>"`. The new hash is in the JSON output (`[0]["uuid"]`). An "unable to determine VCS type" warning is harmless.

   A complete, working script is in `build-presto-spark-with-patch.example.sh` next to this file (a copy of the 2026-10-30 run). It builds stock plus one planner patch in about 30 minutes of wall time and uses about 86 GiB of disk. `oot/` and `m2/` dominate that; delete them when done.

   **Caveat:** the stock Java package is a release build (`v0.301-edge140-spark3`), not trunk at your base revision. A trunk build plus your patch differs from stock in other classes too; the 2026-10-30 build had 48 differing jars, including planner classes. For a clean single-patch A/B, build the same recipe **without** the patch as the baseline (about 25 minutes), rather than comparing against stock.
6. **Fetch it back and verify** (see the `verify-fbpkg-by-fetch-back` memory). Check:
   - the native parts are byte-identical to stock;
   - `launcher.jar` reports `<ver>`;
   - the jar holding your changed class differs from stock (`javap -c` shows the change);
   - the rest of `lib/` matches your build.
7. **Run** with `sapphire-local velox -n <ns> -f <sql> -j <your hash> -c <stock cpp hash>`. Keep the same `-c` as the baseline arm, so only Java differs.

Comparing deployed vs your build is how you decide "file a new Velox bug" vs "an existing fix just needs deploying."

## Java vs Velox A/B

`sapphire-local ab -n <ns> -f <sql>` submits the query on Java, then on Velox, and prints both instance ids. `extract` each when it finishes and compare the `Rows` blocks. This is the canonical way to reproduce a Sapphire verifier `ROW_COUNT_MISMATCH`.

## What it touches (safety)

- **Reads** the input tables as the data project.
- **EXPLAIN** on a production Presto coordinator (planning only).
- **Writes** TTL'd temp directories (Cosco shuffle, broadcast, spill) under the job's own identity, and the query text to `sapphire_velox_test_queries/tree/<you>_tests/` (3-day TTL).
- Writes a table only if **your SQL** is a CTAS or DML. Keep those to uniquely named scratch tables with a short `retention_days`; never write production tables this way.

Runs are independent Chronos jobs, so several can run at once (e.g. a determinism check). History-based tuning sizes executor containers from earlier runs with the same app name; give a run whose memory needs differ its own with `-- -e spark.app.name.override=<name>`.

## Session properties: system (`-s`) vs catalog (`-t`)

`sapphire-submit.sh` (and so `sapphire-local`) builds the launcher's JSON config, which keeps two separate maps: `sessionProperties` (system) and `catalogSessionProperties` (catalog → properties). See `PrestoFacebookSparkPipelineConfiguration.java`.

- **`-s name=value` always goes into `sessionProperties`.** A catalog-prefixed name like `-s prism_batch.order_based_execution_enabled=true` is validated as a *system* property. The query fails at startup with `Unknown session property prism_batch.order_based_execution_enabled`, raised from `SessionPropertyManager.validateSystemSessionProperty` ← `Session.beginTransactionId`.
- **Connector (Hive/Prism) properties need `-t name=value`, without a catalog prefix.** The script puts them under `catalogSessionProperties.prism_batch` (`sapphire-submit.sh:69`, `:375-388`). Check the submit log's `"catalogSessionProperties"` line to confirm.
- **Only `prism_batch` works.** The launcher deliberately drops every `prism.*` catalog property and logs only "Skipping following prism connector session properties" (`PrestoFacebookSparkPipeline.filterCatalogSessionProperties`, `:527-548`). Interactive Presto lists both `prism.` and `prism_batch.` variants, which makes this easy to miss.
- **Example:** order-based execution, so the planner sees a `sorted_by` table as sorted and can pick a merge join: `-s prefer_merge_join_for_sorted_inputs=true -t order_based_execution_enabled=true`.

## Where per-operator / per-driver stats live

`di.presto_on_spark_query_statistics` has only query-level totals: CPU, BCU, peak memory, shuffle bytes, Spark app id. Its `presto_spark_execution_info_json` holds only physical resource settings. For anything finer:

- **Operator stats:** Hive `di.presto_query_operator_stats_inc_archive`, about 1–2 h lag, `ds` = PT date. Use it instead of `di.presto_query_operator_stats`, which lags about 19 h.
  - One row per (stage, pipeline, operator), with `total_drivers` summed over tasks, `input_positions`, and `runtime_stats` JSON.
  - Strip the literal `\n` before parsing `runtime_stats`.
  - Keys are prefixed with the plan node id, e.g. `FilterProject.5.driverCpuTimeNanos` {sum, count, max}. Its count is the number of drivers and its max is the busiest driver.
  - Custom Velox runtime stats appear here too, e.g. `FilterProject.5.vectorSearchCandidatesExamined`, whose count is the number of UDF calls.
  - This is native Velox CPU.
- **Stage stats:** `di.presto_query_stage_stats_inc_archive`: `tasks`, `total_cpu_time_ms`, and a per-task `cpu_distribution` (p25…max).
- **Busy threads per task** = stage native CPU ÷ the sum of Spark task run time. Take the run times from Scuba `spark_stage_metrics` (`app_id`, `executor_run_time_ms`, submission and completion times; real-time). Spark stage ids count from the leaves while Presto fragment ids count from the root, so match them by `num_tasks`.
- **Spark's `executor_cpu_time_ms` excludes Velox CPU.** The native worker is a separate C++ process, so that number is mostly JVM warm-up. Don't use it as a parallelism measure.
- **Driver log:** in the instance `sapphire-local extract` names (`driver: x<id>`). With Global Tetris Routing off that is the submitted instance itself, not a `_launcher_child`.

## Cluster placement

The Chronos driver host is in FTW (`create-chronos-job.py` sets that affinity). Executors go to the cluster Global Tetris Routing or the namespace picks. To pin it, pass `-- -e spark.fb.only.wrapper.cluster=dw-<dc>-spark -e wrapper.gtr.force.enabled=false` (the driver log then says `Overriding spark_cluster to dw-<dc>-spark`). Check executor hosts in Scuba `spark_task_metrics`.

## Debugging Java-vs-Velox row-count mismatches (methodology)

This skill's main use is reproducing/root-causing verifier mismatches. The bisection that worked:

1. **Decompose `UNION ALL` branches** into per-branch `count(*)` (tag each branch, `GROUP BY`) → which branch/source table carries the gap. (A matching branch exonerates its shared logic — regex, `NOT IN`, struct access.)
2. **Predicate funnel** — cumulative `count_if(p1 AND … AND pk)` columns → the first column where Java≠Velox names the culprit predicate. `count_if` is the **projection** path.
3. **Projection vs filter** — compare `count_if(<pred>)` against `count(*) … WHERE <pred>` over the same scan in one run. A gap here = a **filter-path** bug (filter pushdown / adaptive filtering), which `count_if` bypasses. This is a high-yield check — Velox filter-path bugs won't show up in projection.
4. **Determinism** — run the divergent query 2× (or concurrently). **Different counts on identical data ⇒ a Velox race/instability**, not a logic difference. (Seen: a filter-path count that varied run-to-run.)
5. **Isolate `NOT IN`** — compare `NOT IN` vs `NOT EXISTS` and check probe/set NULL counts; equal ⇒ not a NULL-aware-anti-join issue.
6. **Pin the data** — `c0_scan` (raw partition `count(*)`) stable across runs/engines confirms it's an engine bug, not source drift. Watch for `inc_archive`-style tables that may drift.

## Common issues

| Symptom | Cause and fix |
| --- | --- |
| `AI agents are not allowed to set expiration times on directories` | The driver ran in an agent session (`--devvm-driver` or a bare `sapphire-submit.sh` without `-x`). Use the Chronos default. Do not strip agent environment variables. |
| `GTR_TABLE_NOT_FOUND ... databaseName='<job ns>'` | An input named `ns.table` in another namespace. Use its link name `"table:ns"`. |
| `Cross namespace queries are not allowed in this cluster` | Read other namespaces by link name; write only into `-n`. |
| `Policy Zones failure: this access violates the XSU policy` (`DIPS_Error_Code: XSU`) | The data project's universe doesn't allow an input. See [Who runs the query](#who-runs-the-query-the-data-project); stop and tell the person. |
| `[403] Unauthorized -- Denied permission for read requests ... Bucket=[...]` | The data project can't read a Manifold file the query loads. `access` doesn't check this; see [Who runs the query](#who-runs-the-query-the-data-project). |
| `AccessDenied` / `PERMISSION_DENIED` for a table | The data project lacks the grant. `sapphire-local access` shows which tables; report the gap or ask the person about another data project. |
| `Error resolving flagfile //mode/opt` | `sapphire-submit.sh -x` was run outside `fbcode/`. `sapphire-local` runs it from there. |
| Query text uploaded under the wrong `<name>_tests` folder | `whoami` is not your unixname (containers). Set `SAPPHIRE_MANIFOLD_USER=<unixname>`. |
| `unable to fetch tempfs tier` | `-l` (local mode). Not supported; `sapphire-local` refuses it. |
| `mismatched input ';'` | Trailing semicolon in the SQL. |
| `INVALID_FBPKG: presto.spark:X not found` | Wrong `-j`; `fbpkg versions presto.spark \| head` shows recent ones. |
| `invalid fbpkg failures exceeded threshold of 50` on executors | The `-c` package expired or does not exist. |
| `Unsupported FSST compression type: 130` in `MaterializedOutput` | An engine failure in the package (seen 2026-12-31 on `stable_cpp_fb34`, a string `GROUP BY` shuffle), not a launch problem. Retry with another `-j`, and check the open Sapphire Velox SEVs. |
| `MessageTooLargeException: Frame size ... exceeded max size 16MB` | Post-completion stats logging; harmless. |

## Verified 2026-12-31

All from an agent session in a Metamate container, as `test_sapphire_velox`. **Every input here was labelled `XSU_NONE` or was a constant, so these runs say nothing about tables with user data or no label:**

| Run | Shape | Result |
| --- | --- | --- |
| [x43910106513188719](https://www.internalfb.com/intern/chronos/lucky/?query=43910106513188719) | Velox, `stable_cpp_fb34`, constant `SELECT` | `[1, 3]` |
| [x34902907452645240](https://www.internalfb.com/intern/chronos/lucky/?query=34902907452645240) | Velox, `stable_cpp_fb34`, `-n di` read of `di.presto_query_statistics`, `hash_partition_count=64` | `[100000]` |
| [x70931704232030956](https://www.internalfb.com/intern/chronos/lucky/?query=70931704232030956) | Java, `stable_fb34`, cluster pinned to `dw-ftw-spark` (routing off: no child instance) | `[100000]` |
| [x68679904420841155](https://www.internalfb.com/intern/chronos/lucky/?query=68679904420841155) | Velox, `-j 1508 -c 9a2d8b6…` (DEV_TEST), CTAS into `ad_metrics` | 1000 rows, read back by the agent with `presto` |
| [x19140308825998812](https://www.internalfb.com/intern/chronos/lucky/?query=19140308825998812) | Velox, `-j 1508`, `-n ad_metrics`, link-name read `"presto_query_statistics:di"`, `owners_only` CTAS | 1 row, read back by the agent (Matt is a member of the data project) |
| [x55169105544686776](https://www.internalfb.com/intern/chronos/lucky/?query=55169105544686776) | `-n ad_metrics` read of `di.presto_query_statistics` | `GTR_TABLE_NOT_FOUND` |
| [x48413706134462761](https://www.internalfb.com/intern/chronos/lucky/?query=48413706134462761) | same, routing off | `Cross namespace queries are not allowed` |
| [x39406506886974986](https://www.internalfb.com/intern/chronos/lucky/?query=39406506886974986) | `-n di` CTAS into `ad_metrics` | `Cross namespace queries are not allowed` (write) |
| [x39406506886980754](https://www.internalfb.com/intern/chronos/lucky/?query=39406506886980754) | `sapphire-local velox` itself (container, `SAPPHIRE_MANIFOLD_USER`), `stable_cpp_fb34`, `GROUP BY` over a string column | submitted and ran; failed in the engine: `Unsupported FSST compression type: 130` in `MaterializedOutput` |

As `sapphire_velox`, on Matt's unlabelled test tables that `test_sapphire_velox` had been refused:

| Run | Shape | Result |
| --- | --- | --- |
| [x43910106513261604](https://www.internalfb.com/intern/chronos/lucky/?query=43910106513261604) | read `ad_metrics.test_mkarrmann_qrt_ab_hour_planner_w` | 10 rows |
| [x59672705169213418](https://www.internalfb.com/intern/chronos/lucky/?query=59672705169213418) | read `feed.tmp_mkarrmann_x24_full_q1b_v1_copy` | 10 rows |
| [x64176304796447064](https://www.internalfb.com/intern/chronos/lucky/?query=64176304796447064) | read `ad_metrics.test_mkarrmann_qrt_ab_hour_events490`, write a scratch table | 1,000 rows, read back by the agent |
| [x43910106513269733](https://www.internalfb.com/intern/chronos/lucky/?query=43910106513269733) | the x24 table plus an `FB_ASSIGN_TOP_K_CLUSTERS` codec in Manifold bucket `presto_query_info_test` | table read passed; codec refused: `[403] Unauthorized -- Denied permission for read requests` (the bucket's ACL lacked `DATA_PROJECT:sapphire_velox`) |
| [x48413706134537265](https://www.internalfb.com/intern/chronos/lucky/?query=48413706134537265) | the same query after Matt granted `sapphire_velox` read on that bucket (2026-12-31, the grant expires) | 10 rows, 96 distinct clusters each |

An `owners_only` table written by the data project was readable by Matt because he is in `test_sapphire_velox`; for another data project, check who can read its output before relying on it.

## Diff test plan boilerplate

```
Ran on Sapphire via `sapphire-local <velox|java|ab>` (Chronos x<id>, run as <data project>, packages <-j/-c>).
SQL: <link or inline>
Presto-on-Spark query ids:
- Java:  YYYYMMDD_HHMMSS_00000_xxxxx → Rows: N [value]
- Velox: YYYYMMDD_HHMMSS_00000_xxxxx → Rows: N [value]
Result: <match / diff>.
```
