# Pi network security sensor

A Raspberry Pi that watches for security events and sends them to Elastic through an OpenTelemetry (OTel) Collector pipeline.

## Architecture

Solid lines work today. Dashed lines come later.

```mermaid
flowchart LR
  laptop["Laptop<br/>nmap, failed SSH logins"] --> pi
  subgraph pi["Raspberry Pi 4"]
    ssh["SSH and sudo logs"] --> col["OTel Collector<br/>parse, filter, buffer"]
    met["Pi metrics"] --> col
    dns["Pi-hole DNS logs"] --> col
    sur["Suricata alerts"] --> col
  end
  subgraph gwpi["Same Pi, own service"]
    gw["Gateway Collector<br/>merge DNS lookups, buffer"]
  end
  col --> gw
  gw --> es["Elastic Cloud Serverless<br/>Observability"]
  gw -.-> other["Dynatrace or Splunk"]
```

On WiFi the Pi sees only its own traffic. Watching other devices at home is left out on purpose.

## Hardware

| Item | Value |
| --- | --- |
| Model | Raspberry Pi 4 Model B Rev 1.2 |
| Memory | 3.7 GiB usable, 3.3 GiB available when checked |
| Architecture | aarch64, 4 KB pages |
| Address | `pi@raspberrypi.local` |

The 4 KB pages matter: a user report blames the Pi 5's 16 KB pages for breaking Elastic Defend.

## Roadmap

- [x] Check the Pi (64-bit, 4 GB)
- [x] Allow SSH logins with keys only
- [x] Close port 111 (`rpcbind`) and install system updates automatically
- [x] Reserve the Pi's IP address in the router
- [x] Create the Elastic project and copy the endpoint and API key
- [x] Install the Collector as a service on the Pi
- [x] See the first SSH event in Elastic's Discover
- [x] Install Pi-hole and send its DNS log to Elastic
- [x] Use Pi-hole as DNS on the Mac only
- [x] Install Suricata and catch a port scan from the Mac
- [x] Prepare a detection rule and a safe test for each attack
- [x] Create the rules in Elastic
- [x] Confirm that each rule alerts
- [x] Get an email when a rule alerts
- [x] Update Suricata's rules automatically
- [x] Test an outage on the real Pi
- [x] Prepare a gateway Collector that merges repeated DNS lookups
- [x] Measure the saving on real lookups: up to 59.4% fewer events
- [x] Install the gateway
- [x] Confirm the alerts through the gateway, and measure the real saving
- [x] Repeat the outage test with the gateway in place
- [ ] Add a second backend
- [x] Draft the write-up on buffering, sampling and data volume

Pi-hole stays off the router's DNS setting, because a Pi crash would then take DNS down for the whole house.

## Files

| File | Purpose |
| --- | --- |
| `WRITEUP.md` | Write-up: design choices, measurements and lessons |
| `collector/config.yaml` | Collector config: SSH and sudo events, Pi-hole DNS queries, Suricata alerts, plus Pi metrics |
| `collector/secrets.env.example` | Template for the two Elastic values |
| `collector/secrets.env` | Your real values. Not in this repository, and ignored by git. Never share it |
| `collector/install.sh` | Installs everything on the Pi, run there with `sudo` |
| `collector/systemd/pi-sensor.conf` | Makes the service load the secrets and gives it a folder for its disk queue |
| `pihole/pi-sensor.conf` | Pi-hole settings pinned for this setup |
| `pihole/install-pihole.sh` | Installs Pi-hole and connects its log to the Collector, run on the Pi with `sudo` |
| `suricata/pi-sensor.yaml` | Suricata settings, loaded on top of Debian's defaults |
| `suricata/pi-sensor.conf` | Service settings: home network, start-up time limit |
| `suricata/pi-sensor.rules` | Own rule for port scans |
| `suricata/disable.conf` | Downloaded rules that are switched off |
| `suricata/install-suricata.sh` | Installs Suricata and connects its alerts to the Collector, run on the Pi with `sudo` |
| `secure/52pi-sensor` | Automatic system updates: what is covered and what is held back |
| `secure/suricata-rules-update.service`, `.timer` | Nightly update of Suricata's rules |
| `secure/secure-pi.sh` | Closes port 111 and switches on both automatic updates, run on the Pi with `sudo` |
| `gateway/config.yaml` | Gateway Collector: merges repeated DNS lookups, passes everything else on |
| `gateway/pi-to-gateway.yaml`, `.conf` | Make the Pi's Collector send to the gateway instead of Elastic |
| `gateway/otelcol-gateway.service` | Runs the gateway as its own service |
| `gateway/install-gateway.sh` | Installs the gateway, or undoes it, run on the Pi with `sudo` |
| `outage/outage-test.sh` | Cuts the Pi off from Elastic, kills both Collectors and checks what is lost, run on the Pi with `sudo` |
| `detections/elastic-rules.txt` | The three Elastic rules, ready to paste into its Console |
| `detections/test-attacks.py` | A harmless test attack for each rule, run from the Mac |

## Setup

### Use your own values

The username and addresses in this repository are examples. Replace them before you run anything:

| Example | Replace with | Used in |
| --- | --- | --- |
| `pi@raspberrypi.local` | Your username on the Pi, and the Pi's name | The commands in this README |
| `192.168.1.50` | The Pi's address | `gateway/install-gateway.sh`, `outage/outage-test.sh`, `detections/test-attacks.py`, and the Pi-hole steps below |
| `192.168.1.0/24` | Your home network's address range | `suricata/pi-sensor.conf` |

The Pi-hole and Suricata settings expect the Pi to be on WiFi, as `wlan0`.

### 1. Elastic project

1. Sign up at [cloud.elastic.co](https://cloud.elastic.co) directly. The 14-day trial starts when the account is created.
2. Create a serverless project: Elastic for Observability, **Observability Complete**, in the region you want. It can't be changed later. Logs Essentials won't do, because the config also sends metrics.
3. In the project, open **Add data**, then **OpenTelemetry** under Applications, and find **Configure the OpenTelemetry SDK**.

| Elastic shows | Copy | Name in `secrets.env` |
| --- | --- | --- |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | The whole `https://...` address | `ELASTIC_OTLP_ENDPOINT` |
| `OTEL_EXPORTER_OTLP_HEADERS` | Only the part after `Authorization=ApiKey ` | `ELASTIC_API_KEY` |

Copy `collector/secrets.env.example` to `collector/secrets.env` and fill in the values there. Git ignores `secrets.env` but not the example, so never put real values in the example.

### 2. Copy the files to the Pi

From this folder on the Mac:

```bash
ssh pi@raspberrypi.local 'mkdir -p -m 700 otel-install'
```

```bash
scp collector/config.yaml collector/secrets.env collector/install.sh collector/systemd/pi-sensor.conf pi@raspberrypi.local:otel-install/
```

### 3. Download the Collector

On the Pi:

```bash
cd ~/otel-install && wget https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v0.167.0/otelcol-contrib_0.167.0_linux_arm64.deb
```

### 4. Install and start it

From the Mac. It asks for the Pi password:

```bash
ssh -t pi@raspberrypi.local 'sudo ~/otel-install/install.sh'
```

The script checks the package's checksum, installs it with the config, secrets and service settings, starts the service, and deletes the spare copy of the secrets. It stops the service straight after the package install, because the default config opens ports.

### 5. Check it

On the Pi. The second command shows how many events Elastic has accepted:

```bash
journalctl -u otelcol-contrib -n 30 --no-pager
```

```bash
curl -s http://127.0.0.1:8888/metrics | grep -E '^otelcol_exporter_(sent|send_failed)'
```

### 6. Trigger an event

From the laptop, run `ssh ghost@raspberrypi.local` and let it fail. In Elastic's Discover, search for `event.action: "ssh_rejected"`. There is one per failed connection, which makes it the field to build the first detection on.

## Pi-hole

Status: installed and answering on the Pi's WiFi address. The Mac has used it since 2027-01-01.

### Install

1. In the router, reserve the Pi's current address. Devices will use it as their DNS server, so it must not change. The examples here use `192.168.1.50`.
2. From this folder on the Mac:

   ```bash
   ssh pi@raspberrypi.local 'mkdir -p -m 700 pihole-install'
   ```

   ```bash
   scp collector/config.yaml pihole/pi-sensor.conf pihole/install-pihole.sh pi@raspberrypi.local:pihole-install/
   ```

   ```bash
   ssh -t pi@raspberrypi.local 'sudo ~/pihole-install/install-pihole.sh'
   ```

3. In the installer, choose `wlan0`, an upstream DNS provider, the suggested blocklist, query logging on, and privacy level 0 (show everything). Any other privacy level hides data the detections need.
4. Set the Mac's DNS server to the Pi's address. Other devices at home keep using the router.

   ```bash
   networksetup -setdnsservers Wi-Fi 192.168.1.50
   ```

   To go back to the router's DNS, for example away from home or if the Pi is down:

   ```bash
   networksetup -setdnsservers Wi-Fi empty
   ```

   Don't add a second DNS server as a backup, because the Mac could then skip Pi-hole.

To remove it, run `sudo pihole uninstall` on the Pi. The previous Collector config is kept as `/etc/otelcol-contrib/config.yaml.previous`.

### Design choices

- **WiFi only.** Raspberry Pi OS runs its own DNS on the USB address `10.12.194.1` for its USB gadget feature. Pi-hole normally claims port 53 on every address, which fails with `Address already in use`. Binding it to `wlan0` lets both run.
- **The Pi itself keeps using the router for DNS**, so the Collector can still reach Elastic if Pi-hole stops.
- **Data volume.** Only questions and blocks are sent. Answers, forwards and cache hits are dropped on the Pi. In the trial that kept 12 of 30 log lines.
- **Least access.** The Collector may read Pi-hole's log folder only. Joining the `pihole` group would also have exposed Pi-hole's settings and databases.
- **Privacy.** DNS logs show every site a device looks up, and they are stored in the Elastic project's region.
- **iCloud Private Relay does not work with it.** Pi-hole blocks it by default, as it would bypass the DNS log.

### Fields

| Field | Example |
| --- | --- |
| `event.action` | `dns_query` or `dns_blocked` |
| `source.ip` | The device that asked |
| `dns.question.name`, `dns.question.type` | `example.com`, `AAAA` (type is on `dns_query` only) |
| `pihole.block_reason` | `gravity blocked` (on a blocklist) or `regex denied` |

## Suricata

Status: installed and watching `wlan0`.

### Install

From this folder on the Mac:

```bash
ssh pi@raspberrypi.local 'mkdir -p -m 700 suricata-install'
```

```bash
scp collector/config.yaml suricata/* pi@raspberrypi.local:suricata-install/
```

```bash
ssh -t pi@raspberrypi.local 'sudo ~/suricata-install/install-suricata.sh'
```

The rules update themselves every night, see [Securing the Pi](#securing-the-pi). To update them by hand, run this on the Pi:

```bash
sudo suricata-update --no-reload && sudo systemctl restart suricata
```

A restart leaves a gap of about half a minute. A live reload would avoid it, but holds two copies of the rules in memory while it runs.

To remove it, run `sudo apt purge suricata suricata-update` on the Pi, delete `/etc/systemd/system/suricata.service.d`, and restore `/etc/otelcol-contrib/config.yaml.previous`.

### Design choices

- **Attackers inside the home network count.** By default many rules only match traffic from outside `HOME_NET`. `EXTERNAL_NET` is set to `any`, so an attack from the laptop is noticed too. In the trial, Debian's defaults raised one alert for an nmap-style web probe and these settings raised two.
- **Those two settings live in the service file.** Putting them in `pi-sensor.yaml` replaces Debian's whole `vars` section, including the port lists that many rules need.
- **Alerts only.** Pi-hole covers DNS, and connection logs are left out. This keeps the data volume low.
- **Visibility.** On WiFi, Suricata sees the Pi's own traffic only.
- **It runs as root**, which is Debian's default. Running it as a separate user is a possible later step.

### Fields

| Field | Example |
| --- | --- |
| `event.action` | `suricata_alert` |
| `rule.name`, `rule.id`, `rule.category` | `PI-SENSOR Possible TCP port scan`, `1000001` |
| `event.severity` | `1` is the most severe |
| `source.ip`, `destination.ip`, and their ports | Who sent the packet that raised the alert, and to whom |
| `network.community_id` | Same value for the same connection in other tools, such as Zeek |
| `event.original` | The full alert as JSON |

## Securing the Pi

Status: installed, and the Pi's IP address is reserved in the router.

### Install

From this folder on the Mac:

```bash
ssh pi@raspberrypi.local 'mkdir -p secure-install'
```

```bash
scp secure/* pi@raspberrypi.local:secure-install/
```

```bash
ssh -t pi@raspberrypi.local 'sudo ~/secure-install/secure-pi.sh'
```

### Update by hand, about once a month

Kernel and firmware updates are held back, because they need a restart and a bad one could stop the Pi from starting. Run these on the Pi:

```bash
sudo apt update && sudo apt full-upgrade
```

```bash
sudo reboot
```

Pi-hole (`sudo pihole -up`) and the Collector (a new package from its releases page) are not updated by apt either.

### Design choices

- **Raspberry Pi's package source is included.** Debian's default covers only Debian's own packages, but `libc6` and hundreds of others on the Pi come from Raspberry Pi. That source has no separate security channel, so all its updates are installed, except the kernel and firmware.
- **New Suricata rules are tested before use.** If the test fails, the old rules stay. Suricata restarts only when rules have changed.
- **Restart, not live reload.** Suricata misses traffic for about half a minute, between 04:30 and 05:00. A reload would hold both rule sets in memory at once.
- **No automatic restart of the Pi.**

### Undo

```bash
sudo systemctl enable --now rpcbind.socket rpcbind.service
```

```bash
sudo systemctl disable --now suricata-rules-update.timer
```

```bash
sudo rm /etc/apt/apt.conf.d/52pi-sensor && sudo apt purge unattended-upgrades
```

## Detections

Status: running in Elastic. All three alerted on their test attack and sent an email.

| Rule | Alerts when, within 5 minutes | Test |
| --- | --- | --- |
| Port scan | Suricata's own scan rule fires (50 connections in a minute) | `scan` |
| Repeated failed SSH logins | One source fails 10 times | `ssh` |
| Possible DNS tunnel | One device looks up 50 different names under one domain, averaging 40 or more characters before it | `dns` |

### Create the rules

1. In Elastic, open **Developer tools**, then **Console**.
2. On the Mac, copy the rules with `pbcopy < detections/elastic-rules.txt`. Paste them into the Console, select everything, and run it. Each of the three requests should return `200`.

The rules check every minute and raise one alert per source. They only show up under **Alerts** until you add an action to each rule. For email, use the built-in `Elastic-Cloud-SMTP` connector, run for each alert, on status changes, when the query is matched. Leave **If alert matches a query** switched off, because the rules already do the filtering.

### Test them

From this folder on the Mac, against your own Pi only:

```bash
python3 detections/test-attacks.py scan
```

```bash
python3 detections/test-attacks.py ssh
```

```bash
python3 detections/test-attacks.py dns
```

Alerts should appear within about two minutes and recover by themselves about five minutes later.

### Design choices

- **The port scan rule uses only the sensor's own Suricata rule.** The downloaded `ET SCAN Potential SSH Scan` rules also fire on normal, frequent SSH logins, so including them would cause false alarms.
- **SSH limit of 10.** Ordinary use on 2026-12-31 peaked at 4 failures in five minutes from one source. The test makes 12.
- **DNS needs many names and long names.** Either one alone is common in normal traffic. The limits have not been checked against real browsing yet. The Mac started using Pi-hole on 2027-01-01. Some content networks and antivirus lookups may need an exception.
- **What slips through:** very slow scans, password guessing spread over many sources, and slow DNS tunnels.

## Outage test

Status: passed twice on 2027-01-01.

- **Before the gateway:** all 250 test events arrived exactly once.
- **With the gateway:** 15 of 228 test lookups were lost, all from the gateway's memory. Everything else arrived exactly once, including all 11 logins.

```bash
ssh pi@raspberrypi.local 'mkdir -p outage-test'
```

```bash
scp outage/outage-test.sh pi@raspberrypi.local:outage-test/
```

```bash
ssh -t pi@raspberrypi.local 'sudo ~/outage-test/outage-test.sh'
```

It takes about 10 minutes:

1. It creates a test DNS lookup every 2 seconds and a failed SSH login every 45 seconds, too few to set off an alert.
2. It blocks all outgoing HTTPS from the Pi, which cuts off Elastic.
3. It waits until the gateway has merged once, and 25 seconds later kills both Collectors. They have to come back by themselves, and the gateway with its backlog.
4. It stays blocked for almost 6 more minutes. A Collector gives up after 5 minutes by default, and the kill resets that clock, so the long part comes after it.
5. It removes the block, waits for the last merge and the backlog, and prints how many events Elastic should have, with a query to count them.

The block goes away when the script ends, is stopped or loses its connection, and after 12 minutes at most.

**How to read the count:** too few events means loss, and more events than different names means duplicates. The query adds up `log_count`, so merging can't hide a duplicate.

Lookups that are in the gateway's memory at the kill may be lost. That is the known cost of merging, so the query counts them in a row of their own. Logins, and lookups from before and after that window, must all be there.

## Gateway

Status: installed on the Pi since 2027-01-01. All events go through it.

The gateway is a second Collector between the Pi's Collector and Elastic. It turns repeated lookups of the same name, by the same device and in the same minute, into one event with the number of lookups in `log_count`.

### Install

From this folder on the Mac:

```bash
ssh pi@raspberrypi.local 'mkdir -p gateway-install'
```

```bash
scp gateway/* pi@raspberrypi.local:gateway-install/
```

```bash
ssh -t pi@raspberrypi.local 'sudo ~/gateway-install/install-gateway.sh'
```

To send straight to Elastic again:

```bash
ssh -t pi@raspberrypi.local 'sudo ~/gateway-install/install-gateway.sh undo'
```

The outage test needs the gateway and refuses to run without it.

### Design choices

- **Merging, not random sampling.** The DNS tunnel rule counts different names. Merging keeps every name, while sampling would hide most of them.
- **IPv4, IPv6 and HTTPS lookups count as one.** Devices often ask for all of them at once. A merged event has the type `A/AAAA/HTTPS`, and its message is that of the first lookup. Other types, such as TXT, which DNS tunnels often use, stay separate. This raised the saving from 20.7% to 59.4%.
- **Merged by the minute a lookup happened.** By default a merged event gets the time it was sent, so a backlog after an outage would look like new activity. `timestamp_mode: preserved` and the minute in the merge key prevent that.
- **Logins, alerts and blocked lookups skip the merging** and go straight to the queue on disk.
- **What it costs:** ordinary lookups arrive up to a minute later, and wait in memory until then. If the gateway crashes, up to a minute of them is lost. In the outage test that was 15 lookups.
- **The Pi's exporter keeps its name.** Its queue on disk is stored under that name, so events waiting during the switch are sent, not left behind.
- **It only accepts connections from the same machine.** On another machine it would need encryption and a login first.

To count lookups in Elastic, use `SUM(log_count)` instead of `COUNT(*)`.

## Troubleshooting

| Error in the log | Likely cause |
| --- | --- |
| `Unauthenticated` | Wrong or incomplete key, or the word `ApiKey` was included |
| `permission denied` on `/var/lib/otelcol-contrib` | `pi-sensor.conf` is not installed, or `daemon-reload` was skipped |
| `Dropping data` with `interrupted due to shutdown` | Harmless: a Collector was stopped while it could not send. The events stay on disk and are sent after the next start |
| `PermissionDenied` from Elastic | The key is limited to specific indices. Use the ready-made one from Add data |

## Test evidence

### First tests

Done before this repository existed, with the same ARM64 package and real SSH logins.

- A fake username written to spoof the attacker's IP address did not fool the parser.
- With no backend for over 5 minutes and the Collector killed partway through, all 200 events arrived with no duplicates.
- Events took about 80 seconds to appear after reconnecting.

### Trial on the real Pi, 2026-12-31

Collector 0.167.0 run by hand as a normal user, with this config and only the storage folder changed.

- The Collector accepted the config.
- Elastic accepted 6 login events and 134 metric readings, with none refused.
- In a second run, written to a local file instead of Elastic, failed logins over IPv4 and IPv6 produced `ssh_invalid_user` and `ssh_rejected` with the right user and source address. Two usernames crafted to fake the address did not fool it.

IPv6 link-local addresses are logged with the interface name, such as `fe80::1%wlan0`. Elasticsearch's IP parser ignores the part after `%`.

### Installed service, 2026-12-31

- The service runs as its own user, starts at boot, and created its storage folder through `pi-sensor.conf`.
- New failed logins over IPv4 and IPv6 were collected, and Elastic accepted all 14 login events sent by then, with none refused.
- The Collector's own metrics port, 8888, listens only on the Pi itself. The Collector opens no ports to the network.

Not tested yet: a reboot of the Pi.

### Pi-hole log trial on the real Pi, 2026-12-31

- Reproduced the port clash, and showed that binding to `wlan0` avoids it. Both used a spare port and the Pi's own `dnsmasq`, the DNS program Pi-hole is built on.
- The Collector parsed 7 real queries (A, AAAA, TXT, UDP and TCP) correctly, including a long tunnelling-style name and two names that imitate log lines.
- It parsed 5 block lines correctly. These were written by hand from the format in Pi-hole FTL 6.9.1's source code, because Pi-hole isn't installed yet.
- The SSH patterns were run again with the new config and still pass.

### Pi-hole installed, 2026-12-31

- Pi-hole 6.7 (FTL 6.9.1, web 6.6.2) runs next to the USB DNS service, with 85,917 domains on its blocklist.
- From the Mac, an allowed domain resolved over UDP and TCP, and `doubleclick.net` was blocked with `0.0.0.0`.
- The Collector read the real log through its read-only access, and Elastic accepted every event with none refused.
- The `doubleclick.net` block shows up in Elastic's Discover as `dns_blocked`.

Not tested yet: a reboot. The daily log rotation has worked since, see [the first night](#first-night-of-automatic-jobs-2027-01-02).

### Suricata trial on the real Pi, 2026-12-31

Suricata 7.0.10 was run from a temporary folder on simulated traffic, using the options in `pi-sensor.conf`.

| Test | Result |
| --- | --- |
| Port scan, 200 ports in 2 seconds | 1 alert, from the own rule |
| nmap-style web probe | 2 alerts, from the downloaded rules |
| 12 normal web page loads, full rule set | No alerts |
| Full rule set, 53,473 rules | Loaded without errors in 26 s, peak memory 1.2 GB |

The Collector turned those three alerts into the fields above. The SSH and DNS checks were run again with the new config and still pass.

### Suricata installed, 2026-12-31

- Suricata started with 53,840 rules and none failed. It uses about 1.2 GB of memory, which leaves 2.1 GB free on the Pi, and under 1% CPU when idle.
- A slow scan from the Mac, about two ports a second, raised one `PI-SENSOR Possible TCP port scan` alert per minute.
- A fast scan, 200 ports in 1.1 seconds, raised its alert within the same second.
- The scan found ports 22, 53, 80 and 111 open. Port 111 is `rpcbind`, which only NFS file sharing needs, and the Pi has no NFS mounts.
- An nmap-style web probe against Pi-hole's web page raised two alerts from the downloaded rules.
- The Collector passed every alert to Elastic, with none refused.
- The first install reported two failed checks by mistake, because it checked before the rules had finished loading. The script now waits for them; that change has not been run yet.

Known and harmless: Suricata logs a warning that `tpacket-v3` is recommended for capture.

Not tested yet: a real `nmap` scan, the weekly log rotation, and a reboot.

### Detection rules, 2026-12-31

- The Pi recorded 12 of 12 test logins and 80 of 80 test lookups.
- The day's real scan alerts and SSH events were replayed through the same logic in Python. Both rules would have alerted around the test attacks and at no other time.
- The DNS logic flagged the tunnel test and ignored 420 made-up lookups imitating busy normal traffic.
- Elastic accepted all three rules. The three test attacks then ran at 23:52, and Elastic accepted all 302 log events sent by then, with none refused.
- All three alerts showed up in Elastic.
- Email actions were added to all three rules, and the attacks ran again on 2027-01-01 at 00:41. Not every email arrived: the SSH rule had a typo in its recipient address. It was corrected, and the SSH attack ran again at 12:16. Emails from all three rules have now arrived.

### Automatic updates trial, 2027-01-01

Run on the real Pi as a normal user in a temporary folder, with the installed rules standing in for a fresh download.

- A full-size rule update took 38 seconds with 53,839 active rules. Free memory dropped from 2,155 MB to 749 MB at the lowest point, with no swap used.
- New rules led to a restart request, unchanged rules did not, and a broken rule was rejected and the old rules restored.
- Of the Pi's installed packages, 1,336 are covered through Debian and 332 through Raspberry Pi. 16 kernel and firmware packages are held back. Two are not covered: `otelcol-contrib` and `pihole-meta`.
- Nothing on the Pi uses port 111: no network shares, and no service that needs `rpcbind`.

### Securing the Pi, 2027-01-01

- The script finished with all nine checks passing.
- From the Mac, port 111 is closed over IPv4 and IPv6. Ports 22, 53 and 80 are still open, as intended.
- The real rule update ran in 24 seconds and found no changes, so Suricata was not restarted.
- Pi-hole and the Collector kept running, and the Collector reported no errors.

Not seen yet: a nightly rule update that brings new rules, and an automatic system update that installs something. None were waiting on the day or in [the first night](#first-night-of-automatic-jobs-2027-01-02).

### Pi-hole on the Mac, 2027-01-01

- The Mac uses only the Pi for DNS, and six test websites were reachable.
- `doubleclick.net` and `googleadservices.com` resolve to `0.0.0.0`, so they are blocked.
- The Collector picked up 54 new DNS events during the test and refused none. Elastic accepted them without errors.

### Outage test script, simulated on 2027-01-01

Run on the Mac with stand-in commands and shortened times, not on the Pi.

- A healthy run passes and reports the right number of events.
- It fails, as it should, when the block leaks, the Collector gives up on events, the backlog is lost in the kill, or the Collector does not come back.
- Stopping it with Ctrl-C or closing the connection removes the block at once.

### Outage on the real Pi, 2027-01-01

Elastic was unreachable from 14:09:45 to 14:17:17, and the Collector was killed at 14:10:46.

| | Expected | In Elastic | Different |
| --- | --- | --- | --- |
| DNS lookups | 239 | 239 | 239 |
| Failed SSH logins | 11 | 11 | 11 |

- **Kill:** the Collector was back within a second, with the same 56,935 bytes of events waiting as before.
- **Backlog:** it grew to 537,515 bytes, including the Mac's normal DNS lookups. At that rate, the 200 MB queue would hold almost two days of logs.
- **Recovery:** logs were flowing again within 20 seconds. Metrics took about a minute, because logs and metrics each have their own connection, which waits longer after every failed attempt.
- The Collector kept retrying past the 5 minutes after which it gives up by default, and dropped nothing.

Only log events were counted in Elastic, not the metrics.

### Outage test for the gateway, trial on 2027-01-01

The real script ran on the Pi in a temporary folder, with real Collectors, shortened times and a stand-in for Elastic. The installed Collectors were not touched.

- **Healthy runs pass**, and what arrived matched the script's forecast exactly: all logins, and all lookups from before and after the at-risk window, once each.
- **It fails, as it should,** when the block leaks, the gateway gives up on events, the gateway's backlog is only in memory, or the gateway does not come back.
- It refuses to start without the gateway, and stopping it with Ctrl-C removes the block.

### Gateway trial, 2027-01-01

Three Collectors ran on the real Pi as a normal user in a temporary folder: the Pi's config, the gateway, and a stand-in for Elastic. All events were made up, including the SSH log lines.

| Check | Result |
| --- | --- |
| 397 lookups through the gateway | 145 events, and their counts add up to 397 |
| A, AAAA, HTTPS, A and TXT lookups of one name | Two events: four lookups merged, and TXT on its own |
| One name looked up in three different minutes, arriving together | Three events, each in the right minute |
| The three detection rules, replayed in Python on original and merged data | Same attacks found in both |
| 150 each of logins, blocked lookups and alerts, with the gateway killed and the stand-in gone for a while | All arrived exactly once |
| 150 ordinary lookups during the same faults | 111 arrived. The 39 that were waiting to be merged were lost |

The gateway used about 45 MB of its own memory. The saving on made-up lookups says nothing about real traffic. On the Mac's real lookups, counted in Elastic over its first hours with Pi-hole, merging would give 20.7% fewer events with every type kept apart, and 59.4% fewer with IPv4, IPv6 and HTTPS as one. The real figure will be a little lower, because the gateway sends once a minute and can split a minute in two.

A second trial switched from direct sending to the gateway and back, with Elastic gone at the start and a gateway restart in between. All 180 events arrived exactly once, including 60 that were waiting during the switch.

### Gateway installed, 2027-01-01

- The installer finished with all seven checks passing. Both Collectors run without warnings, and the Pi has about 2.1 GB of memory available.
- The gateway and both metrics ports listen on `127.0.0.1` only.
- The three test attacks ran at 15:14. The Pi recorded all 12 failed logins, the 80 DNS lookups were answered and the port scan raised its alert. The gateway sent the events on within 34 seconds of the attacks ending, with no failures.
- All three alerts arrived by email, on data that came through the gateway.
- In the first nine minutes the gateway merged 697 lookups into 364 events. Without the 80 test lookups, which are all different, that is 617 into 284, or 54% fewer. Across all log events the saving was about a third, because blocked lookups are kept in full.

To read the current figures on the Pi, compare `sum` (lookups) with `count` (events):

```bash
ssh pi@raspberrypi.local "curl -s http://127.0.0.1:8889/metrics | grep -E 'dedup.*_(sum|count)'"
```

### Outage with the gateway on the real Pi, 2027-01-01

Elastic was unreachable from 18:48:52 to 18:56:00, and both Collectors were killed at 18:50:14. All nine of the script's checks passed.

| | Created | In Elastic |
| --- | --- | --- |
| Failed SSH logins | 11 | 11 |
| Lookups before the at-risk window | 33 | 33 |
| Lookups that could be in the gateway's memory at the kill | 17 | 2 |
| Lookups after it | 178 | 178 |

- **Loss:** 15 test lookups. The other 2 in that window had either been merged already or not reached the gateway yet. Any of the Mac's own lookups waiting at that moment were lost too, and are not counted here.
- **No duplicates** among the logins and the lookups before and after the window.
- **Kill:** both Collectors were back within about a second, and the gateway still had its 46,891 bytes of waiting events.
- **Backlog:** it grew to 190,251 bytes. The first events left about 26 seconds after the block was removed, and the queue was empty after about a minute and a half.
- Neither Collector gave up on any event, and Pi-hole kept running.

As in the first test, only log events were counted in Elastic, not the metrics.

### First night of automatic jobs, 2027-01-02

| Job | Time | Result |
| --- | --- | --- |
| Pi-hole's log rotation | 00:06 | Worked. The Collector opened the new log 8 seconds later and kept reading |
| Suricata rule update | 04:56 | Worked. No new rules, so Suricata was not restarted |
| Automatic system update | 06:03 | Worked. Nothing to install, and no restart needed |

- No event failed to send overnight, and both Collectors kept running.
- In the 15 hours from 20:07 on 2027-01-01, the gateway merged 8,195 lookups into 4,093 events, or 50.1% fewer. Across all log events the saving was 42.1%. These are interim figures, and a full week is still to be measured.
- Suricata raised 26 low-priority alerts, all for ordinary lookups by the laptop. Each lookup is reported twice: from the laptop to the Pi, and from the Pi to its DNS provider.

Not checked: whether a line was lost in the seconds around the rotation.

## License

MIT, see [LICENSE](LICENSE).
