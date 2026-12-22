#!/usr/bin/env python3
"""Compare container requests/limits with measured usage and suggest values.

Reads Prometheus (cAdvisor + kube-state-metrics) and prints, per running container:
CPU avg/p95/max, memory avg/max over the window, the current requests/limits and
the values suggested by the rules in docs/resources.md.

Usage: scripts/resource-report.py [--prom URL] [--window 7d] [--namespace NS] [--csv]
Default Prometheus: http://172.31.1.36:9090 (the kube-prometheus-stack LoadBalancer).
Only the standard library is used.
"""
import argparse, csv, json, sys, urllib.parse, urllib.request

CPU_STEPS = [5, 10, 15, 20, 25, 30, 40, 50, 75, 100, 150, 200, 250, 300, 400, 500, 750,
             1000, 1500, 2000, 3000, 4000]                      # millicores
MEM_STEPS = [16, 24, 32, 48, 64, 96, 128, 160, 192, 256, 320, 384, 512, 640, 768, 1024,
             1280, 1536, 2048, 2560, 3072, 4096, 5120, 6144, 8192]  # MiB
CPU_LIMIT_FLOOR = 250   # m
MEM_LIMIT_FLOOR = 64    # Mi


def step(value, steps):
    return next((s for s in steps if value <= s), steps[-1])


def suggest(p95, cpu_max, mem_max):
    """Rules from docs/resources.md. Inputs in cores and bytes; returns (m, m, Mi, Mi)."""
    cpu_req = step(max(p95 * 1000, 5), CPU_STEPS)
    cpu_lim = max(step(max(cpu_max * 1500, cpu_req * 4), CPU_STEPS), CPU_LIMIT_FLOOR)
    mem_req = step(mem_max / 2**20 * 1.15, MEM_STEPS)
    mem_lim = max(step(mem_req * 1.5, MEM_STEPS), MEM_LIMIT_FLOOR)
    return cpu_req, cpu_lim, mem_req, mem_lim


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--prom", default="http://172.31.1.36:9090")
    ap.add_argument("--window", default="7d")
    ap.add_argument("--namespace", default=None)
    ap.add_argument("--csv", action="store_true")
    a = ap.parse_args()

    def query(expr):
        url = a.prom + "/api/v1/query?" + urllib.parse.urlencode({"query": expr})
        res = json.load(urllib.request.urlopen(url, timeout=120))["data"]["result"]
        return {(r["metric"].get("namespace"), r["metric"].get("pod"), r["metric"].get("container")):
                float(r["value"][1]) for r in res}

    ns = f',namespace="{a.namespace}"' if a.namespace else ""
    sel = f'container!="",container!="POD"{ns}'
    cpu = f'rate(container_cpu_usage_seconds_total{{{sel}}}[5m])'
    mem = f'container_memory_working_set_bytes{{{sel}}}'
    by = "max by (namespace,pod,container)"
    w = a.window
    m = {
        "cpu_avg": query(f"{by} (avg_over_time({cpu}[{w}:5m]))"),
        "cpu_p95": query(f"{by} (quantile_over_time(0.95, {cpu}[{w}:5m]))"),
        "cpu_max": query(f"{by} (max_over_time({cpu}[{w}:5m]))"),
        "mem_avg": query(f"{by} (avg_over_time({mem}[{w}]))"),
        "mem_max": query(f"{by} (max_over_time({mem}[{w}]))"),
    }
    for kind in ("requests", "limits"):
        for res in ("cpu", "memory"):
            m[f"{kind}_{res}"] = query(f'{by} (kube_pod_container_resource_{kind}{{resource="{res}"{ns}}})')
    running = query(f"{by} (kube_pod_container_status_running{{{ns.lstrip(',')}}} == 1)")

    rows = []
    for key in sorted(k for k in running if k in m["cpu_p95"] and k in m["mem_max"]):
        g = lambda name: m[name].get(key)
        cr, cl, mr, ml = suggest(g("cpu_p95"), g("cpu_max"), g("mem_max"))
        fmt_c = lambda v: "-" if v is None else f"{v * 1000:.0f}m"
        fmt_m = lambda v: "-" if v is None else f"{v / 2**20:.0f}Mi"
        rows.append([*key,
                     f"{g('cpu_avg') * 1000:.0f}m", f"{g('cpu_p95') * 1000:.0f}m", f"{g('cpu_max') * 1000:.0f}m",
                     f"{g('mem_avg') / 2**20:.0f}Mi", f"{g('mem_max') / 2**20:.0f}Mi",
                     f"{fmt_c(g('requests_cpu'))}/{fmt_c(g('limits_cpu'))}",
                     f"{fmt_m(g('requests_memory'))}/{fmt_m(g('limits_memory'))}",
                     f"{cr}m/{cl}m", f"{mr}Mi/{ml}Mi"])
    head = ["namespace", "pod", "container", "cpu_avg", "cpu_p95", "cpu_max", "mem_avg", "mem_max",
            "now_cpu_req/lim", "now_mem_req/lim", "sug_cpu_req/lim", "sug_mem_req/lim"]
    if a.csv:
        out = csv.writer(sys.stdout); out.writerow(head); out.writerows(rows); return
    widths = [max(len(str(x)) for x in col) for col in zip(head, *rows)]
    for r in [head] + rows:
        print("  ".join(str(x).ljust(wd) for x, wd in zip(r, widths)))


if __name__ == "__main__":
    main()
