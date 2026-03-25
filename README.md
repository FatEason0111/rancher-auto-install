# Rancher Automated Installation on SLE Micro 6.2

A reusable automation repository for deploying **Rancher** on **SLE Micro 6.2** with a **single-node K3s** architecture.

This project is intended for clean, repeatable lab and PoC installation workflows, with an emphasis on:

- no edition-specific branding in code or defaults
- no hard-coded regional mirror dependency
- no embedded credentials or sensitive values
- configurable install endpoints and registry behavior
- TLS-protected Rancher ingress

---

## Scope

### Supported topology

- Operating system: **SLE Micro 6.2**
- Kubernetes distribution: **K3s**
- Rancher deployment: **latest chart by default**, or pinned chart version when configured
- Topology: **single node**
- TLS mode: **bring your own certificate**
- CA mode: **optional private CA**

### Typical use cases

- internal demo environments
- engineering validation labs
- customer PoC environments
- repeatable rebuild of a clean Rancher test platform

---

## Design principles

This version intentionally avoids exposing or hard-coding:

- `Prime`-specific naming
- `cn`-specific endpoints
- real usernames or passwords
- fixed chart versions unless you choose to pin them

Instead, install sources and runtime behavior are controlled through `config.env`.

---

## Repository structure

```text
.
├── config.env
├── config.env.example
├── install-rancher-slem62.sh
├── .gitignore
└── README.md
```

---

## Prerequisites

Before running the installer, confirm the following:

- the host is running **SLE Micro 6.2**
- the host has network access to the configured install endpoints
- the Rancher FQDN resolves to the target node IP
- you can run the script as `root`
- you understand that `transactional-update` changes on SLE Micro may require a reboot

Example local resolution entry:

```bash
192.168.202.141  rancher.lab.local
```

---

## Configuration model

All runtime parameters are defined in `config.env`.

Key variables include:

- Rancher hostname and node IP
- optional Rancher chart version pinning
- K3s version pinning or latest behavior
- K3s install script URL
- Helm install script URL
- Rancher Helm repository URL
- optional custom registry authentication
- optional `system-default-registry`
- TLS subject and SAN configuration
- kubectl convenience settings
- validation timeout

### Security guidance

This repository intentionally ships with placeholder values only.

Do not commit any of the following into a public repository:

- real bootstrap passwords
- registry usernames or passwords
- customer hostnames and IP addresses
- enterprise mirror endpoints that should remain private

---

## Execution flow

### Step 1: edit configuration

```bash
vi config.env
```

### Step 2: initialize the OS

```bash
sudo ./install-rancher-slem62.sh init-os
sudo reboot
```

### Step 3: continue after reboot

```bash
sudo ./install-rancher-slem62.sh gen-certs
sudo ./install-rancher-slem62.sh install-k3s
sudo ./install-rancher-slem62.sh install-helm
sudo ./install-rancher-slem62.sh install-rancher
sudo ./install-rancher-slem62.sh verify
```

---

## Phase description

### `init-os`

Prepares the SLE Micro host.

### `gen-certs`

Generates a local CA and Rancher ingress certificate.

### `install-k3s`

Installs K3s using a configurable install endpoint and optional version pin.

### `install-helm`

Installs Helm using a configurable install endpoint and optional version pin.

### `install-rancher`

Installs Rancher from a configurable Helm repository.

By default, the script installs the latest chart available in the configured repository unless a specific chart version is set.

### `verify`

Prints node, pod, ingress, Helm, and certificate validation output.

---

## Source customization

The script no longer hard-codes region-specific endpoints.

Examples of customizable source variables include:

- `K3S_INSTALL_SCRIPT_URL`
- `K3S_INSTALL_MIRROR`
- `HELM_INSTALL_SCRIPT_URL`
- `HELM_INSTALL_MIRROR`
- `RANCHER_HELM_REPO_NAME`
- `RANCHER_HELM_REPO_URL`

This allows the same automation to be reused across:

- direct internet environments
- mirror-based environments
- internal proxy environments
- alternate chart delivery strategies

---

## TLS model

The deployment uses Rancher ingress with a Kubernetes TLS secret.

Secrets used:

- `tls-rancher-ingress`
- `tls-ca` when private CA is enabled

Helm settings used:

- `ingress.tls.source=secret`
- `privateCA=true` when enabled

---

## Example validation commands

```bash
kubectl get nodes -o wide
kubectl get pods -A
kubectl -n cattle-system get ingress rancher
helm -n cattle-system ls
openssl x509 -in /opt/certs/tls.crt -text -noout | sed -n '/Subject Alternative Name/,+1p'
```

---

## Notes

- `config.env` and `config.env.example` are deliberately sanitized.
- The default behavior is oriented toward a stable online install path.
- If you later introduce Harbor or a private mirror, validate `system-default-registry` and registry rewrite behavior separately.

---

## Disclaimer

This repository is intended as an installation accelerator for lab and PoC scenarios. Review and adapt it before using it in any controlled or production environment.
