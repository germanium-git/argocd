# Resource requests and limits

Every long-running container in this repo sets CPU and memory **requests and limits**.
The values come from measured usage, by the rules below, so that a new app gets the same
treatment as the existing ones.

## Why these rules

- A **request** is what the scheduler reserves for the container on a node. Requests far below
  real usage overcommit the node, so pods share less than the scheduler thinks they have.
  - CPU can be shared, so an overcommitted pod only slows down.
  - Memory cannot be shared. Under node memory pressure the kubelet evicts the pods that use
    the most memory above their request first.
- A **memory limit** caps a leak: the container is OOM-killed instead of taking the node down.
- A **CPU limit** throttles the container even when the node is idle. A tight limit hurts
  latency and start-up, so limits here are generous. They only stop one pod from taking a whole
  node, which was the reason to add them.

## Rules

Measure over at least 7 days of normal operation, and leave out upgrades and one-off imports.

| | Rule | Floor |
|---|---|---|
| CPU request | p95 of usage (5-minute rate) | 5m |
| CPU limit | max(1.5 × observed max, 4 × request) | 250m |
| Memory request | observed max working set + 15 % | 16Mi |
| Memory limit | 1.5 × request | 64Mi |

The values are rounded up to the steps in `scripts/resource-report.py`. Adjust by hand where
the app needs it, and leave a comment in the values file saying why:

- **Bursty jobs** inside a long-running pod (ESPHome compiling firmware, Paperless OCR, n8n
  workflows): keep the request at the idle level and size the limit for the burst.
- **Heavy start-up** (stash-bot `sheets-mcp` installs its Python packages with `uv` on every
  start): the 7-day metrics miss the short start-up burst, so size the CPU limit so that start-up
  fits the startupProbe budget.
- **JVM** (XWiki): the memory limit must cover the heap (`-Xmx`) plus metaspace, threads and
  embedded Solr, about 2 GiB on top of the heap.
- **Fixed-size caches** (memcached in Loki): size the cache (`allocatedMemory`) first. Then
  request = limit = cache + 20 %.
- **Init containers and Jobs** are not covered by these rules. Leave them unset unless the
  chart copies the main container's resources.

## Checking and updating

```bash
scripts/resource-report.py                      # all containers, 7-day window
scripts/resource-report.py --namespace xwiki    # one namespace
scripts/resource-report.py --csv > usage.csv
```

The report shows the current values next to the suggested ones. Review it every few months,
and after any big change to an app. Change values only when they are clearly off: a request
below real usage, or more than about 2× above it.

## New apps

1. Deploy with an estimate from the upstream chart defaults or docs. Always set a memory request
   and limit, and a CPU request and limit.
2. After a week of normal use, run `scripts/resource-report.py --namespace <ns>` and set the
   values by the rules above.
3. For a Helm chart, find the key in the chart's `values.yaml`. It is not always `resources`:
   for example `prometheus.prometheusSpec.resources`, `singleBinary.resources` or `main.resources`.
   Render the chart (`helm template`) and check that the values reach the container.

## Out of scope

Things not deployed from this repo: the kubeadm control plane (static pods), kube-proxy,
coredns, flannel, alloy and new-address-alert.

## Capacity

The nodes are orange1 (8 cores, 8 GiB), orange2 and orange3 (8 cores, 16 GiB each). After the
December 2026 tuning, about 4 of 24 cores and about 20 of 39 GiB were requested in total. Watch
the per-node sums:

```bash
kubectl describe nodes | grep -A8 "Allocated resources"
```

Keep memory requests under about 80 % per node, so that a node can still take over pods when
another one is drained.
