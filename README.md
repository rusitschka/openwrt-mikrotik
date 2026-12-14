# openwrt-mikrotik

This script builds OpenWRT via Docker images/containers, i.e. Docker is your only build dependency.

Tested versions of OpenWRT:

* 24.10.0

## Configuring

The default target is ipq40xx for Mikrotik hAP ac2 and cAP ac.

You can add new targets by creating files in configs, similar to ipq40xx. A config will get merged
with common.txt which basically contains all the packages you'd like to have in the image.

To create new configs use

```bash
./build.sh docker config
```

which runs OpenWRTs menuconfig. Use the resulting
output to create new config files with the name of your choice.

## Building firmware images

To build OpenWRT execute:

```bash
./build.sh
```

The default target is `ipq40xx`. If you'd like to use a different target run the script like this:

```bash
TARGET=ath79 ./build.sh
```

This will use `configs/ath79.txt` as config.

You can also build multiple targets at the same time:

```bash
TARGET=ipq40xx,ath79,rtl838x ./build.sh
```


To build the master branch of OpenWRT use:

```bash
OPENWRT_VERSION=master ./build.sh
```

To build a tagged 24.10.0 OpenWRT version which supports hAP ac2 and cAP ac use for example:

```bash
OPENWRT_VERSION=v24.10.0 ./build.sh
```

To build a branch, use the branch name, e.g.:

```bash
OPENWRT_VERSION=openwrt-24.10 ./build.sh
```

After the script finishes the resulting target builds are
copied from the Docker container to the `build` folder in the local
file system. The resulting Docker images/containers will be up to
12G each in size and can be deleted after the build finished.

The whole process takes about 45 minutes on a modern CPU.

To clean the build files and force a fresh next build execute:

```bash
./build.sh clean
```

To get shell access to the build environment (useful for debugging):

```bash
./build.sh shell
```

## ath10k recovery watchdog

After a radio restart, a Wi-Fi client can remain associated while traffic
has stopped. See the [upstream AP recovery discussion](https://lore-kernel.gnuweeb.org/ath10k/20261210113649.3085487-1-fmaurer@disroot.org/T/).
This workaround asks affected clients to reconnect. It cannot prevent
firmware failures and can briefly interrupt healthy older sessions.

The shared overlay installs `/etc/init.d/ath10k-recovery` and
`/usr/libexec/ath10k-recovery`. OpenWrt enables the service during image
assembly. Each detected ath10k AHB or PCI radio has its own `procd` worker.
The `ieee80211/95-ath10k-recovery` hotplug hook rescans on PHY addition and
removal, including after boot. It respects manual stops and disabled services.

The default `ipq40xx` profile covers hAP ac² and cAP ac. Discovery uses
the driver and device links under `/sys/class/ieee80211`. There is no host,
radio number, band, SSID or interface list to maintain. The same image also
covers devices serving Wi-Fi alongside other roles, such as a gateway.
Only hostapd interfaces belonging to the recovered radio are eligible.
Other Wi-Fi drivers and devices without ath10k have no workers.

* Follow live kernel messages with `logread`. Only a matching radio's
  `device successfully recovered` message triggers a check. Use uptime
  at receipt, since kernel timestamps can drift relative to uptime. A
  separate reader timestamps notices even while a recovery is in progress.
* Wait five seconds. Recheck each station with `iw` and verify its radio
  immediately before the hostapd request. Prefer `associated at [boottime]`
  over station age. Skip associations from the event second or later.
  Use `connected time` only if the timestamp is absent. Leave existing
  hostapd bans untouched.
* Limit each `ubus` or `iw` command to four seconds, including lookups.
  The timer uses BusyBox ash's timed read. No timeout package is required.
  On shutdown the worker stops its command, timer, collector and log reader.
* Scan hostapd three times, waiting two seconds between scans. This catches
  late interfaces even after a successful first scan. Skip interfaces that
  were processed successfully and retry failures within those three scans.
  Keep unresolved errors even if an interface disappears. Only accepted
  interface and client pairs enter a five-minute cooldown. A new event
  can still retry failed clients and reach newly visible ones. A worker
  restart clears its cooldowns.
* The `ath10k-recovery` syslog summary counts accepted requests and
  unresolved errors. `attempts` counts scans. `complete` and `partial`
  describe request processing. Neither confirms a client reconnected.
  `failed` means errors prevented all requests, `idle` means none were
  needed, and `suppressed` indicates a cooldown.

The offline suite simulates sysfs, kernel messages, station lists and
hostapd responses. It covers late radios and interfaces, queued events, retries,
ban preservation, client changes, concurrent recovery, logging, stalled
commands and shutdown. Run it from the project root using macOS sh or
BusyBox ash with timed read support.

```bash
set -euo pipefail
umask 077
logdir=$(mktemp -d "${TMPDIR:-/tmp}/ath10k-recovery-tests.XXXXXX")
logfile="$logdir/tests.log"
sh tests/ath10k_recovery.sh 2>&1 | tee "$logfile"
```

## ath10k AQL mitigation

The image includes a test mitigation for ath10k Wi-Fi stalls where the kernel logs
`ath10k... failed to lookup txq` and clients disconnect or stall. This matches
[OpenWrt issue #9455](https://github.com/openwrt/openwrt/issues/9455), where
disabling AQL through debugfs is reported as a workaround.

At boot, `/etc/init.d/ath10k-aql-disable` tries to disable AQL on all radios:

```sh
for aql in /sys/kernel/debug/ieee80211/phy*/aql_enable; do
    [ -e "$aql" ] && echo 0 > "$aql"
done
```

Treat this as a test mitigation. Monitor whether `ath10k` txq lookup errors,
Wi-Fi stalls, and client disconnect counts drop after deploying the image.

## Prometheus monitoring

`configs/common.txt` includes `prometheus-node-exporter-lua` plus the filesystem
and OpenWrt collectors. Dependencies pull in LuaSocket and the matching uHTTPd Lua
module. `ipq40xx`, `hap-ac2` and `ath79` also include `wifi` and `wifi_stations`;
`rtl838x` includes neither Wi-Fi collector.

The exporter uses the **unmodified upstream init script and enabled default**.
Fresh installs use upstream configuration, listening on loopback port 9100 until
Ansible selects the management interface. No custom build-time disablement,
startup scripts, firewall helpers or upgrade recovery hooks are installed.

Ansible configures two normal UCI firewall rules: allow the monitoring IPv4 source
to the management address/port, then drop other traffic to that port (IPv4 and
IPv6). It stops/disables the exporter before configuration, checks/reloads the
firewall, then enables and starts the standard service. Each configuration run
briefly interrupts monitoring. Firewall setup failure leaves it stopped/disabled.
Once enabled, normal startup/respawn uses upstream behavior with no firewall gate.

Ordinary reboots retain enablement. Settings-preserving sysupgrade retains the
firewall and exporter configuration under `/etc/config/`; the image's enabled
default resumes monitoring without another Ansible run. OpenWrt's standard
disabled-service backup keeps explicitly disabled services disabled. Fresh installs
still need Ansible to configure remote monitoring.
All seven devices run image `2026-11-21-08-23-35`, flashed by the operator on
2026-11-21, with the native Prometheus Ansible configuration deployed. APs and
Gateway reported 15 healthy collectors; Switch reported 13 without Wi-Fi packages.
Zotac scraping and blocked unauthorized IPv4/IPv6 access were verified. All seven
hosts are linked to the shared production Zabbix template. Switch still has
unsupported items for an exporter-advertised nonexistent `switch.1` and retained
errors on unused Wi-Fi items after an outage; see `ansible-openwrt/zabbix/README.md`.
Entrance was flashed a second time: exporter settings, enabled service and native
firewall rules persisted and monitoring resumed without rerunning Ansible.
Ansible monitoring now defaults to enabled; Switch keeps Wi-Fi explicitly disabled.

Use the single Zabbix template in `ansible-openwrt/zabbix/`. Wi-Fi defaults to on;
set `{$OPENWRT.WIFI.ENABLED}=0` for Switch. Build output size still needs validation
before flashing.

### Local integration tests

`tests/prometheus_boot.py` exercises the actual rootfs service-selection code and
runs the Ansible role against a disposable OpenWrt Docker container. It requires
the local `openwrt-mikrotik-root-openwrt` source volume, build image
`openwrt-mikrotik`, and an OpenWrt 25.12.6 ARM64 fixture with `/sbin/init`, fw4 and
exporter packages. The sibling `ansible-openwrt` checkout needs its existing venv
and the `community.openwrt`/`community.docker` collections (set
`ANSIBLE_COLLECTIONS_PATH` if installed outside the default search path). Cached `postgres:17-alpine` supplies an HTTP test peer.
No production devices are contacted.

With `FIXTURE_IMAGE` set to the local fixture image:

```bash
set -euo pipefail
umask 077
logdir=$(mktemp -d "${TMPDIR:-/tmp}/openwrt-monitoring-tests.XXXXXX")
logfile="$logdir/tests.log"
python3 tests/prometheus_boot.py --image "$FIXTURE_IMAGE" 2>&1 | tee "$logfile"
```

Coverage includes upstream default enablement, fresh loopback startup, saved
enabled/disabled service state, standard-service reboot, native
firewall access restrictions, unrelated include/file preservation, native rule
ownership and pending-edit checks, earlier input/SYN-chain accept rejection,
failed/interrupted reload and retry, stale live rules and check mode. This does
not build a complete firmware image or flash hardware.
