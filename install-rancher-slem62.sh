#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/config.env"
[[ -f "$CONFIG_FILE" ]] || { echo "Missing config.env" >&2; exit 1; }
# shellcheck disable=SC1090
source "$CONFIG_FILE"

PHASE="${1:-help}"
MARKER_DIR="/var/lib/rancher-auto-installer"
mkdir -p "$MARKER_DIR"

log() { echo "[$(date '+%F %T')] $*"; }
warn() { echo "[$(date '+%F %T')] WARNING: $*"; }
die() { echo "[$(date '+%F %T')] ERROR: $*" >&2; exit 1; }
require_root() { [[ ${EUID:-0} -eq 0 ]] || die "Please run as root"; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

wait_for_rollout() {
  local ns="$1" kindname="$2"
  kubectl -n "$ns" rollout status "$kindname" --timeout="${WAIT_TIMEOUT_SECONDS}s"
}

show_usage() {
  cat <<USAGE
Usage:
  ./install-rancher-slem62.sh init-os
  ./install-rancher-slem62.sh gen-certs
  ./install-rancher-slem62.sh install-k3s
  ./install-rancher-slem62.sh install-helm
  ./install-rancher-slem62.sh install-rancher
  ./install-rancher-slem62.sh verify
  ./install-rancher-slem62.sh all
USAGE
}

write_registries_yaml() {
  mkdir -p /etc/rancher/k3s
  local file="/etc/rancher/k3s/registries.yaml"
  {
    if [[ "${ENABLE_CUSTOM_REGISTRY_AUTH}" == "true" && -n "${CUSTOM_REGISTRY_HOST}" ]]; then
      cat <<YAML
configs:
  "${CUSTOM_REGISTRY_HOST}":
    auth:
      username: "${CUSTOM_REGISTRY_USERNAME}"
      password: "${CUSTOM_REGISTRY_PASSWORD}"
YAML
    else
      echo "# custom registry auth disabled"
    fi

    if [[ -n "${CUSTOM_REGISTRIES_YAML_APPEND}" ]]; then
      printf '\n%s\n' "${CUSTOM_REGISTRIES_YAML_APPEND}"
    fi
  } > "$file"
  chmod 600 "$file"
  log "Wrote $file"
}

write_k3s_config() {
  mkdir -p /etc/rancher/k3s
  local file="/etc/rancher/k3s/config.yaml"
  {
    cat <<YAML
write-kubeconfig-mode: "0644"
token: "${K3S_TOKEN}"
tls-san:
  - ${RANCHER_HOSTNAME}
  - ${NODE_IP}
YAML
    if [[ -n "${TLS_SAN_EXTRA}" ]]; then
      while IFS= read -r line; do
        [[ -n "$line" ]] && echo "  - ${line}"
      done <<< "${TLS_SAN_EXTRA}"
    fi
    if [[ -n "${SYSTEM_DEFAULT_REGISTRY}" ]]; then
      echo "system-default-registry: ${SYSTEM_DEFAULT_REGISTRY}"
    fi
  } > "$file"
  chmod 600 "$file"
  log "Wrote $file"
}

configure_kubectl_env() {
  [[ "${CONFIGURE_KUBECTL_ENV}" == "true" ]] || return 0
  cat > "${KUBECTL_PROFILE_FILE}" <<'PROFILE'
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
alias k=kubectl
PROFILE
  chmod 644 "${KUBECTL_PROFILE_FILE}"
  log "Configured kubectl environment in ${KUBECTL_PROFILE_FILE}"
}

phase_init_os() {
  require_root
  if [[ "${RUN_TRANSACTIONAL_UPDATE}" == "true" ]]; then
    require_cmd transactional-update
    local pkgs=(curl tar bash-completion openssl ca-certificates)
    if [[ "${INSTALL_VIM_SMALL}" == "true" ]]; then
      pkgs+=(vim-small)
    fi
    log "Running transactional-update pkg install: ${pkgs[*]}"
    transactional-update pkg install -y "${pkgs[@]}"
  else
    warn "RUN_TRANSACTIONAL_UPDATE=false, skipping package installation"
  fi

  if [[ "${DISABLE_NM_CLOUD_SETUP}" == "true" ]]; then
    systemctl disable --now nm-cloud-setup.service 2>/dev/null || true
    systemctl disable --now nm-cloud-setup.timer 2>/dev/null || true
    log "Disabled nm-cloud-setup service/timer if present"
  fi

  touch "${MARKER_DIR}/init-os.done"
  log "OS init phase completed. A reboot may be required on SLE Micro before continuing."
}

phase_gen_certs() {
  require_root
  require_cmd openssl
  mkdir -p "${CERT_DIR}"
  cd "${CERT_DIR}"

  if [[ ! -f ca.key || ! -f ca.crt ]]; then
    log "Generating CA key/certificate"
    openssl genrsa -out ca.key 4096
    openssl req -x509 -new -nodes \
      -key ca.key \
      -sha256 \
      -days "${CERT_VALID_DAYS}" \
      -subj "/C=${CERT_COUNTRY}/ST=${CERT_STATE}/L=${CERT_LOCALITY}/O=${CERT_ORG}/OU=${CERT_ORG_UNIT}/CN=${CA_COMMON_NAME}" \
      -out ca.crt
  else
    warn "CA already exists, reusing ${CERT_DIR}/ca.crt"
  fi

  log "Generating server certificate for ${RANCHER_HOSTNAME}"
  openssl genrsa -out tls.key 4096
  cat > csr.conf <<CSR
[req]
default_bits = 4096
prompt = no
default_md = sha256
distinguished_name = dn

[dn]
C=${CERT_COUNTRY}
ST=${CERT_STATE}
L=${CERT_LOCALITY}
O=${CERT_ORG}
OU=${CERT_ORG_UNIT}
CN=${RANCHER_HOSTNAME}
CSR

  openssl req -new -key tls.key -out tls.csr -config csr.conf

  {
    cat <<CONF
[v3_req]
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = ${RANCHER_HOSTNAME}
DNS.2 = rancher
IP.1 = ${NODE_IP}
CONF
    local idx=3
    if [[ -n "${TLS_SAN_EXTRA}" ]]; then
      while IFS= read -r san; do
        [[ -z "$san" ]] && continue
        if [[ "$san" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
          echo "IP.${idx} = ${san}"
        else
          echo "DNS.${idx} = ${san}"
        fi
        idx=$((idx + 1))
      done <<< "${TLS_SAN_EXTRA}"
    fi
  } > cert.conf

  openssl x509 -req \
    -in tls.csr \
    -CA ca.crt \
    -CAkey ca.key \
    -CAcreateserial \
    -out tls.crt \
    -days "${CERT_VALID_DAYS}" \
    -sha256 \
    -extensions v3_req \
    -extfile cert.conf

  openssl verify -CAfile ca.crt tls.crt
  touch "${MARKER_DIR}/gen-certs.done"
  log "Certificates generated under ${CERT_DIR}"
}

phase_install_k3s() {
  require_root
  require_cmd curl
  write_k3s_config
  write_registries_yaml
  configure_kubectl_env

  local -a install_env=()
  [[ -n "${K3S_VERSION}" ]] && install_env+=("INSTALL_K3S_VERSION=${K3S_VERSION}")
  [[ -n "${K3S_INSTALL_MIRROR}" ]] && install_env+=("INSTALL_K3S_MIRROR=${K3S_INSTALL_MIRROR}")

  log "Installing K3s"
  curl -sfL "${K3S_INSTALL_SCRIPT_URL}" | env "${install_env[@]}" sh -

  systemctl enable k3s >/dev/null 2>&1 || true
  systemctl start k3s

  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
  log "Waiting for node to become Ready"
  local start_ts now
  start_ts=$(date +%s)
  until kubectl get nodes >/dev/null 2>&1 && kubectl get nodes | grep -q ' Ready '; do
    now=$(date +%s)
    if (( now - start_ts > WAIT_TIMEOUT_SECONDS )); then
      journalctl -u k3s -n 200 --no-pager || true
      die "Timed out waiting for K3s node Ready"
    fi
    sleep 5
  done
  kubectl get nodes -o wide
  touch "${MARKER_DIR}/install-k3s.done"
  log "K3s installed successfully"
}

phase_install_helm() {
  require_root
  require_cmd curl

  local -a helm_env=()
  local -a helm_args=()
  [[ -n "${HELM_INSTALL_MIRROR}" ]] && helm_env+=("HELM_INSTALL_MIRROR=${HELM_INSTALL_MIRROR}")
  [[ -n "${HELM_VERSION}" ]] && helm_args+=(--version "${HELM_VERSION}")

  log "Installing Helm"
  curl -sfL "${HELM_INSTALL_SCRIPT_URL}" | env "${helm_env[@]}" bash -s -- "${helm_args[@]}"
  helm version
  touch "${MARKER_DIR}/install-helm.done"
}

phase_install_rancher() {
  require_root
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
  kubectl get nodes >/dev/null 2>&1 || die "kubectl cannot access cluster. Run install-k3s first."

  kubectl get ns "${RANCHER_NAMESPACE}" >/dev/null 2>&1 || kubectl create namespace "${RANCHER_NAMESPACE}"

  kubectl -n "${RANCHER_NAMESPACE}" delete secret tls-rancher-ingress >/dev/null 2>&1 || true
  kubectl -n "${RANCHER_NAMESPACE}" create secret tls tls-rancher-ingress \
    --cert="${CERT_DIR}/tls.crt" \
    --key="${CERT_DIR}/tls.key"

  if [[ "${USE_PRIVATE_CA}" == "true" ]]; then
    kubectl -n "${RANCHER_NAMESPACE}" delete secret tls-ca >/dev/null 2>&1 || true
    kubectl -n "${RANCHER_NAMESPACE}" create secret generic tls-ca \
      --from-file=cacerts.pem="${CERT_DIR}/ca.crt"
  fi

  helm repo add "${RANCHER_HELM_REPO_NAME}" "${RANCHER_HELM_REPO_URL}" >/dev/null 2>&1 || true
  helm repo update

  local chart_ref="${RANCHER_HELM_REPO_NAME}/rancher"
  local -a common_args=(
    --namespace "${RANCHER_NAMESPACE}"
    --set hostname="${RANCHER_HOSTNAME}"
    --set ingress.tls.source=secret
    --set bootstrapPassword="${RANCHER_BOOTSTRAP_PASSWORD}"
    --set replicas=1
  )
  [[ "${USE_PRIVATE_CA}" == "true" ]] && common_args+=(--set privateCA=true)
  [[ -n "${RANCHER_CHART_VERSION}" ]] && common_args+=(--version "${RANCHER_CHART_VERSION}")

  if helm -n "${RANCHER_NAMESPACE}" status "${RANCHER_RELEASE_NAME}" >/dev/null 2>&1; then
    helm upgrade "${RANCHER_RELEASE_NAME}" "$chart_ref" "${common_args[@]}"
  else
    helm install "${RANCHER_RELEASE_NAME}" "$chart_ref" "${common_args[@]}"
  fi

  wait_for_rollout "${RANCHER_NAMESPACE}" deploy/rancher
  kubectl -n "${RANCHER_NAMESPACE}" get pods -o wide
  kubectl -n "${RANCHER_NAMESPACE}" get ingress
  touch "${MARKER_DIR}/install-rancher.done"
  log "Rancher installed. Access: https://${RANCHER_HOSTNAME}"
}

phase_verify() {
  require_root
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
  echo "===== Nodes ====="
  kubectl get nodes -o wide
  echo
  echo "===== System Pods ====="
  kubectl get pods -A
  echo
  echo "===== Rancher Ingress ====="
  kubectl -n "${RANCHER_NAMESPACE}" get ingress rancher -o yaml | sed -n '1,120p'
  echo
  echo "===== Helm Values ====="
  helm get values "${RANCHER_RELEASE_NAME}" -n "${RANCHER_NAMESPACE}"
  echo
  echo "===== TLS SAN ====="
  openssl x509 -in "${CERT_DIR}/tls.crt" -text -noout | sed -n '/Subject Alternative Name/,+1p'
  echo
  echo "Open in browser: https://${RANCHER_HOSTNAME}"
  echo "If browser does not trust the certificate, import ${CERT_DIR}/ca.crt to the client trust store."
}

phase_all() {
  phase_init_os
  warn "A reboot may be required after init-os on SLE Micro. Continue with gen-certs, install-k3s, install-helm, install-rancher, and verify after reboot."
}

case "$PHASE" in
  init-os) phase_init_os ;;
  gen-certs) phase_gen_certs ;;
  install-k3s) phase_install_k3s ;;
  install-helm) phase_install_helm ;;
  install-rancher) phase_install_rancher ;;
  verify) phase_verify ;;
  all) phase_all ;;
  help|-h|--help) show_usage ;;
  *) show_usage; exit 1 ;;
esac
