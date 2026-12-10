#!/bin/bash
# © 2026 CubeCoders Limited. All Rights Reserved.
#
# customstart.sh: runs as root in the container before AMP switches to the
# amp user. Creates the Kubernetes ServiceAccount dir, owned by amp, where
# mock-k8s writes token/namespace/ca.crt for the director to read.
# install.sh copies it to <instance>/customstart.sh on every update.
set -e
SA_DIR=/var/run/secrets/kubernetes.io/serviceaccount
mkdir -p "$SA_DIR"
chown -R "${AMPUSERID:-1001}:${AMPGROUPID:-1001}" /var/run/secrets
chmod 0755 "$SA_DIR"
