# A dashboard for MAX

A Grafana dashboard and Prometheus alerts for [MAX](https://github.com/modular/modular), Modular's server for AI models. You don't need to write or know Mojo.

## Try it

Start your model with `max serve`. Then, with Docker running, run this in this folder:

```sh
docker compose up
```

Open http://localhost:3000/d/observe-max. The panels fill in about a minute after the first requests. If port 3000 is taken, use `GRAFANA_PORT=3001 docker compose up` and open that port.

It reads MAX's metrics from port 8001 of this computer, where `max serve` puts them.

## What it shows

- **Speed:** the time to the first token, the time between tokens, and whole requests
- **Traffic:** requests by status, tokens per second in and out, and requests that run and wait
- **GPUs:** how busy they are, their memory, power and temperature
- **Batches and KV cache:** batch size and time, how full the cache is, and how much of the prompts it saved

Some panels need more than `max serve`:

| Panels | Need |
| --- | --- |
| GPUs | [NVIDIA's DCGM exporter](https://github.com/NVIDIA/dcgm-exporter) on port 9400, or [AMD's Device Metrics Exporter](https://github.com/ROCm/device-metrics-exporter) on port 5000 |
| Batches, KV cache, and the line "waiting" | `max serve --legacy`, since [the new engine doesn't report them yet](https://github.com/modular/modular/blob/main/max/docs/site/docs/serve/metrics.mdx) |
| Time to first token by prompt length | MAX 26.8 or newer |

It works with MAX 26.7 and 26.8, which use different names for their metrics.

## Use your own Grafana

1. Add MAX to your `prometheus.yml`, like the job `max` in [prometheus.yml](prometheus.yml).
2. In Grafana, choose **Dashboards**, **New**, **Import**, and upload [dashboard.json](dashboard.json).
3. For the alerts, add [alerts.yml](alerts.yml) to `rule_files`. They expect the job to be called `max`, and warn if 5% of the answers take more than 2 seconds to start.

To change them, or to add panels for your own metrics, write them from Mojo: see [generate.mojo](generate.mojo) and [`max_dashboard`](../docs/dashboards.md).
