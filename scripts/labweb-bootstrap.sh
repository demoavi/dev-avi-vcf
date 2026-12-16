#!/bin/bash
#
# Optional demo web application on the shared Kubernetes cluster built by k8s-bootstrap.sh: a Deployment with 2 replicas of
# tacobayle/dev-lab-web (labweb_upstream_image) and a NodePort Service, so it can be reached on any node of the cluster. Switch:
# spec.sddc.k8s.labweb.enabled in the CR (-> labweb_enabled; needs sddc.k8s.enabled). Everything else is in variables.json's "labweb"
# block (-> labweb_* in variables.sh): namespace, replicas, container port, health path, NodePort, image file, Harbor project.
#
# What it builds:
#   - namespace labweb_namespace, Deployment labweb (labweb_replicas, spread over the nodes, readiness + liveness probe on
#     labweb_health_path of the container port) and Service labweb (type NodePort, labweb_nodeport -> container port).
#   - NO Avi virtual service, NO AKO, NO IPAM: the application is reached on http://<node ip>:<labweb_nodeport>/ (from the gw, or
#     through the WireGuard tunnels of the orgs: the nodes are on the NSX segment of the cluster).
#
# Offline-first, like git-bootstrap.sh: the image (labweb_image_file, <name>_<tag>.tar) comes from the gw-tools ISO and
# supervisor-bootstrap.sh - which runs before this phase - pushes it to Harbor (<harbor>/<labweb_harbor_project>/<name>:<tag>, the
# file must be listed in the images of the Harbor entry of vcenter.supervisor_services); the pods then pull it from there,
# after the cluster's nodes were made to trust Harbor's self-signed CA (/home/ubuntu/harbor-ca.crt). The cluster does not use Harbor
# by itself: the Harbor reference is written into the Deployment. Image not in Harbor / no CA / a node cannot be set up -> the
# upstream image (labweb_upstream_image) with a warning. Test knobs: LABWEB_HARBOR_HOST and HARBOR_CA_CERT_PATH.
#
# Idempotent (kubectl apply; a rerun only rolls out when the image or the manifest changed). NON-FATAL like k8s-bootstrap.sh and
# git-bootstrap.sh: every failure is logged (log_notify ERROR) and the script exits 0.
#
jsonFile="${1}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source /home/ubuntu/bash/variables.sh
source "${script_dir}/functions.sh"

if [ "${labweb_enabled}" != "true" ]; then
  log_only "sddc.k8s.labweb.enabled is not true, skipping the labweb application"
  exit 0
fi
log_notify "labweb-bootstrap.sh started"

labweb_fail() {
  log_notify "ERROR: labweb-bootstrap: $1 - the labweb application is not (fully) built, continuing with the rest of the deployment"
  exit 0
}

[ "${k8s_enabled}" == "true" ] || labweb_fail "sddc.k8s.labweb.enabled needs sddc.k8s.enabled (the application runs on that cluster)"
for tool in kubectl jq curl; do
  command -v "${tool}" > /dev/null 2>&1 || labweb_fail "${tool} is not installed on gw"
done

k8s_dir="${K8S_WORK_DIR:-/home/ubuntu/k8s}"
kubeconfig="${k8s_dir}/${k8s_cluster_name}.kubeconfig"
kc() { kubectl --kubeconfig "${kubeconfig}" "$@"; }
[ -s "${kubeconfig}" ] || labweb_fail "no kubeconfig ${kubeconfig} (did k8s-bootstrap.sh complete?)"
kc get nodes > /dev/null 2>&1 || labweb_fail "the Kubernetes cluster ${k8s_cluster_name} does not answer"

#
# Where the labweb image comes from: Harbor if it has it, else upstream (Docker Hub). <name>_<tag>.tar -> <name>:<tag>.
#
image_base="$(basename "${labweb_image_file}" .tar.gz)"; image_base="$(basename "${image_base}" .tar)"
image_name="${image_base%%_*}"; image_tag="${image_base#*_}"
harbor_host="${LABWEB_HARBOR_HOST:-harbor.${avi_subdomain}.${domain}}"
harbor_ca_file="${HARBOR_CA_CERT_PATH:-/home/ubuntu/harbor-ca.crt}"
harbor_image=""
harbor_why=""
if [ "${image_name}" == "${image_base}" ]; then
  harbor_why="labweb_image_file ${labweb_image_file} does not follow <name>_<tag>.tar"
elif [ ! -s "${harbor_ca_file}" ]; then
  harbor_why="no Harbor CA at ${harbor_ca_file} (Harbor not deployed on this gw?)"
else
  # Harbor answers 401 to a plain manifest request even for a public project: a registry client first gets an anonymous
  # token from the token service and sends it as a Bearer. No token endpoint (a plain registry): no header, as before.
  harbor_token=$(curl -s -m 15 --cacert "${harbor_ca_file}" "https://${harbor_host}/service/token?service=harbor-registry&scope=repository:${labweb_harbor_project}/${image_name}:pull" 2> /dev/null | jq -r '.token // empty' 2> /dev/null)
  harbor_code=$(curl -s -m 15 --cacert "${harbor_ca_file}" -o /dev/null -w '%{http_code}' ${harbor_token:+-H "Authorization: Bearer ${harbor_token}"} \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.index.v1+json' \
    "https://${harbor_host}/v2/${labweb_harbor_project}/${image_name}/manifests/${image_tag}")
  if [ "${harbor_code}" == "200" ]; then
    harbor_image="${harbor_host}/${labweb_harbor_project}/${image_name}:${image_tag}"
  else
    harbor_why="${harbor_host}/${labweb_harbor_project}/${image_name}:${image_tag} is not there (HTTP ${harbor_code})"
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
  log_notify "labweb image from Harbor: ${harbor_image}"
else
  log_notify "WARNING: labweb-bootstrap: labweb image NOT from Harbor (${harbor_why}), the nodes will pull ${labweb_upstream_image} from the Internet"
fi


#
# Namespace, Deployment, Service. The image is the Harbor one when the checks above passed, else the upstream one.
#
labweb_image="${harbor_image:-${labweb_upstream_image}}"
kc get namespace "${labweb_namespace}" > /dev/null 2>&1 || kc create namespace "${labweb_namespace}" > /dev/null || labweb_fail "unable to create namespace ${labweb_namespace}"
kc apply -f - > "${k8s_dir}/labweb-apply.log" 2>&1 <<LABWEB_EOF || labweb_fail "creating the Deployment/Service failed (log: ${k8s_dir}/labweb-apply.log)"
apiVersion: apps/v1
kind: Deployment
metadata:
  name: labweb
  namespace: ${labweb_namespace}
  labels:
    app: labweb
spec:
  replicas: ${labweb_replicas}
  selector:
    matchLabels:
      app: labweb
  template:
    metadata:
      labels:
        app: labweb
    spec:
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              app: labweb
      containers:
        - name: labweb
          image: ${labweb_image}
          imagePullPolicy: IfNotPresent
          ports:
            - containerPort: ${labweb_port}
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
          readinessProbe:
            httpGet:
              path: ${labweb_health_path}
              port: ${labweb_port}
            initialDelaySeconds: 3
            periodSeconds: 5
          livenessProbe:
            httpGet:
              path: ${labweb_health_path}
              port: ${labweb_port}
            initialDelaySeconds: 10
            periodSeconds: 10
---
apiVersion: v1
kind: Service
metadata:
  name: labweb
  namespace: ${labweb_namespace}
  labels:
    app: labweb
spec:
  type: NodePort
  selector:
    app: labweb
  ports:
    - name: http
      port: ${labweb_port}
      targetPort: ${labweb_port}
      nodePort: ${labweb_nodeport}
LABWEB_EOF
kc -n "${labweb_namespace}" rollout status deployment/labweb --timeout=300s > /dev/null 2>&1 \
  || labweb_fail "the labweb Deployment is not ready (kubectl --kubeconfig ${kubeconfig} -n ${labweb_namespace} get pods; image ${labweb_image})"

#
# Check: every node answers on the NodePort (kube-proxy forwards to a pod on any node).
#
labweb_urls=""
labweb_bad=""
for node_ip in $(kc get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}'); do
  labweb_code="000"
  for attempt in $(seq 1 12); do
    labweb_code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://${node_ip}:${labweb_nodeport}${labweb_health_path}")
    [ "${labweb_code}" == "200" ] && break
    sleep 5
  done
  if [ "${labweb_code}" == "200" ]; then labweb_urls="${labweb_urls} http://${node_ip}:${labweb_nodeport}${labweb_health_path}"; else labweb_bad="${labweb_bad} ${node_ip}(${labweb_code})"; fi
done
[ -z "${labweb_bad}" ] || labweb_fail "the NodePort ${labweb_nodeport} does not answer 200 on:${labweb_bad}"
log_notify "labweb ready: ${labweb_replicas} replica(s) of ${labweb_image} in ${labweb_namespace}, reachable on${labweb_urls}"
