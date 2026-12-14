<p align="center">
  <img src="screenshots/banner.png" alt="nicwatch for ESXi 6.7: Un-wedges a hung Intel I219-LM NIC without anyone at the box." width="100%">
</p>

<p align="center">
  <img alt="ESXi 6.7" src="https://img.shields.io/badge/ESXi-6.7-607078?logo=vmware&logoColor=white">
  <img alt="POSIX sh" src="https://img.shields.io/badge/POSIX-sh-4EAA25">
  <img alt="Intel I219-LM" src="https://img.shields.io/badge/Intel-I219%E2%80%93LM-0071C5">
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-8957e5"></a>
</p>

A small watchdog for ESXi 6.7 hosts whose onboard **Intel I219-LM** (driver
`ne1000`) gets stuck after a network cable is unplugged and plugged back in:
the switch shows the link up, but the host sends nothing until it is rebooted.

`nicwatch` notices that state and fixes it without anyone at the box. It first
resets the NIC, and if that doesn't help it shuts the VMs down cleanly and
reboots the host.

## The problem

Seen on Lenovo ThinkCentre M700 Tiny hosts (Intel I219-LM) running
**ESXi 6.7.0 build 19195723** with the inbox driver **`ne1000 0.8.4-2vmw.670.2.48`**.
Similar small PCs (other ThinkCentre Tiny, HP EliteDesk/ProDesk Mini, Dell
OptiPlex Micro, Intel NUC with I219 variants) use the same chip and driver.

After a cable move, `/var/log/vmkernel.log` shows the link come up and then:

```
2026-12-09T11:41:18Z ... INFO (ne1000): vmnic0: Link is Up
2026-12-09T11:41:23Z ... INFO (ne1000): hardware TX hang detected on vmnic0
... the driver resets the adapter, the link comes up, TX hangs again ...
```

The driver resets the adapter, the link comes back, and it hangs again, every
~15 seconds. In one case this repeated **about 1,140 times over 6 hours** until
the host was rebooted by hand. Meanwhile:

- the switch port is up/up at 1000 Mb/s, but its input counter never moves;
- the host and every VM on it are unreachable (one NIC, no out-of-band access);
- anything clustered across hosts sees that node vanish. In our case, a DRBD
  pair on two such hosts ended up in split brain, and a Kubernetes control plane
  with 2 of its 3 nodes on the stuck host lost quorum.

It is intermittent: a later cable pull on the same host logged a single TX hang,
the driver's reset worked, and the link came back in 5 seconds.

### What we ruled out

| Suspect | Result |
|---|---|
| EEE (Energy Efficient Ethernet) | Not it. ESXi 6.7 has no EEE control (`esxcli network nic eee` doesn't exist, `ne1000` has no such module parameter), and the switch (Cisco 2960G) doesn't support EEE, so it is never negotiated. |
| TSO | Already off on the hosts; still wedged. |
| TX/RX checksum offload | Turned off (`esxcli network nic cso set -n vmnic0 -e 0`), pulled the cable: same wedge. |
| A newer driver | None exists for 6.7. Intel's last release supporting ESXi 6.7 is 27.9, and the community `ne1000` / *Community Networking Driver for ESXi* Fling target ESXi 7.0+. |
| `esxcli network nic down/up` | Not yet confirmed either way. `nicwatch` tries it first and logs the result. |

The only reliable fix we found is a **reboot**, and the long-term fix is newer
hardware/ESXi. Until then, `nicwatch` does the reboot for you.

## What nicwatch does

Runs every minute from root's crontab. It acts only when **both** are true:

1. `vmkernel.log` has 2 or more `TX hang detected on vmnic0` lines in the last
   2 minutes, **and**
2. the host's default gateway does not answer ping.

Then it escalates:

| Check (1/min) | Action |
|---|---|
| 1 | `esxcli network nic down` / `up` on the NIC |
| 2 to 4 | wait and watch (logged) |
| 5 | shut the VMs down cleanly through the autostart manager (each VM's configured stop action, usually guest shutdown), power off any still running after 5 min, save the host config (`auto-backup.sh`), **reboot** |

Safety rails:
- Never reboots within 20 minutes of boot, so it can't loop.
- A single TX hang that the driver recovers from on its own is ignored.
- If the gateway still answers, it does nothing (the NIC isn't stuck).
- Everything it does goes to `nicwatch.log` on the datastore (survives the
  reboot) and to syslog (tag `nicwatch`).
- `/tmp/nicwatch.lastrun` is updated every minute, so you can see it is running.

**VM autostart:** after the reboot your VMs come back only if ESXi autostart is
enabled for them (Host > Manage > System > Autostart). Set that up first.

## Install

On the ESXi host, as root (SSH enabled):

```sh
wget -qO- https://raw.githubusercontent.com/baldwinsung/esxi67-ne1000-nicwatch/main/install.sh | sh
```

The installer:
- copies `nicwatch.sh` to `<first VMFS datastore>/esxi67-ne1000-nicwatch/`;
- writes `nicwatch.conf` next to it (edit it any time);
- adds a cron line for root and restarts `crond`;
- adds a line to `/etc/rc.local.d/local.sh` that re-adds the cron line at every
  boot (ESXi rebuilds root's crontab from the image at boot);
- runs `auto-backup.sh` so the boot hook persists.

Options, as environment variables in front of `sh`:

| Variable | Default | |
|---|---|---|
| `NICWATCH_DS` | first VMFS-5/6 datastore | where the script and log live |
| `NIC` | `vmnic0` | NIC to watch |
| `GW` | default route, looked up each run | address to ping |
| `NICWATCH_SRC` | download from GitHub | install from a local copy instead |

Example: `wget -qO- .../install.sh | NIC=vmnic1 sh`

**No internet on the host?** Copy both files over and point the installer at them:

```sh
scp nicwatch.sh install.sh root@esxi-host:/tmp/
ssh root@esxi-host 'NICWATCH_SRC=/tmp/nicwatch.sh sh /tmp/install.sh'
```

The installer opens ESXi's outbound `httpClient` firewall rule for the download.

## Check it

```sh
cat /tmp/nicwatch.lastrun                                  # updates every minute
cat /vmfs/volumes/<datastore>/esxi67-ne1000-nicwatch/nicwatch.log   # only written when it acts
```

Dry run with a fake log (changes nothing, logs what it would do):

```sh
d=/vmfs/volumes/<datastore>/esxi67-ne1000-nicwatch
n=$(date -u +%Y-%m-%dT%H:%M:%S)
printf '%s.1Z x)INFO (ne1000): hardware TX hang detected on vmnic0\n' $n $n > /tmp/fake.log   # 2 lines
for i in 1 2 3 4 5; do DRYRUN=1 VMKLOG=/tmp/fake.log GW=192.0.2.1 sh $d/nicwatch.sh; done
cat $d/nicwatch.log
```

(`192.0.2.1` is a documentation address that never answers, so the gateway
check fails the way it would on a stuck NIC.)

## Uninstall

```sh
wget -qO- https://raw.githubusercontent.com/baldwinsung/esxi67-ne1000-nicwatch/main/install.sh | sh -s uninstall
```

Removes the cron and boot lines. The files on the datastore are left in place.

## A trap we hit: don't `kill -HUP` ESXi's crond

The usual way to make cron re-read its crontab is `kill -HUP <crond pid>`. On
ESXi 6.7, `crond` is busybox, which has **no SIGHUP handler, so HUP kills it**.
That silently stops every cron job, including ESXi's own hourly config backup.
The installer restarts crond instead:

```sh
kill $(cat /var/run/crond.pid); /usr/lib/vmware/busybox/bin/busybox crond
```

## Tested on

- ESXi 6.7.0 build 19195723, Lenovo ThinkCentre M700 Tiny, Intel I219-LM,
  `ne1000 0.8.4-2vmw.670.2.48`.

It should work on any ESXi 6.7 host using `ne1000`. Issues and PRs welcome,
especially reports of whether `nic down/up` alone clears the hang.

## License

MIT
