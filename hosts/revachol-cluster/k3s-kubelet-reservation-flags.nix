# Shared by dubois/master-k3s-config.nix and node-config.nix (cuno/katsuragi).
#
# Without these, allocatable == all 12.5 GiB of RAM, so the scheduler hands every byte to
# pods and k3s-server itself (apiserver + etcd, ~1.6 GiB RSS) competes with them. When a
# node absorbs another's pods it swap-thrashes, etcd stalls, the node goes NotReady and
# its evictions cascade onto the next one (2026-09-24, 2026-10-27, 2026-12-14).
# Reserving memory caps the kubepods cgroup (enforce-node-allocatable=pods, the default),
# so an overpacked node OOM-kills or evicts pods instead of starving its control plane.
[
  "--kubelet-arg=system-reserved=cpu=250m,memory=1Gi"
  "--kubelet-arg=kube-reserved=cpu=500m,memory=2Gi"
  # Evict before reclaim turns into thrash; soft first so pods get a graceful stop.
  "--kubelet-arg=eviction-hard=memory.available<500Mi,nodefs.available<10%,imagefs.available<10%"
  "--kubelet-arg=eviction-soft=memory.available<1Gi"
  "--kubelet-arg=eviction-soft-grace-period=memory.available=1m"
  "--kubelet-arg=eviction-max-pod-grace-period=60"
]
