#!/bin/bash
# Run after deploy.sh. Creates the second Web VM and the HW5 load balancer.
# Intended for initial provisioning; existing named resources are not overwritten.
set -euo pipefail
trap 'echo "Setup failed at line $LINENO. Inspect the error; previously created resources are retained." >&2' ERR

PROJECT_ID=${PROJECT_ID:-cs-528-508021}
REGION=${REGION:-us-central1}
ZONE_A=${ZONE_A:-${REGION}-a}
ZONE_B=${ZONE_B:-${REGION}-b}
VM_A=${VM_A:-web-server-vm}
VM_B=${VM_B:-web-server-vm-b}
NETWORK=${NETWORK:-default}
WEB_TAG=${WEB_TAG:-hw4-web-server}
SERVER_SA=${SERVER_SA:-hw4-web-server-sa}
MACHINE_TYPE=${MACHINE_TYPE:-f1-micro}
BUCKET_NAME=${BUCKET_NAME:-cs528hw2}
OBJECT_PREFIX=${OBJECT_PREFIX:-pages}
TOPIC_ID=${TOPIC_ID:-forbidden-requests}

for dependency in gcloud python3; do
    command -v "$dependency" >/dev/null || { echo "Missing: $dependency" >&2; exit 1; }
done
if [ "$ZONE_A" = "$ZONE_B" ] || [[ "$ZONE_A" != "$REGION"-* ]] || [[ "$ZONE_B" != "$REGION"-* ]]; then
    echo "Choose different zones in the same region." >&2
    exit 1
fi
if [ "$VM_A" = "$VM_B" ]; then
    echo "VM_A and VM_B must differ." >&2
    exit 1
fi
for value in "$PROJECT_ID" "$REGION" "$ZONE_A" "$ZONE_B" "$VM_A" "$VM_B" \
    "$NETWORK" "$WEB_TAG" "$SERVER_SA" "$MACHINE_TYPE" "$BUCKET_NAME" "$TOPIC_ID"; do
    [[ "$value" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || { echo "Invalid resource name: $value" >&2; exit 1; }
done
[[ "$OBJECT_PREFIX" =~ ^[a-zA-Z0-9._/-]*$ ]] || { echo "Invalid OBJECT_PREFIX" >&2; exit 1; }

DEPLOY_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$DEPLOY_ROOT"
gcloud compute instances describe "$VM_A" --project="$PROJECT_ID" --zone="$ZONE_A" \
    --format='value(name)'

# Fail before creating anything if this setup already exists or is partial.
assert_absent() {
    local label=$1 found
    shift
    found=$("$@")
    if [ -n "$found" ]; then
        echo "$label already exists. This script is for initial provisioning; do not rerun it on the current experiment." >&2
        exit 1
    fi
}
assert_absent "$VM_B" gcloud compute instances list --project="$PROJECT_ID" \
    --filter="name=$VM_B" --format='value(name)'
for group in hw5-web-a hw5-web-b; do
    assert_absent "$group" gcloud compute instance-groups list --project="$PROJECT_ID" \
        --filter="name=$group" --format='value(name)'
done
assert_absent hw5-web-health gcloud compute health-checks list --project="$PROJECT_ID" \
    --filter='name=hw5-web-health' --format='value(name)'
assert_absent hw5-web-backend gcloud compute backend-services list --project="$PROJECT_ID" \
    --filter='name=hw5-web-backend' --format='value(name)'
assert_absent hw5-lb-ip gcloud compute addresses list --project="$PROJECT_ID" \
    --filter='name=hw5-lb-ip' --format='value(name)'
assert_absent hw5-web-forwarding gcloud compute forwarding-rules list --project="$PROJECT_ID" \
    --filter='name=hw5-web-forwarding' --format='value(name)'

DEPLOY_TMP=$(mktemp -d)
trap 'rm -rf -- "$DEPLOY_TMP"' EXIT
cat > "$DEPLOY_TMP/web.env" <<EOF
BUCKET_NAME=$BUCKET_NAME
OBJECT_PREFIX=$OBJECT_PREFIX
PUBSUB_TOPIC=projects/$PROJECT_ID/topics/$TOPIC_ID
EOF

gcloud compute instances create "$VM_B" \
    --project="$PROJECT_ID" --zone="$ZONE_B" --machine-type="$MACHINE_TYPE" \
    --image-family=debian-12 --image-project=debian-cloud \
    --boot-disk-size=10GB --boot-disk-type=pd-standard \
    --network="$NETWORK" --network-tier=PREMIUM --tags="$WEB_TAG" \
    --service-account="${SERVER_SA}@${PROJECT_ID}.iam.gserviceaccount.com" \
    --scopes=cloud-platform \
    --metadata-from-file="startup-script=deploy/startup.sh,hw4-server-py=service1/server.py,hw4-requirements=service1/requirements.txt,hw4-service-unit=deploy/hw4-web.service,hw4-web-config=$DEPLOY_TMP/web.env"

gcloud compute instance-groups unmanaged create hw5-web-a --project="$PROJECT_ID" --zone="$ZONE_A"
gcloud compute instance-groups unmanaged add-instances hw5-web-a \
    --project="$PROJECT_ID" --zone="$ZONE_A" --instances="$VM_A"
gcloud compute instance-groups unmanaged create hw5-web-b --project="$PROJECT_ID" --zone="$ZONE_B"
gcloud compute instance-groups unmanaged add-instances hw5-web-b \
    --project="$PROJECT_ID" --zone="$ZONE_B" --instances="$VM_B"

gcloud compute health-checks create tcp hw5-web-health \
    --project="$PROJECT_ID" --region="$REGION" --port=8080 \
    --check-interval=2s --timeout=1s --healthy-threshold=2 --unhealthy-threshold=2
gcloud compute backend-services create hw5-web-backend \
    --project="$PROJECT_ID" --region="$REGION" --load-balancing-scheme=EXTERNAL \
    --protocol=TCP --health-checks=hw5-web-health --health-checks-region="$REGION" \
    --session-affinity=NONE
gcloud compute backend-services add-backend hw5-web-backend \
    --project="$PROJECT_ID" --region="$REGION" \
    --instance-group=hw5-web-a --instance-group-zone="$ZONE_A"
gcloud compute backend-services add-backend hw5-web-backend \
    --project="$PROJECT_ID" --region="$REGION" \
    --instance-group=hw5-web-b --instance-group-zone="$ZONE_B"

gcloud compute addresses create hw5-lb-ip \
    --project="$PROJECT_ID" --region="$REGION" --network-tier=PREMIUM
gcloud compute forwarding-rules create hw5-web-forwarding \
    --project="$PROJECT_ID" --region="$REGION" --load-balancing-scheme=EXTERNAL \
    --network-tier=PREMIUM --ip-protocol=TCP --ports=8080 --address=hw5-lb-ip \
    --backend-service=hw5-web-backend --backend-service-region="$REGION"

echo "Provisioning commands completed. Wait for startup and verify both backends are HEALTHY:"
echo "gcloud compute backend-services get-health hw5-web-backend --project=$PROJECT_ID --region=$REGION"
echo "Load balancer IP:"
gcloud compute addresses describe hw5-lb-ip --project="$PROJECT_ID" --region="$REGION" \
    --format='value(address)'
