#!/usr/bin/env bash
# Runs as root inside the Packer build instance (Canonical's arm64 Ubuntu 24.04).
set -euo pipefail

# Refuse an image that the demo could not run on or reach: the app is an arm64
# binary, and SSM is the only way in.
check_image() {
  local arch
  arch="$(uname -m)" || return 1
  if [[ "$arch" != "aarch64" ]]; then
    echo "expected an aarch64 image, got ${arch}" >&2
    return 1
  fi
  if ! snap list amazon-ssm-agent; then
    echo "the amazon-ssm-agent snap is missing" >&2
    return 1
  fi
}

main() {
  : "${BUILD_TIMESTAMP:?BUILD_TIMESTAMP must be set}"

  export DEBIAN_FRONTEND=noninteractive
  local apt_opts=(-y -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

  # Let first-boot cloud-init finish with apt before we use it.
  cloud-init status --wait || true

  apt-get "${apt_opts[@]}" update
  apt-get "${apt_opts[@]}" full-upgrade
  apt-get "${apt_opts[@]}" install curl jq ca-certificates
  # Security baseline: kernel audit logging (auditd) on every host.
  apt-get "${apt_opts[@]}" install auditd
  systemctl enable auditd

  # The app's service user and directories are created by Ansible at deploy time.
  printf '%s\n' "${BUILD_TIMESTAMP}" > /etc/deploy-anywhere-vm-base
  chmod 0644 /etc/deploy-anywhere-vm-base

  apt-get "${apt_opts[@]}" autoremove --purge
  apt-get clean

  # After the last package change, so it checks what the image will hold.
  check_image

  # Generalize: every instance re-runs cloud-init and gets a fresh machine-id
  # and fresh SSH host keys.
  cloud-init clean --logs --seed
  truncate -s 0 /etc/machine-id
  if [ -d /var/lib/dbus ]; then
    ln -sf /etc/machine-id /var/lib/dbus/machine-id
  fi
  rm -f /etc/ssh/ssh_host_*
  sync
}

# Sourcing the file defines the functions only, so the checks can be tested.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main
fi
