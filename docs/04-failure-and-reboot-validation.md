# Failure and reboot validation

`sudo ./lxdkube validate` proves what the cluster is built to guarantee. It runs four stages,
84 checks in all, and exits with a non-zero status when one of them has failed:

| Stage | What it does to the cluster | What that proves |
|---|---|---|
| `etcd` | Freezes the etcd process of the raft leader for 40 s | The two survivors elect and commit without it; the VIP leaves the frozen master |
| `ha-vip` | Stops the VIP holder gracefully, then kills it | Another master takes the VIP both times; two masters keep committing writes; the stopped one returns as a full member |
| `reboot` | Restarts every master in turn | What must persist inside a container does; the API through the VIP stays reachable |
| `connectivity` | Starts one test pod per master | Pod to pod across masters, ClusterIP, DNS |

`post-reboot`, 14 more checks, is run by hand after the host itself has rebooted. The stages
are destructive: they stop masters and freeze etcd, so run them on a cluster that may take
that.

```console
sudo ./lxdkube validate              # the four stages
sudo ./lxdkube validate etcd         # one of them
sudo ./lxdkube validate post-reboot  # after the host rebooted
```

Each stage that measures a running cluster first waits up to 60 s for every pod of
`kube-system` to be Running and Ready, and refuses to start on one that is not: a measurement
on a half-up cluster says nothing. A failed check prints the output of the command that
failed.

## What was measured

In one uninterrupted run on a freshly created Debian 13 VM (arm64, 8 vCPUs, 12 GiB of RAM, a
`dir` storage pool on the VM's disk), from `incus-init` to `post-reboot`:

| Property | Measurement |
|---|---|
| etcd keeps quorum without its leader | Leader frozen for 40 s: the two survivors elect a new one in 2.4 s and commit a write while the old one is still frozen |
| The VIP leaves a master whose etcd is frozen | API unreachable for 23.1 s |
| The VIP leaves a master that is stopped | API unreachable for 20.6 s after a graceful `incus stop`, 16.3 s after a forced one |
| A stopped master comes back | A full member again 50 to 54 s after `incus start` |
| Every master restarted in turn | `incus restart` returns after 21 s; the master is a full member again 73 to 77 s after the restart began; the API through the VIP was unreachable only while its holder was the one restarted: 16.6 s |
| Host reboot | All three masters are full members again 70 s after the kernel started, without anyone touching them |
| Pod to pod across masters, ClusterIP, DNS | 6 of 6 directions, 30 requests spread over 3 pods, every DNS case |

The stages took 48 s (`etcd`), 150 s (`ha-vip`), 230 s (`reboot`) and 5 s (`connectivity`).
Section 7 says what these numbers do not prove.

How "unreachable" is measured, everywhere below: a probe of `https://VIP:6443/readyz` every
0.5 s, each given 2 s. The API was unreachable for X s when X is the time from the last probe
that answered `ok` to the next one that did.

## 1. etcd: quorum without the leader

A three-member etcd tolerates one failed member. A member that crashes is not a failure,
though: the kubelet recreates a dead static pod within a second, and the same member gets
re-elected. What has to be survived is a member that is alive and does nothing. So the stage
freezes the etcd process of a master with `SIGSTOP`, for 40 s, and lets it continue with
`SIGCONT`.

40 s is chosen on purpose: longer than a lease lasts, so that the VIP has to move, and
shorter than the kubelet's liveness probe needs to act. That probe times out after 15 s and
restarts the container after 8 failures. Measured once, on a master that was neither the
leader nor the VIP holder: the kubelet killed the frozen etcd 123 s after the freeze and
started it again 31 s later (a stopped process does not act on `SIGTERM`, so the pod's 30 s
grace period ran out first), with its member ID and data intact. So a hung etcd is repaired by
the kubelet after about two minutes; the stage measures what happens before that.

It freezes the worst master: the one that carries the VIP is first made the raft leader
(`etcdctl move-leader`, when it is not already), so that one fault loses two things at once.
The raft leader goes away, and so does the etcd that the VIP holder's kube-vip needs to renew
its lease.

```text
[..] === etcd
  PASS  etcd's voting members are exactly the three masters
[..] members: kcp1 kcp2 kcp3; raft term 2; leader: kcp1
  PASS  every member reports the same leader
  PASS  every member is on the same raft term
  PASS  that leader is one of the members
  PASS  all three members are healthy (each committed a proposal)
  PASS  no etcd alarm is raised
  PASS  the VIP holder kcp1 leads raft: freezing its etcd loses the leader and the API behind the VIP together
[..] freezing the etcd process of kcp1 (PID 3897) for 40 s, probing the API through the VIP every 0.5 s
  PASS  the two survivors elect a new leader within 15 s (took 2.4 s: kcp3, seen from kcp2)
  PASS  a write on a surviving master is committed while the old leader is still down
  PASS  the VIP leaves kcp1 for kcp3, and the API answers through it, while kcp1's etcd is still frozen (after 25.2 s)
[..]   etcd was frozen for 40.3 s; the API through the VIP was unreachable for 23.1 s
  PASS  the API through the VIP was unreachable for less than 40 s
  PASS  the old leader comes back on resume: healthy again, without a restart
  PASS  etcd's voting members are exactly the three masters
[..] members: kcp1 kcp2 kcp3; raft term 3; leader: kcp3
  PASS  every member reports the same leader
  PASS  every member is on the same raft term
  PASS  that leader is one of the members
  PASS  all three members are healthy (each committed a proposal)
  PASS  no etcd alarm is raised
  PASS  the raft term advanced (2 -> 3): the old leader cannot resume with stale authority
  PASS  the resumed member follows the new leader kcp3 (no leadership flap)
[..] waiting for kube-vip, the scheduler and the controller manager on kcp1 to come back on their own
  PASS  they are Running and Ready again, 5 s after the resume
  21 passed, 0 failed
[..]     etcd took 48.3 s
```

What each part shows:

* **The election.** The two survivors elect a leader in 2.4 s; the limit is 15 s.
* **Writes without the leader.** A ConfigMap is created through the API server of one
  surviving master and read from the other. It needs neither the VIP nor the frozen member.
* **Quorum is kept afterwards.** The resumed member is healthy without a restart (it was
  frozen, not killed), every member sees the new leader, and the raft term has advanced: the
  old leader comes back with an obsolete term and follows, it does not take over again.
* **The lease holders on the frozen master.** kube-vip, the scheduler and the controller
  manager there could not renew their leases during the freeze, gave them up and exited. The
  kubelet starts them again; they were Running and Ready 5 s after the resume.

### Why the API is unreachable for about 20 s

etcd recovers in 2.4 s. The VIP does not move as fast, because kube-vip follows its lease and
not the health of anything:

1. kube-vip renews its lease through the API server of its own master (it resolves
   `kubernetes` to `127.0.0.1`), and that API server needs the etcd that is now frozen.
2. The lease stays valid for 15 s after its last renewal. Only its expiry lets a survivor
   take the lease, and the address with it.
3. The old holder keeps the address until its kube-vip gives up and exits. Until then the
   host's ARP entry for the VIP flips between the two masters, so the stage waits for the old
   holder to have let go of the address, not only for the new one to have it.

In this run the VIP had left the frozen master after 25.2 s and the API had answered again
after 23.1 s. Across the runs on the same kind of VM: 17 to 23 s.

By hand, read-only:

```console
for n in kcp1 kcp2 kcp3; do
  sudo incus exec $n -- sh -c 'crictl exec $(crictl ps --name "^etcd$" -q) etcdctl \
      --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt \
      --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key \
      endpoint status -w table'
done
```

```text
│ https://127.0.0.1:2379 │ e9ca7f8ac7312e6d │   3.7.0 │           3.7.0 │   13 MB │  13 MB │                    0% │ 2.1 GB │      true │  false │
```

etcd's image has no shell, which is why this goes through `crictl exec`. The last two columns
are `IS LEADER` and `IS LEARNER`. To freeze and release the etcd of `kcp1`:

```console
pid=$(sudo incus exec kcp1 -- crictl inspect "$(sudo incus exec kcp1 -- crictl ps --name '^etcd$' -q)" | jq -r .info.pid)
sudo incus exec kcp1 -- kill -STOP "$pid"
sudo incus exec kcp1 -- kill -CONT "$pid"
```

## 2. ha-vip: the VIP leaves a master that is stopped

Two rounds. In each, the master that carries the VIP is taken away, and the API is probed
through the VIP from before the stop until it answers again:

| Round | Command | `incus stop` returned after | API unreachable for | Full member again |
|---|---|---|---|---|
| Graceful | `incus stop kcp3` | 21.0 s | 20.6 s | 53.7 s after `incus start` |
| Forced | `incus stop --force kcp1` | not measured by the stage | 16.3 s | 50.2 s after `incus start` |

```text
[..] --- graceful stop of the VIP holder kcp3, probing the API through the VIP every 0.5 s
  PASS  systemd stopped the master within its stop timeout (20s): incus stop returned after 21.0 s
[..] the VIP went from kcp3 to kcp1; the API was unreachable for 20.6 s
  PASS  another master takes the VIP over
  PASS  within 40 s (took 20.6 s)
  PASS  the host's ARP entry for the VIP now points at kcp1
  PASS  with two masters the cluster still commits writes
[..] --- starting kcp3 again
  PASS  kcp3 is a full member again 53.7 s after the start
  PASS  the VIP stays with kcp1 when kcp3 returns
```

What each check shows:

* **Stopped within the stop timeout.** `incus stop` hands the container to systemd, which
  stops all of its units at once. The API server cannot finish that while the etcd beside it
  stops, so systemd kills it when `MASTER_STOP_TIMEOUT` expires
  ([prerequisites](01-host-and-lxc-prerequisites.md#9-stopping-a-master-systemds-stop-timeout),
  section 9). With systemd's default of 90 s that was 91 s; with the configured 20 s it is
  21 s. The check fails when a stop takes clearly longer than the timeout, which means
  systemd did not get to kill: something else hangs.
* **Another master takes the VIP over.** After the stop, exactly one master carries the
  address, it is another one, and the API answers through it. The limit is 40 s.
* **The host's ARP entry follows.** The MAC the host has for the VIP is that of the new
  holder. Without this the address could have moved and the host still send to the old one.
* **Two masters still commit writes.** A ConfigMap is created through the VIP and read from
  another master's own API server: the write is in etcd, not in one API server's memory.
* **A full member again.** After `incus start`: container running, Node `Ready`, every pod of
  `kube-system` on the master Running and Ready, its etcd member answering. All of it has to
  be younger than the start: the kubelet has to have renewed the node lease and every pod has
  to have become Ready again. A status left over from before the stop does not count, which
  is what makes the 50 s honest. The limit is 300 s.
* **The VIP does not move back.** The returning master does not take the address from the
  one that holds it. A fail-back is another interruption, and kube-vip does not do one.

### Why a graceful stop is not faster than a forced one

On `SIGTERM` kube-vip drops the address at once and tries to release its lease, so that a
survivor can take it over without waiting for the expiry. That release is a write to etcd
through the API server of the master that is stopping, whose etcd is stopping in the same
instant. It normally loses that race, and then the lease expires as in a forced stop:
15 s of lease duration, and a candidate retries every 2 s. Over five runs on the same kind of
VM the API was unreachable for 16 to 21 s after a graceful stop and for 16 to 22 s after a
forced one. One graceful stop took 4.1 s: that time the release had won the race.

By hand:

```console
while sleep 0.5; do curl -sk --max-time 2 https://10.20.30.10:6443/readyz || echo "no answer at $(date +%T)"; done
sudo incus stop kcp3                      # in another terminal
ip neigh show 10.20.30.10 dev incusbr0    # the MAC of the master that took over
sudo ./lxdkube kubectl -n kube-system get lease plndr-cp-lock -o jsonpath='{.spec.holderIdentity}'
```

## 3. reboot: every master restarted in turn

`incus restart` for each master, one after the other, with the API probed through the VIP
during all of it. The VIP was on `kcp3`, so the third restart is the one that takes the
endpoint away.

| Master | `incus restart` returned after | Full member again | API through the VIP unreachable for |
|---|---|---|---|
| `kcp1` | 21.1 s | 75.7 s after the restart began | 0 s |
| `kcp2` | 21.3 s | 76.9 s after the restart began | 0 s |
| `kcp3` (the VIP holder) | 21.1 s | 73.4 s after the restart began | 16.6 s |

```text
[..] --- incus restart kcp3 (the VIP is on kcp3)
  PASS    systemd stopped it within its stop timeout (20s): incus restart returned after 21.1 s
  PASS  kcp3 is a full member again 73.4 s after the restart began (incus restart itself returned after 21.1 s)
  PASS    /dev/kmsg is there again (a profile device, not a one-off mknod)
  PASS    the sysctls are applied again (ip_forward, bridge-nf-call-iptables)
  PASS  kube-vip is running on it again
[..]   API through the VIP during this restart (the VIP was on kcp3): unreachable for 16.6 s
```

The 21 s are the stop of the container, the same as in the `ha-vip` stage. What the restart
adds is the boot of the container's systemd, and that is where the checks of this stage are:

* **`/dev/kmsg` is there again.** The kubelet's node log watcher and anything that reads the
  kernel ring buffer need it. It is a device of the Incus profile, so it exists after every
  start. An `mknod` at boot, which is what the upstream repository did, has to succeed every
  time.
* **The sysctls are applied again.** `ip_forward` and `bridge-nf-call-iptables` are namespaced
  and start at their kernel default in a new network namespace. The file
  `/etc/sysctl.d/99-kubernetes.conf` of the master puts them back at every boot.
* **kube-vip is running on it again.** It is a static pod: a file under
  `/etc/kubernetes/manifests`, which the kubelet starts as soon as it runs.
* **Full member again**, with the same definition as above and the same limit of 300 s.

The stage passes only if the API through the VIP was never unreachable for 40 s or more over
all three restarts.

## 4. post-reboot: after the host rebooted

Run it after the host itself has rebooted (`sudo systemctl reboot`, then
`sudo ./lxdkube validate post-reboot`). It is the only stage that expects a control plane
still coming up: every other one refuses to measure a cluster that is not up.

```text
[..] the host has been up for 20 s
  PASS  the kernel modules of host/k8s-modules.conf are loaded again (systemd-modules-load)
  PASS  net.netfilter.nf_conntrack_max is 524288 again (systemd-sysctl runs after the modules)
  PASS  fs.inotify.max_user_instances is 8192 again
  PASS  all three masters came back on their own (boot.autostart): full members again, 70 s after the kernel started
```

Everything on the host side is a file that a systemd service reads at boot: the module list,
the sysctls, and the Incus database with `boot.autostart` for the three masters. Everything
inside a master is on the master's root filesystem. Nothing is kept only in memory, and
nothing is started by hand. Every status this stage reads has to be younger than the boot:
the kubelet of each master has to have renewed its node lease, and every pod has to have
become Ready again.

## 5. connectivity

No fault here. A DaemonSet starts one small web server per master in a temporary namespace,
and the stage checks the data path between the masters:

* pod to pod, all six directions between the three masters, by pod IP;
* the ClusterIP of a Service: 30 requests from one pod are served by all three pods;
* the same Service by its name, and by its short name through the search path;
* `kubernetes.default.svc.cluster.local` resolving to the first address of the Service CIDR,
  and a name that does not exist being answered with a failure rather than a timeout;
* on every master, kube-proxy's and Calico's rules exist and only in the `nf_tables` backend
  of iptables. A mix of two backends is what a host with the wrong `iptables` alternative
  looks like, and it loses traffic silently.

```text
[..] Service netcheck has ClusterIP 10.101.68.254
  PASS  ClusterIP: 30 requests from one pod are spread over all three pods
  PASS  DNS: kubernetes.default.svc.cluster.local resolves to 10.96.0.1
  PASS  on kcp2, kube-proxy and Calico rules exist and live only in the nf_tables backend
  16 passed, 0 failed
[..]     connectivity took 5.3 s
```

All three masters sit in one subnet, so this traffic is routed, not encapsulated. Calico's
IP-in-IP is configured for nodes on another subnet and is not exercised.

## 6. The limits the checks use

| Check | Limit | Where the limit comes from |
|---|---|---|
| The two survivors elect a leader | 15 s | Measured 1.4 to 2.4 s; the bound is generous |
| The VIP has left the master that lost it | 40 s | 15 s of lease and a retry every 2 s give about 20 s; the rest is for a loaded host |
| The API through the VIP is unreachable | 40 s | The same |
| The resumed etcd member is healthy | 30 s | It was frozen, not damaged |
| The lease holders of a frozen master are back | 360 s | Measured 5 s. The kubelet restarts a container that crashed before after 10 s, doubled at every further crash, up to 5 min |
| A started master is a full member | 300 s | Measured 50 to 77 s |
| `incus stop` of a master has returned | `MASTER_STOP_TIMEOUT` + 15 s | Measured 21 s with 20 s configured |
| The freeze itself | 40 s | Longer than a lease lasts, and shorter than the kubelet's liveness probe, which restarts a hung etcd after 8 timed-out probes: 123 s measured |

## 7. What the measurements do not prove

* **They are one machine's numbers.** A Debian 13 VM on Apple silicon, with the storage pool
  on the VM's virtual disk, and nothing running but the control plane and the test pods.
  Other runs on the same kind of VM moved the take-over between 16 and 23 s. Real hardware, a
  loaded host or a different disk changes every number, in either direction.
* **A host is a single point of failure.** The three masters protect against a failing master,
  container or process. When the host is down, so is the cluster: for the time of the boot,
  70 s measured, plus whatever the hardware needs.
* **Every failover interrupts the API for about 20 s.** The VIP follows a lease, and when its
  holder cannot release it the lease has to expire. Clients have to retry: kubelets,
  controllers and `kubectl` do. A client with a timeout below 20 s sees errors.
* **The VIP does not follow health.** kube-vip moves the address when its lease cannot be
  renewed, and for no other reason. A master whose etcd is merely slow keeps the VIP as long
  as its kube-vip can still write.
* **`incus stop` ends with a kill.** By design, when `MASTER_STOP_TIMEOUT` expires: the API
  server keeps no state, and waiting for it would cost 90 s per stop. It is not the only one:
  anything that has not exited by then is killed the same way. In the host reboot of the
  final run that was also a `busybox httpd` of the test DaemonSet.
* **Pods are not shut down in order.** systemd signals every container of the master at once,
  so a pod's `terminationGracePeriodSeconds` plays no part in a master stop. A workload that
  needs an orderly shutdown needs the kubelet's graceful node shutdown, which this layout
  bypasses.
* **A frozen master is not every kind of broken master.** The freeze lasts 40 s and is
  released by hand. Left alone, the kubelet restarts a hung etcd after about two minutes
  (123 s, measured once on a follower). The leader and the VIP holder were not measured that
  way, and neither were a disk that is slow instead of stopped, or a master that partitions
  instead of stopping.
* **One platform.** Debian 13, kernel 6.12, Incus 6.0.4, arm64. LXD and amd64 are untested.
* **Calico without encapsulation.** All three masters are in one subnet, so IP-in-IP never
  carried traffic in these runs.

## 8. Repeating it

```console
sudo ./lxdkube validate                  # about 7 minutes
sudo systemctl reboot
# after the boot:
sudo ./lxdkube validate post-reboot
```

Each stage can be run on its own, and they can be repeated: the test namespace is deleted on
exit, and nothing a stage creates outlives it. Expect the restart counts of the control-plane
pods to grow with every run. Every pod of a master counts one restart each time its master is
stopped or restarted, and in the `etcd` stage `kube-vip`, `kube-scheduler` and
`kube-controller-manager` of the frozen master exit once more on their own, when they give up
their leases. After the whole sequence above they stood at 2 to 4.
