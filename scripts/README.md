# scripts/ - what the bootstrap phases do

These scripts run **on the gw VM** (as `ubuntu`), not on the operator host. `vcf_bootstrap.sh <json>` is the
orchestrator: it sources `/home/ubuntu/bash/variables.sh` (rendered by `userdata.py`) and `functions.sh`, logs in to VCD,
checks that DNS (bind9) and NTP (chrony) are running, then runs each phase below **as its own `bash <phase>.sh`
process**, in this order. A non-zero exit of any phase aborts the whole pipeline (`log_notify "ERROR: <phase>.sh failed"`).
All phases append to the same `/home/ubuntu/vcf_bootstrap.log`.

**Pausing and resuming.** `sddc.stop_before_phase` (CR field, optional; variable `stop_before_phase` in `variables.sh`, empty = off) makes an
automatic run stop before that phase: `vcf_bootstrap.sh` logs and notifies `paused before <phase>.sh (stop_before_phase=<phase>)`, with the
resume command, and exits 0 (not an error); nothing after that phase runs either. Resume on the gw, from the scripts directory:
`bash vcf_bootstrap.sh <json> --from <phase>` runs that phase and all the following ones in order, `bash vcf_bootstrap.sh <json> --only <phase>`
runs one phase. Both ignore `stop_before_phase`. A phase name that is not in the list below (a typo in the field, `--from` or `--only`) stops
the script before anything runs, with the list of valid names. Typical use: build everything up to `nsx-bootstrap` and pause before
`avi-bootstrap` while the Avi licence pool has no free service units. The vApp CRD limits the field to the phase names (an enum).

**Status file (vApp use case only).** `vcf_bootstrap.sh` keeps `/home/ubuntu/json/vcf_status.json` (written by `vcf_status.sh`, atomically) for
whatever cannot read the log: `state` (`running`, `failed`, `paused`, `complete`, `partial` = a `--from`/`--only` run ended well but some phases are
not `ok`, `interrupted` = the runner was killed), the current `phase` with `phase_index`/`phase_count` and `phase_exit_code`, `failed_phase` and the
exact `resume_command` after a failure, and per phase `state`/`started`/`ended`/`seconds`/`exit_code`. A resumed run keeps what the earlier run recorded for the
phases it does not touch. It changes at events only (phase start/end, failure, pause, end), not while a phase is silent. On the sddc use case the
calls do nothing. A gw started from a captured template must reset it.

Phases are self-contained and idempotent (re-runnable): each re-sources the variables, re-logs in, and skips what already
exists. Phases marked **soft-fail** log an ERROR and exit 0, so an optional feature never aborts the pipeline.

Do not edit a phase script while it is executing (bash reads scripts incrementally; it corrupts the running copy).

```
gw-accounts -> gw-org-api -> gw-blueprint-api -> vault-pki-bootstrap -> esxi-bootstrap -> vcf-installer-bootstrap
-> vcfa-stabilize -> vcenter-bootstrap -> nsx-bootstrap -> avi-bootstrap -> nsx-project-vpc -> supervisor-bootstrap -> k8s-bootstrap
-> labweb-bootstrap -> git-bootstrap -> vcfa_provider_bootstrap -> vcfa_tenant_bootstrap -> supervisor-blueprint-watcher
```

## Phases

### 1. `gw-accounts.sh` (both use cases, WireGuard included)
Creates one Linux account per VCF-A org on the gw (`org-1`, `org-2`, ...), SSH + password login. The password is
`VMware1!<4 hex of sha256(gw_accounts_secret + org_name)>VMware1!` (20 chars exactly: vCenter SSO caps at 20, VCFA
requires mixed character classes). The same derivation is used for the org's vCenter SSO, NSX, Avi, VCF-A, Git and
Argo accounts, so it must stay identical in every script that copies it. Password SSH login and the accounts, then the WireGuard part: generates the gw's WireGuard
keypair (once, never regenerated) and, per org, `/home/<org>/wireguard` (keypair + `wg0.conf`, tunnel address
`10.8.0.<N>/24`, the gw as peer), and the gw's own `/etc/wireguard/wg0.conf` with one peer per org (applied live with `wg syncconf`). The routed ranges (`192.168.0.0/16, 172.16.0.0/17`), the port (51820) and the gw endpoint (the source address of its default route) can be overridden with `gw_wg_allowed_ips`, `gw_wg_port` and `gw_wg_endpoint` in `variables.sh`. No dependency on anything else, hence first.

### 2. `gw-org-api.sh` (both use cases, opt-in, soft-fail)
Installs `gw-org-api.py` as a systemd HTTPS service (self-signed cert, basic auth) with `GET /orgs` and `POST /org`,
which hands an unassigned org (name, password, SSO domain, bookmarks of the SDDC/application services, folders to copy,
`WAF_DEMO_HOST`) to a student desktop. Enabled by `spec.vms.gw.org_api` (vApp) or `.gw.org_api.*` of the spec (sddc: `username`, `password`, `port`, read by the reference `bash/variables.sh`); not set -> skipped. Config is re-read per request. In the sddc use case the reference `variables.sh` must not reset `org_api_username`/`org_api_password`/`org_api_port` after reading them (lines at the end of the file did that on 2026-10-28), or the phase always skips.
`WAF_DEMO_HOST` is derived from the `metadata.name` of the first `HTTPRoute` under `gitops/` (`<name>.<org>-gitops.<domain>`).

### 3. `gw-blueprint-api.sh` (both use cases, soft-fail)
Installs `gw-blueprint-api.py` as a systemd HTTPS service (port 8444, HMAC-authenticated `PUT /apps/state`). It receives
the "app" labels of the VMs of each org namespace (posted by the Supervisor watcher, last phase) and rewrites the enum of
one input of one VCF-A blueprint. Creates the self-signed cert, the shared HMAC secret (generated once) and `config.json`.
Enabled when any org has `blueprints.auto_update.enabled`.

### 4. `vault-pki-bootstrap.sh` (optional)
Vault on the gw (single shared instance) plus a root/intermediate PKI for cert-manager. Runs when any org has
`namespace.vault_integration` or the shared k8s cluster is enabled. Auto-unseals at service start, creates the PKI
roles, and a read-only `student-readonly` userpass login per org. Must finish before `vcfa_tenant_bootstrap` (it reads
Vault's root token and TLS cert) and `k8s-bootstrap` (ClusterIssuer).

### 5. `esxi-bootstrap.sh`
Powers on and waits for the nested ESXi VMs (sized by `esx.dynamic_sizing_mgmt`, which scales with org count), marks
their disks as SSD, and builds the `hostSpecs` JSON handed to the next phase through a temp file.
**vApp: who powers the hosts on, and what the phase checks.** With `vms.esx.powerOn: false` (CR) the operator builds each host (boot ISO uploaded and inserted) and leaves it **off**; the phase powers every host on itself, in the
background so the installs run in parallel, once its boot ISO is inserted **and** its kickstart answers `200` on `http://<ip_gw>/kickstart/KS_<host>.CFG` (the URL of the ISO's boot line). Without the setting the operator powers the hosts on at creation (the old behaviour:
the first hosts could boot before gw-setup had written the kickstarts, and got 404s, edu 12-org 2026-11-19) and the phase only waits for them. **Rollout order: push this script first, set `powerOn: false` only afterwards**: an old script with `powerOn: false` waits 100 minutes for a host that never starts.
Per host: https answers (25 minutes, then ONE reset of the VM, then 25 more, then the host is recorded as failed), the TLS thumbprint (6 attempts), then a **clean reboot** (guest shutdown, hard power off only as a fallback; a hard power off right after the first boot lost the
`%firstboot` network settings of two hosts on 2026-11-18), https again (15 minutes), SSD marking. The phase **ends with exit code 1 and the list of hosts** when a host never started, never answered or gave no thumbprint (before, the installer's validation failed 40
minutes later with `NO_SSL_THUMB` or `ESXI_PING`); every step can be run again with `vcf_bootstrap.sh <json> --from esxi-bootstrap`. Tested with mocked VCD and web calls and the real XML of VCD VMs, not on a live build yet. (sddc use case: ejects
the kickstart ISOs; it talks to the external vCenter through govc.)

### 6. `vcf-installer-bootstrap.sh`
Patches the VCF Installer appliance (lcm/domainmanager config -> staging depot + license service, through `su -` +
expect), exchanges license credentials for an activation code, downloads the INSTALL bundles (only those whose
`toVersion` starts with `<vcf_version_full>.`, i.e. base `9.1.1.0.*`), validates the SDDC spec (`POST /v1/sddcs/validations`),
then submits and polls the SDDC build until `COMPLETED_WITH_SUCCESS`. The build itself can take many hours.

**Build progress (milestones).** The installer reports the build as 8 milestones (Deploy vCenter, Deploy SDDC Manager, Configure vSphere
cluster, Deploy and configure NSX, ...the VCF Management Platform, the operations appliance, VCF Management Services, VCF Automation), each
`NOT_STARTED`, `IN_PROGRESS` or `COMPLETED_WITH_SUCCESS`, with completed/total tasks (`GET /v1/sddcs/<id>`). The phase polls it every minute
and sends one `log_notify` (the chat webhook; in the vApp use case the message is also in `vcf_bootstrap.log`, which goes to the diagnostics repo) for each milestone that starts, completes or ends in
another status, e.g. `VCF-I: build milestone completed - Deploy SDDC Manager (2/8 milestones done, 71 min into the build)`. The first poll only
sends one summary line (`VCF-I: build milestones (N/8 done): ...`), so restarting the phase does not replay what was already done. A response
without milestones is ignored.

**Patch levels (`highest_patch_version`).** The release comes from the ESX ISO file name: its first three numbers are the family
(`vcf_version`, `9.1.1`). A patched ISO (`...9.1.1.0100...`) carries its patch level in the fourth number; that only says which ESX
build the hosts are. The spec's `"version"` is always the base release `<family>.0` (`9.1.1.0`, the value every build has run with),
whatever the ISO's patch level (logged when they differ). Patch releases (`9.1.1.0100`, `9.1.1.0200`) only rebuild some components, so a
deployment can legitimately mix levels. `sddc.highest_patch_version` (CR field, boolean, default `false`; variable
`highest_patch_version` in `variables.sh`) chooses the bundles: `false` takes the base release only (`9.1.1.0.<build>`);
`true` takes, for every component, the highest patch level that exists for the same family (compared on the patch number, then the
build) - e.g. SDDC Manager and the depot service at `0200`, vCenter and NSX at `0100`. The versions picked are logged
(`VCF-I: bundle <component> <toVersion>`), because the depot catalog changes over time. Whether the installer accepts a patched mix
under the base `"version"` is not verified - the spec validation (before the long build) is the test; likewise a patched ESX with
base management components is not checked against Broadcom's interoperability matrix.

**Alignment check.** The VCF Installer image and the ESX ISO must be the same X.Y.Z release (the patch level may differ). In the
vApp CRD this is a CEL rule on `spec.vms` (compares the first `N.N.N` of `vms.vcf_installer.template` with the one in the file name
of `vms.esx.template_url`); `kubectl apply` rejects a mismatch with a message naming both versions. A name without any version
number is not checked. The same rule, with the sddc spec's own paths (`vcf_installer.ova_url`, `esxi.iso_url`), can be put in the sddc CRD.

### 7. `vcfa-stabilize.sh` (soft-fail) + `vcfa-stabilize-node.sh`
Runs right after the SDDC build, as soon as VCF Automation exists and before anything talks to it. Finds the single VCF-A
node: the addresses of `spec.vcf_automation.ip_pool` that answer SSH and have the control-plane static pod manifests, counted
by machine (`/etc/machine-id`), not by address - the control-plane VIP (kube-vip, a /32 on the node's NIC) answers SSH as the node that
holds it, so two addresses can be one node; the node's own address is kept, the VIP only if nothing else answers. Logs in as `vmware-system-user` (override with
`vcfa_ssh_user`) with the VCF-A admin password (`generic_password`; sshpass environment variable and sudo stdin, never a
command line), copies `vcfa-stabilize-node.sh` over and runs it as root. The node script (idempotent; `status` is
read-only, `apply` waits a bounded time for load1 < 20 first) sets what was measured to keep VCF-A up through its own CPU
bursts (see "VCF-A stability" below): leader election 60s/40s/6s for kube-controller-manager, kube-scheduler,
vsphere-cpi and Envoy Gateway, kube-vip 60/40/6 + preserve for both the control-plane static pod and the gateway VIPs,
etcd CPU request 2500m + hourly compaction, probe tolerance for the Envoy Gateway controller and the two gateway proxies,
and a CPU request for the BestEffort UI deployments. Static manifests are backed up to `/root/manifest-bak` and edited
once (the etcd edit restarts the API server for ~2 minutes); objects the operator or Flux revert are re-asserted by a
60-second systemd keeper (`vcfa-live-keeper`). Soft-fail: a node that cannot be found or logged in to, a layout with more
than one control-plane node, or a remote error is logged and the pipeline goes on. `vcfa_stabilize=false` skips it.
Not done here: any VM CPU/memory resize (the results below were measured at 32 vCPU / 128 GiB).

### 8. `vcenter-bootstrap.sh`
Against the newly built nested vCenter (govc): creates the extra port groups and silences the vSAN health alarms a
nested vSAN can never pass (they block Supervisor enablement).

vApp use case with `vms.esx.dedicated_host` (one more management host after the numbered ones: `<basename>-mgmt-esx05` with 4 entries in `vms.esx.ips`, `-esx09` with 8; name in the variable `dedicated_host_name`; 48 vCPU / 224 GiB by default):
calls `dedicated-host-placement.sh`. It creates the host group `dedicated-host` and the VM groups `specific-VMs` (vCenter and
the VCF Automation VM, matched by name) and `other-VMs` (every other VM except templates, vCLS and ESX agent VMs), vMotions
each VM where it belongs and waits until they are there (30 minutes at most, then an ERROR and the pipeline goes on), then
creates two mandatory DRS rules (`specific-VMs` must run on the dedicated host, `other-VMs` must not). It finally installs a
crontab entry (every minute, `--cron`, log `/home/ubuntu/dedicated-host-placement.log`) that moves new VMs into `other-VMs`;
DRS does the moves. If the dedicated host stays disconnected or not responding for 3 runs the cron disables the two rules
(a mandatory rule would stop vCenter and VCF Automation from restarting elsewhere) and enables them again when it is back.
For planned maintenance of that host, disable the two rules first (`govc cluster.rule.change -name <rule> -enable=false`): a host
cannot enter maintenance mode while a mandatory rule pins VMs to it.
`--dry-run` prints what a first pass would change without touching anything.

### 9. `nsx-bootstrap.sh`
NSX Manager readiness, uplink profile for the edge, transport zones, the external VLAN segment, the host transport
node profile update, disables the OVF validation flag, deploys the edge nodes (fp-eth0 = overlay, fp-eth1 = external),
waits for them, creates the edge cluster, then the Tier-0 (with its edge cluster association) and the overlay segments, and finally the single shared read-only NSX node user (`student`) that every org uses (NSX caps local node users, so none per org).

### 10. `avi-bootstrap.sh`
Deploys the Avi controller through SDDC Manager (bundle pinned by `spec.sddc.avi.version`) then configures it: NSX
cloud integration, service engine group(s), the **DNS profile** `dns-avi` (domains for the base
subdomain plus three per org: `<org>.<domain>`, `<org>-vks.<domain>`, `<org>-gitops.<domain>`), the DNS virtual
service on a **static VIP**, license/JWT, the traffic-generator helper, system WAF policies (`clone_waf_policy`, including
`System-WAF-Policy-Enforcement-Php2shell` with the pre-CRS rules from Broadcom KB 460068), and the Avi upgrade.

**No IPAM profile (since 2026-12-16).** The NSX cloud has **no** `ipam_provider_ref`, only `dns_provider_ref` (`dns-avi`, added by a PATCH of the cloud), and no `ipam-avi` object is
created: a product bug with the IPAM profile was the reason, and every VIP this repo needs is static. The old IPAM steps (the wait for the VIP network to be discovered, the `ipam-avi` create/correct logic and the
`STATIC_IPS_FOR_VIP` range on `seg-vip-1`) are still in the script as comments. What that means:
- **DNS virtual service:** `dns-VsVip` is created with `auto_allocate_ip: false` and a fixed address, the **first address of the VIP pool** (`avi_ipam_vip.pool` of the NSX segment plan, `.11` on the lab) - the address
  the gw's bind delegation (`avi-dns-vs`) points at - and `dns-vs` is added to `api/systemconfiguration` (`dns_virtualservice_refs`). The pool itself is no longer applied in Avi; it is only the source of this address
  (and of the Git VIP, the second address, see `git-bootstrap.sh`). Explicit `dns_vip` / `git_vip` CR fields would be cleaner and are a known nice-to-have, not done.
- **Other VIPs:** the Supervisor Services (Harbor), the VKS clusters' control planes and the ArgoCD Gateways of the org VKS clusters take their addresses from the NSX-created VPC networks, not from Avi, so they never needed the profile.
  Gitea does not use AKO any more: `git-bootstrap.sh` creates its virtual service through the Avi API on the static Git VIP. The shared k8s cluster does not run AKO either (`k8s-bootstrap.sh`): AKO refuses to start on a cloud without an IPAM profile.
- **Harbor's DNS name** is a static DNS record added to `dns-vs` by `supervisor-bootstrap.sh`, so it is lost if `dns-vs` is recreated afterwards.
Rerun behaviour: the DNS profile is created only when missing (there is no IPAM profile), and the Avi cloud-services (Pulse) step skips the
registration when the controller is already `ALBSERVICES_REGISTERED` and the pool subscription when a license refresh is already
recorded. A subscription that fails (`Error(018011): not enough service units in pool`) aborts the phase by default; with the
environment variable `avi_license_soft_fail=true` it logs a warning and continues unlicensed (subscribe later with
`POST api/licensing/v1/cloud/subscribe {pool_id}`). After the license step the availability zones, the service engine groups, `dns-VsVip` and `dns-vs` are looked up by name
first and only created when missing; a DNS virtual service that is not up is retried (and toggled disabled/enabled up to 3 times to start a new Service Engine deployment, which fixed a first-SE failure seen on the nested lab) for up to 25 minutes before the phase fails.

**Service engine sizing:** the NSX cloud's `Default-Group` is patched with 4 vCPU, 4096 MiB memory and 15 GB disk per SE (fixed in the script), `mem_reserve: false` and `cpu_reserve: false`; every extra group
of `spec.sddc.avi.service_engine_groups` takes its sizing from the CR and is created with `mem_reserve: false` (fixed in the script, not a CR field).

**Licensing mode** (`spec.sddc.avi.vmware_cloud_service`, default `true`; the gw variable is `avi_vmware_cloud_service`, and an unset
variable counts as `true`). `true`: the license tier is `ENTERPRISE_WITH_CLOUD_SERVICES` and the Service Engines are licensed through
the Pulse registration above (`jwt_token` + `account_id`). `false`: the tier is `ENTERPRISE`, the Controller uses the on-prem License
Hub (the built-in evaluation: 20 service units, valid 30 days from the Controller's first boot) and the registration, token refresh
and pool subscription are skipped even if the token and account id are set. The tier is written to `api/systemconfiguration`
(`default_license_tier`) before the first Service Engine is created for the DNS virtual service.

### 11. `nsx-project-vpc.sh`
NSX multi-tenancy: per non-default project the Tier-0/edge-cluster project settings, transit-gateway attachments,
inter-VPC transit gateway IP blocks, VPC connectivity profiles and VPC service profiles (VCF 9.1 only; the Avi
onboarding workflow of the reference script is dropped).

### 12. `supervisor-bootstrap.sh`
Subscribes the vCenter content library, enables the Supervisor (1 or 3 control-plane VMs from `supervisor_control_plane_count`, NSX_VPC networking, vSAN storage policy, waits for
RUNNING/READY plus an extra settle time), installs the Supervisor Services (Harbor, ArgoCD) and pushes the ISO-delivered
images to Harbor (preload list in the CR; the push waits for `/api/v2.0/health` to be healthy (5 minutes at most), creates the public project `registry` when it is missing - any answer other than 200/404 counts as "not ready" and is asked again - and retries each push 3 times; before this, sddc01 lost all 7 pushes on 2026-12-13 because Harbor's core was not up yet when the project was checked; an entry with `enabled: false` is skipped, and a disabled Harbor also turns off the per-org
Harbor users and the Harbor bookmark), and renders the Supervisor auth helper scripts and `harbor_rewrite_images.sh`.

### 13. `k8s-bootstrap.sh` (optional, soft-fail)
`spec.sddc.k8s.enabled`: one control-plane + N worker VMs from the Ubuntu cloud-image OVA (govc, static IPs,
cloud-init), kubeadm, Antrea (NodePortLocal), Gateway API CRDs, local-path-provisioner, cert-manager and a
ClusterIssuer backed by the gw's Vault PKI (AppRole). Shared platform for Helm releases.
**AKO is no longer installed here** (the install is commented out in the script, 2026-12-18): with no IPAM profile on the Avi cloud AKO refuses to start (`Cloud does not have a ipam_provider_ref configured`, it crash-looped 816 times in 33 h on the sddc lab), nothing on the cluster uses it (Gitea goes through the Avi API, labweb is a NodePort), and a rerun of the phase would have failed on the wait for `ako-0`. The `k8s.ako_*` variables are still rendered but unused. A cluster built earlier keeps its AKO until `helm uninstall ako -n avi-system` is run by hand.

### 13b. `labweb-bootstrap.sh` (optional, soft-fail)
`spec.sddc.k8s.labweb.enabled` (needs `sddc.k8s.enabled`; the other settings are in `variables.json`, block `labweb`): a demo web application on the shared k8s cluster. Namespace
`labweb`, Deployment `labweb` with 2 replicas of `tacobayle/dev-lab-web:1.4` (spread over the nodes, readiness and liveness probes on `/` of port 80) and a Service of type
**NodePort** (30080), so it answers on `http://<any node ip>:30080/` (from the gw or through the WireGuard tunnels; no Avi virtual service, no AKO, no IPAM). The cluster does not use
Harbor by itself: like `git-bootstrap.sh`, the phase checks (anonymous token) that Harbor has `registry/dev-lab-web:1.4`, makes every node trust Harbor's CA (`/home/ubuntu/harbor-ca.crt`,
containerd restarted when the CA is new) and writes the Harbor reference into the Deployment; otherwise it uses the upstream image from Docker Hub with a warning. For the Harbor path the
file `dev-lab-web_1.4.tar.gz` has to be on the gw-tools ISO (`Iso` CR) **and** listed in the `images` of the Harbor entry of `vcenter.supervisor_services` (`supervisor-bootstrap.sh` pushes it). A rerun applies
the manifests again (a rollout only when something changed) and checks that every node answers `200` on the NodePort. On the sddc use case the reference `variables.sh` needs a line for each `labweb_*` variable
(`labweb_enabled` unset = the phase skips).
(`vcfa_tenant_bootstrap.sh` has a block that put the same application in each org's VKS cluster; it is commented out, see phase 16.)

### 14. `git-bootstrap.sh` (optional, soft-fail)
`spec.sddc.k8s.git.enabled`: Gitea (Helm, from the gw-tools ISO; image from Harbor) on the shared cluster, exposed **without AKO and without an IPAM profile**
at `git.<avi subdomain>.<domain>`: a NodePort Service, a cert-manager Certificate, and an Avi virtual service created through the Avi API (`git-vsvip` on a static
VIP - `git_vip`, default the second address of the VIP pool -, `git-pool` = the nodes' NodePort, `git-vs` on 80/443 with the certificate imported from the Secret; the
VsVip's DNS name is answered by Avi's DNS virtual service). A rerun updates the Avi objects, including a renewed certificate (a renewal is not pushed by itself). The Certificate asks for one year (`git.cert_duration` 8760h, renewed 720h before the end): it needs the k8s Vault PKI role's own `max_ttl` (`k8s.vault_pki_role_max_ttl`, 9000h; the org flows' `pki_intermediate_role` keeps 1440h, so there a request is cut to 60 days). The role is only written when the ClusterIssuer does not exist yet, so an existing lab needs the role updated by hand. AKO's Gateway
`addresses` field was tried first: it is only a preferred IP and still needs the IPAM profile. Creates one private Gitea user
and one private repo per org, then verifies one org cannot see another's repo.

### 15. `vcfa_provider_bootstrap.sh`
VCF Automation **provider-portal** half (provider bearer token): regions, external IP spaces, provider gateways,
shared content libraries and their OVA items, then a per-org loop (see recap). Everything the tenant script needs
already exists on exit. No-op if `spec.sddc.vcf_a` is unset.

**SE egress NAT** (`org_se_egress_snat` in `functions.sh`, called per org right after the NSX Project is confirmed, also for orgs that already exist; soft-fail, idempotent; only with `sddc.k8s.enabled`, `se_egress_nat=false` turns it off).
The org's Service Engines sit in its VPC on the `_services` subnet (DHCP gives them a default route to the VPC gateway, so no Avi route is needed), but the VPC's default SNAT rule only covers the private block of the VKS nodes: a pool member outside the VPC (a node of the shared cluster, `<node ip>:30080`)
could not answer. Two NSX writes per VPC under the fixed id `se-services-snat`: an EXTERNAL address allocated by NSX (`ip-address-allocations`, `allocation_size: 1`; NSX picks it from the VPC's external space(s), nothing is pinned because there is one `/24` ip_space per 16 orgs at 16 IPs per org) and the USER SNAT rule
`nat/USER/nat-rules` from the CIDR of the VPC's `_services` subnet (read, not assumed) to that address. NSX refuses the VPC's own system SNAT address in a rule, hence the second one. An existing allocation or rule is read back and kept. One address per VPC comes out of the same `ips_per_org` budget as the Avi VIPs.
The allocation and the rule are expected to go with the VPC when an org is deleted (nothing removes them by hand; not verified on a real org delete yet - check that the `ip_space` usage goes back down). Starts with a **health gate** (`vcfa_health_gate`): it waits for 5
consecutive answers of the VCF-A gateway in under 3 s (`vcfa_gate_good`, `vcfa_gate_limit_sec`, `vcfa_gate_max_wait_sec` 900,
`vcfa_health_gate=false` to skip) and then goes on even if the platform never calmed down.

### 16. `vcfa_tenant_bootstrap.sh`
VCF Automation **org-portal** half (org-scoped OAuth token obtained by jwt-bearer exchange, one per org): supervisor
namespaces, Vault integration, VKS clusters, ArgoCD, blueprints, and the per-org vCenter / Avi / NSX / Harbor
accounts (see recap).
The VKS clusters are created and finished **one org at a time** (create, wait for Available, kubeconfig, pod security,
`cert01`, ArgoCD, then the next org), because 16 clusters bootstrapping together overloaded the single-node VCF Automation
and the Supervisor. A "calm gate" waits before each new cluster until the provider API and the Supervisor API answer fast
(`vks_calm_limit_sec` 3, `vks_calm_max_wait_sec` 600, `vks_calm_gate=false` to disable); a catch-up pass at the end retries any
cluster that was not Available the first time. `vks_sequential=false` restores the old create-all-then-wait behaviour;
`vks_pause_between_orgs_sec` (default 20) spaces the orgs. These are environment variables of the script.

**labweb in each VKS cluster - DISABLED** (the block is commented out in `vcfa_tenant_bootstrap.sh` since 2026-12-17; what follows describes it for when it is switched back on) (same switch as phase 13b, `sddc.k8s.labweb.enabled` -> `labweb_enabled`; soft-fail, after the ArgoCD step of each org): namespace `labweb`
(Pod Security `baseline`, because the VKS clusters enforce `restricted` and the image runs as root on port 80), Deployment `labweb` (`labweb_replicas` replicas, probes on the health path) and a Service of
type **NodePort** (`labweb_nodeport`, 30080). The nodes are on the org's private VPC subnet: the application answers on `http://<node ip>:30080/` from inside that VPC only (no Avi virtual service). Image: like ArgoCD's,
Harbor when the gw finds `<harbor>/registry/dev-lab-web:1.4` there (anonymous token + manifest check), else the upstream image from Docker Hub with a warning. A VKS cluster does not use Harbor by itself: it trusts Harbor's CA only
because `/home/ubuntu/harbor-ca.crt` was passed as `trust.additionalTrustedCAs` when the cluster was created (a cluster created before that file existed cannot pull from Harbor). If the pods are not ready 150 s after the
Harbor image was applied (name not resolvable from the nodes, CA not trusted, ...), the Deployment is switched to the upstream image with a warning. A rerun applies the manifests again.
The pod wait of each org ignores the `tanzu-system-monitoring` namespace (the vApp lab's VKS prometheus 3.5.3 package asks for a 150Gi volume that the 50 GiB org quota cannot give, so its server stays `Pending`).

### 17. `supervisor-blueprint-watcher.sh` (last, soft-fail)
Needs the org namespaces, their labels and the uploaded blueprints, hence last. Creates a provider-only vSphere
namespace (`vm-watcher`), a ServiceAccount + HMAC Secret + cert and code ConfigMaps in it, namespaced Role/RoleBinding in
every org namespace of an org with `blueprints.auto_update`, the watcher Deployment, and checks that the watcher posted a
state and that each project has the named blueprint.

### Manual tool: `vcfa_tenant_cleaning.sh` (not part of the pipeline)
Run by hand on the gw to reset orgs: `vcfa_tenant_cleaning.sh [--org <name>] [--yes] [--dry-run] [--no-recreate]`.
Without `--org` it takes every org still free in gw-org-api (assigned ones are left alone); with `--org` that org only,
even if assigned. It always prints a destructive-action warning and asks for `yes` (`--yes` skips the prompt).
Per org: claim it (`POST /org`, or a root-created `.assigned` for `--org`), reset the Gitea repo to the sample
ConfigMap only, set AKO `deleteConfig=true` in each VKS cluster and wait for the Avi tenant to be empty, delete the
blueprint deployments, the VKS cluster(s) and all namespaces. Then it reruns `vcfa_tenant_bootstrap.sh` to recreate
the namespace and VKS cluster, and releases the cleaned orgs (an org whose cleaning failed stays claimed). Log:
`/home/ubuntu/vcfa_tenant_cleaning.log`.

### Manual tool: `vcfa_org.sh` (not part of the pipeline)
Adds, deletes or inspects ONE VCF-A org on a running deployment: `vcfa_org.sh status|add|delete|isolate|recreate-vks <org> [--yes] [--dry-run] [--json <file>]`
(`add` also takes `--no-isolate-others`). `status` prints one line per object (spec, gw account and folders, Vault login, Avi DNS
domains / tenant / user, Gitea user and repo, Harbor user, vCenter SSO user, permissions and isolation, VCF-A org / vDC / regional
networking / org user, NSX project, namespaces, VKS clusters, deployments). `add` follows the bootstrap order: gw account, Vault login, Avi
DNS domains, Gitea user and repo, then `vcfa_provider_bootstrap.sh` and `vcfa_tenant_bootstrap.sh` limited to that org (environment
variable `VCFA_ORG_ONLY`, read by `functions.sh`; `VCFA_ORG_EXCLUDE` is the opposite), the vCenter isolation, and the blueprint watcher again.
`delete` is the reverse: Harbor / Avi / vCenter accounts, the blueprint deployments (first: a deployment can own virtual services in the org's Avi tenant, which only go with it), AKO cleanup (`deleteConfig=true`, re-applied every minute while it waits up to 15 minutes for the org's Avi virtual services to go; on a timeout the ones left are listed in the log and the VKS cluster is NOT deleted), VKS
clusters, virtual machines still in the namespaces (deleted through the VM Operator API, a namespace with a VM in it can get stuck in Terminating), namespaces, watcher, then VCF-A (the certificates left in the org's Avi tenant, AKO's Gateway CA and the Vault intermediate, are deleted first, otherwise Avi refuses to delete the tenant and the Avi setting stays active; then the setting is switched off with `{"active":false}`, then regional networking, vDC, the
org), Gitea, Avi DNS domains, Vault login, files. The gw account is kept, locked (`nologin`, expired, sessions killed), its home is cleaned
(kubeconfig, WireGuard keys, files) and `/home/<org>/.delete` is left in it (an org that never had an account gets one just to hold the marker).
`functions.sh` then hides every org with that marker from `vcf_a_organizations` / `blueprint_apps_orgs` in every phase, so an org that stays in
the spec is not created again by a later phase run (not by `gw-accounts` either: its WireGuard peer drops), and `gw-org-api.py` does not hand
it out (no `.assigned` and no `.delete`). `add` removes the marker, unlocks the account, then runs the phases. `vcfa_org.sh` itself sets the
plain variable `VCFA_KEEP_DELETED` (not exported) to see every org; `status` shows `deleted-marker`. A second `delete` of the same org just
cleans what is left; running `delete` on an org deleted by an older version of the script (no marker) marks it. On a gw without accounts nothing
is marked, and an org that stays in the spec is recreated by the next `vcf_bootstrap.sh`. The org must be in the spec to be added. Isolation: an org's vCenter user needs an explicit NoAccess entry on every other org's namespace
(vCenter shows all namespaces to a user with any grant above them); `add` and `isolate` write them in both directions, `status` checks
them. Refuses to run while a bootstrap phase runs; `delete` asks for `yes`. Log: `/home/ubuntu/vcfa_org.log`.
**VKS cluster retry (`add`, `recreate-vks`).** After the tenant phase the cluster is checked (CAPI `Available`, every machine holds a node). When it is not, the
evidence goes to the log (`[diag ...]` lines: cluster and machine conditions, VM states), the cluster is deleted and built again, up to `--vks-retries N` times (default 1;
0 = never). An attempt that can be repeated waits `--vks-stall-min` minutes (default 20; builds take 7-11) and skips the tenant script's catch-up wait (`vks_retry`,
`vks_pause`, `vks_catchup` are its environment overrides); the last attempt waits as long as the pipeline always did. If the cluster is still not ready the rest of the
command (vCenter isolation, watcher) is done and the exit code is 1; `add` and `recreate-vks` end with the items of `status` that are not in place. `recreate-vks` now also
re-runs the watcher. In the vApp use case with `spec.diagnostics`, every run that changes something (not `status`, not `--dry-run`) pushes the status and the logs to the
diagnostics repo when it starts and when it ends (`diag_kick`), and the messages of `vcfa_org.sh` are in `vcf_bootstrap.log`, which is what gets uploaded; `status.json` -> `activity`
lists the scripts running on the gw, also for a run started by hand.
**`--all`** (`vcfa_org.sh status|add|delete --all [--yes] [--force] [--dry-run] ...`): the same action for every org of the spec, one after the other, stopping at the first failure (run it
again to continue). `delete` takes the orgs without a `/home/<org>/.delete` marker, `add` the ones with it, so the marker is the only state and it travels with the gw's disk (a
captured template keeps it). A preflight first lists the orgs a student holds (`/home/<org>/.assigned`): without `--force` nothing at all is deleted while there is one (exit code 2); with
it they are deleted anyway and the list is logged as a WARNING. `delete --all` asks for `yes` once. About 4 minutes per org for delete, 10-30 for add (the VKS cluster).
`recreate-vks <org>` keeps the org (account, namespace, VCF-A, Git, Vault, Avi domains, isolation) and replaces its VKS cluster: deployments,
AKO's Avi objects and the cluster(s) are deleted (namespace kept), then `vcfa_tenant_bootstrap.sh` limited to the org builds a new cluster and
redoes pod security, cert, ArgoCD and `/home/<org>/.kube/config` (about 20 min on the sddc lab). VM names: the cluster is called
`<org>-vks-<id>` (generateName), so its nodes are `<org>-vks-<id>-...`; blueprint VMs are `<namespace>-<deployment>-N` and the namespace is
`<org>-ns-<id>`. Every VM of an org therefore starts with `<org>-` (the dash keeps `org-1-` from matching `org-10-`), which is what a DRS VM
group per org can match (groups are static lists: something has to refresh them, like the cron of `dedicated-host-placement.sh`).
Avi placement: an Avi service engine (SE) has 9 data vNICs and needs one per org network it serves, and Avi can put the VKS control-plane VIP
(made by the Supervisor) and the VSes AKO makes for the org's Gateways on different SEs, so one org takes a vNIC on each. After ArgoCD got its VIP,
`vcfa_tenant_bootstrap.sh` calls `avi_colocate_org_vs` (functions.sh): it reads the SE of the cluster's control-plane VIP (VS marker
`GatewayName` = the cluster) and moves every VS AKO made for the cluster (marker `clustername`) that is elsewhere onto it, with
`POST api/virtualservice/<uuid>/migrate` (`serviceengine_ref`, `to_new_se: false`). Never fatal; `avi_colocate_vs=false` turns it off. Only acts
when the tenant phase runs for the org (new orgs, `recreate-vks`, a rerun); existing orgs are not moved on their own.

### Manual tool: `vcf_shutdown.sh` (not part of the pipeline; also the lifecycle action `platform-shutdown`)
`bash vcf_shutdown.sh <json> [--dry-run] [--from|--only <phase>] [--skip-flush] [--flush-minutes N] [--poweroff-gw] [--keep-orgs]`: the ordered shutdown of the nested platform, written from
`SHUTDOWN-STARTUP-RECIPE.md`. Phases: `precheck` (refuses, exit 2, unless every org has `/home/<org>/.delete`: run `vcfa_org.sh delete --all` first; `--dry-run` only warns), `inventory`
(`/home/ubuntu/platform-state/`: VMs, hosts, what was powered on), `vcfa`, `vsp` (Broadcom's `vcf_services_runtime_shutdown.sh`, path in `VSP_SHUTDOWN_SCRIPT`, default `/home/ubuntu/vcf_services_runtime_shutdown.sh`; NOT in
this repo: it comes with the gw ISO, which copies it to `/home/ubuntu/` with mode 600, so it is run with `bash`; the phase fails when it is missing), `wcp`, `supervisor`, `k8s-shared`, `vsp-vms`, `avi`, `nsx`, `operations`, `sddc-manager`, `vcenter`, `audit`, `stragglers` (guest shutdown, pod VMs
powered off with the Harbor database last), `flush` (vSAN OSA elevator, ceiling `--flush-minutes`, default 45; not finishing is logged, not fatal), `hosts` (hard guard: exit 3 while any VM is
on), `installer`, `ready`. sddc: VMs through the underlay govc; vApp: through VCD (`vcd_vm_filter`, power/action/shutdown). Status: `/home/ubuntu/json/vcf_shutdown_status.json` (same shape as
`vcf_status.json` plus `ready_for_poweroff`; the uploader sends it as `shutdown` in `status.json`), log `/home/ubuntu/vcf_shutdown.log`. `--keep-orgs` skips the "orgs removed" precheck: the orgs, their VKS clusters and Avi objects stay and are stopped with everything else (the VKS node VMs go in `stragglers`, after the Supervisor VMs are off: stopped earlier, the Supervisor's VM operator powers them back on). Tested 2026-12-16 on the 6-org ninja vApp: after the template copy and the start all six clusters were Available with their old machines. The orgs must be CLEAN (no student state): that is the operator's responsibility, see the Confluence page "Clean gate". In the vApp use case the `ready` phase also installs the `@reboot` entry of `vcf_startup.sh --auto` (once, `grep -qF` guard) next to the `cycle-complete` marker. The gw stays up (`--poweroff-gw` schedules `shutdown -h +2`
on the sddc use case); the vApp is powered off afterwards by the operator through VCD. Resume after a failure: `--from <phase>` on the gw, or `fromPhase` in `spec.lifecycle` / `args.from` through the channel; the inventory of the first run is kept (marker `cycle-complete` in `platform-state/`, written by the `ready` phase). The first real run on a vApp (2026-11-17, 6-02) stopped at `vsp` although the VSP script had succeeded: `PIPESTATUS` was read after another command; fixed. Dry-run tested against the live SDDC lab on 2026-11-16 (discovery and the `hosts` guard); a real run is not tested.

### Manual tool: `vcf_startup.sh` (not part of the pipeline; also the action `platform-startup`; it runs by itself ONCE after the first boot of a copy of a template, `--auto`)
`bash vcf_startup.sh <json> [--dry-run] [--from|--only <phase>] [--auto] [--force] [--no-orgs] [--no-repair] [--vks-wait-minutes N] [--vcfa-wait-minutes N]`: the ordered, gated start of the nested platform, in the order of the first cold start
of the SDDC lab (2026-11-16, `SHUTDOWN-STARTUP-RECIPE.md` section 4) with the corrections made by hand during that run. Phases: `identify` (the gw holds `ip_gw_direct`, else exit 4 and nothing is
started: the students' WireGuard tunnels point at that address; the vApp is found in VCD by that IP, its name is written to `.vcd.vapp` of the deployment json when a template copy has another
name, `ready_for_poweroff` goes to false), `gw` (bind9, chrony, wg0, DNS, Vault active and unsealed, the `ExecStartPost=+` drop-in), `hosts` (VCD already started them; https, vSAN members healthy and
resync), `vcenter` (powered on from its host), `nsx` (manager STABLE on the node IP, edges back on their pre-shutdown host, fabric whole), `avi` (**the gate**: nothing of Avi starts until every
edge and host transport node is UP with 0 tunnels down; then controller and service engines together), `services` (SDDC Manager + VSP together, then Operations + VCF Automation together,
`vmsp-operator` back to 1 only if it is 0), `supervisor` (WCP started, **restarted once Avi is up**, until kubernetes=READY and the AKO pods Running), `k8s-shared` (Gitea answers), `vcfa-wait`
(no VCF Automation pod outside Running/Completed for 3 polls of 5 minutes; ceiling `--vcfa-wait-minutes`, default 240), `orgs` (`vcfa_org.sh add --all --yes` for the orgs that were deleted, none when they were kept; then the VKS clusters of the orgs that stayed are verified through Cluster API on the Supervisor: every cluster Available and every machine holding a node, up to `--vks-wait-minutes`, default 30; an org whose cluster does not recover gets ONE `vcfa_org.sh recreate-vks` unless `--no-repair`; `--no-orgs` skips `vcfa-wait` and this phase), `finish` (ssh on
the hosts stopped, the VMs that were on before are on, `inventory-before.*` moved aside, `cycle-complete` removed). Every phase can be run again; a failed
phase stops the run and prints the `--from` command. `--auto` (the cron entry `@reboot sleep 120; ... --auto`, installed by the `ready` phase of `vcf_shutdown.sh`) starts only when `platform-state/cycle-complete` exists and `~/.no-autostart` does not. The marker is the stateful flag that makes the start happen once: the `ready` phase writes it (the template carries it), the `finish` phase of a successful start removes it, a new shutdown writes it again; so a later reboot of a running platform does nothing, a reboot after a failed start retries. Without `--auto` a run needs `--force` when the marker is missing. One run at a time (`flock`). Status:
`/home/ubuntu/json/vcf_startup_status.json` (the uploader sends it as `startup`), log `/home/ubuntu/vcf_startup.log`. The power-on of the vApp itself, and its start order, are VCD's (the gw first,
the hosts 2 minutes later); the IP of the gw is not something this script can change. First real run on a vApp gw (2026-11-18, 6-02 from a template): phases `identify` to `services` passed on real signals. `supervisor` then found that AKO crash-looped with `x509: certificate signed by unknown authority`: on a vApp built at the base release (`highest_patch_version: false`, SDDC Manager 9.1.1.0) NSX's Avi endpoint (`alb-endpoint`) kept the default portal certificate while the controller served the VMCA-signed one after the reboot, and WCP writes AKO's `avi-secret` from that endpoint. The sddc lab, built with `highest_patch_version: true` (SDDC Manager 9.1.1.0200, vCenter and VSP 0100), has SDDC Manager refresh that endpoint by itself, so the problem is not automated here on purpose: build vApps at the same versions as the sddc lab (`highest_patch_version: true`, the 0100 ESX ISO, the 0200 SDDC Manager appliance). The by-hand repair, in case it is needed on a base-release vApp: PATCH `.../enforcement-points/alb-endpoint` with the served certificate plus `username admin` and the Avi admin password (NSX refuses it without the password), wait until WCP has rewritten `avi-secret` (about 10 minutes), restart the AKO pods once (each restart is another Avi login; Avi locks the account for about 5 minutes after failed logins). A read-only diagnosis of the AKO pods (x509, 423 locked, 401) is printed when the Supervisor does not become ready. The attempt to automate it as a phase `avi-trust` is in commit 71ecde4 (ANS) / 14662bb (mirror) and was removed again.

### Manual tool: `api-monitor.sh` (not part of the pipeline)
Availability probe for the stability question "which API is not always on". `bash api-monitor.sh [json] [--duration 1800] [--interval 3] [--edge-interval 10] [--out dir]`
calls vCenter, NSX, Avi, VCF-A (provider login + orgs list, first org's login + session, the org CCI API through the token exchange,
the UI), the Supervisor's `:6443/readyz`, `kubectl get nodes` on the Supervisor and on the first org's VKS cluster (private kubeconfigs, the gw's own kubectl contexts are not touched; ok = every node Ready), the VCF Installer, each ESX host, Vault, Harbor, Git, the gw and Avi DNS and (vApp) VCD, with
credentials derived from `variables.sh`. Targets run in parallel; within a target one call is made every interval (3 s) **only if the
previous call of that target has finished**, so a hanging API is never hit again while it is still being asked (no cascade). Such a skipped
tick is counted (`skipped.csv`, "skipped ticks" in the report), not a sample. Output in `/home/ubuntu/api-monitor/<timestamp>/`:
`samples.csv`, `skipped.csv`, `monitor.log`, `report.md`, and `report.html` (how it was tested - request, authentication and success criterion per target -, timeline per target, tables). The html report and the raw
files are also copied to nginx (`/var/www/html/api-monitor/<timestamp>/`, needs sudo) every 60 s, so the run can be watched; the link
(`http://<gw address>/api-monitor/<timestamp>/report.html`) is printed at the start and the end and logged in `monitor.log`. A failed
sample's code is `000:<curl exit code>` (28 timeout, 7 refused, 6 DNS, 35/60 TLS). The NSX call also yields an `nsx-cluster` sample from the same answer (no extra request): management and control cluster `STABLE`, else code `NotStable:mgmt=..,ctl=..,overall=..`; it is only recorded when `nsx` answered 200. `--report <dir>` rebuilds and republishes a report.
Read-only except for the sessions it logs in to.
NSX Edge nodes: besides the targets, a collector reads every Edge transport node from NSX every `--edge-interval` seconds (default 10;
`/api/v1/transport-nodes/<id>/status` and `/state`: node, tunnel and NIC status, datapath (DPDK) and other CPU, load, memory) into
`edge.csv`/`edge.tsv`; the report adds an "NSX Edge nodes" section with the figures per Edge, inside against outside the outage windows
and the Edge values around each outage. NSX refreshes these figures only about every 15-30 s, so they show sustained load, not a 5 s stall.

### Guardrail: `enforce-vs-placement.sh` (cron, installed by `vcfa_tenant_bootstrap.sh`, vApp only)
Keeps every org's Avi virtual services on ONE service engine (SE): an SE has 9 data vNICs and needs one per org network it serves, so an org spread over
several SEs takes a vNIC on each; with one SE per org, 2 SEs carry up to 18 orgs. `bash enforce-vs-placement.sh <json> [--dry-run] [--org <org>] [--no-delete-idle-se]`; vApp use case only (the sddc use case runs 2-3 orgs and does not need it, like `dedicated-host-placement.sh`);
`--install-cron [--no-delete-idle-se]` puts it in ubuntu's crontab every 5 minutes (log `/home/ubuntu/enforce-vs-placement.log`). `vcfa_tenant_bootstrap.sh` installs it at its end in the vApp use case (a rerun or `vcfa_org.sh add` replaces the same entry).
Per Avi tenant other than admin: the anchor is the VKS control-plane VIP VS (the only normal VS of the tenant; else the one whose cluster has AKO VSes), its SE is
the org's SE; every other parent or normal VS on another SE is moved there with `POST api/virtualservice/<uuid>/migrate` (`to_new_se: false`), child VSes
(HTTPRoutes) follow their parent. An ArgoCD VS that was not on the SE of the VKS VS is reported with `log_notify` (once, again after it was fixed) and moved. Only when
nothing is left to move: an SE with no VS is removed (unless `--no-delete-idle-se`), after two idle runs and 10 minutes online, when its SE group has `buffer_se` 0
(with `buffer_se` 1 Avi creates the SE again at once, it is the buffer: reported once, set `buffer_se: 0` on the group) and keeps more than `min_se` SEs; with
`--no-delete-idle-se` it is only reported. A tenant without a VKS control-plane VIP VS is left alone. Skips the run while a bootstrap phase or `vcfa_org.sh` runs. A move takes the VS out for a few seconds.

### vApp only: the diagnostics channel (`spec.diagnostics`: private repo, status, encrypted logs, commands)
For a vApp gw nobody can ssh to. `spec.diagnostics` (CR: `repo`, `ssh_private_key`, `log_encryption_key`) gives the gw a deploy key and a passphrase (written by
`gw-setup.sh.tpl` at first boot only: an existing gw does not get them). `vcf_bootstrap.sh` then installs two crontab entries, both in the vApp use case only:
- `vapp-diagnostics-upload.sh` (every 5 minutes, and started at each status write): pushes `status.json` (the `vcf_status.json` above plus the last command) and
  the AES-256 encrypted, gzipped logs (`vcf_bootstrap.log`, now also holding `vcfa_org.sh`'s messages, and the output of the last commands) to the branch
  `instance/<vApp uuid>` under `instances/<uuid>/`; one commit, amended and force-pushed. The status goes when it changed or every 5 minutes while something runs;
  the log tail (3000 lines, the whole log after a failure) with every change and every 30 minutes while running. Without `log_encryption_key` no log is uploaded.
- `vapp-diagnostics-command.sh` (every minute): looks at `main:instances/<uuid>/command.json` and runs it when it is valid and nothing else is going on.
  A command is `{id, action, args, issued_at, expires_at, uuid, sig}`; `sig` is an HMAC-SHA256 with `log_encryption_key` (no key on the gw = no command ever runs). Refused:
  bad signature, another vApp's uuid, an id seen before, an unknown action or arguments; expired: `expires_at` (at most 7 days) passed before it could start. Actions are a fixed
  table, never a shell: `status`, `upload-now` (read-only, run even when busy), `org-delete-all`, `org-add-all` (`vcfa_org.sh delete|add --all`; args `dry_run`, `force`), `org-delete`/`org-add` (args `org`),
  `bootstrap-from` (arg `phase`, checked against `vcf_bootstrap.sh`'s list), `platform-shutdown` (`vcf_shutdown.sh <json>`; args `dry_run`, `skip_flush`, `keep_orgs`, `flush_minutes` 0-240, `from`; see "Manual tool: `vcf_shutdown.sh`"), `platform-startup` (`vcf_startup.sh <json>`; args `dry_run`, `no_orgs`, `force`, `from`; see "Manual tool: `vcf_startup.sh`"). The others wait ("waiting" in `status.json`) while a bootstrap phase, `vcfa_org.sh` or a cleaning is
  running or an earlier command still runs; one command at a time.
- The vApp uuid is read from VCD (the gw VM's container), cached in `/run` only: a vApp made from a captured template has its own uuid. Reset `vcf_status.json`, `.vapp-diagnostics/`
  (command state, ids seen) and the work trees before capturing a template.
- The operator side (`diagnostics_client.py`, the timer `vapp_lifecycle` in `vapp_operator.py`, every 30 s, only when `spec.diagnostics` is set): `spec.lifecycle`
  (`action`: `delete-vcfa-orgs` = `org-delete-all`, `add-vcfa-orgs` = `org-add-all`, `shutdown-platform` = `platform-shutdown`; `requestId`: any text, an action is sent once per requestId; `force`, `dryRun`, `skipFlush`, `keepOrgs` and `flushMinutes` (shutdown only), `ttlSeconds`)
  becomes a signed command pushed to `main:instances/<status.vappId>/command.json` through git with the deploy key (the operator pod installs `git` and `openssh-client` at start).
  Two more actions are done by the operator itself, through VCD, with no gw and no `spec.diagnostics` (`vapp_power.py`): `poweron-vapp` (the gw first, wait until VMware Tools
  reports its address and 2 more minutes for DNS and NTP, then every nested ESX VM together; the VCF Installer VM only with `withInstaller: true`; ends with "next:
  `startup-platform`", it starts nothing inside the nested lab) and `poweroff-vapp` (refused until the gw reported `ready_for_poweroff`, the end of `shutdown-platform`, unless
  `force: true`; then the ESX VMs off and the gw shut down last, a hard power off after 10 minutes; then every CD/DVD media of every VM ejected (the gw tools ISO, the per-host ESX boot ISOs: a template must not carry them) and the vApp itself undeployed with power off, because a vApp whose VMs went off one by one stays status MIXED / deployed: the end state is a powered off vApp that can be captured as a template). `poweron-vapp` powers VMs on without deploying the vApp. Third operator action: `set-start-order` writes the vApp's Start/Stop order in VCD (the gw order 1 and `startDelay` 120 s by default, the ESX VMs order 2 together, the installer VM `startAction none`; stop: guest shutdown, reverse order), which is what a vApp made from the template follows when it is powered on in VCD. Fourth operator action: `capture-template` captures the powered off vApp as a vApp template into `spec.lifecycle.catalog` (required; the "Add to catalog" of the VCD UI): name `templateName`, else `<YYYYMMDDHHMM UTC>-template-<vApp name>-<gw IP>` (the gw's direct address is the one the nested DNS and NTP settings were built with, so the name tells which address the lab in the template expects), `templateDescription` optional, `customizeVmSettings` false = Make identical copy (default) or true = Customize VM settings. Refused unless the vApp is POWERED_OFF with empty CD/DVD drives, `powerIntent` is off, the gw reported `ready_for_poweroff`, the catalog exists and has no template of that name; the capture is a long VCD task the operator follows (`done` / `failed` with VCD's message); the source vApp is kept. `dryRun: true` lists
  what would be done and changes nothing. They are state machines advanced every 30 s with their progress in `status.lifecycle` (`step`, `outputTail`), so they survive an
  operator restart. `ready_for_poweroff` stays true in the gw's status file until the next `shutdown-platform` run resets it: the startup must reset it. After a boot the gw
  pushes one status (`@reboot` entry of the crontab, installed by `vcf_status.sh`), so the operator and the diagnostics repo see that it is back.
  `status.lifecycle` follows it (`blocked` = could not be sent yet and is retried every tick, `sent`, then the gw's `waiting`/`running`/`done`/`failed`/`refused`, or `expired`) with
  `rc` and the last lines of the decrypted output; `status.gw` is what the gw last reported (read every 5 minutes, every 30 s while a request is pending). Without `spec.lifecycle`
  nothing is ever sent; without `spec.diagnostics` the timer does nothing. `kubectl get vapp` has `LIFECYCLE` and `BUILD` columns.
- Other end: `vapp-diagnostics-ctl.sh list|status <uuid>|log <uuid> [<command id>]|send <uuid> <action> [--args '<json>'] [--ttl s]` on any host with the deploy key
  and the key file. State of a command: `status.json` -> `command` (`waiting|running|done|failed|refused|expired`, `rc`, `reason`); its output: `command-<id>.log.gz.enc`.

### Shutdown and startup of the nested lab: the recipe
`SHUTDOWN-STARTUP-RECIPE.md` (this directory) records the first full shutdown and cold start of the SDDC lab (2026-11-16): the phases and commands, what the HOL zip got wrong for this build, the gates (start Avi only when the NSX fabric is whole), the timings, what is still open, and what changes for the vApp use case. It is the source for `vcf_shutdown.sh` / `vcf_startup.sh` and the lifecycle actions.

### Helpers
`functions.sh` (log_notify, vcd_login, vcfa_login/vcfa_api, `vcfa_health_gate`, `chown_org_or_ubuntu`, avi/nsx/vcenter API helpers, `find_org_manifest`). Sourcing it also
fails the phase at once when `gw_accounts_secret` is empty or the text `null` (what `jq -r` prints for a missing key): every per-org
password is derived from that secret, so without it they would be guessable from the public scripts.
`gw-org-api.py`, `gw-blueprint-api.py`, `supervisor-blueprint-watcher.py`: the runtimes behind phases 2, 3 and 16.

## vApp vs sddc: what differs

The same scripts serve two use cases, told apart by `deployment_kind` in `variables.sh`: `vApp` (the nested lab built inside
VCD by this repo's operator) and `sddc` (the nested lab built on an external vCenter by the reference project
`tacobayle/nested-vcf`, whose `sddc.sh` creates the gw). `functions.sh` defaults it to `sddc` when nothing sets it
(`: "${deployment_kind:=sddc}"`); the operator always renders `vApp`, and the reference `bash/variables.sh` sets `sddc`.
Every phase not named in the second table behaves identically in both.

### Phase by phase: vApp vs sddc at a glance

"same" = the same code and behaviour in both use cases (only the values of `variables.sh` differ). Details of every difference are in the tables below.

| # | Phase | vApp | sddc |
|---|---|---|---|
| 0 | `vcf_bootstrap.sh` itself (`vcd_login`, DNS/NTP check) | VCD login (used by the licence relay and the diagnostics scripts) | no VCD: `vcd_login` returns at once, messages only to the chat webhook and stdout |
| 1 | `gw-accounts` | runs (accounts, password SSH, WireGuard) | runs, same (WireGuard needs `wireguard-tools`, installed if missing) |
| 2 | `gw-org-api` | runs when `spec.vms.gw.org_api` is set | runs when `.gw.org_api` is set in the spec; the reference `variables.sh` must not reset `org_api_*` afterwards |
| 3 | `gw-blueprint-api` | same | same |
| 4 | `vault-pki-bootstrap` | same | same |
| 5 | `esxi-bootstrap` | ESXi VMs through VCD; host names from the operator (`names_esxi`, so a dedicated fifth host is possible); VCD power API; nothing to clean up | ESXi VMs on the external vCenter through govc; host names computed in the script; govc power cycle; ejects and deletes the kickstart ISOs at the end |
| 6 | `vcf-installer-bootstrap` | VCD login; licence activation relayed through the gw VM's VCD metadata by the operator | no VCD login; the gw calls the licence service itself |
| 7 | `vcfa-stabilize` | same | same |
| 8 | `vcenter-bootstrap` | vSAN alarms, plus `dedicated-host-placement.sh` (DRS rules, vMotion, cron) when the dedicated host `<basename>-mgmt-esx05` exists | vSAN alarms only |
| 9 | `nsx-bootstrap` | same | same |
| 10 | `avi-bootstrap` | same | same |
| 11 | `nsx-project-vpc` | same | same |
| 12 | `supervisor-bootstrap` | same (message prefix `(vApp)`) | same (message prefix `(sddc)`) |
| 13 | `k8s-bootstrap` | same | same |
| 13b | `labweb-bootstrap` | same | same (needs the `labweb_*` variables in the reference `variables.sh`) |
| 14 | `git-bootstrap` | same | same |
| 15 | `vcfa_provider_bootstrap` | content-library items by `name` (already delivered by the gw ISO); files in `/home/<org>` | items by `ova_url` (downloaded); files in `/home/<org>` once the org has a gw account, else `/home/ubuntu/<org>` |
| 16 | `vcfa_tenant_bootstrap` | files in `/home/<org>` | same as 15 for the folders |
| 17 | `supervisor-blueprint-watcher` | same | same |
| - | `vcfa_tenant_cleaning.sh`, `vcfa_org.sh`, `api-monitor.sh` (manual tools) | work in both; `vcfa_org.sh` also reruns `gw-accounts` / `gw-org-api` | work in both; the same reruns once accounts / the org API exist on the gw |

### Around the scripts (who builds and feeds the gw)

| | vApp | sddc |
|---|---|---|
| Who creates the gw and its inputs | The operator (`userdata.py`, `vapp_operator.py`): cloud-init renders `/home/ubuntu/bash/variables.sh` (`derive_gw_env_vars`) and `/home/ubuntu/json/deployment.json` (`derive_deployment_json`) from the CR. | The reference `sddc.sh`: merges the spec JSON with its public `json/variables.json` into `/root/<basename>_<operation>.json` and copies it to the gw as `/home/ubuntu/json/<basename>_<operation>.json`. `variables.sh` is the reference's own hand-written list of `jq` lines (no `derive_*`). |
| JSON file passed to every phase (`$1`) | `/home/ubuntu/json/deployment.json` | `/home/ubuntu/json/<basename>_<operation>.json` (for example `sddc01_apply.json`) |
| Where the settings of k8s, git, Argo CD, blueprint_apps and vault come from | The CR switches (`sddc.k8s.enabled`, `sddc.k8s.git.enabled`, per-org `vks_cluster.argocd.enabled` and `blueprints.auto_update`) plus the blocks of `variables.json`, rendered by `userdata.py`. | Same inputs, but each variable needs its own `jq` line in the reference `bash/variables.sh` and its block in the reference `json/variables.json`. A variable missing there is simply unset (not an error), so the feature silently misbehaves or is skipped. |
| Launch of the pipeline | The gw's cloud-init runs `nohup bash .../vcf_bootstrap.sh .../deployment.json > /home/ubuntu/vcf_bootstrap.log 2>&1 &` as `ubuntu`, in the background (the log is truncated at every start). | `sddc.sh` runs it over ssh with the real JSON file name. As of the 2026-10-24 reference commits that line is commented out (followed by `exit`), so the pipeline is started by hand. |
| Tool files (charts, image tars, OVAs, `vcf-cli`, Avi package) | An Iso CR (`spec.vms.gw.iso`, `spec.sddc.avi.pkg_iso`) is built by `iso_operator.py` and attached as the gw's CD-ROM; cloud-init (`gw-setup.sh.tpl`) mounts it, installs `vcf-cli`, puts the Avi package in `/home/ubuntu/avi/` and copies everything else to `/home/ubuntu/` (mode 600). | `sddc.sh` builds an ISO (`xorrisofs`) from `.gw.iso` (list of URLs) and attaches it with govc; the reference cloud-init mounts it at `/mnt/gw-tools` and (since reference commit 204b3d7) copies every file to `/home/ubuntu/` with the same mode. The Avi package and OVAs are `scp`ed by `sddc.sh`. |
| `ip_gw` | The gw's management-side address, `<MANAGEMENT three octets>.1` (`userdata.py`). | `.gw.ip` of the spec, the gw's own routable address (the one you ssh to). Used as DNS server for NSX segments and VSP, Avi backup host and Vault certificate address, so the nested networks must be able to reach it. |
| `ip_gw_direct` | The gw's address on its direct (outside) NIC, passed by the operator. | `.gw.ip`, like `ip_gw`. It is the only DNS and NTP server written into the SDDC spec (`templates/sddc_vcf_installer_trunk_9.1.json.template`). |
| VCD | The gw logs in to VCD (`.vcd.*` in `deployment.json`) and uses it for the licence relay (the gw VM's VCD metadata); progress is no longer written to VCD (the old `vcf_bootstrap_progress` key was read by nobody), it goes to the diagnostics repo. | There is no VCD and no `.vcd` in the spec. `vcd_login` returns at once, `gw_vm_href` stays unset, and `log_notify` only prints and posts to `google_webhook`. |

### Inside the phases

| Phase | vApp | sddc |
|---|---|---|
| `functions.sh` `vcd_login` | Logs in to VCD and looks up the gw VM (`vcd_find_vm_href`). | Returns immediately. Before this was added, a spec without `.vcd` made `vcd_find_vm_href` page a nonexistent VCD forever (a log of hundreds of `integer expected` lines per second): every phase that calls `vcd_login` at its top, and `vcf_bootstrap.sh` itself, hung. `vcd_find_vm_href` now also gives up when the answer is not a number. |
| `log_notify` | Message prefix `nested-<basename> (vApp)`. | Prefix `nested-<basename> (sddc)`. |
| `gw-accounts` | Runs: one Linux account per org, the gw's WireGuard keys and per-org `wg0.conf`. | Runs the same, WireGuard included (tested on the SDDC gw). |
| `gw-org-api` | Runs when `spec.vms.gw.org_api` is set. | Runs when `.gw.org_api` is set in the spec (tested on the SDDC gw: service up, basic auth, `POST /org` hands out an org with the SDDC bookmarks). |
| `gw-blueprint-api`, `supervisor-blueprint-watcher` | Run when an org has `blueprints.auto_update.enabled`. | Same, as long as the `blueprint_apps_*` variables exist in `variables.sh`. |
| `esxi-bootstrap` | `vcd_login`; waits for the ESXi VMs through VCD (`vcd_wait_vm_powered_on`) and power-cycles them with the VCD power API. | No VCD login; talks to the external vCenter with govc (`GOVC_*` from `vsphere_underlay_*`): `govc_wait_vm_powered_on`, `govc vm.power -s` / `-on`. At the end it also ejects the kickstart ISOs from the ESXi VMs and deletes them from the datastore (`nested-vcf/...iso`); the vApp case has nothing to eject. |
| `vcf-installer-bootstrap` (license) | The gw cannot reach the license service, so the machine id is posted to the gw VM's VCD metadata (`vcfi_machineId`), the operator (`relay_vcf_installer_activation`) exchanges it and writes `vcfi_activation_code` back, and the script clears both afterwards. | The gw calls the license service itself (client-credentials token, then the machine id for an activation code). No metadata, nothing to clear. |
| `vcfa_provider_bootstrap`, `vcfa_tenant_bootstrap` (per-org files) | Per-org Linux accounts exist (`gw-accounts`, both use cases): the rendered demo yamls (`<yaml_folder>/`), the GitOps manifests (`gitops/`) and the VKS kubeconfig (`.kube/`) go to `/home/<org>/` and are owned by the org account. | Same, now that `gw-accounts` runs here too. `org_home_dir` (functions.sh) returns `/home/<org>` whenever the account exists and only falls back to `/home/ubuntu/<org>/` (owned by `ubuntu`) when it does not. Blueprints are never written to disk in either kind: the tenant script substitutes `avi_subdomain`/`domain` in memory and uploads them through the API. |
| `vcfa_tenant_cleaning.sh` (manual) | Without `--org` it takes the free orgs from `gw-org-api`. | Works the same once `gw-org-api` is enabled there (it needs `spec .gw.org_api`); without it only `--org <name>` has anything to work with. |
| `vcenter-bootstrap` | After the vSAN alarms, with `vms.esx.dedicated_host` (names_esxi lists `<basename>-mgmt-esx05`): `dedicated-host-placement.sh --place` and `--install-cron`. | Only the vSAN alarms (the placement script exits at once outside the vApp). |
| All other phases (`vault-pki-bootstrap`, `vcfa-stabilize`, `nsx-bootstrap`, `avi-bootstrap`, `nsx-project-vpc`, `supervisor-bootstrap`, `k8s-bootstrap`, `labweb-bootstrap`, `git-bootstrap`) | No branch on the kind. | Same code. They differ only through the values of `variables.sh` and the guard below. |

Common to both: sourcing `functions.sh` aborts when `gw_accounts_secret` is empty or `null` (so the spec JSON must carry that
key in the sddc use case too, as `gw-accounts` now runs there); the `vcfa-stabilize` and `vcfa_health_gate`
steps are the same; `avi-bootstrap` is re-runnable in both.

## VCF-A stability (nested lab)

Measured on the 16-org nested lab, VCF-A as one node (32 vCPU, 128 GiB), 2026-10-23. What `vcfa-stabilize` does and does not fix:

- **Symptom:** every 12-26 minutes the node load goes from ~10 to 100-500 for ~30 s (hundreds of runnable tasks, 0% idle,
  0% steal in the last captures). Un-tuned, each burst made leader-elected controllers miss their lease (the API server
  stalls for 10 s or more), `kube-vip` dropped the control-plane and gateway VIPs, and pods restarted in waves.
- **Fixed:** with the settings above the platform survived bursts up to load 502 with no restart of kube-controller-manager,
  kube-scheduler, kube-vip or the gateway proxies and no failed VIP probe over 4+ hours (only Envoy Gateway's own controller
  restarted before its lease setting was held by the keeper). The bursts themselves are **not** fixed.
- **What a burst is made of:** a crowd of short-lived processes - the kubelet's exec probes (`runc exec`, `kubectl`,
  `rabbitmq-diagnostics` which starts a whole Erlang VM each time) and dozens of `postgres` backends, `iptables` restores,
  `ytt`. Once the node stalls for a few seconds, the probes pile up and deepen the stall. What starts the first stall is
  unknown.
- **Ruled out:** storage latency (2-3 ms), DRS churn, VCD snapshots, a VDC CPU limit, Velero and the backup CronWorkflows
  (only the etcd backup every 3 h and the hourly WAL cleanup run, neither matches), the host shared with the Supervisor
  control-plane VM (bursts continued with them on different hosts). Early captures did show hypervisor steal (4-25 %) on
  an overcommitted host; moving the VM and giving it 32 vCPU removed it.
- **Not worth doing:** the Kyverno cleanup webhook patch (Kyverno rewrites it itself), more tuning of exec probes across
  the platform (vmsp-operator reverts it).
- **Remaining levers are capacity, not tuning:** more CPU headroom for the nested hosts (a CPU reservation or shares for the
  ESX VMs is a question for the VCD admin) or a second VCF-A node.

## Recap: what is done per org

An "org" is one entry of `vcf_a_organizations` (expanded from `organization_templates`, e.g. `org-1` ... `org-16`).
Scripts not listed do nothing per org.

| Script | Per-org work |
|---|---|
| `gw-accounts.sh` | Linux account `<org>` with the derived password; `/home/<org>/wireguard` (700) with keypair, `wg0.conf` (tunnel `10.8.0.<N>/24`) and the wg-quick init script. |
| `gw-org-api.sh` | Adds the org to the assignable list (name + derived password, bookmarks, folders, `WAF_DEMO_HOST`; the NSX bookmark carries the shared `student` login); `POST /org` assigns one org to one student desktop. |
| `vault-pki-bootstrap.sh` | Read-only `student-readonly` Vault userpass login `<org>` (one per org). |
| `avi-bootstrap.sh` | Three DNS service domains per org: `<org>.<domain>`, `<org>-vks.<domain>`, `<org>-gitops.<domain>`. (The Avi tenant itself is created by VCF-A, see provider script.) |
| `git-bootstrap.sh` | Gitea user `<org>` (derived password) owning one private repo `<org>/<git_repo_name>`. |
| `vcfa_provider_bootstrap.sh` | Renders the GitOps manifests (`gitops/*/*.yaml`, hostnames `<route>.<org>-gitops.<domain>`; existing files are kept) and the demo yaml (`<org>-vks.<domain>`) into `/home/<org>/`; creates the VCF-A **organization**, its **vDC** (CPU/memory/storage limits), VM classes, **regional networking settings** (NSX project, with a delete+recreate retry if it is not really backed), the **Avi setting** (PROVIDER_MANAGED tenant + quota + SEG, when `enable_avi`), and the **org admin user** `<org>` (Organization Administrator). Skips what already exists. |
| `vcfa_tenant_bootstrap.sh` | Per org, with a fresh org-scoped token: **supervisor namespace** (PROVIDER_MANAGED orgs; class, limits, VM Service content library binding); **Vault integration** (cert-manager token Secret + Issuer in the namespace, if `vault_integration`); **VKS cluster** (1 per org, named `<org>-vks-<id>`) then waits for Available, fetches its kubeconfig, sets pod security and the `cert01` TLS secret; **ArgoCD** in that VKS cluster (`argocd.<org>-vks.<domain>`, if enabled); **blueprints** created and released in the org's project; **accounts**: vCenter SSO `<org>@<sso domain>` scoped to the org's namespace (siblings NoAccess), Avi `Tenant-Admin` `<org>` in tenant `<org>`, Harbor read-only user `<org>` (no NSX user: one shared account, see `nsx-bootstrap.sh`). |
| `supervisor-blueprint-watcher.sh` | Role + RoleBinding in each org namespace (auto_update orgs only) and a target entry in `blueprint-watcher-targets`. |

All per-org accounts share the single derived password of `gw-accounts.sh`.
