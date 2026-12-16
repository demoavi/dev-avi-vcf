#!/bin/bash
#
# Avi Controller deployment via SDDC Manager, full Avi configuration (NSX cloud integration, SEG, VIP, DNS virtual service), and Avi upgrade.
#
jsonFile="${1}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source /home/ubuntu/bash/variables.sh
source "${script_dir}/functions.sh"
vcd_login
log_notify "avi-bootstrap.sh started"

# project's sddc-manager/avi-sddc.sh) - the 9.0 branch (manual pvc.json/OVA
# upload over scp) is dropped, VCF 9.1-only scope as elsewhere in this
# script. SDDC Manager exposes the same v1/tokens + v1/bundles API shape as
# the VCF Installer appliance, so this reuses create_api_session/
# sddc_manager_api directly rather than needing new helpers - just pointed
# at ${basename_sddc}-sddcm.${domain} instead of ${ip_vcf_installer}, since
# once the SDDC finishes building, SDDC Manager (not VCF Installer) owns
# the API. Login is administrator@<ssoDomain>, not admin@local - the local
# VCF Installer account doesn't carry over to the persistent SDDC Manager
# appliance.
#
ip_sddcm="${basename_sddc}-sddcm.${domain}"
create_api_session "administrator@$(jq -c -r .sddc.vcenter.ssoDomain $jsonFile)" "${generic_password}" "${ip_sddcm}" /tmp/token_sddcm.json

# spec.sddc.avi.version pins which NSX_ALB bundle to use when set (see
# crd-vapp.yaml) - matched by version prefix. Otherwise falls back to
# just taking the first NSX_ALB entry found (the historical behavior,
# ambiguous only if a later depot sync adds a second one before this
# first-ever download/deploy runs - unusual but not impossible).
sddc_manager_api 3 2 GET '' "${ip_sddcm}" v1/bundles $(jq -c -r .accessToken /tmp/token_sddcm.json)
if [ -n "${avi_version}" ]; then
  avi_bundle_id=$(echo ${response_body} | jq -c -r --arg arg "NSX_ALB" --arg ver "${avi_version}" '.elements[] | select(.components[0].description == $arg and (.version | startswith($ver))) | .id')
  avi_download_status=$(echo ${response_body} | jq -c -r --arg arg "NSX_ALB" --arg ver "${avi_version}" '.elements[] | select(.components[0].description == $arg and (.version | startswith($ver))) | .downloadStatus')
else
  avi_bundle_id=$(echo ${response_body} | jq -c -r --arg arg "NSX_ALB" '.elements[] | select(.components[0].description == $arg) | .id' | head -1)
  avi_download_status=$(echo ${response_body} | jq -c -r --arg arg "NSX_ALB" '.elements[] | select(.components[0].description == $arg) | .downloadStatus' | head -1)
fi
if [[ ${avi_download_status} != "SUCCESSFUL" ]]; then
  sddc_manager_api 3 2 PATCH '{"bundleDownloadSpec":{"downloadNow":true}}' "${ip_sddcm}" v1/bundles/${avi_bundle_id} $(jq -c -r .accessToken /tmp/token_sddcm.json)
  log_only "waiting 120 seconds for Avi bundle download to start"
  sleep 120
fi

retry_avi_download=30 ; pause_avi_download=10 ; attempt_avi_download=1
while true ; do
  sddc_manager_api 3 2 GET '' "${ip_sddcm}" v1/bundles $(jq -c -r .accessToken /tmp/token_sddcm.json)
  if [ -n "${avi_version}" ]; then
    avi_download_status=$(echo ${response_body} | jq -c -r --arg arg "NSX_ALB" --arg ver "${avi_version}" '.elements[] | select(.components[0].description == $arg and (.version | startswith($ver))) | .downloadStatus')
  else
    avi_download_status=$(echo ${response_body} | jq -c -r --arg arg "NSX_ALB" '.elements[] | select(.components[0].description == $arg) | .downloadStatus' | head -1)
  fi
  if [[ ${avi_download_status} == "SUCCESSFUL" ]]; then
    log_notify "Avi bundle downloaded"
    break
  fi
  if [ ${attempt_avi_download} -eq ${retry_avi_download} ]; then
    log_notify "ERROR: Avi bundle not downloaded after ${attempt_avi_download} attempts of ${pause_avi_download} seconds"
    exit 100
  fi
  sleep ${pause_avi_download}
  ((attempt_avi_download++))
done

sddc_manager_api 3 2 GET '' "${ip_sddcm}" v1/domains $(jq -c -r .accessToken /tmp/token_sddcm.json)
nsx_id=$(echo ${response_body} | jq -c -r '.elements[0].nsxtCluster.id')

# Rerun: SDDC Manager refuses a second alb-cluster on the same IPs (ECM_ALB_IPS_ALREADY_IN_USE), so an ACTIVE one means the
# deployment already happened and only the configuration below is left.
sddc_manager_api 3 2 GET '' "${ip_sddcm}" v1/alb-clusters $(jq -c -r .accessToken /tmp/token_sddcm.json)
avi_existing_status=$(echo ${response_body} | jq -c -r '.elements[0].deploymentStatus // empty')
if [[ ${avi_existing_status} == "ACTIVE" ]]; then
  log_notify "Avi controller already deployed (alb-cluster ACTIVE), skipping the deployment"
elif [[ $(echo ${ips_avi} | jq -c -r '. | length') -eq 3 ]]; then
  avi_cluster_json=$(jq -n --arg pw "${generic_password}" --arg bundle "${avi_bundle_id}" --arg fqdn "${basename_sddc}-avi.${domain}" --arg nsx "${nsx_id}" --argjson ips "${ips_avi}" \
    '{adminPassword: $pw, bundleId: $bundle, clusterFqdn: $fqdn, clusterName: "cluster-1", formFactor: "SMALL",
      nodes: [$ips[] | {ipAddress: .}], nsxIds: [$nsx], vcfopsAdminPassword: $pw}')
  sddc_manager_api 3 2 POST "${avi_cluster_json}" "${ip_sddcm}" v1/alb-clusters $(jq -c -r .accessToken /tmp/token_sddcm.json)
  log_notify "Avi cluster deployment started"
else
  #
  # single-node Avi controller needs a feature flag enabled on SDDC Manager
  # first (same expect-based su pattern as the earlier lcm/domainmanager
  # patch, since su also refuses to run without a real controlling
  # terminal here) - replaces the reference project's more generic
  # patch_sddcm.sh with just the two commands it actually runs.
  #
  log_notify "patching SDDC Manager for single-node Avi controller support"
  export SDDCM_ROOT_PASSWORD="${generic_password}"
  export SDDCM_HOST="${ip_sddcm}"
  expect <<'SDDCM_EXPECT_EOF'
set timeout 60
set password $env(SDDCM_ROOT_PASSWORD)
spawn ssh -tt -o StrictHostKeyChecking=no vcf@$env(SDDCM_HOST)
expect "*assword:" { send "$password\r" }
expect "*$ " { send "su -\r" }
expect "*assword:" { send "$password\r" }
expect "*# " { send "echo 'feature.vcf.vgl-41078.alb.single.node.cluster=true' | tee /home/vcf/feature.properties\r" }
expect "*# " { send "printf 'y' | /opt/vmware/vcf/operationsmanager/scripts/cli/sddcmanager_restart_services.sh\r" }
expect "*# " { send "exit\r" }
expect "*$ " { send "exit\r" }
expect eof
SDDCM_EXPECT_EOF
unset SDDCM_ROOT_PASSWORD SDDCM_HOST
log_only "waiting 180 seconds for SDDC Manager services to restart"
sleep 180

avi_cluster_json=$(jq -n --arg pw "${generic_password}" --arg bundle "${avi_bundle_id}" --arg fqdn "${basename_sddc}-avi.${domain}" --arg nsx "${nsx_id}" --arg ip "$(echo ${ips_avi} | jq -r '.[0]')" \
  '{adminPassword: $pw, bundleId: $bundle, clusterFqdn: $fqdn, clusterName: "cluster-1", formFactor: "SMALL",
    nodes: [{ipAddress: $ip}], nsxIds: [$nsx], vcfopsAdminPassword: $pw}')
sddc_manager_api 3 2 POST "${avi_cluster_json}" "${ip_sddcm}" v1/alb-clusters $(jq -c -r .accessToken /tmp/token_sddcm.json)
log_notify "single-node Avi controller deployment started"
#
# Poll from the start (the deployment took 30 to 43 minutes on the two lab builds: OVA transfer, then first boot) up to 90 minutes.
# A plain curl, not sddc_manager_api: that helper exits the phase after one failed call, and a blip of SDDC Manager must only
# mean "not yet" here. The token is renewed every 5 minutes (a failed renewal keeps the old one).
#
log_only "waiting for the Avi controller deployment (polling every 10 seconds, 90 minutes at most)"
retry_avi_deploy=540 ; pause_avi_deploy=10 ; attempt_avi_deploy=1
while true ; do
  if [ $(( (attempt_avi_deploy - 1) % 30 )) -eq 0 ]; then
    avi_new_token=$(curl -k -s -X POST -d '{"username" : "administrator@'$(jq -c -r .sddc.vcenter.ssoDomain $jsonFile)'", "password" : "'${generic_password}'"}' "https://${ip_sddcm}/v1/tokens" -H "Content-Type: application/json" -H "Accept: application/json" | jq -c -r .)
    if echo "${avi_new_token}" | jq -e '.accessToken' > /dev/null 2>&1; then
      echo "${avi_new_token}" > /tmp/token_sddcm.json
    fi
  fi
  avi_deploy_status=$(curl -k -s -H 'Accept: application/json' -H "Authorization: Bearer $(jq -c -r .accessToken /tmp/token_sddcm.json)" "https://${ip_sddcm}/v1/alb-clusters" | jq -c -r '.elements[0].deploymentStatus // empty' 2>/dev/null)
  if [[ ${avi_deploy_status} == "ACTIVE" ]]; then
    log_notify "Avi controller deployed"
    break
  fi
  if [ $(( attempt_avi_deploy % 30 )) -eq 0 ]; then
    log_only "Avi controller deployment status: ${avi_deploy_status:-unknown} (attempt ${attempt_avi_deploy} of ${retry_avi_deploy})"
  fi
  if [ ${attempt_avi_deploy} -eq ${retry_avi_deploy} ]; then
    log_notify "ERROR: Avi controller not deployed after ${attempt_avi_deploy} attempts of ${pause_avi_deploy} seconds (last status: ${avi_deploy_status:-unknown})"
    exit 100
  fi
  sleep ${pause_avi_deploy}
  ((attempt_avi_deploy++))
done
fi

#
# Avi Controller configuration (merged from the reference project's
# avi/configure_avi.sh) - the 9.0/8.0U3b branch (ansible-driven config via
# an external avi_ansible_config_repo playbook) is dropped, VCF 9.1-only
# scope as elsewhere in this script. Reuses create_api_session/
# sddc_manager_api against ${ip_sddcm} (already set up in the Avi
# deployment section above) to look up the Avi bundle version.
#
# The reference project's top-of-script content library creation targets
# the OUTER/host vCenter (via load_govc_env_with_cluster, a vCenter/govc
# managing the physical hosts this whole nested lab runs on) - this project
# has no such thing, everything outer-layer is VCD-managed instead. The
# content library Avi's own vcenterserver config later attaches to is
# created on OUR nested vCenter instead, reusing the same GOVC_* pattern as
# the port-group section earlier in this script.
#
#
# /home/ubuntu/avi is also created earlier by gw's own cloud-init
# runcmd (root context, no sudo -u ubuntu wrapper) - confirmed live
# this leaves it root-owned with default 755 perms, so this script's
# own `mkdir -p` below is a no-op on an already-existing directory
# (doesn't touch ownership) and the later `cat > .../traffic_gen_client.sh`
# write fails "Permission denied" as ubuntu. chown defensively here so
# this script self-heals regardless of what state cloud-init left the
# directory in, matching the same sudo pattern vault-pki-bootstrap.sh
# already uses for other root-owned paths.
#
mkdir -p /home/ubuntu/avi
sudo chown ubuntu:ubuntu /home/ubuntu/avi
export GOVC_URL="${basename_sddc}-vc01.${domain}"
export GOVC_USERNAME="administrator@$(jq -c -r .sddc.vcenter.ssoDomain $jsonFile)"
export GOVC_PASSWORD="${generic_password}"
export GOVC_DATACENTER="${basename_sddc}-dc"
export GOVC_INSECURE=true
export GOVC_PERSIST_SESSION=false
unset GOVC_CLUSTER
govc_error=$(govc about 2>&1)
if [ $? -ne 0 ]; then
  log_notify "ERROR: unable to connect to vCenter for Avi content library setup: ${govc_error}"
  exit 100
fi
content_library_id=$(govc library.ls -json | jq -c -r --arg arg "${avi_content_library_name}" '(. // [])[] | select(.name == $arg) | .id')
if [ -z "${content_library_id}" ]; then
  govc library.create "${avi_content_library_name}" > /dev/null
fi

#
# Avi HTTPS check - ip_avi is the first (and, for a standalone controller,
# only) node from the Avi deployment section above.
#
ip_avi=$(echo ${ips_avi} | jq -r '.[0]')
count=1
until $(curl --output /dev/null --silent --head -k https://${ip_avi})
do
  log_only "Attempt ${count}: Waiting for Avi ctrl at https://${ip_avi} to be reachable..."
  sleep 10
  count=$((count+1))
  if [[ "${count}" -eq 60 ]]; then
    log_notify "ERROR: Unable to connect to Avi ctrl at https://${ip_avi}"
    exit 100
  fi
done
log_notify "Avi ctrl reachable at https://${ip_avi}"

# spec.sddc.avi.version pins this explicitly when set (see crd-vapp.yaml)
# - only fall back to deriving it from SDDC Manager's v1/bundles list when
# unset. That lookup is ambiguous once more than one NSX_ALB bundle shows
# up there (a later depot sync can add a newer one alongside whatever was
# already downloaded) - filtering on downloadStatus == "SUCCESSFUL" picks
# the one that's actually usable rather than just whatever jq happens to
# return first.
if [ -z "${avi_version}" ]; then
  create_api_session "administrator@$(jq -c -r .sddc.vcenter.ssoDomain $jsonFile)" "${generic_password}" "${ip_sddcm}" /tmp/token_sddcm.json
  sddc_manager_api 3 2 GET '' "${ip_sddcm}" v1/bundles $(jq -c -r .accessToken /tmp/token_sddcm.json)
  avi_version=$(echo ${response_body} | jq -c -r --arg arg "NSX_ALB" '.elements[] | select(.components[0].description == $arg and .downloadStatus == "SUCCESSFUL") | .version' | head -1 | cut -d"-" -f1)
fi

avi_login

#
# backup user + backup config
#
# Idempotent (unlike the reference project's own always-POST version) -
# reuses an existing "ubuntu" cloudconnectoruser instead of erroring with
# a 409 on every re-run after the first, since this step has no natural
# reason to ever need re-creating.
avi_api 2 2 GET "" "api/cloudconnectoruser?name=ubuntu"
cloudconnectoruser_uuid=$(echo ${response_body} | jq -c -r '.results[0].uuid // empty')
if [ -z "${cloudconnectoruser_uuid}" ]; then
  avi_api 2 2 POST "$(jq -n --arg n "ubuntu" --arg p "${generic_password}" '{name: $n, password: $p}')" api/cloudconnectoruser
  cloudconnectoruser_uuid=$(echo ${response_body} | jq -c -r '.uuid')
fi
avi_api 2 2 GET "" api/backupconfiguration
backupconfiguration_uuid=$(echo ${response_body} | jq -c -r '.results[0].uuid')
backup_json=$(jq -n --arg pw "${generic_password}" --arg host "${ip_gw}" --arg ssh "${cloudconnectoruser_uuid}" \
  '{replace: {name: "Backup-Configuration", backup_passphrase: $pw, save_local: true, upload_to_remote_host: true,
    remote_directory: "/home/ubuntu/avi/backup", remote_file_transfer_protocol: "SCP", remote_hostname: $host, ssh_user_ref: $ssh}}')
avi_api 2 2 PATCH "${backup_json}" "api/backupconfiguration/${backupconfiguration_uuid}"

#
# system config, fault config, controller properties
#
avi_api 2 2 GET "" api/systemconfiguration
# avi_vmware_cloud_service (CR sddc.avi.vmware_cloud_service, default true; anything but "false" counts as true): true = tier
# ENTERPRISE_WITH_CLOUD_SERVICES, the SEs are licensed through the Pulse registration below; false = tier ENTERPRISE, the on-prem
# License Hub (built-in 30-day evaluation, 20 service units, valid from the controller's first boot), no registration at all.
# Set here, before the first SE is created for the DNS virtual service.
if [ "${avi_vmware_cloud_service:-true}" == "false" ]; then avi_license_tier="ENTERPRISE"; else avi_license_tier="ENTERPRISE_WITH_CLOUD_SERVICES"; fi
avi_api 2 2 PUT "$(echo ${response_body} | jq -c --arg tier "${avi_license_tier}" '. + {welcome_workflow_complete: true, default_license_tier: $tier}')" api/systemconfiguration
avi_api 2 2 GET "" api/inventoryfaultconfig
avi_api 2 2 PUT "$(echo ${response_body} | jq -c '. + {controller_faults: {sslprofile_faults: false, license_faults: false}}')" api/inventoryfaultconfig
avi_api 2 2 GET "" api/controllerproperties
avi_api 2 2 PUT "$(echo ${response_body} | jq -c '. + {api_idle_timeout: 240}')" api/controllerproperties

#
# cloud + NSX discovery (transport zone, tier1s, segments)
#
avi_api 2 2 GET "" api/cloud
cloud_uuid=$(echo ${response_body} | jq -c -r --arg arg "CLOUD_NSXT" '.results[] | select(.vtype == $arg) | .uuid')
cloud_url=$(echo ${response_body} | jq -c -r --arg arg "CLOUD_NSXT" '.results[] | select(.vtype == $arg) | .url')
nsx_url=$(echo ${response_body} | jq -c -r --arg arg "CLOUD_NSXT" '.results[] | select(.vtype == $arg) | .nsxt_configuration.nsxt_url')
avi_api 2 2 GET "" api/cloudconnectoruser
nsx_cloudconnectoruser_uuid=$(echo ${response_body} | jq -c -r '.results[] | select(has("nsxt_credentials")) | .uuid')
vcenter_cloudconnectoruser_uuid=$(echo ${response_body} | jq -c -r '.results[] | select(has("vcenter_credentials")) | .uuid')

# Avi 32.1.5 answers HTTP 500 "When providing external NSXT host, you must provide explicit username and password" to host + credentials_uuid.
# With cloud_uuid in the body the call succeeds but is answered from the cloud's own (still empty) inventory: nsxt/tier1s returned no Tier-1, so the
# cloud was given an empty tier1_lr_id and went CLOUD_STATE_FAILED. Explicit username/password makes Avi ask NSX itself (checked on 32.1.5).
nsx_lookup_json=$(jq -n --arg h "${nsx_url}" --arg p "${generic_password}" '{host: $h, username: "admin", password: $p}')
avi_api 2 2 POST "${nsx_lookup_json}" api/nsxt/transportzones
tz_id=$(echo ${response_body} | jq -c -r --arg arg "VCF-Created-Overlay-Zone" '.resource.nsxt_transportzones[] | select(.name == $arg) | .id')

avi_api 2 2 POST "${nsx_lookup_json}" api/nsxt/tier1s
t1_mgmt_id=$(echo ${response_body} | jq -c -r --arg arg "$(echo ${nsx_segments_overlay} | jq -c -r '.[] | select( .avi_mgmt == true) | .tier1')" '.resource.nsxt_tier1routers[] | select(.name == $arg) | .id')
t1_vip_name=$(echo ${nsx_segments_overlay} | jq -c -r '.[] | select(has("avi_ipam_vip")) | .tier1')
t1_vip_id=$(echo ${response_body} | jq -c -r --arg arg "${t1_vip_name}" '.resource.nsxt_tier1routers[] | select(.name == $arg) | .id')

avi_api 2 2 POST "$(echo ${nsx_lookup_json} | jq -c --arg tz "${tz_id}" '. + {transport_zone_id: $tz}')" api/nsxt/segments
seg_mgmt_id=$(echo ${response_body} | jq -c -r --arg arg "$(echo ${nsx_segments_overlay} | jq -c -r '.[] | select( .avi_mgmt == true) | .display_name')" '.resource.nsxt_segments[] | select(.name == $arg) | .id')
seg_vip_id=$(echo ${response_body} | jq -c -r --arg arg "$(echo ${nsx_segments_overlay} | jq -c -r '.[] | select(has("avi_ipam_vip")) | .display_name')" '.resource.nsxt_segments[] | select(.name == $arg) | .id')

#
# vcenterserver + content library attach (avi_content_library_id is Avi's
# own internal id for the library from its vCenter discovery, distinct
# from govc's content_library_id fetched/created above by name)
#
avi_api 2 2 GET "" api/vcenterserver
vcenter_server_uuid=$(echo ${response_body} | jq -c -r '.results[0].uuid')
vcenter_server_url=$(echo ${response_body} | jq -c -r '.results[0].vcenter_url')
# Avi 32.1.5: host + credentials_uuid alone gives HTTP 500 "When providing host, username and password are required"; with the NSX cloud's
# cloud_uuid and the vcenterserver uuid in the body the lookup works (checked on 32.1.5, also with host + credentials_uuid kept in the body)
avi_api 2 2 POST "$(jq -n --arg u "${cloud_uuid}" --arg v "${vcenter_server_uuid}" --arg h "${vcenter_server_url}" --arg c "${vcenter_cloudconnectoruser_uuid}" '{cloud_uuid: $u, vcenter_uuid: $v, host: $h, credentials_uuid: $c}')" api/vcenter/contentlibraries
avi_content_library_id=$(echo ${response_body} | jq -c -r --arg arg "${avi_content_library_name}" '.resource.vcenter_clibs[] | select(.name == $arg) | .id')
avi_api 2 2 PATCH "$(jq -n --arg id "${avi_content_library_id}" '{add: {content_lib: {id: $id}}}')" "api/vcenterserver/${vcenter_server_uuid}"

#
# cloud nsxt_configuration update (mgmt + data network placement)
#
cloud_update_json=$(jq -n --arg tz "${tz_id}" --arg t1m "${t1_mgmt_id}" --arg segm "${seg_mgmt_id}" --arg t1v "${t1_vip_id}" --arg segv "${seg_vip_id}" \
  '{add: {nsxt_configuration: {
      management_network_config: {tz_type: "OVERLAY", transport_zone: $tz, overlay_segment: {tier1_lr_id: $t1m, segment_id: $segm}},
      data_network_config: {tz_type: "OVERLAY", transport_zone: $tz, tier1_segment_config: {segment_config_mode: "TIER1_SEGMENT_MANUAL", manual: {tier1_lrs: [{tier1_lr_id: $t1v, segment_id: $segv}]}}}
  }}}')
avi_api 2 2 GET "" "api/cloud/${cloud_uuid}"
if echo ${response_body} | jq -e '[.nsxt_configuration.management_network_config.overlay_segment.tier1_lr_id, (.nsxt_configuration.data_network_config.tier1_segment_config.manual.tier1_lrs[]?.tier1_lr_id)] | any(. == "")' > /dev/null; then
  log_notify "the NSX cloud holds an empty Tier-1 id from an earlier run, rewriting its placement"
  avi_api 2 2 PUT "$(echo ${response_body} | jq -c --argjson u "${cloud_update_json}" '.nsxt_configuration += $u.add.nsxt_configuration')" "api/cloud/${cloud_uuid}"
else
  avi_api 2 2 PATCH "${cloud_update_json}" "api/cloud/${cloud_uuid}"
fi

#
# DNS profile, then re-login (matching the reference's own wait+relogin
# here, presumably to pick up the cloud placement before the next calls)
#
# One dns_service_domain entry for the base avi_subdomain (e.g.
# app.vcf9.lab, used by anything not org-scoped - Harbor's own FQDN in
# particular, harbor.${avi_subdomain}.${domain}, since that stays shared/
# global rather than per-org), PLUS two entries per org actually
# configured: "${org_name}.${domain}" (org-1.vcf9.lab, ...) - resolved by
# that org's blueprints (vcfa_tenant_bootstrap.sh's blueprint-rendering
# step substitutes avi_subdomain with the org's own name for exactly this
# reason) - and "${org_name}-vks.${domain}" (org-1-vks.vcf9.lab, ...) -
# resolved by that org's demo-yaml rendering (vcfa_provider_bootstrap.sh's
# own per-org loop) - and "${org_name}-gitops.${domain}" (org-1-gitops.vcf9.lab,
# ...) - resolved by whatever the org deploys from its own Git repo
# (ArgoCD in its VKS cluster). All three are needed per org, not just one, since they're
# three different consumers with three different naming conventions. Without a
# matching DNS service domain for each, Avi's internal DNS/IPAM has
# nothing authoritative to resolve those hostnames against.
# vcf_a_organizations is already the full expanded per-org list (empty
# array if sddc.vcf_a is unset, matching every other vcf_a_* variable).
# Confirmed live (pass_through: true on every entry) via the equivalent
# manual config on the sddc/vCenter reference environment's own Avi
# controller.
#
avi_dns_domains_json=$(jq -n --arg base "${avi_subdomain}.${domain}" --argjson orgs "${vcf_a_organizations}" --arg domain "${domain}" \
  '[{domain_name: $base, pass_through: true}]
   + ($orgs | map({domain_name: (.name + "." + $domain), pass_through: true}))
   + ($orgs | map({domain_name: (.name + "-vks." + $domain), pass_through: true}))
   + ($orgs | map({domain_name: (.name + "-gitops." + $domain), pass_through: true}))')
# Created once: a rerun of this phase must not POST the same profile name again (Avi rejects duplicates).
avi_api 2 2 GET "" "api/ipamdnsproviderprofile?name=dns-avi"
if [ "$(echo ${response_body} | jq -c -r '.count // 0')" -gt 0 ]; then
  log_only "DNS profile dns-avi already exists, skipping creation"
else
  avi_api 2 2 POST "$(jq -n --argjson dsd "${avi_dns_domains_json}" '{name: "dns-avi", type: "IPAMDNS_TYPE_INTERNAL_DNS", internal_profile: {dns_service_domain: $dsd}}')" api/ipamdnsproviderprofile
  log_only "configure Avi - waiting 120 seconds"
  sleep 120
fi
avi_login

# #
# # IPAM profile + cloud ipam/dns refs
# #
# vip_net_name=$(echo ${nsx_segments_overlay} | jq -c -r '.[] | select(has("avi_ipam_vip")) | .display_name')
# # the NSX cloud discovers its networks some time after the placement above; an empty uuid made the next calls build "/api/network/"
# # (Avi accepted it for the IPAM profile and answered 405 to the network PATCH), so wait for the network and stop if it never shows up
# attempt_vip_net=0
# while true ; do
#   avi_api 2 2 GET "" "api/network?page_size=200"
#   vip_uuid=$(echo ${response_body} | jq -c -r --arg arg "${vip_net_name}" '.results[] | select(.name == $arg) | .uuid')
#   [ -n "${vip_uuid}" ] && break
#   ((attempt_vip_net++))
#   if [ ${attempt_vip_net} -ge 30 ]; then
#     avi_api 2 2 GET "" "api/cloud/${cloud_uuid}/status"
#     log_notify "ERROR: Avi has no network named ${vip_net_name} after 10 minutes (cloud state: $(echo ${response_body} | jq -c -r '[.state, .reason] | join(" - ")'))"
#     exit 100
#   fi
#   log_only "waiting for Avi to discover the network ${vip_net_name} (attempt ${attempt_vip_net} of 30)"
#   sleep 20
# done
# avi_api 2 2 GET "" "api/ipamdnsproviderprofile?name=ipam-avi"
# if [ "$(echo ${response_body} | jq -c -r '.count // 0')" -gt 0 ]; then
#   ipam_uuid=$(echo ${response_body} | jq -c -r '.results[0].uuid')
#   if [ "$(echo ${response_body} | jq -c -r '.results[0].internal_profile.usable_networks[0].nw_ref // ""' | awk -F/ '{print $NF}')" != "${vip_uuid}" ]; then
#     # a failed run once created it with "/api/network/" (empty uuid): point it at the VIP network
#     log_notify "IPAM profile ipam-avi did not point at ${vip_net_name}, correcting it"
#     avi_api 2 2 PATCH "$(jq -n --arg ref "/api/network/${vip_uuid}" '{replace: {internal_profile: {usable_networks: [{nw_ref: $ref}]}}}')" "api/ipamdnsproviderprofile/${ipam_uuid}"
#   else
#     log_only "IPAM profile ipam-avi already exists, skipping creation"
#   fi
# else
#   avi_api 2 2 POST "$(jq -n --arg ref "/api/network/${vip_uuid}" '{name: "ipam-avi", type: "IPAMDNS_TYPE_INTERNAL", internal_profile: {usable_networks: [{nw_ref: $ref}]}}')" api/ipamdnsproviderprofile
# fi
avi_api 2 2 PATCH '{"add": {"dns_provider_ref": "/api/ipamdnsproviderprofile/?name=dns-avi"}}' "api/cloud/${cloud_uuid}"

# #
# # network update - static VIP pool on the overlay segment
# #
# vip_cidr=$(echo ${nsx_segments_overlay} | jq -c -r '.[] | select(has("avi_ipam_vip")) | .avi_ipam_vip.cidr')
# vip_pool=$(echo ${nsx_segments_overlay} | jq -c -r '.[] | select(has("avi_ipam_vip")) | .avi_ipam_vip.pool')
# network_update_json=$(jq -n --arg addr "$(echo ${vip_cidr} | cut -d'/' -f1)" --arg mask "$(echo ${vip_cidr} | cut -d'/' -f2)" \
#   --arg begin "$(echo ${vip_pool} | cut -d'-' -f1)" --arg end "$(echo ${vip_pool} | cut -d'-' -f2)" \
#   '{add: {dhcp_enabled: true, exclude_discovered_subnets: true, configured_subnets: [{
#       prefix: {ip_addr: {addr: $addr, type: "V4"}, mask: $mask},
#       static_ip_ranges: [{type: "STATIC_IPS_FOR_VIP", range: {begin: {addr: $begin, type: "V4"}, end: {addr: $end, type: "V4"}}}]
#   }]}}')
# avi_api 2 2 PATCH "${network_update_json}" "api/network/${vip_uuid}"

#
# Pulse cloud-services registration - optional, skipped entirely unless
# spec.sddc.avi.jwt_token/account_id are set, or when spec.sddc.avi.vmware_cloud_service is false.
#
if [ "${avi_license_tier}" == "ENTERPRISE" ]; then
  log_only "avi_vmware_cloud_service=false: tier ENTERPRISE (on-prem License Hub), skipping the Pulse cloud-services registration even if jwt_token/account_id are set"
elif [ -n "${avi_jwt_token}" ] && [ -n "${avi_account_id}" ]; then
  avi_api 2 2 GET "" api/albservices/status
  alb_registration=$(echo ${response_body} | jq -c -r '.registration_status // ""')
  alb_license_refreshed=$(echo ${response_body} | jq -c -r '.tenant_status.license_refreshed_at // ""')
  # A rerun of this phase must not register a second controller (each registration is a new asset, and nothing
  # deregisters it): skip the token refresh + registration when the controller already shows as registered.
  if [ "${alb_registration}" == "ALBSERVICES_REGISTERED" ]; then
    log_only "controller already registered with Avi cloud services, skipping the registration"
  else
    avi_api 2 2 POST "$(jq -n --arg t "${avi_jwt_token}" '{jwt_token: $t}')" api/portal/refresh-access-token
    log_only "waiting 20 seconds"
    sleep 20
    random_string=$(cat /dev/urandom | tr -dc 'a-zA-Z0-9' | fold -w 10 | head -n 1)
    avi_api 2 2 POST "$(jq -n --arg n "workshop-demo-${random_string}" --arg acct "${avi_account_id}" '{name: $n, description: "Registration and deregistration", email: "avi.workshop@broadcom.com", account_id: $acct}')" api/albservices/register
    log_only "waiting 20 seconds"
    sleep 20
  fi
  avi_api 2 2 PATCH '{"replace": {"feature_opt_in_status": {"enable_appsignature_sync": true, "enable_ip_reputation": true, "enable_pulse_case_management": false, "enable_pulse_waf_management": true, "enable_user_agent_db_sync": false}, "waf_config": {"enable_auto_download_waf_signatures": true, "enable_waf_signatures_notifications": true}}}' api/albservicesconfig
  log_only "waiting 10 seconds"
  sleep 10
  if [ -n "${alb_license_refreshed}" ]; then
    log_only "license already refreshed at ${alb_license_refreshed}, skipping the pool subscription"
  else
    avi_api 2 2 GET "" api/albservices/pool
    # Not enough free service units in the pool (Error 018011) fails this call with a 500. avi_api exits the process on
    # failure, so it runs in a subshell and the result decides: abort (default) or, with avi_license_soft_fail=true,
    # warn and continue unlicensed - subscribe later by rerunning this phase once the pool has units.
    if ( avi_api 2 2 POST "$(jq -n --arg id "$(echo ${response_body} | jq -c -r '.results[0].pool_id')" '{pool_id: $id}')" api/licensing/v1/cloud/subscribe ); then
      log_only "Avi license pool subscribed"
    elif [ "${avi_license_soft_fail:-false}" == "true" ]; then
      log_notify "WARNING: Avi license subscription failed, continuing unlicensed because avi_license_soft_fail=true - once the pool has free service units, subscribe it with POST api/licensing/v1/cloud/subscribe {pool_id} (pool id: GET api/albservices/pool); do not rerun this whole phase after it completed, the DNS virtual service etc. are created without an existence check"
    else
      log_notify "ERROR: Avi license subscription failed (no free service units in the pool?), aborting - set avi_license_soft_fail=true to continue unlicensed"
      exit 100
    fi
  fi
else
  log_only "avi_jwt_token/avi_account_id not set, skipping Pulse cloud-services registration"
fi

#
# availability zones (one per nested ESXi host, via Avi's NSX-T transport
# node discovery) and the default Service Engine Group
#
# Re-run support for the objects created below: looks <endpoint>?name=<name> up and sets found_uuid/found_url (empty when
# missing), so a phase interrupted half way can be run again without POSTing what already exists.
avi_lookup() { # endpoint name
  avi_api 2 2 GET "" "$1?name=$2"
  found_uuid=$(echo ${response_body} | jq -c -r '.results[0].uuid // empty')
  found_url=$(echo ${response_body} | jq -c -r '.results[0].url // empty')
}

avi_api 2 2 GET "" api/vcenterserver
vcenter_uuid=$(echo ${response_body} | jq -c -r '.results[0].uuid')
log_only "waiting 10 seconds"
sleep 10
avi_api 2 2 GET "" api/cloud
cloud_uuid=$(echo ${response_body} | jq -c -r --arg arg "CLOUD_NSXT" '.results[] | select(.vtype == $arg) | .uuid')
log_only "waiting 60 seconds"
sleep 60
# transport_zone_id is required here even though neither the reference
# project's own script nor Avi's inferred-from-cloud-config behavior
# includes it - confirmed empirically (fails with "Transportzone path
# missing" / HTTP 500 without it, works with it) against this Avi
# version (32.1.1), despite the cloud object's own nsxt_configuration
# already having a valid transport_zone set. tz_id was already looked up
# earlier in this same script (transport zone discovery, above).
avi_api 2 2 POST "$(jq -n --arg c "${cloud_uuid}" --arg v "${vcenter_uuid}" --arg tz "${tz_id}" '{cloud_uuid: $c, vcenter_uuid: $v, transport_zone_id: $tz}')" api/nsxt/transportnodes
list_az_uuids="[]"
while read -r item
do
  az_json=$(jq -n --arg hid "$(echo ${item} | jq -c -r '.vc_mobj_id')" --arg vc "${vcenter_uuid}" --arg cloud "${cloud_uuid}" --arg n "az-$(echo ${item} | jq -c -r '.name')" \
    '{az_hosts: [{host_ids: [$hid], vcenter_ref: $vc}], cloud_ref: $cloud, name: $n}')
  avi_lookup api/availabilityzone "az-$(echo ${item} | jq -c -r '.name')"
  if [ -n "${found_uuid}" ]; then
    log_only "availability zone az-$(echo ${item} | jq -c -r '.name') already exists, skipping creation"
    list_az_uuids=$(echo ${list_az_uuids} | jq -c --arg id "${found_uuid}" '. + [$id]')
    continue
  fi
  log_only "waiting 10 seconds"
  sleep 10
  avi_api 2 2 POST "${az_json}" api/availabilityzone
  list_az_uuids=$(echo ${list_az_uuids} | jq -c --arg id "$(echo ${response_body} | jq -c -r '.uuid')" '. + [$id]')
done < <(echo ${response_body} | jq -c -r '.resource.nsxt_transportnodes[]')

avi_api 2 2 GET "" "api/serviceenginegroup?name=Default-Group&cloud_ref=${cloud_uuid}"
serviceenginegroup_uuid=$(echo ${response_body} | jq -c -r '.results[0].uuid')
seg_update_json=$(jq -n --argjson azs "$(echo ${list_az_uuids} | jq -c '.[-3:]')" \
  '{replace: {availability_zone_refs: $azs, cpu_reserve: false, mem_reserve: false, se_deprovision_delay: 120, buffer_se: 0, min_scaleout_per_vs: 1, algo: "PLACEMENT_ALGO_PACKED", ha_mode: "HA_MODE_SHARED", vcpus_per_se: 4, memory_per_se: 4096, disk_per_se: 15, realtime_se_metrics: {duration: 30, enable: false}}}')
avi_api 2 2 PATCH "${seg_update_json}" "api/serviceenginegroup/${serviceenginegroup_uuid}"

#
# Extra Service Engine Groups (spec.sddc.avi.service_engine_groups) - in
# addition to the Default-Group patched above. Mirrors the reference
# project's avi/configure_avi.sh "seg creation" section exactly: each
# entry's fields are passed through as-is, only cloud_ref is added.
# Optional - skipped entirely if unset/empty.
#
if [ -z "${service_engine_groups}" ] || [ "${service_engine_groups}" == "null" ] || [ "${service_engine_groups}" == "[]" ]; then
  log_only "skipping seg creation"
else
  while read -r item
  do
    # mem_reserve is always false (no memory reservation for the SEs - lighter on the nested hosts), like Default-Group above
    json_data=$(echo ${item} | jq -c --arg cloud_url "${cloud_url}" '. + {cloud_ref: $cloud_url, mem_reserve: false}')
    avi_lookup api/serviceenginegroup "$(echo ${item} | jq -c -r '.name')"
    if [ -n "${found_uuid}" ]; then
      log_only "service engine group $(echo ${item} | jq -c -r '.name') already exists, skipping creation"
      continue
    fi
    avi_api 2 2 POST "${json_data}" api/serviceenginegroup
  done < <(echo "${service_engine_groups}" | jq -c -r '.[]')
fi

#
# DNS VsVip + DNS virtual service, then wait for it to come up
#
# Static VIP (no IPAM profile on the cloud): the first address of the VIP pool, the one the gw's bind delegation (avi-dns-vs) points at
dns_vip=$(echo ${nsx_segments_overlay} | jq -c -r '.[] | select(has("avi_ipam_vip")) | .avi_ipam_vip.pool' | cut -d'-' -f1)
[ -n "${dns_vip}" ] || { log_notify "ERROR: no avi_ipam_vip pool in nsx_segments_overlay, cannot derive the static DNS VIP"; exit 100; }
vsvip_json=$(jq -n --arg cloud "${cloud_url}" --arg fqdn "dns.${avi_subdomain}.${domain}" --arg addr "${dns_vip}" --arg vrf "/api/vrfcontext/?name=${t1_vip_name}" \
  '{cloud_ref: $cloud, dns_info: [{algorithm: "DNS_RECORD_RESPONSE_CONSISTENT_HASH", fqdn: $fqdn, ttl: 30, type: "DNS_RECORD_A"}],
    name: "dns-VsVip", vip: [{auto_allocate_ip: false, ip_address: {addr: $addr, type: "V4"}}],
    vrf_context_ref: $vrf}')
avi_lookup api/vsvip "dns-VsVip"
if [ -n "${found_uuid}" ]; then
  log_only "dns-VsVip already exists, skipping creation"
  vsvip_url="${found_url}"
else
  avi_api 2 2 POST "${vsvip_json}" api/vsvip
  vsvip_url=$(echo ${response_body} | jq -c -r '.url')
fi
avi_lookup api/virtualservice "dns-vs"
if [ -n "${found_uuid}" ]; then
  log_only "dns-vs already exists, skipping creation"
else
avi_api 2 2 POST "$(jq -n --arg cloud "${cloud_url}" --arg vsvip "${vsvip_url}" '{cloud_ref: $cloud, name: "dns-vs", vsvip_ref: $vsvip, application_profile_ref: "/api/applicationprofile/?name=System-DNS", network_profile_ref: "/api/networkprofile/?name=System-UDP-Per-Pkt", services: [{port: 53, enable_ssl: false}]}')" api/virtualservice
fi

avi_api 2 2 GET "" api/systemconfiguration
avi_api 2 2 PUT "$(echo ${response_body} | jq -c '. + {dns_virtualservice_refs: ["/api/virtualservice/?name=dns-vs"]}')" api/systemconfiguration

count_dns=1 ; pause_dns=10 ; max_dns=150 ; dns_vs_status="" ; dns_vs_toggles=0 ; dns_vs_max_toggles=3 ; dns_vs_since=0
until [[ ${dns_vs_status} == "OPER_UP" ]]
do
  avi_api 2 2 GET "" api/virtualservice-inventory
  dns_vs_status=$(echo ${response_body} | jq -c -r '.results[0].runtime.oper_status.state')
  dns_vs_reason=$(echo ${response_body} | jq -c -r '(.results[0].runtime.oper_status.reason // []) | join(" ")')
  if [[ ${dns_vs_status} == "OPER_UP" ]]; then
    break
  fi
  # Seen on a nested lab: the controller gave up creating the first Service Engine (no SE VM at all, the VS stuck in
  # OPER_RESOURCES with "Maximum failed attempts to create Service Engine reached"). Disabling then enabling the VS makes it
  # start a new SE deployment, which then worked. Done when the controller says it failed (after 1 minute, so a stale reason
  # right after a toggle does not trigger another one) or when the VS is still not up 5 minutes after the start or the last
  # toggle (a normal SE deployment takes a few minutes and is left alone until then). At most dns_vs_max_toggles times.
  ((dns_vs_since++))
  dns_vs_toggle=false
  [[ "${dns_vs_reason}" == *[Ff]ailed* && ${dns_vs_since} -ge 6 ]] && dns_vs_toggle=true
  [[ ${dns_vs_since} -ge 30 ]] && dns_vs_toggle=true
  if [[ ${dns_vs_toggle} == "true" && ${dns_vs_toggles} -lt ${dns_vs_max_toggles} ]]; then
    ((dns_vs_toggles++))
    dns_vs_since=0
    log_notify "DNS VS not up (state ${dns_vs_status:-unknown}${dns_vs_reason:+, ${dns_vs_reason}}): disabling then enabling dns-vs to start a new Service Engine deployment (${dns_vs_toggles} of ${dns_vs_max_toggles})"
    avi_lookup api/virtualservice "dns-vs"
    avi_api 2 2 GET "" api/virtualservice/${found_uuid}
    avi_api 2 2 PUT "$(echo ${response_body} | jq -c '.enabled = false')" api/virtualservice/${found_uuid}
    sleep 5
    avi_api 2 2 GET "" api/virtualservice/${found_uuid}
    avi_api 2 2 PUT "$(echo ${response_body} | jq -c '.enabled = true')" api/virtualservice/${found_uuid}
  fi
  if (( count_dns % 6 == 0 )); then
    log_only "DNS VS state: ${dns_vs_status:-unknown} (attempt ${count_dns} of ${max_dns})"
  fi
  sleep ${pause_dns}
  ((count_dns++))
  if [[ "${count_dns}" -eq ${max_dns} ]]; then
    log_notify "ERROR: Unable to get the DNS VS UP after ${count_dns} attempts of ${pause_dns} seconds"
    exit 100
  fi
done
log_notify "DNS VS UP after ${count_dns} attempts of ${pause_dns} seconds"

#
# demo traffic generator - adds loopback IPs to source synthetic client
# traffic from, and a cron job that spreads requests (with random user
# agents) across any virtual-hosted VS every minute.
#
cat > /home/ubuntu/avi/traffic_gen_client.sh <<TRAFFICGEN_EOF
#!/bin/bash
IFS=\$'\n'
username="admin"
password="${generic_password}"
ip="${ip_avi}"
rm -f /home/ubuntu/avi/avi_cookie.txt
amount_of_ip=\$(ip a show lo: | grep -v 127 | grep -v inet6 | grep inet | cut -d" " -f6 | cut -d"/" -f1 | wc -l)
amount_of_user_agent=\$(jq -c -r '. | length' /home/ubuntu/json/user_agents.json)
curl -s -k -X POST -H "Content-Type: application/json" -d "{\\"username\\": \\"\$username\\", \\"password\\": \\"\$password\\"}" -c /home/ubuntu/avi/avi_cookie.txt "https://\$ip/login" > /dev/null
curl_tenants=\$(curl -s -k -X GET -H "Content-Type: application/json" -b /home/ubuntu/avi/avi_cookie.txt "https://\$ip/api/tenant")
echo \$curl_tenants | jq -c -r '.results[].name' | while read tenant
do
  if [[ \$tenant != "admin" ]]; then
    curl_virtualservice=\$(curl -s -k -X GET -H "Content-Type: application/json" -H "X-Avi-Tenant: \$tenant" -b /home/ubuntu/avi/avi_cookie.txt "https://\$ip/api/virtualservice")
    if [[ \$(echo \$curl_virtualservice | jq -c -r '.results | length') -gt 0 ]] ; then
      for vs in \$(echo \$curl_virtualservice | jq -c -r .results[])
      do
        if [[ \$(echo \$vs | jq -c -r .type) == "VS_TYPE_VH_CHILD" ]] ; then
          for vh_match in \$(echo \$vs | jq -c -r .vh_matches[])
          do
            host=\$(echo \$vh_match | jq -c -r '.host')
            random_number=\$(( RANDOM % 45 + 1 ))
            for i in \$(seq 1 "\$random_number")
            do
              ip_index=\$(( RANDOM % amount_of_ip + 1 ))
              user_agent_index=\$(( RANDOM % amount_of_user_agent ))
              user_agent=\$(jq -c -r --arg i "\$user_agent_index" '.[\$i | tonumber]' /home/ubuntu/json/user_agents.json)
              ip_source=\$(ip a show lo: | grep -v 127 | grep -v inet6 | grep inet | cut -d" " -f6 | cut -d"/" -f1 | head -\$ip_index | tail +\$ip_index)
              curl --interface \$ip_source -A "\$user_agent" -k -o /dev/null "https://\$host"
              curl --interface \$ip_source -A "\$user_agent" -k -o /dev/null "http://\$host"
              sleep 0.5
            done
            for i in \$(seq 1 2)
            do
              ip_index=\$(( RANDOM % amount_of_ip + 1 ))
              user_agent_index=\$(( RANDOM % amount_of_user_agent ))
              user_agent=\$(jq -c -r --arg i "\$user_agent_index" '.[\$i | tonumber]' /home/ubuntu/json/user_agents.json)
              ip_source=\$(ip a show lo: | grep -v 127 | grep -v inet6 | grep inet | cut -d" " -f6 | cut -d"/" -f1 | head -\$ip_index | tail +\$ip_index)
              curl --interface \$ip_source -A "\$user_agent" -k -o /dev/null "https://\$host/wrong-path"
              sleep 0.5
            done
          done
        fi
      done
    fi
  fi
done
TRAFFICGEN_EOF
chmod u+x /home/ubuntu/avi/traffic_gen_client.sh

echo ${avi_loopback_ips} | jq -c -r . | tee /home/ubuntu/json/loopback_ips.json > /dev/null
echo ${avi_user_agents} | jq -c -r . | tee /home/ubuntu/json/user_agents.json > /dev/null
echo ${avi_loopback_ips} | jq -c -r '.[]' | while read -r lo_ip ; do sudo ip a add ${lo_ip} dev lo: ; done
(crontab -l 2>/dev/null; echo "* * * * * /home/ubuntu/avi/traffic_gen_client.sh") | crontab -
log_notify "Avi ctrl configured, traffic generator scheduled"

#
# Avi Controller upgrade (merged from the reference project's
# avi/upgrade_avi.sh) - entirely skipped if spec.sddc.avi.pkg_iso isn't
# set, since most deployments don't need one. Reuses ip_avi/avi_version/
# avi_login/avi_api from the configuration section just above instead of
# re-deriving them, since this now runs later in the same process.
#
if [ -z "${avi_pkg_filename}" ]; then
  log_only "sddc.avi.pkg_iso not set, skipping Avi upgrade check"
else
  # gw has no route to download this itself - gw-setup.sh.tpl already
  # copied it here at boot from the Iso CR referenced by
  # sddc.avi.pkg_iso, mounted as gw's CD-ROM (see
  # vapp_operator._ensure_gw_tools_media). If it's still missing, that
  # Iso's media didn't contain a file matching pkg_iso.file, or wasn't
  # attached at all - not something retrying here would fix.
  avi_pkg_file="/home/ubuntu/avi/${avi_pkg_filename}"
  if [ ! -f "${avi_pkg_file}" ]; then
    log_notify "ERROR: ${avi_pkg_file} not found - gw tools ISO was not attached or didn't contain this file"
    exit 100
  fi
  avi_login
  avi_api 2 2 GET "" api/version/controller "*"
  current_version=$(echo ${response_body} | jq -c -r '.[0].version' | cut -d")" -f1 | tr '(' '-')
  target_version=$(basename "${avi_pkg_filename}" .pkg | cut -d"-" -f2-3)
  if [[ ${current_version} == ${target_version} ]]; then
    log_notify "Avi upgrade not required (already ${current_version})"
  else
    log_notify "Avi upgrade required, from ${current_version} to ${target_version}"
    avi_api 2 2 POST "" api/image admin "${avi_pkg_file}"
    image_uuid=$(echo ${response_body} | jq -c -r '.uuid')
    sleep 10
    upgrade_json=$(jq -n --arg id "${image_uuid}" '{image_uuid: $id, system: true, skip_warnings: true, dryrun: false, prechecks_only: false, se_group_options: {action_on_error: "CONTINUE_UPGRADE_OPS_ON_ERROR"}}')
    avi_api 2 2 POST "${upgrade_json}" api/upgrade
    log_only "waiting 1200 seconds for Avi upgrade to apply"
    sleep 1200
    retry_avi_up=10 ; pause_avi_up=60 ; attempt_avi_up=1
    while true ; do
      http_code=$(curl -k -o /dev/null -s --write-out '%{http_code}' "https://${ip_avi}/api/initial-data")
      if [[ ${http_code} -eq 200 ]]; then
        log_only "Avi ctrl reachable again after upgrade"
        break
      fi
      ((attempt_avi_up++))
      if [ ${attempt_avi_up} -eq ${retry_avi_up} ]; then
        log_notify "ERROR: Avi ctrl not reachable after ${retry_avi_up} attempts of ${pause_avi_up} seconds post-upgrade"
        exit 100
      fi
      sleep ${pause_avi_up}
    done
    avi_login
    avi_api 2 2 GET "" api/upgradestatusinfo "*"
    failed_items=$(echo ${response_body} | jq -c --arg tv "${target_version}" '[.results[] | select(.version != null and (.version | startswith($tv)) and .state.state != "UPGRADE_FSM_COMPLETED")]')
    if [ "$(echo ${failed_items} | jq -c -r 'length')" -gt 0 ]; then
      log_notify "ERROR: Avi has not been upgraded to ${target_version}: ${failed_items}"
      exit 100
    else
      log_notify "Avi has been upgraded to ${target_version}"
    fi
  fi
fi


#
# WAF policies: two copies of the default System-WAF-Policy, identical to it except for the name and the mode -
# System-WAF-Policy-Detection (WAF_MODE_DETECTION_ONLY) and System-WAF-Policy-Enforcement
# (WAF_MODE_ENFORCEMENT). Runs last, after the optional upgrade (which restarts the controller), hence the new
# login. A copy is made the way the controller's own UI does it: read the default policy, drop what the
# controller assigns itself (uuid, url, _last_modified, created_by), set name and mode, and POST that to
# api/macro as {model_name: wafpolicy, data: ...}. A copy that already exists is left alone, so a re-run is safe.
#
# clone_waf_policy <new name> <mode> [pre_crs_groups json array, optional]
clone_waf_policy() {
  local new_name=$1 new_mode=$2 pre_crs_groups=$3
  avi_api 2 2 GET "" "api/wafpolicy?name=${new_name}"
  if [ "$(echo ${response_body} | jq -c -r '.count')" -gt 0 ]; then
    log_only "WAF policy ${new_name} already exists, skipping"
    return 0
  fi
  avi_api 2 2 GET "" "api/wafpolicy?name=System-WAF-Policy"
  if [ "$(echo ${response_body} | jq -c -r '.count')" -eq 0 ]; then
    log_notify "ERROR: default WAF policy System-WAF-Policy not found on the Avi ctrl, cannot create ${new_name}"
    exit 100
  fi
  if [ -n "${pre_crs_groups}" ]; then
    waf_policy_json=$(echo ${response_body} | jq -c --arg n "${new_name}" --arg m "${new_mode}" --argjson pcg "${pre_crs_groups}" '.results[0] | del(.uuid, .url, ._last_modified, .created_by) | .name = $n | .mode = $m | .pre_crs_groups = $pcg')
  else
    waf_policy_json=$(echo ${response_body} | jq -c --arg n "${new_name}" --arg m "${new_mode}" '.results[0] | del(.uuid, .url, ._last_modified, .created_by) | .name = $n | .mode = $m')
  fi
  avi_api 2 2 POST "$(jq -n -c --argjson d "${waf_policy_json}" '{model_name: "wafpolicy", data: $d}')" api/macro
  log_only "WAF policy ${new_name} created (${new_mode})"
}
avi_login
clone_waf_policy "System-WAF-Policy-Detection" "WAF_MODE_DETECTION_ONLY"
clone_waf_policy "System-WAF-Policy-Enforcement" "WAF_MODE_ENFORCEMENT"
log_notify "WAF policies System-WAF-Policy-Detection and System-WAF-Policy-Enforcement configured"

#
# System-WAF-Policy-Enforcement-Php2shell: same clone as System-WAF-Policy-Enforcement above, plus four
# pre-CRS rules (200-203) for the PHP2Shell RCE indicators from Broadcom KB 460068 (CVE-2026-109618/109619) -
# PHPSESSID submitted as a POST form field, a malformed PHP_SESSION_UPLOAD_PROGRESS value, an uploaded
# filename containing a PHP open tag, and an uploaded filename containing a serialized-PHP-object pattern.
# Kept as its own policy rather than added to System-WAF-Policy-Enforcement so the php2shell demo app is the
# only thing that ever references it.
#
php2shell_pre_crs_groups='[
  {
    "name": "php2shell-pre-crs",
    "index": 0,
    "rules": [
      { "name": "php2shell-200-phpsessid-form-field", "index": 0, "enable": true, "mode": "WAF_MODE_ENFORCEMENT",
        "rule": "SecRule REQUEST_METHOD \"@streq POST\" \"id:200,phase:2,deny,status:403,t:none,tag:'"'"'CVE-2026-109618'"'"',tag:'"'"'CVE-2026-109619'"'"',msg:'"'"'PHP2Shell: PHPSESSID submitted as POST form field (session fixation)'"'"',severity:'"'"'CRITICAL'"'"',chain\" SecRule ARGS_NAMES \"@streq phpsessid\" \"t:none,t:lowercase\"" },
      { "name": "php2shell-201-malformed-upload-progress", "index": 1, "enable": true, "mode": "WAF_MODE_ENFORCEMENT",
        "rule": "SecRule REQUEST_METHOD \"@streq POST\" \"id:201,phase:2,deny,status:403,t:none,tag:'"'"'CVE-2026-109618'"'"',tag:'"'"'CVE-2026-109619'"'"',msg:'"'"'PHP2Shell: PHP_SESSION_UPLOAD_PROGRESS value contains unsafe characters'"'"',severity:'"'"'CRITICAL'"'"',chain\" SecRule ARGS:PHP_SESSION_UPLOAD_PROGRESS \"!@rx ^[a-zA-Z0-9_.-]+$\" \"t:none\"" },
      { "name": "php2shell-202-php-tag-filename", "index": 2, "enable": true, "mode": "WAF_MODE_ENFORCEMENT",
        "rule": "SecRule FILES \"@rx <\\?(?:php|=)\" \"id:202,phase:2,deny,status:403,t:none,t:lowercase,tag:'"'"'CVE-2026-109618'"'"',msg:'"'"'PHP2Shell: PHP open tag in upload filename'"'"',severity:'"'"'CRITICAL'"'"'\"" },
      { "name": "php2shell-203-serialized-object-filename", "index": 3, "enable": true, "mode": "WAF_MODE_ENFORCEMENT",
        "rule": "SecRule FILES \"@rx [|;](?:O|C|a|s):\\d+:\" \"id:203,phase:2,deny,status:403,t:none,tag:'"'"'CVE-2026-109619'"'"',msg:'"'"'PHP2Shell: Serialized PHP object in upload filename'"'"',severity:'"'"'CRITICAL'"'"'\"" }
    ]
  }
]'
clone_waf_policy "System-WAF-Policy-Enforcement-Php2shell" "WAF_MODE_ENFORCEMENT" "${php2shell_pre_crs_groups}"
log_notify "WAF policy System-WAF-Policy-Enforcement-Php2shell configured"
