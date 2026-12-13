# Firewall for a two-server cluster

`kedgr setup` does not touch the firewall. This page shows what a cluster of
two servers needs, written as an inventory for
[harden-linux](https://github.com/fredimachado/harden-linux), a playbook that
hardens a server and manages its firewall. The list of ports comes from the
Kedgr user guide,
[Firewall ports](https://github.com/fredimachado/kedgr/blob/main/docs/user-guide.md#firewall-ports).
With another tool, open the same ports to the same sources.

Every address on this page is a placeholder.

## The cluster

Two servers on a private network (`10.0.0.0/24`) that are also on a tailnet.
Docker Swarm and the containers use the private network. Kedgr's own API uses
the tailnet, which encrypts it. In `kedgr.prod.yml`:

```yaml
servers:
  web1:
    ssh: ops@100.64.0.5
    address: 10.0.0.5          # private network: Swarm and container traffic
    kedgr_address: 100.64.0.5  # tailnet: the agent API
    agent: true
  web2:
    ssh: ops@100.64.0.6
    address: 10.0.0.6
    kedgr_address: 100.64.0.6  # tailnet: the node API
```

- `kedgr_address` needs Kedgr 3.0.0-rc.2 or newer.
- `ssh` names the tailnet address because a server hardened by harden-linux
  accepts SSH over the tailnet only.

## The inventory

These are the entries the cluster adds to the harden-linux inventory. The
other keys of a host (its public address, the admin user and key) are in
harden-linux's
[`inventory/hosts.example.yml`](https://github.com/fredimachado/harden-linux/blob/main/inventory/hosts.example.yml).

```yaml
all:
  hosts:
    web1:                                            # runs the Kedgr agent
      swarm_interface: eth1                          # its interface on the private network
      swarm_peers: ["10.0.0.6"]                      # web2's private address
      tailnet_ports: ["7710/tcp from 100.64.0.10"]   # the machine you run kedgr from
    web2:                                            # runs kedgr node
      swarm_interface: eth1
      swarm_peers: ["10.0.0.5"]                      # web1's private address
      tailnet_ports: ["7711/tcp from 100.64.0.5"]    # web1's tailnet address
```

| Setting | What it opens | To whom |
| --- | --- | --- |
| `swarm_peers` with `swarm_interface` | `2377/tcp`, `7946/tcp`, `7946/udp`, `4789/udp` and ESP, on the private interface only | the other server |
| `tailnet_ports` on `web1` | the agent API, `7710/tcp`, on the tailnet | the machine you run `kedgr` from |
| `tailnet_ports` on `web2` | the node API, `7711/tcp`, on the tailnet | the agent's server |

- `ip -br addr` on a server lists its interfaces with their addresses.
- Each machine that runs `kedgr`, a CI runner included, needs its own
  `7710/tcp` entry. An entry without `from` opens the port to the whole
  tailnet.
- With more servers, each one lists all the others in `swarm_peers`, and each
  one except the agent's opens `7711/tcp` to the agent's server.
- Do not add `ufw` rules on `tailscale0` by hand. harden-linux compares the
  rules on that interface with `tailnet_ports`, and its check fails on a rule
  it did not add.

harden-linux explains both settings in its README, under
[Docker Swarm between servers](https://github.com/fredimachado/harden-linux#docker-swarm-between-servers)
and
[Ports open to some sources only](https://github.com/fredimachado/harden-linux#ports-open-to-some-sources-only).
