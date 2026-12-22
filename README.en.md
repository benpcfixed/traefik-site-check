# traefik-site-check 1.0.0

*Version française : [README.md](README.md)*

Checks in one command what a Traefik publishes: HTTP to HTTPS redirections,
HTTP and HTTPS answers, the certificate served for each host (chain, name,
issuer, expiry), and the content of `acme.json`. The sites declared in the
Traefik files can be added to the checks automatically.

The script only ever modifies its own configuration file, never Traefik.

## Requirements

- bash 4 or later, `curl`, `openssl`.
- `python3` (standard library) for the `acme.json` analysis.
- Access to Docker for the `CONNECT=container` mode and to read `acme.json`
  inside the container.

## Setup

```bash
cp traefik_site_check.conf.example traefik_site_check.conf
nano traefik_site_check.conf
./traefik_site_check.sh
```

For a display that refreshes: `watch -n 30 ./traefik_site_check.sh --no-color`.

## Configuration

A single file, one instruction per line, fields separated by `|`.

| Line | Purpose |
|---|---|
| `set\|KEY\|value` | Setting (see below). |
| `domain\|name\|fqdn` | Domain, usable in URLs as `{name}`. |
| `section\|Title` | Heading in the report. |
| `redirect\|Label\|http://...` | Must answer 301, 302, 307 or 308 to `https://`. |
| `http\|Label\|http://...` | Must answer 2xx or 3xx. |
| `https\|Label\|https://...\|ANSWER` | Must not answer 5xx. `ANSWER`, optional, is the expected answer. The certificate of the host is checked. |
| `site\|host[/path]\|ANSWER\|LOCAL_ANSWER` | Whole site: HTTPS and certificate, then the same request sent to `LOCAL_URL`. `-`: path not checked. |
| `ignore\|host` | Host never added automatically. |

An expected answer is written `200`, `302,303` (either one) or
`302>login.example.com` (redirection to this host or one of its subdomains).

| Setting | Purpose | Default |
|---|---|---|
| `LANG` | Language of the report: `en` or `fr`. | `en` |
| `TRAEFIK_CONTAINER` | Name of the Traefik container. | `traefik` |
| `CONNECT` | Target of the requests: `container`, `dns` or an IP address. | `container` |
| `TIMEOUT` | Maximum time per request, in seconds. | `10` |
| `WARN_DAYS` | Warning threshold before expiry, in days. | `30` |
| `VERIFY_CERT` | Checks the chain and the name of the certificate: `yes` or `no`. | `yes` |
| `CHECK_CONTAINER` | State of the Traefik container: `yes`, `no`, or `auto` (only when Docker is already used). | `auto` |
| `HTTPS_PORT` | HTTPS port of the `site` lines. | `443` |
| `LOCAL_URL` | Entry point of Traefik, second path of the `site` lines. | empty |
| `SYNC_DIR` | Dynamic configuration directory of Traefik. | empty |
| `EXPECTED_ISSUER` | Regular expression expected in the issuer. Empty: any issuer accepted. | `let.s encrypt` |
| `CHECK_ACME` | `acme.json` analysis: `yes` or `no`. | `yes` |
| `ACME_CONTAINER_PATH` | Path of `acme.json` inside the container. | `/acme.json` |
| `ACME_HOST_FILE` | Path of `acme.json` on the host. Takes precedence when set. | empty |

### The CONNECT setting

- `container`: requests go straight to the IP of the Traefik container. DNS, a
  proxy or a CDN in front are bypassed: Traefik itself is tested, including the
  certificate it serves.
- `dns`: normal resolution. The public path is tested, CDN included. The
  certificate checked is then the one a visitor sees.
- an IP address: for a Traefik on another host.

With `container` or an IP, the proxy variables of the environment
(`HTTPS_PROXY`...) are ignored.

### Traefik behind a tunnel or a CDN

A CDN may answer in place of a stopped site, with a login page for example.
With `CONNECT=dns` and `LOCAL_URL`, each `site` line is checked twice in the same
run: through the public address, then straight on Traefik, with the real host
name and `X-Forwarded-Proto: https`.

```
set|CONNECT|dns
set|LOCAL_URL|http://127.0.0.1:8080
site|app.example.com|302>login.example.com|403
```

### Automatic addition of the sites

With `SYNC_DIR`, each run starts by reading the `Host(...)` rules of the
`*.yml`, `*.yaml` and `*.toml` files of the directory. The sites missing from the
configuration are added to it, then checked in the same run.

- They are added without an expected answer: complete it for a strict check.
- Nothing is removed automatically. A site gone from the files raises a warning.
- `HostRegexp(...)` rules are reported, to be added by hand.
- Routes declared by Docker labels are not read.

### Adding or removing a site

```bash
./traefik_site_check.sh --add-host app.example.com
./traefik_site_check.sh --rm-host app.example.com
```

`--rm-host` removes every check line of the host. If it is still in the Traefik
files, an `ignore` line prevents it from coming back. `--add-host` lifts this
exclusion.

Before any change, the previous configuration is kept in
`traefik_site_check.conf.bak`.

## Options

| Option | Purpose |
|---|---|
| `-c`, `--config FILE` | Configuration file. Default: `traefik_site_check.conf` next to the script. |
| `-v`, `--verbose` | Shows the issuer and the expiry date of every certificate. |
| `--log FILE` | Also writes the report, without colours. |
| `--lang fr\|en` | Language, takes precedence over the configuration file. |
| `--no-color` | Output without colours. |
| `--no-sync` | Does not add the sites of `SYNC_DIR` for this run. |
| `--add-host HOST` | Adds a site, then stops. Repeatable. |
| `--rm-host HOST` | Removes a site, then stops. Repeatable. |

Exit code: `0` without failure, `1` with at least one failure, `2` when the
configuration is invalid or cannot be modified. Warnings do not change the exit code.

## Results

| Check | OK | WARN | FAIL |
|---|---|---|---|
| `redirect` | 30x to `https://` | | Anything else |
| `http` | 2xx or 3xx | 4xx | 5xx or no answer |
| `https` | Correct answer and valid certificate | Unexpected answer, unreadable certificate, unexpected issuer, expiry close | 5xx, no answer, expired or invalid certificate |
| `site` | Same as `https` | Same as `https`, except unexpected answer; local 404 without an expected answer | Same as `https`, and unexpected answer |
| `acme.json` | Valid certificate, domain covered | Expiry close or unreadable, domain not covered, file unreadable | |

`acme.json` also holds private keys. The script only reads its `domain` and
`certificate` fields and prints nothing else.

## Tests

```bash
tests/run_tests.sh              # local HTTP and HTTPS servers, nothing leaves the machine
tests/run_tests.sh --coverage   # also lists the lines never executed
```

Version history: [CHANGELOG.md](CHANGELOG.md).

## License

Free and open source, under the [MIT](LICENSE) license.
