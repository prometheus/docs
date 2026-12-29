---
title: First steps with Prometheus
nav_title: First steps
sort_rank: 3
---

Welcome to Prometheus! Prometheus is a monitoring platform that collects metrics from monitored targets by scraping metrics HTTP endpoints on these targets. This guide will show you how to install, configure and monitor our first resource with Prometheus. You'll download, install and run Prometheus. You'll also download and install an exporter, tools that expose time series data on hosts and services. Our first exporter will be Prometheus itself, which provides a wide variety of host-level metrics about memory usage, garbage collection, and more.

If you are new to monitoring, or want to learn more about Prometheus' architecture and components before getting hands-on, see the [Overview](/docs/introduction/overview).

## Downloading Prometheus

[Download the latest release](/download) of Prometheus for your platform.
Browsers usually save it to your `Downloads` folder, so run the following
commands from there (for example, `cd ~/Downloads`).

Before extracting the archive, check that it wasn't corrupted or tampered with:
compute its SHA256 checksum and compare it with the checksum listed for that file
on the [download page](/download).

```language-bash
# Linux
sha256sum prometheus-*.tar.gz
# macOS
shasum -a 256 prometheus-*.tar.gz
```

On Windows, run `Get-FileHash prometheus-*.zip -Algorithm SHA256` in PowerShell.
If the checksums don't match, delete the file and download it again.

On Linux or macOS, extract the archive and change into the extracted directory:

```language-bash
tar xvfz prometheus-*.tar.gz
cd prometheus-*/
```

The trailing `/` makes the wildcard match only the extracted directory. Without
it, `prometheus-*` also matches the `.tar.gz` file and `cd` fails with
`too many arguments` (bash) or `string not in pwd` (zsh). If your shell reports
`no matches found`, you're not in the directory that contains the download.

The Prometheus server is a single binary called `prometheus` (or `prometheus.exe` on Microsoft Windows). We can run the binary and see help on its options by passing the `--help` flag.

```language-bash
./prometheus --help
usage: prometheus [<flags>]

The Prometheus monitoring server

. . .
```

On Windows, extract the ZIP in PowerShell using its exact filename. For example,
replace the filename below with the one you downloaded:

```language-powershell
$archive = 'prometheus-3.16.0.windows-amd64.zip'
Expand-Archive -LiteralPath $archive -DestinationPath .
Set-Location -LiteralPath ([System.IO.Path]::GetFileNameWithoutExtension($archive))
.\prometheus.exe --help
```

NOTE: On macOS, binaries downloaded with a web browser are quarantined. Because the Prometheus binaries aren't notarized by Apple, macOS blocks `prometheus` the first time you run it, and the shell reports that the process was killed (for example, `zsh: killed`). After verifying the checksum, either click **Allow Anyway** next to "prometheus" in **System Settings > Privacy & Security** and run the command again, or run `xattr -dr com.apple.quarantine .` inside the extracted directory. Downloads made with `curl` or `wget` aren't quarantined.

Before starting Prometheus, let's configure it.

## Configuring Prometheus

Prometheus configuration is [YAML](https://yaml.org/). The Prometheus download comes with a sample configuration in a file called `prometheus.yml` that is a good place to get started.

We've stripped out most of the comments in the example file to make it more succinct (comments are the lines prefixed with a `#`).

```language-yaml
global:
  scrape_interval:     15s
  evaluation_interval: 15s

rule_files:
  # - "first.rules"
  # - "second.rules"

scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ['localhost:9090']
```

There are three blocks of configuration in the example configuration file: `global`, `rule_files`, and `scrape_configs`.

The `global` block controls the Prometheus server's global configuration. We have two options present. The first, `scrape_interval`, controls how often Prometheus will scrape targets. You can override this for individual targets. In this case the global setting is to scrape every 15 seconds. The `evaluation_interval` option controls how often Prometheus will evaluate rules. Prometheus uses rules to create new time series and to generate alerts.

The `rule_files` block specifies the location of any rules we want the Prometheus server to load. For now we've got no rules.

The last block, `scrape_configs`, controls what resources Prometheus monitors. Since Prometheus also exposes data about itself as an HTTP endpoint it can scrape and monitor its own health. In the default configuration there is a single job, called `prometheus`, which scrapes the time series data exposed by the Prometheus server. The job contains a single, statically configured, target, the `localhost` on port `9090`. Prometheus expects metrics to be available on targets on a path of `/metrics`. So this default job is scraping via the URL: http://localhost:9090/metrics.

The time series data returned will detail the state and performance of the Prometheus server.

For a complete specification of configuration options, see the
[configuration documentation](/docs/prometheus/latest/configuration/configuration/).

## Starting Prometheus

To start Prometheus with our newly created configuration file, change to the directory containing the Prometheus binary and run:

```language-bash
./prometheus --config.file=prometheus.yml
```

On Windows, run `.\prometheus.exe --config.file=prometheus.yml` in PowerShell.

Prometheus should start up. You should also be able to browse to a status page about itself at http://localhost:9090. Give it about 30 seconds to collect data about itself from its own HTTP metrics endpoint.

You can also verify that Prometheus is serving metrics about itself by
navigating to its own metrics endpoint: http://localhost:9090/metrics.

## Using the expression browser

Let us try looking at some data that Prometheus has collected about itself. To
use Prometheus's built-in expression browser, navigate to
http://localhost:9090/query and choose the "Table" tab.

As you can gather from http://localhost:9090/metrics, one metric that
Prometheus exports about itself is called
`promhttp_metric_handler_requests_total` (the total number of `/metrics` requests the Prometheus server has served). Go ahead and enter this into the expression console:

```
promhttp_metric_handler_requests_total
```

This should return a number of different time series (along with the latest value recorded for each), all with the metric name `promhttp_metric_handler_requests_total`, but with different labels. These labels designate different requests statuses.

If we were only interested in requests that resulted in HTTP code `200`, we could use this query to retrieve that information:

```
promhttp_metric_handler_requests_total{code="200"}
```

To count the number of returned time series, you could write:

```
count(promhttp_metric_handler_requests_total)
```

For more about the expression language, see the
[expression language documentation](/docs/prometheus/latest/querying/basics/).

## Using the graphing interface

To graph expressions, navigate to http://localhost:9090/query and use the "Graph" tab.

For example, enter the following expression to graph the per-second HTTP request rate returning status code 200 happening in the self-scraped Prometheus:

```
rate(promhttp_metric_handler_requests_total{code="200"}[1m])
```

You can experiment with the graph range parameters and other settings.

## Monitoring other targets

Collecting metrics from Prometheus alone isn't a great representation of Prometheus' capabilities. To get a better sense of what Prometheus can do, let's add a second target: the [node exporter](https://github.com/prometheus/node_exporter), which exposes a wide variety of Linux or macOS host metrics like CPU, memory, and disk usage.

[Download the latest release](/download#node_exporter) of the node exporter for your platform, then extract and run it:

```language-bash
tar xvfz node_exporter-*.tar.gz
cd node_exporter-*
./node_exporter
```

The node exporter serves metrics on port 9100 by default. To have Prometheus scrape it, add a second job to the `scrape_configs` section of `prometheus.yml`:

```language-yaml
scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ['localhost:9090']
  - job_name: node_exporter
    static_configs:
      - targets: ['localhost:9100']
```

Restart Prometheus to pick up the new configuration. After about 30 seconds, the node exporter's metrics are available in the expression browser, for example:

```
node_memory_MemAvailable_bytes
```

To explore other exporters and what they monitor, see the [exporters and integrations documentation](/docs/instrumenting/exporters/). The [Monitoring Linux or macOS host metrics using a node exporter](/docs/guides/node-exporter) guide goes into more depth about monitoring hosts with the node exporter.

## Summary

In this guide, you installed Prometheus, configured it to monitor itself and a node exporter, and learned some basics of working with time series data in Prometheus' expression browser. To continue learning about Prometheus, check out the [Overview](/docs/introduction/overview) for some ideas about what to explore next.
