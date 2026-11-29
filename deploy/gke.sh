#!/usr/bin/env bash
# Usage: bash deploy/gke.sh [image|deploy|all]
# Uses imperative commands only: no Kubernetes YAML files or service account keys.
set -euo pipefail
trap 'echo "GKE deployment failed at line $LINENO. Inspect the error before retrying." >&2' ERR

PROJECT_ID=${PROJECT_ID:-cs-528-508021}
REGION=${REGION:-us-central1}
ZONE=${ZONE:-us-central1-a}
BUCKET_NAME=${BUCKET_NAME:-cs528hw2}
OBJECT_PREFIX=${OBJECT_PREFIX:-pages}
TOPIC_ID=${TOPIC_ID:-forbidden-requests}
REPOSITORY=${REPOSITORY:-cs528-images}
CLUSTER=${CLUSTER:-cs528-gke}
NAMESPACE=cs528
APP=cs528-web
KSA=web-server
NODE_SA_ID=cs528-gke-node
WEB_SA_ID=cs528-gke-web
NODE_SA="${NODE_SA_ID}@${PROJECT_ID}.iam.gserviceaccount.com"
WEB_SA="${WEB_SA_ID}@${PROJECT_ID}.iam.gserviceaccount.com"
REGISTRY="${REGION}-docker.pkg.dev"
IMAGE_TAG=${IMAGE_TAG:-v1}
IMAGE="${REGISTRY}/${PROJECT_ID}/${REPOSITORY}/web:${IMAGE_TAG}"
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

fail() { echo "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || fail "Required command not found: $1"; }
gc() { gcloud --project="$PROJECT_ID" "$@"; }
# Pin the context so another terminal cannot redirect these operations.
kc() { kubectl --context="gke_${PROJECT_ID}_${ZONE}_${CLUSTER}" "$@"; }
kn() { kc --namespace="$NAMESPACE" "$@"; }

ensure_service_account() {
    local id=$1 email=$2 existing
    existing=$(gc iam service-accounts list --filter="email=$email" --format='value(email)')
    if [[ -z "$existing" ]]; then
        gc iam service-accounts create "$id" --display-name="$id"
    fi
}

build_image() {
    need docker
    docker info >/dev/null
    gc services enable artifactregistry.googleapis.com
    local existing
    existing=$(gc artifacts repositories list --location="$REGION" \
        --filter="name:$REPOSITORY" --format='value(name.basename())')
    if [[ "$existing" != "$REPOSITORY" ]]; then
        [[ -z "$existing" ]] || fail "Repository search is ambiguous: $existing"
        gc artifacts repositories create "$REPOSITORY" \
            --location="$REGION" --repository-format=docker
    fi
    [[ $(gc artifacts repositories describe "$REPOSITORY" \
        --location="$REGION" --format='value(format)') == DOCKER ]] \
        || fail 'Existing repository is not a Docker repository.'
    gcloud auth configure-docker "$REGISTRY" --quiet
    docker build --platform=linux/amd64 \
        -f "$ROOT/service1/Dockerfile" -t "$IMAGE" "$ROOT"
    docker push "$IMAGE"
    echo "Image uploaded: $IMAGE"
}

deploy_app() {
    need kubectl
    need gke-gcloud-auth-plugin
    gc services enable container.googleapis.com compute.googleapis.com \
        iam.googleapis.com iamcredentials.googleapis.com \
        logging.googleapis.com monitoring.googleapis.com \
        storage.googleapis.com pubsub.googleapis.com artifactregistry.googleapis.com

    # Resolve the uploaded tag to an immutable digest before creating resources.
    local digest deployed_image existing node_identity workload_pool metadata_mode
    digest=$(gc artifacts docker images describe "$IMAGE" \
        --format='value(image_summary.digest)')
    [[ "$digest" == sha256:* ]] || fail 'Image digest missing; run the image stage first.'
    deployed_image="${REGISTRY}/${PROJECT_ID}/${REPOSITORY}/web@${digest}"
    gc storage buckets describe "gs://$BUCKET_NAME" --format='value(name)'
    gc pubsub topics describe "$TOPIC_ID" --format='value(name)'

    ensure_service_account "$NODE_SA_ID" "$NODE_SA"
    ensure_service_account "$WEB_SA_ID" "$WEB_SA"
    gc projects add-iam-policy-binding "$PROJECT_ID" \
        --member="serviceAccount:$NODE_SA" \
        --role=roles/container.defaultNodeServiceAccount --condition=None --quiet >/dev/null
    gc artifacts repositories add-iam-policy-binding "$REPOSITORY" \
        --location="$REGION" --member="serviceAccount:$NODE_SA" \
        --role=roles/artifactregistry.reader --condition=None --quiet >/dev/null
    gc storage buckets add-iam-policy-binding "gs://$BUCKET_NAME" \
        --member="serviceAccount:$WEB_SA" --role=roles/storage.objectViewer \
        --condition=None --quiet >/dev/null
    gc pubsub topics add-iam-policy-binding "$TOPIC_ID" \
        --member="serviceAccount:$WEB_SA" --role=roles/pubsub.publisher \
        --quiet >/dev/null

    existing=$(gc container clusters list --zone="$ZONE" \
        --filter="name=$CLUSTER" --format='value(name)')
    if [[ -z "$existing" ]]; then
        gc container clusters create "$CLUSTER" --zone="$ZONE" \
            --num-nodes=1 --machine-type=e2-standard-2 \
            --disk-type=pd-standard --disk-size=30 \
            --service-account="$NODE_SA" --scopes=cloud-platform \
            --workload-pool="${PROJECT_ID}.svc.id.goog" \
            --workload-metadata=GKE_METADATA --release-channel=regular \
            --logging=SYSTEM,WORKLOAD --monitoring=SYSTEM \
            --enable-ip-alias
    fi
    workload_pool=$(gc container clusters describe "$CLUSTER" --zone="$ZONE" \
        --format='value(workloadIdentityConfig.workloadPool)')
    node_identity=$(gc container node-pools describe default-pool \
        --cluster="$CLUSTER" --zone="$ZONE" --format='value(config.serviceAccount)')
    metadata_mode=$(gc container node-pools describe default-pool \
        --cluster="$CLUSTER" --zone="$ZONE" \
        --format='value(config.workloadMetadataConfig.mode)')
    [[ "$workload_pool" == "${PROJECT_ID}.svc.id.goog" \
        && "$node_identity" == "$NODE_SA" && "$metadata_mode" == GKE_METADATA ]] \
        || fail 'Existing cluster identity configuration does not match this script.'

    gc container clusters get-credentials "$CLUSTER" --zone="$ZONE"
    existing=$(kc get namespace "$NAMESPACE" --ignore-not-found -o name)
    [[ -n "$existing" ]] || kc create namespace "$NAMESPACE"
    existing=$(kn get serviceaccount "$KSA" --ignore-not-found -o name)
    [[ -n "$existing" ]] || kn create serviceaccount "$KSA"
    gc iam service-accounts add-iam-policy-binding "$WEB_SA" \
        --role=roles/iam.workloadIdentityUser \
        --member="serviceAccount:${PROJECT_ID}.svc.id.goog[${NAMESPACE}/${KSA}]" \
        --condition=None --quiet >/dev/null
    kn annotate serviceaccount "$KSA" \
        "iam.gke.io/gcp-service-account=$WEB_SA" --overwrite

    # Create at zero replicas so the initial Pod starts with its identity configured.
    existing=$(kn get deployment "$APP" --ignore-not-found -o name)
    if [[ -z "$existing" ]]; then
        kn create deployment "$APP" --image="$deployed_image" --port=8080 --replicas=0
    fi
    kn set serviceaccount "deployment/$APP" "$KSA"
    kn set env "deployment/$APP" \
        GOOGLE_CLOUD_PROJECT="$PROJECT_ID" BUCKET_NAME="$BUCKET_NAME" \
        OBJECT_PREFIX="$OBJECT_PREFIX" PUBSUB_TOPIC="projects/$PROJECT_ID/topics/$TOPIC_ID" \
        CLOUD_LOGGING_ENABLED=false
    # GKE collects JSON stdout; direct Logging API writes are unnecessary here.
    kn set resources "deployment/$APP" \
        --requests=cpu=250m,memory=256Mi --limits=cpu=1,memory=512Mi
    kn set image "deployment/$APP" "*=$deployed_image"
    # TCP readiness: GET / is a validation error, not a health endpoint.
    kn patch deployment "$APP" --type=strategic -p \
        '{"spec":{"template":{"spec":{"containers":[{"name":"web","readinessProbe":{"tcpSocket":{"port":8080},"initialDelaySeconds":5,"periodSeconds":5}}]}}}}'
    kn scale "deployment/$APP" --replicas=1
    kn rollout status "deployment/$APP" --timeout=600s

    existing=$(kn get service "$APP" --ignore-not-found -o name)
    if [[ -z "$existing" ]]; then
        kn expose deployment "$APP" --type=LoadBalancer --port=80 --target-port=8080
    fi
    kn wait "service/$APP" --for=jsonpath='{.status.loadBalancer.ingress}' --timeout=600s
    kn get deployments,pods,services -o wide
    local external_ip
    external_ip=$(kn get service "$APP" -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
    echo "Deployment ready. File access and Pub/Sub delivery still require verification."
    echo "Test URL: http://${external_ip}/8069.html"
}

case "${1:-all}" in
    image|deploy|all) stage=${1:-all} ;;
    *) fail 'Usage: bash deploy/gke.sh [image|deploy|all]' ;;
esac
need gcloud
[[ "$stage" == deploy ]] || build_image
[[ "$stage" == image ]] || deploy_app
