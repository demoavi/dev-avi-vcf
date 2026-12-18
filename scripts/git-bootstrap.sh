#!/bin/bash
#
# Optional Git server (Gitea, helm) on the shared Kubernetes cluster built by k8s-bootstrap.sh - phase 2 of that
# platform. Switch: spec.sddc.k8s.git.enabled in the CR (-> git_enabled; needs sddc.k8s.enabled). Everything else is in
# variables.json's "git" block (-> git_* in variables.sh): chart version, namespace, FQDN prefix, volume size,
# admin user, repo name, TLS secret name (the Gateway name is not used any more).
#
# What it builds:
#   - Gitea with the official chart: SQLite + in-memory cache/session (the chart's bundled postgresql-ha and
#     valkey-cluster are switched off, far too heavy for this), a PVC on the default StorageClass (local-path), no
#     SSH, no self-registration, sign-in required to view anything, every repo forced private, users and orgs private
#     by default and the explore pages for users/organizations hidden. The chart's default admin password is replaced
#     by this deployment's generic password.
#   - exposure WITHOUT AKO and without an IPAM profile: a NodePort Service (gitea-http-nodeport, git_nodeport, 30300), a cert-manager
#     Certificate (the Secret git_tls_secret, ClusterIssuer from k8s-bootstrap.sh: cert-manager + Vault PKI; without the issuer
#     the virtual service has an HTTP listener only, warning) and an Avi virtual service built through the Avi API: git-vsvip on the
#     static VIP git_vip (default: the second address of the VIP pool, the first one is the DNS virtual service) carrying
#     git.<avi subdomain>.<domain> (git.avi.vcf9.lab on the vApp, git.app.vcf9.lab on the SDDC; Avi's DNS virtual service answers it),
#     git-pool = the nodes' NodePort (System-TCP monitor), git-vs on 80 and 443 (TLS ends at Avi, certificate git-cert imported from
#     the Secret, updated again by a rerun - a renewal is not pushed to Avi by itself). Why not AKO: the Gateway "addresses" field is
#     only a preferred IP, still taken from the IPAM profile of the cloud (tested 2026-12-16: "No suitable network found").
#   - tenancy: one Gitea user per VCF-A org (same name and the same derived password as that org's other accounts),
#     private, owning ONE private repo <org>/<git_repo_name> (initialised, so the web UI can commit at once). No
#     shared organization, so nothing lists another org; a final check logs in as the first org and verifies it
#     cannot see the second one's repo or user.
#
# Offline-first: the chart (git_chart_file, a .tgz) and the Gitea image (git_image_file, <name>_<tag>.tar) come from the
# gw-tools ISO. supervisor-bootstrap.sh - which runs before this phase - pushes the image to Harbor
# (<harbor>/<git_harbor_project>/<name>:<tag>); the Gitea pods then pull it from there (chart value image.fullOverride),
# after the cluster's nodes were made to trust Harbor's self-signed CA (/home/ubuntu/harbor-ca.crt, saved by
# supervisor-bootstrap.sh). Anything missing falls back to the Internet with a warning: no chart file -> the chart
# repo (git_helm_repo_url), image not in Harbor / no CA / a node cannot be set up -> the upstream image.
# Test knobs (not used in a deployment): GIT_HARBOR_HOST (a registry host[:port] to use instead of Harbor's FQDN) and
# HARBOR_CA_CERT_PATH.
#
# Idempotent (existing release, users and repos are left alone; passwords of existing users are re-set to the derived
# value). NON-FATAL like k8s-bootstrap.sh: every failure is logged (log_notify ERROR) and the script exits 0.
#
jsonFile="${1}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source /home/ubuntu/bash/variables.sh
source "${script_dir}/functions.sh"

if [ "${git_enabled}" != "true" ]; then
  log_only "sddc.k8s.git.enabled is not true, skipping the Git server"
  exit 0
fi
vcd_login
log_notify "git-bootstrap.sh started"

git_fail() {
  log_notify "ERROR: git-bootstrap: $1 - the Git server is not (fully) built, continuing with the rest of the deployment"
  exit 0
}

[ "${k8s_enabled}" == "true" ] || git_fail "sddc.k8s.git.enabled needs sddc.k8s.enabled (the Git server runs on that cluster)"
for tool in kubectl helm jq curl openssl; do
  command -v "${tool}" > /dev/null 2>&1 || git_fail "${tool} is not installed on gw"
done

k8s_dir="${K8S_WORK_DIR:-/home/ubuntu/k8s}"
kubeconfig="${k8s_dir}/${k8s_cluster_name}.kubeconfig"
kc() { kubectl --kubeconfig "${kubeconfig}" "$@"; }
helm_k() { helm --kubeconfig "${kubeconfig}" "$@"; }
[ -s "${kubeconfig}" ] || git_fail "no kubeconfig ${kubeconfig} (did k8s-bootstrap.sh complete?)"
kc get nodes > /dev/null 2>&1 || git_fail "the Kubernetes cluster ${k8s_cluster_name} does not answer"
kc get storageclass local-path > /dev/null 2>&1 || git_fail "no default StorageClass on ${k8s_cluster_name} (k8s-bootstrap.sh installs local-path)"
# AKO is not used any more (the Avi VS is built through the API below): no GatewayClass check
# kc get gatewayclass avi-lb > /dev/null 2>&1 || git_fail "no GatewayClass avi-lb on ${k8s_cluster_name} (AKO not installed?)"

git_fqdn="${git_fqdn_prefix}.${avi_subdomain}.${domain}"
# Static VIP of the Git virtual service (no IPAM profile, no AKO): git_vip if the variables set it, else the second address of the
# Avi VIP pool (the first one is the DNS virtual service, avi-bootstrap.sh). NodePort of the Service the Avi pool points at.
git_vip="${git_vip:-$(echo "${nsx_segments_overlay}" | jq -r '[.[] | select(has("avi_ipam_vip"))][0].avi_ipam_vip.pool // empty' | cut -d- -f1 | awk -F. 'NF == 4 {printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')}"
[ -n "${git_vip}" ] || git_fail "no static VIP for the Git virtual service (git_vip is not set and nsx_segments_overlay has no avi_ipam_vip pool)"
git_nodeport="${git_nodeport:-30300}"
tls_enabled="false"
kc get clusterissuer "${k8s_cluster_issuer}" > /dev/null 2>&1 && tls_enabled="true"
[ "${tls_enabled}" == "true" ] || log_notify "WARNING: git-bootstrap: no ClusterIssuer ${k8s_cluster_issuer} (Vault not available when the cluster was built): ${git_fqdn} will be HTTP only"
git_scheme="https"; [ "${tls_enabled}" == "true" ] || git_scheme="http"

#
# Where the Gitea image comes from: Harbor if it has it, else upstream. <name>_<tag>.tar -> <name>:<tag>.
#
image_base="$(basename "${git_image_file}" .tar.gz)"; image_base="$(basename "${image_base}" .tar)"
image_name="${image_base%%_*}"; image_tag="${image_base#*_}"
harbor_host="${GIT_HARBOR_HOST:-harbor.${avi_subdomain}.${domain}}"
harbor_ca_file="${HARBOR_CA_CERT_PATH:-/home/ubuntu/harbor-ca.crt}"
harbor_image=""
harbor_why=""
if [ "${image_name}" == "${image_base}" ]; then
  harbor_why="git_image_file ${git_image_file} does not follow <name>_<tag>.tar"
elif [ ! -s "${harbor_ca_file}" ]; then
  harbor_why="no Harbor CA at ${harbor_ca_file} (Harbor not deployed on this gw?)"
else
  # Harbor answers 401 to a plain manifest request even for a public project: a registry client first gets an anonymous
  # token from the token service and sends it as a Bearer. No token endpoint (a plain registry): no header, as before.
  harbor_token=$(curl -s -m 15 --cacert "${harbor_ca_file}" "https://${harbor_host}/service/token?service=harbor-registry&scope=repository:${git_harbor_project}/${image_name}:pull" 2> /dev/null | jq -r '.token // empty' 2> /dev/null)
  harbor_code=$(curl -s -m 15 --cacert "${harbor_ca_file}" -o /dev/null -w '%{http_code}' ${harbor_token:+-H "Authorization: Bearer ${harbor_token}"} \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.index.v1+json' \
    "https://${harbor_host}/v2/${git_harbor_project}/${image_name}/manifests/${image_tag}")
  if [ "${harbor_code}" == "200" ]; then
    harbor_image="${harbor_host}/${git_harbor_project}/${image_name}:${image_tag}"
  else
    harbor_why="${harbor_host}/${git_harbor_project}/${image_name}:${image_tag} is not there (HTTP ${harbor_code})"
  fi
fi

# The nodes' containerd verifies Harbor's certificate against the system store: add Harbor's CA to every node (a no-op
# when it is already there) and restart containerd (running pods are not affected).
ssh_key="${k8s_dir}/id_ed25519"
node_ssh() { local ip=$1; shift; ssh -i "${ssh_key}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes -o ConnectTimeout=8 -o LogLevel=ERROR "${k8s_ssh_user}@${ip}" "$@"; }
if [ -n "${harbor_image}" ]; then
  for node_ip in $(kc get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}'); do
    if node_ssh "${node_ip}" "sudo cmp -s /usr/local/share/ca-certificates/harbor-ca.crt -" < "${harbor_ca_file}" > /dev/null 2>&1; then
      continue
    fi
    if ! node_ssh "${node_ip}" "sudo tee /usr/local/share/ca-certificates/harbor-ca.crt > /dev/null && sudo update-ca-certificates > /dev/null 2>&1 && sudo systemctl restart containerd" < "${harbor_ca_file}" > /dev/null 2>&1; then
      harbor_why="could not make node ${node_ip} trust Harbor's CA"
      harbor_image=""
      break
    fi
    log_only "node ${node_ip} now trusts Harbor's CA"
  done
fi
if [ -n "${harbor_image}" ]; then
  log_notify "Gitea image from Harbor: ${harbor_image}"
else
  log_notify "WARNING: git-bootstrap: Gitea image NOT from Harbor (${harbor_why}), the nodes will pull docker.gitea.com/gitea from the Internet"
fi

#
# Gitea (helm). Values as a JSON file (helm reads JSON), root-only: it holds the admin password.
#
kc get namespace "${git_namespace}" > /dev/null 2>&1 || kc create namespace "${git_namespace}" > /dev/null || git_fail "unable to create namespace ${git_namespace}"
values_file="${k8s_dir}/gitea-values.json"
( umask 077
  jq -n --arg fqdn "${git_fqdn}" --arg root "${git_scheme}://${git_fqdn}/" --arg size "${git_pvc_size}" \
        --arg admin "${git_admin_user}" --arg pw "${generic_password}" --arg email "gitea@${domain}" --arg himg "${harbor_image}" \
    '{image: ({rootless: true} + (if $himg != "" then {fullOverride: $himg} else {} end)),
      persistence: {enabled: true, size: $size},
      "postgresql-ha": {enabled: false}, postgresql: {enabled: false}, "valkey-cluster": {enabled: false}, valkey: {enabled: false},
      gitea: {
        admin: {username: $admin, password: $pw, email: $email, passwordMode: "keepUpdated"},
        config: {
          server: {DOMAIN: $fqdn, ROOT_URL: $root, SSH_DOMAIN: $fqdn, DISABLE_SSH: true, START_SSH_SERVER: false},
          database: {DB_TYPE: "sqlite3"},
          session: {PROVIDER: "memory"},
          cache: {ADAPTER: "memory"},
          queue: {TYPE: "level"},
          service: {DISABLE_REGISTRATION: true, REQUIRE_SIGNIN_VIEW: true, DEFAULT_USER_VISIBILITY: "private", DEFAULT_ORG_VISIBILITY: "private"},
          "service.explore": {REQUIRE_SIGNIN_VIEW: true, DISABLE_USERS_PAGE: true, DISABLE_ORGANIZATIONS_PAGE: true},
          repository: {DEFAULT_PRIVATE: "private", FORCE_PRIVATE: true, DEFAULT_BRANCH: "main"}}}}' > "${values_file}" )
chart_file="/home/ubuntu/${git_chart_file}"
if [ -s "${chart_file}" ]; then
  chart_args=("${chart_file}")
  chart_source="${git_chart_file} from the gw-tools ISO"
else
  chart_args=(gitea --repo "${git_helm_repo_url}" --version "${git_chart_version}")
  chart_source="${git_helm_repo_url} (no ${chart_file}: the Internet)"
  log_notify "WARNING: git-bootstrap: ${chart_file} not found (was it added to the gw-tools Iso CR?), fetching the chart from ${git_helm_repo_url}"
fi
if ! helm_k status gitea -n "${git_namespace}" > /dev/null 2>&1; then
  log_notify "Installing Gitea (chart ${chart_source}) in ${git_namespace}, ${git_pvc_size} on local-path, ${git_scheme}://${git_fqdn}"
  helm_k install gitea "${chart_args[@]}" -f "${values_file}" \
    --namespace "${git_namespace}" --wait --timeout 15m > "${k8s_dir}/gitea-install.log" 2>&1 \
    || { rm -f "${values_file}"; git_fail "helm install of Gitea failed (log: ${k8s_dir}/gitea-install.log)"; }
fi
rm -f "${values_file}"
kc -n "${git_namespace}" rollout status deployment/gitea --timeout=300s > /dev/null 2>&1 || git_fail "the Gitea deployment is not ready (kubectl --kubeconfig ${kubeconfig} -n ${git_namespace} get pods)"

#
# Exposure WITHOUT AKO and WITHOUT an IPAM profile: a NodePort Service for the Gitea pods, a cert-manager Certificate, and an Avi virtual
# service built through the Avi API on a static VIP (git_vip) whose pool is the nodes' NodePort. AKO's Gateway "addresses" field is only a
# preferred IP, still allocated by the IPAM profile of the cloud, so the Gateway + HTTPRoute below are not used any more.
#
kc apply -f - > "${k8s_dir}/gitea-nodeport.log" 2>&1 <<NODEPORT_EOF || git_fail "creating the NodePort Service failed (log: ${k8s_dir}/gitea-nodeport.log)"
apiVersion: v1
kind: Service
metadata:
  name: gitea-http-nodeport
  namespace: ${git_namespace}
spec:
  type: NodePort
  selector:
    app.kubernetes.io/instance: gitea
    app.kubernetes.io/name: gitea
  ports:
    - name: http
      port: 3000
      targetPort: 3000
      nodePort: ${git_nodeport}
NODEPORT_EOF
if [ "${tls_enabled}" == "true" ]; then
  # what the Gateway's cert-manager annotation used to ask for: the Secret ${git_tls_secret} for git_fqdn
  kc apply -f - > "${k8s_dir}/gitea-certificate.log" 2>&1 <<CERT_EOF || git_fail "creating the Certificate failed (log: ${k8s_dir}/gitea-certificate.log)"
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ${git_tls_secret}
  namespace: ${git_namespace}
spec:
  secretName: ${git_tls_secret}
  duration: ${git_cert_duration:-8760h}
  renewBefore: ${git_cert_renew_before:-720h}
  dnsNames:
    - ${git_fqdn}
  issuerRef:
    name: ${k8s_cluster_issuer}
    kind: ClusterIssuer
CERT_EOF
fi

# --- no longer used: Gateway + HTTPRoute through AKO (kept for reference) ---
# #
# # Exposure: Gateway + HTTPRoute through AKO. The cert-manager annotation on the Gateway makes cert-manager issue the
# # Secret named in the HTTPS listener's certificateRefs; AKO uses it once it exists.
# #
# if [ "${tls_enabled}" == "true" ]; then
#   gateway_annotations="  annotations:
#     cert-manager.io/cluster-issuer: ${k8s_cluster_issuer}"
#   https_listener="    - name: https
#       protocol: HTTPS
#       port: 443
#       hostname: ${git_fqdn}
#       tls:
#         mode: Terminate
#         certificateRefs:
#           - kind: Secret
#             group: \"\"
#             name: ${git_tls_secret}"
# else
#   gateway_annotations=""
#   https_listener=""
# fi
# kc apply -f - > "${k8s_dir}/gitea-gateway.log" 2>&1 <<GATEWAY_EOF || git_fail "creating the Gateway/HTTPRoute failed (log: ${k8s_dir}/gitea-gateway.log)"
# apiVersion: gateway.networking.k8s.io/v1beta1
# kind: Gateway
# metadata:
#   name: ${git_gateway_name}
#   namespace: ${git_namespace}
# ${gateway_annotations}
# spec:
#   gatewayClassName: avi-lb
#   listeners:
# ${https_listener}
#     - name: http
#       protocol: HTTP
#       port: 80
#       hostname: ${git_fqdn}
# ---
# apiVersion: gateway.networking.k8s.io/v1beta1
# kind: HTTPRoute
# metadata:
#   name: gitea
#   namespace: ${git_namespace}
# spec:
#   parentRefs:
#     - name: ${git_gateway_name}
#   hostnames:
#     - ${git_fqdn}
#   rules:
#     - matches:
#         - path:
#             type: PathPrefix
#             value: /
#       backendRefs:
#         - name: gitea-http
#           port: 3000
# GATEWAY_EOF
# git_vip=""
# for attempt in $(seq 1 60); do
#   git_vip=$(kc -n "${git_namespace}" get gateway "${git_gateway_name}" -o jsonpath='{.status.addresses[0].value}' 2> /dev/null)
#   [ -n "${git_vip}" ] && break
#   sleep 10
# done
# [ -n "${git_vip}" ] || git_fail "the Gateway ${git_gateway_name} got no address from AKO/Avi (kubectl --kubeconfig ${kubeconfig} -n ${git_namespace} describe gateway ${git_gateway_name})"

if [ "${tls_enabled}" == "true" ]; then
  kc -n "${git_namespace}" wait --for=condition=Ready "certificate/${git_tls_secret}" --timeout=300s > /dev/null 2>&1 \
    || git_fail "the certificate ${git_tls_secret} is not Ready (kubectl --kubeconfig ${kubeconfig} -n ${git_namespace} describe certificate ${git_tls_secret})"
fi

# (AKO retrigger of the Gateway: not needed, there is no Gateway)
#   # AKO checks the HTTPS listener's Secret when it first sees the Gateway - a moment before cert-manager has issued it
#   # ("Secret specified in CertificateRef does not exist") - and does not look again when the Secret appears: the
#   # HTTPS listener then answers 404 until the Gateway changes. An annotation change is such a change (live-tested).
#   kc -n "${git_namespace}" annotate gateway "${git_gateway_name}" "ako-retrigger=$(date +%s)" --overwrite > /dev/null 2>&1 \
#     || git_fail "unable to re-trigger AKO on the Gateway ${git_gateway_name}"

# Avi virtual service, through the API: certificate (from the cert-manager Secret), VsVip with the static VIP and the DNS name (Avi's DNS
# virtual service answers it), pool = the nodes' NodePort, VS on 80 (and 443 with TLS). Every object is created or updated, so a rerun
# also puts a renewed certificate into Avi. Runs in a subshell: avi_login/avi_api exit the process on failure.
avi_publish_git() (
  # ip_avi is not in every variables.sh (the vApp one only has the plural ips_avi): derive it like avi-bootstrap.sh and the other phases
  ip_avi="${ip_avi:-$(echo "${ips_avi}" | jq -r '.[0]')}"
  [ -n "${ip_avi}" ] && [ "${ip_avi}" != "null" ] || { log_notify "ERROR: git-bootstrap: no Avi controller address (ip_avi / ips_avi)"; exit 100; }
  avi_login
  avi_find() { avi_api 2 2 GET "" "api/$1?name=$2"; found_uuid=$(echo "${response_body}" | jq -r '.results[0].uuid // empty'); }
  avi_upsert() { # endpoint name body -> object_url
    avi_find "$1" "$2"
    if [ -n "${found_uuid}" ]; then avi_api 2 2 PUT "$3" "api/$1/${found_uuid}"; else avi_api 2 2 POST "$3" "api/$1"; fi
    object_url=$(echo "${response_body}" | jq -r '.url // empty' | cut -d'#' -f1)
    [ -n "${object_url}" ] || { echo "no url in the answer for $1 $2"; exit 1; }
  }
  avi_api 2 2 GET "" api/cloud
  cloud_url=$(echo "${response_body}" | jq -r '[.results[] | select(.vtype == "CLOUD_NSXT") | .url][0] // empty')
  [ -n "${cloud_url}" ] || { echo "no NSX cloud on the Avi controller"; exit 1; }
  vrf="/api/vrfcontext/?name=$(echo "${nsx_segments_overlay}" | jq -r '[.[] | select(has("avi_ipam_vip"))][0].tier1')"
  if [ "${tls_enabled}" == "true" ]; then
    cert_dir=$(mktemp -d); chmod 700 "${cert_dir}"
    kc -n "${git_namespace}" get secret "${git_tls_secret}" -o jsonpath='{.data.tls\.crt}' | base64 -d > "${cert_dir}/tls.crt"
    kc -n "${git_namespace}" get secret "${git_tls_secret}" -o jsonpath='{.data.tls\.key}' | base64 -d > "${cert_dir}/tls.key"
    avi_upsert sslkeyandcertificate git-cert "$(jq -n --rawfile c "${cert_dir}/tls.crt" --rawfile k "${cert_dir}/tls.key" '{name: "git-cert", type: "SSL_CERTIFICATE_TYPE_VIRTUALSERVICE", certificate: {certificate: $c}, key: $k}')"
    rm -rf "${cert_dir}"
    cert_url="${object_url}"
  fi
  avi_upsert vsvip git-vsvip "$(jq -n --arg c "${cloud_url}" --arg f "${git_fqdn}" --arg ip "${git_vip}" --arg vrf "${vrf}" \
    '{name: "git-vsvip", cloud_ref: $c, vrf_context_ref: $vrf, dns_info: [{fqdn: $f, ttl: 30, type: "DNS_RECORD_A"}], vip: [{vip_id: "0", auto_allocate_ip: false, ip_address: {addr: $ip, type: "V4"}}]}')"
  vsvip_url="${object_url}"
  servers=$(kc get nodes -o json | jq -c '[.items[].status.addresses[] | select(.type == "InternalIP") | {ip: {addr: .address, type: "V4"}}]')
  avi_upsert pool git-pool "$(jq -n --arg c "${cloud_url}" --arg vrf "${vrf}" --argjson s "${servers}" --argjson port "${git_nodeport}" \
    '{name: "git-pool", cloud_ref: $c, vrf_ref: $vrf, default_server_port: $port, health_monitor_refs: ["/api/healthmonitor/?name=System-TCP"], servers: $s}')"
  pool_url="${object_url}"
  if [ "${tls_enabled}" == "true" ]; then
    vs_body=$(jq -n --arg c "${cloud_url}" --arg v "${vsvip_url}" --arg p "${pool_url}" --arg cert "${cert_url}" \
      '{name: "git-vs", cloud_ref: $c, vsvip_ref: $v, pool_ref: $p, application_profile_ref: "/api/applicationprofile/?name=System-Secure-HTTP", network_profile_ref: "/api/networkprofile/?name=System-TCP-Proxy",
        ssl_profile_ref: "/api/sslprofile/?name=System-Standard", ssl_key_and_certificate_refs: [$cert], services: [{port: 80, enable_ssl: false}, {port: 443, enable_ssl: true}]}')
  else
    vs_body=$(jq -n --arg c "${cloud_url}" --arg v "${vsvip_url}" --arg p "${pool_url}" \
      '{name: "git-vs", cloud_ref: $c, vsvip_ref: $v, pool_ref: $p, application_profile_ref: "/api/applicationprofile/?name=System-HTTP", network_profile_ref: "/api/networkprofile/?name=System-TCP-Proxy", services: [{port: 80, enable_ssl: false}]}')
  fi
  avi_upsert virtualservice git-vs "${vs_body}"
  vs_uuid=$(echo "${object_url}" | awk -F/ '{print $NF}')
  for attempt in $(seq 1 30); do
    avi_api 2 2 GET "" "api/virtualservice-inventory/${vs_uuid}"
    [ "$(echo "${response_body}" | jq -r '.runtime.oper_status.state // empty')" == "OPER_UP" ] && { echo "git-vs is OPER_UP on ${git_vip}"; exit 0; }
    sleep 10
  done
  echo "git-vs is not OPER_UP after 5 minutes: $(echo "${response_body}" | jq -c '.runtime.oper_status')"
  exit 1
)
avi_publish_git > "${k8s_dir}/gitea-avi.log" 2>&1 || git_fail "building the Avi virtual service git-vs (VIP ${git_vip}) failed (log: ${k8s_dir}/gitea-avi.log, last line: $(tail -1 "${k8s_dir}/gitea-avi.log" | cut -c1-200))"
log_notify "Avi virtual service git-vs: ${git_fqdn} -> ${git_vip} (static VIP, pool = the nodes' NodePort ${git_nodeport})"

# Gitea answers through the Avi VIP (-k: the chain is checked separately below)
gitea_curl() { curl -sk -m 20 --resolve "${git_fqdn}:443:${git_vip}" --resolve "${git_fqdn}:80:${git_vip}" "$@"; }
git_ready="false"
for attempt in $(seq 1 60); do
  if [ "$(gitea_curl -o /dev/null -w '%{http_code}' "${git_scheme}://${git_fqdn}/api/healthz")" == "200" ]; then git_ready="true"; break; fi
  sleep 10
done
[ "${git_ready}" == "true" ] || git_fail "Gitea does not answer on ${git_scheme}://${git_fqdn} (VIP ${git_vip})"
log_notify "Gitea answers on ${git_scheme}://${git_fqdn} (VIP ${git_vip})"

# Does the chain verify against the Vault root, and does the server send the intermediate with the leaf?
if [ "${tls_enabled}" == "true" ]; then
  root_ca_file="$(mktemp)"
  curl -sk -m 10 "https://127.0.0.1:8200/v1/pki/ca/pem" -o "${root_ca_file}"
  if [ -s "${root_ca_file}" ] && [ "$(curl -s -m 20 --cacert "${root_ca_file}" --resolve "${git_fqdn}:443:${git_vip}" -o /dev/null -w '%{http_code}' "https://${git_fqdn}/api/healthz")" == "200" ]; then
    sent=$(echo | openssl s_client -connect "${git_vip}:443" -servername "${git_fqdn}" -showcerts 2> /dev/null | grep -c "BEGIN CERTIFICATE")
    log_notify "Gitea's certificate verifies against the Vault root CA; the server sends ${sent} certificate(s) (leaf + intermediate, plus the root when 3: importing the root CA in a browser is enough)"
  else
    # Addresses are spelled out in notifications: a literal "<...>" is taken for markup by the chat and disappears
    vault_host=$(ip -4 route get 8.8.8.8 2>/dev/null | grep -oP 'src \K[0-9.]+' | head -1)
    log_notify "WARNING: git-bootstrap: the certificate of ${git_fqdn} does not verify against the Vault root CA (https://${vault_host:-this gw}:8200/v1/pki/ca/pem)"
  fi
  rm -f "${root_ca_file}"
fi

#
# Tenancy: one private user per VCF-A org, owning one private repo. The admin's credentials go in a root-only curl
# config (not on the command line), data on stdin. org_password is derived exactly as everywhere else in this project.
#
curl_config="$(mktemp)"
trap 'rm -f "${curl_config}"' EXIT
( umask 077; printf 'user = "%s:%s"\n' "${git_admin_user}" "${generic_password}" > "${curl_config}" )
gitea_admin_api() { # method path [json on stdin]
  local method=$1 path=$2
  gitea_curl -K "${curl_config}" -X "${method}" -H "Content-Type: application/json" -H "Accept: application/json" \
    -o "${k8s_dir}/.gitea-answer" -w '%{http_code}' "${git_scheme}://${git_fqdn}/api/v1/${path}" -d @-
}
org_count=0
org_names=()
while read -r org_name; do
  [ -n "${org_name}" ] || continue
  org_password="VMware1!$(echo -n "${gw_accounts_secret}${org_name}" | sha256sum | cut -c1-4)VMware1!"
  org_count=$((org_count + 1)); org_names+=("${org_name}")
  code=$(echo '{}' | gitea_admin_api GET "users/${org_name}")
  if [ "${code}" == "200" ]; then
    code=$(jq -n --arg pw "${org_password}" --arg u "${org_name}" '{login_name: $u, source_id: 0, password: $pw, must_change_password: false, visibility: "private"}' | gitea_admin_api PATCH "admin/users/${org_name}")
    [ "${code}" == "200" ] || { log_notify "ERROR: git-bootstrap: updating the Gitea user ${org_name} failed (HTTP ${code})"; continue; }
    log_only "Gitea user ${org_name} already exists, password re-set"
  else
    code=$(jq -n --arg pw "${org_password}" --arg u "${org_name}" --arg e "${org_name}@${domain}" \
             '{username: $u, email: $e, password: $pw, must_change_password: false, send_notify: false, visibility: "private"}' | gitea_admin_api POST "admin/users")
    [ "${code}" == "201" ] || { log_notify "ERROR: git-bootstrap: creating the Gitea user ${org_name} failed (HTTP ${code}: $(jq -r '.message // empty' "${k8s_dir}/.gitea-answer" 2> /dev/null))"; continue; }
    log_only "Gitea user ${org_name} created"
  fi
  code=$(echo '{}' | gitea_admin_api GET "repos/${org_name}/${git_repo_name}")
  if [ "${code}" != "200" ]; then
    code=$(jq -n --arg r "${git_repo_name}" --arg d "Private repository of the VCF-A org ${org_name}" \
             '{name: $r, description: $d, private: true, auto_init: true, default_branch: "main", readme: "Default"}' | gitea_admin_api POST "admin/users/${org_name}/repos")
    [ "${code}" == "201" ] || { log_notify "ERROR: git-bootstrap: creating the repo ${org_name}/${git_repo_name} failed (HTTP ${code}: $(jq -r '.message // empty' "${k8s_dir}/.gitea-answer" 2> /dev/null))"; continue; }
    log_only "repo ${org_name}/${git_repo_name} created (private)"
  fi
  # Sample content: <git_sample_path>/<git_sample_configmap>.yaml, a ConfigMap the ArgoCD of the org's VKS cluster syncs
  # (vcfa_tenant_bootstrap.sh) - committed once, never overwritten (the org owns the repo from then on).
  sample_file="${git_sample_path}/${git_sample_configmap}.yaml"
  code=$(echo '{}' | gitea_admin_api GET "repos/${org_name}/${git_repo_name}/contents/${sample_file}?ref=main")
  if [ "${code}" == "404" ]; then
    sample_yaml=$(printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\ndata:\n  from: gitea\n  org: %s\n' "${git_sample_configmap}" "${org_name}")
    code=$(jq -n --arg c "$(printf '%s\n' "${sample_yaml}" | base64 -w0)" --arg m "Sample ConfigMap synced by ArgoCD" \
             '{content: $c, message: $m, branch: "main"}' | gitea_admin_api POST "repos/${org_name}/${git_repo_name}/contents/${sample_file}")
    if [ "${code}" == "201" ]; then
      log_only "sample ${sample_file} committed to ${org_name}/${git_repo_name}"
    else
      log_notify "ERROR: git-bootstrap: committing ${sample_file} to ${org_name}/${git_repo_name} failed (HTTP ${code}: $(jq -r '.message // empty' "${k8s_dir}/.gitea-answer" 2> /dev/null))"
    fi
  fi
done < <(echo "${vcf_a_organizations}" | jq -r '.[].name')
rm -f "${k8s_dir}/.gitea-answer"

#
# Tenancy check: as the first org, the second org's repo and user must not be visible (404) and a search must not list
# it; anonymous access must be refused. Only a warning if it leaks.
#
if [ "${org_count}" -ge 2 ]; then
  first="${org_names[0]}"; second="${org_names[1]}"
  first_password="VMware1!$(echo -n "${gw_accounts_secret}${first}" | sha256sum | cut -c1-4)VMware1!"
  user_config="$(mktemp)"; ( umask 077; printf 'user = "%s:%s"\n' "${first}" "${first_password}" > "${user_config}" )
  as_first() { gitea_curl -K "${user_config}" -H "Accept: application/json" "$@"; }
  leaks=""
  [ "$(as_first -o /dev/null -w '%{http_code}' "${git_scheme}://${git_fqdn}/api/v1/repos/${second}/${git_repo_name}")" == "404" ] || leaks="${leaks} other-org-repo-readable"
  as_first "${git_scheme}://${git_fqdn}/api/v1/users/search?q=${second}" | jq -e --arg u "${second}" '[.data[]? | select(.login == $u)] | length == 0' > /dev/null 2>&1 || leaks="${leaks} other-org-listed-in-user-search"
  as_first "${git_scheme}://${git_fqdn}/api/v1/repos/search?limit=50" | jq -e --arg u "${second}" '[.data[]? | select(.owner.login == $u)] | length == 0' > /dev/null 2>&1 || leaks="${leaks} other-org-repo-in-repo-search"
  [ "$(gitea_curl -o /dev/null -w '%{http_code}' "${git_scheme}://${git_fqdn}/api/v1/repos/${first}/${git_repo_name}")" != "200" ] || leaks="${leaks} anonymous-access"
  rm -f "${user_config}"
  if [ -z "${leaks}" ]; then
    log_notify "Tenancy check OK: ${first} sees neither the repo nor the user of ${second}, and anonymous access is refused"
  else
    log_notify "WARNING: git-bootstrap: tenancy check failed:${leaks}"
  fi
fi

log_notify "Git server ready: ${git_scheme}://${git_fqdn} (Gitea chart ${git_chart_version}), ${org_count} org user(s), each with a private repo named ${git_repo_name} (one per org)"
