# A Raspberry Pi security sensor that survives losing its backend

I turned a Raspberry Pi 4 into a small security sensor. It collects SSH logins, DNS lookups and intrusion alerts, turns them into searchable fields with an OpenTelemetry (OTel) Collector, and sends them to Elastic, which emails me when something looks like an attack.

Collecting the data was the easy part. The questions I cared about were:

- **Buffering:** what happens to events when Elastic can't be reached?
- **Data volume:** what is worth sending, and what should never leave the Pi?
- **Sampling:** can security data be thinned out without blinding the detections?

All three are built, and the numbers below come from the running sensor or its tests.

## How it fits together

```mermaid
flowchart LR
  subgraph pi["Raspberry Pi 4, 4 GB"]
    ssh["SSH and sudo logs"] --> col["Collector<br/>parse, filter, buffer on disk"]
    dns["Pi-hole DNS log"] --> col
    sur["Suricata alerts"] --> col
    met["Pi metrics"] --> col
    col --> gw["Gateway Collector<br/>merge DNS lookups, buffer on disk"]
  end
  gw --> es["Elastic Cloud Serverless"]
  es --> mail["Email alert"]
```

| Part | Memory on the Pi |
| --- | --- |
| Suricata with about 53,800 rules | 1.2 GB |
| OTel Collector | 240 MB |
| Gateway, a second Collector | About 45 MB extra |
| Pi-hole | 14 MB |

That leaves about 2.1 GB available.

## Buffering

By default, the Collector keeps waiting events in memory and gives up on them after five minutes of failed attempts. A restart or a longer outage would therefore lose data, and an attacker who can cut the connection would get an unrecorded window. These settings change that:

```yaml
retry_on_failure:
  enabled: true
  max_interval: 60s
  max_elapsed_time: 0s          # never give up
sending_queue:
  enabled: true
  storage: file_storage         # on disk, not in memory
  sizer: bytes
  queue_size: 200_000_000       # about 200 MB each for logs and metrics
  block_on_overflow: true
```

- **The limit is in bytes**, because on a small SD card the useful question is how much disk the queue can take.
- **A full queue makes the Collector stop reading instead of dropping events.** The Pi-hole log is a file on disk, so the Collector should be able to carry on later from where it stopped. The journal is different: Raspberry Pi OS keeps it in memory, so a reboot while the queue is full would lose login events that hadn't been read yet. I haven't tested a full queue.

### Testing it

Before adding the gateway, I blocked the Pi's outgoing HTTPS for 7.5 minutes, killed the Collector with `SIGKILL` after the first minute, and created uniquely named test events throughout. Unique names show loss and duplicates separately. I repeated the test later [with the gateway](#what-it-costs).

| | Created | Arrived in Elastic | Different |
| --- | --- | --- | --- |
| DNS lookups | 239 | 239 | 239 |
| Failed SSH logins | 11 | 11 | 11 |

- The Collector was back within a second, with the same 56,935 bytes waiting as before the kill.
- The backlog reached 538 kB. At that rate, the log queue would last almost two days.
- Logs were flowing again within 20 seconds of reconnecting. Metrics took about a minute, because each signal has its own connection, and each waits longer after every failed attempt.

### Two mistakes in the test itself

Both would have given me a pass that meant nothing:

1. **I first planned to kill the Collector halfway through.** A restart resets the five-minute clock, so neither half would have been long enough to show whether it gives up. The kill now comes early, followed by 6.5 minutes of outage.
2. **My check for "the backlog survived the kill" only asked whether anything was waiting.** New events arrive within seconds, so it passed even when the backlog was gone. I found this by simulating a lost backlog and seeing the script say OK.

## Data volume

These are the events from one 30-minute window with a single laptop using Pi-hole, before the gateway was added. About 200 of the DNS events came from the outage test.

| Source | Collected |
| --- | --- |
| DNS questions and blocks | 2,746 |
| SSH and sudo | 38 |
| Suricata alerts | 10 |
| Metric readings | 4,252 |

DNS makes up 98% of the log events, so that is where filtering pays off. Metrics are steady at 142 readings a minute, or about 204,000 a day, whether or not anything happens.

What I drop on the Pi, before it costs bandwidth or storage:

- **DNS answers, forwards and cache hits.** The detections only need who asked for what, and what was blocked. In a small trial this kept 12 of 30 log lines.
- **Everything from Suricata except alerts.** It can also log every connection and DNS lookup, but Pi-hole already covers DNS.
- **Journal fields other than the message, severity and program name.**

## Sampling: merge, don't discard

Working through the detections showed me why random sampling is a poor fit for security data:

- **Rare events are the valuable ones.** Ten Suricata alerts in half an hour cost almost nothing to keep.
- **The detections count things.** The DNS tunnel rule looks for 50 different names under one domain in five minutes. Keep one lookup in ten, and a real tunnel has to be ten times as busy to be noticed.

So I added a gateway: a second Collector between the Pi's Collector and Elastic that treats each kind of data differently.

| Data | What the gateway does |
| --- | --- |
| SSH, Suricata alerts, blocked DNS | Keeps everything |
| Repeated lookups of a name by one device in the same minute | Merges them into one event with a count |
| Metrics | Passes them on unchanged |

Merging keeps every different name, which is what the tunnel rule needs. After the gateway went live, I ran all three test attacks again, and all three alerts arrived.

### What it saves

| Measured on real lookups | Fewer lookup events |
| --- | --- |
| Estimate, every record type kept apart | 20.7% |
| Estimate, IPv4, IPv6 and HTTPS lookups counted as one | 59.4% |
| The running gateway, first nine minutes (617 lookups, 284 events) | 54% |

- **The first version was barely worth running.** Devices often ask for a name's IPv4, IPv6 and HTTPS records at once, and I had counted those as different lookups. Other types, such as TXT, which DNS tunnels often use, stay separate.
- **The running gateway saves a little less than the estimate.** It covers a different and much shorter period. It also sends once a minute, and that moment can split a minute in two.
- **Across all log events the saving is about a third**, because blocked lookups are kept in full.

### What it costs

Lookups waiting to be merged are in memory, for up to a minute. To see what that costs, I ran the outage test again with the gateway in place. This time I killed both Collectors at once, 25 seconds after a merge, so that some lookups were sure to be waiting.

| | Created | Arrived in Elastic |
| --- | --- | --- |
| Failed SSH logins | 11 | 11 |
| DNS lookups before the kill | 33 | 33 |
| DNS lookups that could be in memory at the kill | 17 | 2 |
| DNS lookups after the kill | 178 | 178 |

- **The crash cost 15 test lookups**, plus any of my laptop's own that were waiting at that moment. The outage itself, just over seven minutes long, cost nothing.
- **Logins, alerts and blocked lookups are safe.** They skip the merging and go straight to the disk queue. In a separate trial with made-up events, all 450 of them survived a killed gateway, each arriving once.
- **A DNS tunnel could lose up to a minute of its lookups** if the gateway crashed at that moment. The rule looks at five minutes at a time, so a tunnel that keeps running should still be noticed.
- **Ordinary lookups arrive up to a minute later.**
- **The defaults could have misled the detections.** A merged event normally gets the time it was sent. After an outage, old lookups would then look like new activity. The gateway keeps the original time and merges by the minute in which a lookup happened.

## Detections

Three rules run in Elastic every minute. Each has a harmless test attack, and each has sent me an email.

| Rule | Alerts when, within five minutes |
| --- | --- |
| Port scan | Suricata sees 50 new connections from one source in a minute |
| Repeated failed SSH logins | One source fails 10 times |
| Possible DNS tunnel | One device looks up 50 different, long names under one domain |

Attackers choose some of the text in these logs, such as usernames and domain names. I tested usernames written to look like a different source address, and domain names that imitate log lines. Neither fooled the parsing.

## What surprised me

- **With key-only SSH there are no "Failed password" lines.** Rejected logins show up as `Invalid user` and `Connection closed by invalid user`, so a rule built on the usual message would never fire.
- **Suricata's default settings ignore attackers on the home network.** Many rules only match traffic from outside. Counting every source as a possible attacker raised two alerts for a web probe, where the defaults raised one.
- **Automatic updates would have skipped `libc6`.** Debian's defaults cover Debian's packages only, and 332 packages on this Pi come from Raspberry Pi's own source.
- **An alert isn't finished until it reaches someone.** One rule fired correctly but sent its email to a mistyped address. Only testing all the way to the inbox showed it.

## Limits

- On WiFi, Suricata sees the Pi's own traffic, not the rest of the network.
- Very slow scans, password guessing from many sources and slow DNS tunnels would go unnoticed.
- The DNS rule's limits have had little real browsing to prove themselves against.
- I tested killing the Collector, not cutting the power. The Collector's disk storage doesn't force every write to disk by default, so a power cut could lose recent events.
- In both outage tests I counted log events in Elastic, not metrics.
- The gateway runs on the same Pi, so it doesn't protect against losing the Pi itself. The 54% comes from nine minutes of one laptop's lookups.

## What's next

1. Measure the gateway's saving over a full week.
2. Add a second backend behind the gateway, without touching the Pi's own Collector.

The configuration, install scripts and tests are in this repository. The [README](README.md) has the setup steps and the full test evidence.
