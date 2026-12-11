---
title: Securing Prometheus API and UI endpoints using TLS encryption
nav_title: TLS encryption
sort_rank: 1
---

Prometheus supports [Transport Layer Security](https://en.wikipedia.org/wiki/Transport_Layer_Security) (TLS) encryption for connections to Prometheus instances (i.e. to the expression browser or [HTTP API](/docs/prometheus/latest/querying/api/)). If you would like to enforce TLS for those connections, you would need to create a specific web configuration file.

NOTE: This guide is about TLS connections *to* Prometheus instances. TLS is also supported for connections *from* Prometheus instances to [scrape targets](/docs/prometheus/latest/configuration/configuration/#tls_config).

## Pre-requisites

Let's say that you already have a Prometheus instance up and running, and you
want to adapt it. We will not cover the initial Prometheus setup in this guide.

Let's say that you want to run a Prometheus instance served with TLS, available at the `example.com` domain (which you own).

Let's also say that you've generated the following using [OpenSSL](https://www.digitalocean.com/community/tutorials/openssl-essentials-working-with-ssl-certificates-private-keys-and-csrs) or an analogous tool:

* an SSL certificate at `/home/prometheus/certs/example.com/example.com.crt`
* an SSL key at `/home/prometheus/certs/example.com/example.com.key`

You can generate a self-signed certificate and private key using this command:

```bash
mkdir -p /home/prometheus/certs/example.com && cd /home/prometheus/certs/example.com
openssl req \
  -x509 \
  -newkey rsa:4096 \
  -nodes \
  -keyout example.com.key \
  -out example.com.crt
```

Fill out the appropriate information at the prompts, and make sure to enter `example.com` at the `Common Name` prompt.

## Prometheus configuration

Below is an example [`web-config.yml`](https://prometheus.io/docs/prometheus/latest/configuration/https/) configuration file. With this configuration, Prometheus will serve all its endpoints behind TLS.

```yaml
tls_server_config:
  cert_file: /home/prometheus/certs/example.com/example.com.crt
  key_file: /home/prometheus/certs/example.com/example.com.key
```

To make Prometheus use this config, you will need to call it with the flag
`--web.config.file`.


```bash
prometheus \
  --config.file=/path/to/prometheus.yml \
  --web.config.file=/path/to/web-config.yml \
  --web.external-url=https://example.com/
```

The `--web.external-url=` flag is optional here.

## Testing

If you'd like to test out TLS locally using the `example.com` domain, you can add an entry to your `/etc/hosts` file that re-routes `example.com` to `localhost`:

```
127.0.0.1     example.com
```

Use the port configured for Prometheus's web listener (9090 by default) to interact with your local Prometheus setup:

```bash
curl --cacert /home/prometheus/certs/example.com/example.com.crt \
  https://example.com:9090/api/v1/label/job/values
```

You can connect to the Prometheus server without specifying certs using the `--insecure` or `-k` flag:

```bash
curl -k https://example.com:9090/api/v1/label/job/values
```

## Running Prometheus with Docker

For a local test on Linux, use Docker Engine 28 or later, Bash, OpenSSL, and
`curl`. This example uses a standard Docker daemon without user namespace
remapping and assumes your account can run Docker commands.

Create a temporary directory and a one-day, self-signed certificate for
`localhost`. The client uses the certificate's Subject Alternative Name
(SAN) to check the server name. Keep the private key in this directory.

```bash
tls_dir=$(mktemp -d)
(umask 077; openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -subj '/CN=localhost' -addext 'subjectAltName=DNS:localhost' \
  -addext 'extendedKeyUsage=serverAuth' \
  -keyout "$tls_dir/server.key" -out "$tls_dir/server.crt")
printf 'TLS directory: %s\n' "$tls_dir"
```

Create the web configuration. Its paths are relative to the container's
filesystem. Use a minimal Prometheus configuration for the demo so the default
HTTP self-scrape is disabled.

```bash
cat > "$tls_dir/web-config.yml" <<'EOF'
tls_server_config:
  cert_file: /tls/server.crt
  key_file: /tls/server.key
EOF
printf 'scrape_configs: []\n' > "$tls_dir/prometheus.yml"
```

Pull the image and start Prometheus. Run the container with your numeric user
and group IDs so it can read the private key without making it readable by
other users. Arguments after the image replace its default arguments, so pass
the configuration and storage paths along with `--web.config.file`.

```bash
image='docker.io/prom/prometheus:v3.17.0@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c'
docker pull "$image"

docker run --rm --pull=never \
  --user "$(id -u):$(id -g)" --network bridge \
  --publish 127.0.0.1:19090:9090 \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  --mount "type=bind,src=$tls_dir,dst=/tls,readonly" \
  --mount "type=bind,src=$tls_dir/prometheus.yml,dst=/etc/prometheus/prometheus.yml,readonly" \
  --tmpfs /prometheus:rw,nosuid,nodev,size=64m,mode=1777 \
  "$image" \
  --config.file=/etc/prometheus/prometheus.yml \
  --storage.tsdb.path=/prometheus --web.config.file=/tls/web-config.yml
```

The published port is bound to the Docker host's loopback interface. Keep it
local and see Docker's [port publishing documentation](https://docs.docker.com/engine/network/port-publishing/)
for details. The data directory is temporary and the example does not configure
authentication.

In a second terminal on the same host, set `tls_dir` to the path created
above. After Prometheus starts, check its readiness over HTTPS. The
`--resolve` option directs `localhost` to loopback without changing DNS or
the hosts file, and `--cacert` trusts the certificate for this request only.

```bash
curl --disable --noproxy '*' --resolve localhost:19090:127.0.0.1 \
  --cacert "$tls_dir/server.crt" --fail --silent --show-error \
  --max-time 5 --write-out '\nHTTP %{http_code}\n' \
  https://localhost:19090/-/ready
```

Expect HTTP 200 after Prometheus is ready. This checks inbound HTTPS and
readiness. Press Ctrl+C in the terminal running Docker, then delete the
temporary directory and its certificate and key.
