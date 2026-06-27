#!/bin/bash
# SROS2 / DDS-Security keystore generator (SEC B6 part 2).
#
# Builds the keystore + per-node identity certs + signed access-control
# permissions for the drone-control ROS 2 graph, then moves the CA private keys
# OFFLINE (the runtime container only needs the enclave identity + CA certs).
# Run with the live ROS graph up (generate_policy introspects it).
#
# Usage (inside the drone-control container, or any box with ros-humble + the
# live graph reachable):
#   source /opt/ros/humble/setup.bash
#   bash mk_sros2_keystore.sh
# Then on the host: the keystore is left at $KS_RUNTIME (mount it ro into
# drone-control) and the CA keys at $CA_OFFLINE (NEVER mounted; for re-signing).
#
# Result wired via ros2/docker-compose.yml:
#   ROS_SECURITY_ENABLE=true, ROS_SECURITY_STRATEGY=Enforce,
#   ROS_SECURITY_KEYSTORE=<runtime keystore>, ROS_SECURITY_ENCLAVE_OVERRIDE=/
# Rollback: ROS_SECURITY_ENABLE=false (plaintext loopback DDS).
set -euo pipefail
WORK=${WORK:-/tmp/sros2_gen}
KS=$WORK/keystore
rm -rf "$WORK"; mkdir -p "$WORK"

ros2 security create_keystore "$KS"
# Capture every topic/service the live graph actually uses → least-privilege policy.
ros2 security generate_policy "$WORK/policy.xml"
# Identity certs + signed permissions + governance (data+metadata ENCRYPT, RTPS SIGN,
# discovery protection) for every enclave in the policy.
ros2 security generate_artifacts -k "$KS" -p "$WORK/policy.xml"

echo "[sros2] keystore built at $KS"
echo "[sros2] governance protections:"
grep -oE "<(rtps_protection_kind|metadata_protection_kind|data_protection_kind|enable_discovery_protection)>[^<]+" \
    "$KS/enclaves/governance.xml" 2>/dev/null | sed 's/^/    /'
echo "[sros2] NEXT (on host, as root):"
echo "    cp -r $KS /etc/drone/sros2/keystore   # runtime copy (mounted ro)"
echo "    mkdir -p /etc/drone/sros2-ca-offline"
echo "    mv /etc/drone/sros2/keystore/private /etc/drone/sros2-ca-offline/  # CA keys OFFLINE"
echo "    chmod -R go-rwx /etc/drone/sros2 /etc/drone/sros2-ca-offline"
