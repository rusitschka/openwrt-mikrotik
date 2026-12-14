#!/bin/sh
# Offline integration test. All sysfs, clock, log and network inputs are fixtures.
set -eu
cd "$(dirname "$0")/.."
init=files/etc/init.d/ath10k-recovery
worker=files/usr/libexec/ath10k-recovery
test -x "$init" && test -x "$worker" || exit 1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed 's|/sys/|./sys/|g; s|/var/run/|./|g' "$init" > "$tmp/init"
sed 's|/var/run/|./|g; s|/etc/init.d/ath10k-recovery|mock_service|g' \
	files/etc/hotplug.d/ieee80211/95-ath10k-recovery > "$tmp/hotplug"
sed 's|/sys/|./sys/|g; s|/proc/uptime|./uptime|g; s|/tmp/ath10k-|./ath10k-|g;
     s/^collector=\$!$/&; echo "$collector" > collector-pid/' "$worker" > "$tmp/worker"
cd "$tmp"
export PATH="$PWD/bin:$PATH"
mkdir -p bin sys/class/ieee80211 sys/class/net

radio() {
	mkdir -p "sys/class/ieee80211/$1" "devices/$2" "drivers/$3"
	ln -s "$PWD/drivers/$3" "devices/$2/driver"
	ln -s "$PWD/devices/$2" "sys/class/ieee80211/$1/device"
	phy=$1
	shift 3
	for iface in "$@"; do
		mkdir -p "sys/class/net/$iface"
		ln -s "$PWD/sys/class/ieee80211/$phy" "sys/class/net/$iface/phy80211"
	done
}
radio phy3 a000000.wifi ath10k_ahb home iot
radio phy0 a800000.wifi ath10k_ahb other
radio band5 0000:01:00.0 ath10k_pci guest-5g.2
radio phy7 unrelated ath9k ignored

procd_open_instance() { echo "instance $1" >> service; }
procd_set_param() { echo "$*" >> service; }
procd_close_instance() { echo close >> service; }
. ./init
mock_service() {
	case "$1" in
		enabled) [ ! -f disabled ] ;;
		reload) : > service; start_service ;;
		*) exit 1 ;;
	esac
}
hotplug() { ACTION="$1"; . ./hotplug; }
start_service
test ! -e service
mkdir -p sys/module/ath10k_core
touch disabled
hotplug add
test ! -e service
rm disabled
hotplug change
test ! -e service
hotplug add
test "$(grep -c '^instance ' service)" = 3
test "$(grep -c '^respawn ' service)" = 3
test "$(grep -c '^term_timeout 15$' service)" = 3
for pair in 'phy3 a000000.wifi' 'phy0 a800000.wifi' 'band5 0000:01:00.0'; do
	grep -Fxq "command /usr/libexec/ath10k-recovery $pair" service
done
echo 'PASS procd starts one instance per supported radio'
mv sys/class/ieee80211/phy3 offline
hotplug remove
test "$(grep -c '^instance ' service)" = 2
mv offline sys/class/ieee80211/phy3
hotplug add
test "$(grep -c '^instance ' service)" = 3
stop_service
: > service
hotplug add
test ! -s service
echo 'PASS late discovery and driver reload, respecting stop and disable'

cat > bin/logread <<'EOF'
#!/bin/sh
echo "$*" >> reader-args
if [ "$scenario" = stop ] || [ "$scenario" = listen ] || [ "$scenario" = blocked ]; then
	echo $$ > reader-pid
	[ "$scenario" = listen ] || cat events
	exec /bin/sleep 20
fi
cat events
if [ -f next-event ]; then
	n=0
	while [ "$n" -lt 50 ]; do
		n=$((n + 1))
		if [ -e returned ]; then cat next-event; exit 0; fi
		/bin/sleep 0.1
	done
	exit 1
fi
EOF
cat > bin/ubus <<'EOF'
#!/bin/sh
[ "$1 $2" = '-t 3' ] || exit 1
case "$3" in
	list)
		[ "$4" = 'hostapd.*' ] || exit 1
		echo list >> lists
		case "$scenario" in
			transient) [ "$(wc -l < lists)" -gt 1 ] || exit 1 ;;
			blocked|deadline)
				if [ ! -s lookup-pid ]; then
					echo $$ > lookup-pid
					trap '' TERM
					exec /bin/sleep 20
				fi ;;
			disappears)
				if [ -f lost ]; then echo hostapd.home; exit 0; fi ;;
			slow-bss)
				if [ "$(wc -l < lists)" -lt 3 ]; then echo hostapd.home; exit 0; fi ;;
			late)
				if [ ! -f returned ]; then echo hostapd.home; exit 0; fi ;;
			outage) [ "$(wc -l < lists)" -gt 3 ] || exit 1 ;;
			empty) exit 0 ;;
		esac
		printf '%s\n' hostapd.home hostapd.iot hostapd.other hostapd.guest-5g.2 hostapd.ignored ;;
	call)
		echo "$4 $5 $6" >> requests
		case "$scenario:$4" in
			partial:hostapd.iot) exit 1 ;;
			recovery:hostapd.iot) [ -e returned ] || exit 1 ;;
			disappears:hostapd.iot) touch lost; exit 1 ;;
			call-deadline:hostapd.iot)
				if [ ! -s call-pid ]; then echo $$ > call-pid; exec /bin/sleep 20; fi ;;
			rejoin:hostapd.home) touch rejoined ;;
			concurrent:hostapd.home)
				touch blocked
				for n in 1 2 3 4 5; do
					[ ! -e released ] || exit 0
					/bin/sleep 1
				done
				touch timed-out; exit 1 ;;
		esac ;;
	*) exit 1 ;;
esac
EOF

cat > bin/iw <<'EOF'
#!/bin/sh
[ "$1" = dev ] && [ "$3" = station ] || exit 1
case "$2" in
	home) addr=02:00:00:00:00:01 ;;
	iot) addr=02:00:00:00:00:02 ;;
	other) addr=02:00:00:00:00:03 ;;
	guest-5g.2) addr=02:00:00:00:00:04 ;;
	*) exit 1 ;;
esac
case "$4" in
	dump)
		echo "$2" >> queried
		if [ "$scenario" = iw-deadline ] && [ ! -s iw-pid ]; then
			echo $$ > iw-pid
			exec /bin/sleep 20
		fi
		[ "$scenario" != dump-error ] || exit 1
		[ "$scenario" != idle ] || exit 0
		echo "Station $addr (on $2)"
		echo "connected time: 6000 seconds"
		echo "Station invalid (on $2)"
		echo "Station ff:ff:ff:ff:ff:ff (on $2)"
		if [ "$2" = home ]; then
			echo "Station 02:00:00:00:00:05 (on $2)"
			echo "connected time: 1 seconds"
		fi ;;
	get)
		echo "$2 $5" >> checked
		echo "Station $5 (on $2)"
		age=6000
		[ "$5" != 02:00:00:00:00:05 ] || age=1
		case "$scenario:$2" in
			rejoin:iot) [ ! -e rejoined ] || age=1 ;;
			moved:iot)
				rm sys/class/net/iot/phy80211
				ln -s "$PWD/sys/class/ieee80211/phy0" sys/class/net/iot/phy80211 ;;
			queued:iot) echo 'associated at [boottime]: 1003.000s' ;;
			queued:home) read -r now rest < uptime; age=$((now - 1003)) ;;
			reassoc:iot) printf '\tassociated at [boottime]:\t1004.000s\n' ;;
			older:iot) printf '\tassociated at [boottime]:\t980.250s\n'; age=1 ;;
			boundary:iot) echo 'associated at [boottime]: 1000.000s' ;;
			badstamp:iot) echo 'associated at [boottime]: invalid' ;;
			missing-age:iot) exit 0 ;;
			vanished:iot) exit 1 ;;
		esac
		echo "connected time: $age seconds" ;;
	*) exit 1 ;;
esac
EOF

cat > bin/sleep <<'EOF'
#!/bin/sh
echo "$1" >> delays
if [ "$scenario" = stop ]; then
	echo $$ > timer-pid
	exec /bin/sleep 20
fi
if [ "$scenario" != concurrent ]; then
	read -r now rest < uptime
	if [ "$scenario" = queued ] && [ "$now" = 1000 ]; then
		# Let the second notice arrive during the first settling period.
		echo "1001 0" > uptime
		touch returned
		/bin/sleep 1
	fi
	echo "$((now + $1)) 0" > uptime.tmp
	mv uptime.tmp uptime
fi
EOF
cat > bin/logger <<'EOF'
#!/bin/sh
echo "$*" >> logs
case "$scenario:$*" in
	recovery:*"recovery partial"*|late:*"recovery complete"*)
		echo "1060 0" > uptime
		touch returned ;;
esac
if [ "$scenario" = expiry ] && [ ! -e advanced ]; then
	echo "1309 0" > uptime
	touch advanced returned
fi
EOF
chmod +x bin/*

event='Mon Dec 14 17:25:09 2026 kern.info kernel: [2015769.487778] ath10k_ahb a000000.wifi: device successfully recovered'
pci='Mon Dec 14 17:25:10 2026 kern.info kernel: [   18.223456] ath10k_pci 0000:01:00.0: device successfully recovered'
reset_case() {
	export scenario="$1"
	rm -f returned next-event collector-pid reader-pid timer-pid lookup-pid call-pid iw-pid
	echo '1000 0' > uptime
	echo "$event" > events
	for file in logs queried checked requests delays lists reader-args; do
		: > "$file"
	done
}
run_worker() {
	rc=0
	sh worker "$@" || rc=$?
	test "$rc" = 1
	grep -Fq "$1 kernel log stream ended" logs
}
home='hostapd.home del_client {"addr":"02:00:00:00:00:01","reason":3,"deauth":true}'
iot='hostapd.iot del_client {"addr":"02:00:00:00:00:02","reason":3,"deauth":true}'
expected=$(printf '%s\n' "$home" "$iot")

reset_case clock
cat >> events <<'EOF'
Mon Dec 14 17:25:04 2026 kern.warn kernel: [2015764.602269] ath10k_ahb a000000.wifi: SWBA overrun on vdev 2, skipped old beacon
Mon Dec 14 17:25:07 2026 kern.info kernel: [2015767.545747] ieee80211 phy0: Hardware restart was requested
Mon Dec 14 17:25:09 2026 user.info kernel: [2015769.487778] ath10k_ahb a000000.wifi: device successfully recovered
Mon Dec 14 17:25:09 2026 kern.info kernel: [2015769.487778] ath11k_ahb a000000.wifi: device successfully recovered
Mon Dec 14 17:25:09 2026 kern.info kernel: [2015769.487778] ath10k_ahb unknown: device successfully recovered
EOF
echo "$pci" >> events
echo "$event" >> events
run_worker phy3 a000000.wifi
run_worker band5 0000:01:00.0
grep -Fxq -- '-f -z 0 -e device successfully recovered$' reader-args
test "$(cat queried)" = "$(printf 'home\niot\nhome\niot\nguest-5g.2')"
test "$(cat delays)" = "$(printf '5\n2\n2\n5\n2\n2\n5\n2\n2')"
test "$(grep -c 'suppressed' logs)" = 1
test "$(cat requests)" = "$expected
hostapd.guest-5g.2 del_client {\"addr\":\"02:00:00:00:00:04\",\"reason\":3,\"deauth\":true}"
echo 'PASS live AHB/PCI events with clocks skewed both ways, filtering, cooldown, exact ban-neutral payload'

reset_case expiry
echo "$event" > next-event
run_worker phy3 a000000.wifi
test "$(cat requests)" = "$expected
$expected"
echo 'PASS same-radio cooldown expires after 300 seconds'

reset_case queued
echo "$event" | sed 's/2015769/2015770/;s/17:25:09/17:25:10/' > next-event
run_worker phy3 a000000.wifi
test "$(grep -c 'recovery idle' logs)" = 2
test "$(grep -c '^iot ' checked)" = 2
test ! -s requests
echo 'PASS queued recoveries preserve fresh associations with either boottime or station age'

reset_case slow-bss
run_worker phy3 a000000.wifi
test "$(cat requests)" = "$expected"
test "$(cat queried)" = "$(printf 'home\niot')"
test "$(cat delays)" = "$(printf '5\n2\n2')"
grep -q 'recovery complete attempts=3 accepted=2 errors=0' logs
echo 'PASS a single recovery reaches a late BSS on the final scan without repeating earlier work'

reset_case rejoin
run_worker phy3 a000000.wifi
grep -Fxq 'iot 02:00:00:00:00:02' checked
test "$(cat requests)" = "$home"
echo 'PASS freshly rejoined clients skipped after station dump'
for mode in reassoc older boundary badstamp; do
	reset_case "$mode"
	run_worker phy3 a000000.wifi
	case "$mode" in
		older) test "$(cat requests)" = "$expected" ;;
		badstamp) test "$(cat requests)" = "$home"; grep -q 'recovery partial' logs ;;
		*) test "$(cat requests)" = "$home"; grep -q 'recovery complete' logs ;;
	esac
done
echo 'PASS association boottime takes precedence over station age, including same-second and malformed values'

reset_case transient
run_worker phy3 a000000.wifi
test "$(cat requests)" = "$expected"
grep -q 'recovery complete attempts=3 accepted=2 errors=0' logs
reset_case outage
echo "$event" >> events
run_worker phy3 a000000.wifi
test "$(cat requests)" = "$expected"
test "$(cat delays)" = "$(printf '5\n2\n2\n5\n2\n2')"
grep -q 'hostapd lookup failed' logs
grep -q 'recovery failed attempts=3 accepted=0 errors=1' logs
grep -q 'recovery complete attempts=3 accepted=2 errors=0' logs
echo 'PASS bounded retries and no cooldown on total failure'

reset_case partial
run_worker phy3 a000000.wifi
test "$(grep -Fxc "$home" requests)" = 1
test "$(grep -Fxc "$iot" requests)" = 3
grep -q 'recovery partial attempts=3 accepted=1 errors=1' logs
for failure in empty dump-error idle vanished missing-age; do
	reset_case "$failure"
	run_worker phy3 a000000.wifi
	case "$failure" in
		idle) test ! -s requests; grep -q 'recovery idle attempts=3' logs ;;
		empty|dump-error) test ! -s requests; grep -q 'recovery failed attempts=3' logs ;;
		*) test "$(cat requests)" = "$home"; grep -q 'recovery partial attempts=3' logs ;;
	esac
done
echo 'PASS partial, failed and idle outcomes, no repeat for accepted clients'

reset_case disappears
run_worker phy3 a000000.wifi
grep -q 'recovery partial attempts=3 accepted=1 errors=1' logs
test "$(cat requests)" = "$expected"
for mode in recovery late; do
	reset_case "$mode"
	echo "$event" | sed 's/2015769/2015829/;s/17:25/17:26/' > next-event
	run_worker phy3 a000000.wifi
	test "$(grep -Fxc "$home" requests)" = 1
	if [ "$mode" = recovery ]; then
		grep -q 'recovery partial attempts=3 accepted=1 errors=1' logs
		test "$(grep -Fxc "$iot" requests)" = 4
	else
		test "$(grep -Fxc "$iot" requests)" = 1
	fi
	grep -q 'recovery complete attempts=3 accepted=1 errors=0' logs
done
echo 'PASS failed and newly visible clients can recover inside the cooldown for another client'

wait_for() {
	for n in 1 2 3 4 5; do
		[ ! -e "$1" ] || return 0
		/bin/sleep 1
	done
	echo "Timed out waiting for $1" >&2
	return 1
}
reset_case concurrent
echo "$pci" >> events
run_worker phy3 a000000.wifi &
first=$!
wait_for blocked
run_worker band5 0000:01:00.0
grep -q 'band5 recovery complete' logs
touch released
wait "$first"
test ! -e timed-out
grep -q 'phy3 recovery complete' logs
echo 'PASS second radio completes while the first is blocked'

reset_case moved
run_worker phy3 a000000.wifi
test "$(cat requests)" = "$home"
grep -q 'iot radio changed during station check' logs
grep -q 'recovery partial attempts=3 accepted=1 errors=1' logs
rm sys/class/net/iot/phy80211
ln -s "$PWD/sys/class/ieee80211/phy3" sys/class/net/iot/phy80211
echo 'PASS interface moved to another radio before request'

assert_stopped() {
	local pid
	pid=$(cat "$1")
	case "$pid" in ''|*[!0-9]*) echo "Invalid PID in $1" >&2; exit 1 ;; esac
	test "$pid" -gt 1
	if kill -0 "$pid" 2>/dev/null; then
		echo "Orphaned child $1" >&2
		exit 1
	fi
}

for mode in deadline call-deadline iw-deadline; do
	reset_case "$mode"
	started=$(date +%s)
	run_worker phy3 a000000.wifi
	test "$(( $(date +%s) - started ))" -lt 15
	grep -q 'command killed at deadline' logs
	grep -q 'recovery complete attempts=3 accepted=2 errors=0' logs
	case "$mode" in
		deadline) assert_stopped lookup-pid ;;
		call-deadline) assert_stopped call-pid ;;
		iw-deadline) assert_stopped iw-pid ;;
	esac
done
echo 'PASS hung lookup, method call and iw dump reach the deadline and retry'

for mode in listen stop blocked; do
	reset_case "$mode"
	sh worker phy3 a000000.wifi &
	worker_pid=$!
	wait_for reader-pid
	wait_for collector-pid
	case "$mode" in
		stop) wait_for timer-pid ;;
		blocked) wait_for lookup-pid ;;
	esac
	started=$(date +%s)
	kill "$worker_pid"
	wait "$worker_pid"
	test "$(( $(date +%s) - started ))" -lt 4
	assert_stopped reader-pid
	assert_stopped collector-pid
	case "$mode" in
		stop) assert_stopped timer-pid ;;
		blocked) assert_stopped lookup-pid ;;
	esac
	test ! -s requests
	test -z "$(find . -name 'ath10k-recovery.*')"
done
echo 'PASS prompt shutdown while idle, settling or blocked with reader, collector, timer and command PID checks'
