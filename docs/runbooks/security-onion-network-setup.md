# Security Onion — Network Feed Setup

**Companion to:** [security-onion-server.md](security-onion-server.md)
**Scope:** Everything OFF the Security-Onion VM itself — the ESXi vSwitch changes, OPNsense firewall rules, and the *optional* Cisco SG500X SPAN session that feed traffic into SO's sensor NIC.
**Last updated:** 2026-04-24

---

## 1. How traffic flows in Homelab (read this first)

Every VLAN (10, 20, 30, 40, 50, 60, 70, 80) has OPNsense as its gateway. OPNsense sits on Cisco port **TE1** via a 10 Gb trunk. The Dell T430 ESXi host sits on Cisco port **TE2** via a 10 Gb trunk (`vmnic2` — Intel X520-DA2 Port 1). The second X520 port (`vmnic3`) is documented as *available for future use*.

The critical insight for a SIEM sensor:

> **Any flow that crosses a VLAN boundary must leave ESXi on `vmnic2`, hit OPNsense via TE1→TE2, and come back.** There is no inter-VLAN routing happening inside the Cisco or inside ESXi.

This means an ESXi-side promiscuous capture on `vSwitch-VLAN` sees:

- ✅ All inter-VLAN traffic (hits the uplink)
- ✅ All internet-bound traffic (hits the uplink)
- ✅ All intra-VLAN VM↔VM traffic on the same vSwitch (promiscuous mode captures it before it's switched)

It does **not** see:

- ❌ Intra-VLAN flows between two *physical* devices on the Cisco (e.g. MGMT→MGMT between the HP 2530 uplink and a VLAN 20 workstation — that switches inside the Cisco and never hits the ESXi uplink).

For a home network where almost every interesting endpoint is a VM, Option A below (ESXi promisc) covers essentially every attack-surface flow. Option B (Cisco SPAN) closes the physical-to-physical gap and is a later-phase upgrade.

---

## 2. Why VLAN 40 (not VLAN 70) for the SO management IP

The `01-IP-SCHEMA.md` reserves `10.10.70.50-59` for "SIEM/Logging". We are deliberately **not** placing Security Onion there. Trade-off:

| | VLAN 40 (chosen) | VLAN 70 |
|---|---|---|
| Caddy wiring | reuses existing `stack_provisioner` rules | needs cross-VLAN allow for Caddy→SO:443 |
| Wazuh agent → Manager | trivial (same VLAN) | cross-VLAN rule required |
| Rule-feed internet egress | default-allow already present | needs explicit allow; VLAN 70 is "no internet by default" |
| SSO redirects from Keycloak (on VLAN 40) | same VLAN | cross-VLAN rule |
| Isolation of the SIEM itself | moderate | stronger (but SO attack surface is small — it's an analyst console) |
| Consistency with Monitoring-Server (`.35`) | matches | diverges |

Net: place SO in VLAN 40 like every other production service pane of glass. The VLAN 70 SIEM slot remains for CTF/sandbox SIEM experiments where isolation matters more than operational simplicity.

---

## 3. Option A — ESXi promiscuous sensor feed (required; this is the v1 feed)

This is the feed the runbook assumes. It has no dependency on Cisco SPAN and needs no OPNsense change.

### 3.1 Create `vSwitch-VLAN` port group `VM-NETWORK-MONITOR`

In the ESXi Host Client:

1. **Networking → Port groups → Add port group.**
2. Settings:

   | Field | Value |
   |---|---|
   | Name | `VM-NETWORK-MONITOR` |
   | VLAN ID | **4095** (all VLANs / VGT) |
   | Virtual switch | `vSwitch-VLAN` |
   | **Security → Promiscuous mode** | **Accept** (override) |
   | **Security → MAC address changes** | **Accept** (override) |
   | **Security → Forged transmits** | **Accept** (override) |

3. Save.

> **Why VLAN 4095?** On VMware standard vSwitches, VLAN 4095 is "VGT mode" — the guest receives frames for *every* VLAN on the trunk, preserving VLAN tags. This is what Zeek wants to see so it can correctly identify which VLAN each conversation belongs to. Using VLAN 0 instead would strip tags and make all traffic look like it's on the native VLAN.

> **Why override Accept on only this port group?** `vSwitch-VLAN`'s default is "Reject" for promiscuous (line 471 of `08-ESXI-NETWORKING.md`). We want that default to stay — the promiscuous Accept applies **only** to this one port group, which only the SO sensor NIC joins. Other port groups remain locked down.

> **Security note.** Any VM on this port group will receive every other VM's traffic in cleartext. Only attach the SO sensor NIC here. If you ever need a second capture consumer (e.g. Arkime), give it its own port group with the same settings.

### 3.2 Attach the sensor NIC

On the SO VM (created in `security-onion-server.md` Phase 1):

- Network Adapter 2 → port group `VM-NETWORK-MONITOR`.
- Adapter type: VMXNET 3.
- **Do not** assign an IP in the OS — SO binds Suricata/Zeek/Stenographer to the raw interface.

### 3.3 Verify

On the SO box after `so-setup` completes:

```bash
sudo tcpdump -i ens224 -nn -c 40 | awk '{print $3}' | awk -F. '{print $1"."$2"."$3}' | sort -u
```

Expect to see multiple `10.10.X` source prefixes. If you only see the broadcast/ARP noise for one VLAN, the port group security override didn't stick — re-check it in the ESXi UI.

---

## 4. Option B — Cisco SG500X SPAN (optional, phase 2)

Needed **only** if you want to capture flows that never enter ESXi (e.g. two physical devices on the Cisco talking over the same VLAN). Skip this for v1 unless you have specific physical-host traffic you need to see.

### 4.1 Physical setup

1. Cable `vmnic3` (the unused X520 Port 2 on ESXi) to a free Cisco port. Recommend **TE3** (SFP+ → DAC) so the mirror port runs at 10 Gb — a SPAN destination oversubscribed by a combined TE1+TE2 mirror will drop frames at 1 Gb.
2. Note the port you used (hereafter `TE3`).

### 4.2 ESXi: new vSwitch for SPAN ingest

1. **Networking → Virtual switches → Add standard virtual switch:**

   | Field | Value |
   |---|---|
   | Name | `vSwitch-SPAN` |
   | Uplink 1 | `vmnic3` |
   | MTU | 1500 |
   | Security → Promiscuous | **Accept** |
   | Security → MAC address changes | **Accept** |
   | Security → Forged transmits | **Accept** |

2. **Networking → Port groups → Add port group:**

   | Field | Value |
   |---|---|
   | Name | `SPAN-MONITOR` |
   | VLAN ID | **4095** |
   | Virtual switch | `vSwitch-SPAN` |
   | Security | inherit (Accept across the board) |

3. **Do not** add a VMkernel NIC on this vSwitch. SPAN mirrors are one-way and adding management here would create a traffic loop.

### 4.3 SO VM: add a third NIC

- Network Adapter 3 → port group `SPAN-MONITOR`, VMXNET 3.
- In `so-setup` re-run (or `sudo so-setup addnode`), add `ens256` as an *additional* monitor interface, **bonded with `ens224`** for a unified sensor.

### 4.4 Cisco SG500X SPAN config (CLI)

SSH to the Cisco as admin:

```cisco
enable
configure terminal

! Remove any existing monitor session first (only one per switch stack)
no monitor session 1

! Source: both 10 Gb trunk uplinks, both directions
monitor session 1 source interface tengigabitethernet 1/1/1 both
monitor session 1 source interface tengigabitethernet 1/1/2 both

! Destination: TE3 (cabled to ESXi vmnic3)
! network keyword = allow the dest port to still pass normal traffic (we want RX-only for SPAN,
!                   so we leave it OFF by default — the port becomes mirror-only).
monitor session 1 destination interface tengigabitethernet 1/1/3

end
write memory
```

Verify:

```cisco
show monitor session 1
! Expect:
!   Session 1
!   Source Ports: TE1 (Rx+Tx), TE2 (Rx+Tx)
!   Destination Ports: TE3
!   Status: Up
```

### 4.5 Sanity-check on SO

```bash
sudo tcpdump -i ens256 -nn -c 40
# Should show traffic from the PHYSICAL hosts on the Cisco (HP2530 uplink, 
# workstations on gi1-gi3, etc.) that do not pass through ESXi.
```

### 4.6 If you regret enabling SPAN

Cisco side — undo in one line:

```cisco
configure terminal
 no monitor session 1
end
write memory
```

The TE3 port goes back to being a normal access port. On SO, remove the bond in the next `so-setup` re-run (or leave it — empty bonded NIC is harmless).

---

## 5. OPNsense changes needed

For Option A alone, changes are minimal because SO sits in VLAN 40 where most required flows already exist.

> **If your VLAN40_SERVERS tab already has a broad "Allow Servers internal" rule (NET_SERVERS → NET_SERVERS) and a "Servers Internet access" rule (`!NET_RFC1918`), every row in the table below is already covered by those two plus your DNS rule.** Audited 2026-04-24 against the current ruleset — no new entries required. The table below is for environments building VLAN 40 from scratch.

### 5.1 Mandatory rules (add on OPNsense)

| # | Source | Dest | Proto | Port | Description | Reason |
|---|---|---|---|---|---|---|
| 1 | `VLAN 40 net` | `10.10.40.55` | TCP | `9100` | Prometheus → SO node_exporter | Metrics scrape |
| 2 | `10.10.40.35` | `10.10.40.55` | TCP | `443, 9200, 55000` | Wazuh Manager → SO API + OpenSearch (*optional future integration*) | Only needed if you later ingest SO alerts into Wazuh |
| 3 | `10.10.40.55` | `10.10.40.35` | TCP | `1514, 1515, 55000` | SO host → Wazuh Manager | Wazuh agent talkback |
| 4 | `10.10.40.55` | `any` | TCP/UDP | `53, 80, 443, 123` | Rule feeds + NTP | Rule feeds + NTP. VLAN 40 may already have this via a default-allow-out rule; if so, this line is a no-op. |

Rules 1 and 4 are typically already covered by your VLAN 40 blanket-outbound + Prometheus collection rule. **Verify** in **Firewall → Rules → VLAN40-SERVERS** before adding duplicates.

### 5.2 Caddy reach

Caddy on the Provisioner sits on VLAN 40. SOC on `10.10.40.55:443` is reachable with no rule change (same-VLAN). The existing Cloudflare wildcard `*.int.example.com` covers `securityonion.int.example.com`.

### 5.3 WireGuard remote admin

WireGuard tunnel peers (`172.16.10.0/24`) should already have access to VLAN 40 HTTPS per [12-WIREGUARD-ACCESS.md]. That inherits to Caddy → SO with no change.

### 5.4 Nothing goes on the sensor NIC

The SO sensor NIC has **no IP address**. It generates no outbound traffic. It does not need any firewall rule at all.

### 5.5 Do we need to disable IDS on OPNsense?

**No.** OPNsense Suricata on the WAN interface and SO Suricata on the LAN mirror feed serve different purposes:

- OPNsense: edge IDS, catches scan/exploit from the internet before NAT.
- SO: internal IDS, catches lateral movement, C2 callbacks, protocol anomalies on the LAN.

They are complementary. Leave both.

---

## 6. Gotchas

| Gotcha | Symptom | Fix |
|---|---|---|
| ESXi port-group promiscuous override didn't inherit | Only broadcast/ARP on `ens224`; no unicast | In ESXi UI: port group → Edit → Security tab → tick "Override" for Promiscuous mode → set to Accept. The vSwitch-level default does not propagate unless override is checked. |
| SO thinks `ens224` is the management NIC | SOC refuses to bind; MGMT IP appears on the wrong NIC | MAC-address ordering can swap ens192/ens224 between boots on VMXNET3. Fix by pinning MAC to interface name via a `systemd-networkd` link file, or re-run `so-setup` and pick the correct interface. |
| Promiscuous port group catches more than you expected | SO CPU pegged at 100 % | Check if any *other* VM accidentally got attached to `VM-NETWORK-MONITOR`. Only the SO sensor NIC should live there. |
| Cisco SPAN destination drops frames | Zeek on `ens256` shows gaps during peak traffic | You are oversubscribing a 1 Gb port with 2 × 10 Gb mirrors. Move the destination to TE3/TE4 SFP+ (10 Gb) if you were using a 1 Gb port, or narrow the SPAN source to one direction. |
| Zeek logs flagged every internal host as "external" | Dashboards show inter-VLAN traffic as external-to-external | `home_nets` in `so-setup` didn't include all VLANs. Re-run `sudo so-setup homenets` and set to `10.10.0.0/16,172.16.10.0/24`. |
| Wildcard DNS not resolving `securityonion.int.example.com` internally | Caddy route 404; direct `10.10.40.55:443` works | The public Cloudflare wildcard exists but OPNsense Unbound is not serving it. Add a Host Override for `*.int.example.com → 10.10.40.X` (Caddy IP). This already exists for other services; if it does, the SO hostname is covered automatically. |

---

## 7. Quick decision tree

```
Need to watch inter-VLAN / internet-bound traffic only?
  └─ YES → Option A (ESXi promisc) is enough. Skip §4.
Need to watch flows between two physical hosts on the Cisco that never enter ESXi?
  └─ YES → add Option B (Cisco SPAN) on top of Option A.
Need hardware-line-rate capture at 10 Gb sustained?
  └─ Consider a dedicated hardware tap; SPAN destinations drop under full load.
      Out of scope for this build.
```

---

## 8. Cross-references

- [security-onion-server.md](security-onion-server.md) — the main runbook (VM build, install, integration, SSO)
- `homelab-network/08-ESXI-NETWORKING.md` — existing vSwitch layout
- `homelab-network/06A-CISCO-SG500X-CONFIG.md` — Cisco port assignments (TE1, TE2 are used; TE3/TE4 are free)
- `homelab-network/16-IDS-IPS-CONFIGURATION.md` — OPNsense Suricata (complementary, not a duplicate)
