# CS528 HW4 and Multi-Zone Failover

## 1. Overview

Building on HW4, this project runs two Python Flask web servers in different Google Cloud zones behind a regional external passthrough Network Load Balancer. Both servers retrieve Cloud Storage files through HTTP GET/POST requests and publish banned-country events to a Pub/Sub subscriber on a separate VM. Each response includes an `X-Server-Zone` header. A Python client records requests and backend zones to measure traffic distribution, failover, and recovery. The original HW4 stress-testing tools are also retained.

Homework 9 adds a containerized Web server deployed on GKE using command-line configuration. It verifies HTTP 404/501 responses and Cloud Logging, and runs the provided client on an Ubuntu VM to request Cloud Storage files. Banned-country requests are delivered through Pub/Sub to the existing monitoring application on a separate VM.

## 2. File Structure

```mermaid
flowchart LR
    root[CS528-HW4] --> readme[README.md]
    root --> deployscript[deploy.sh]
    root --> service1[service1/]
    service1 --> server[server.py]
    service1 --> requirements1[requirements.txt]
    service1 --> dockerfile[Dockerfile: HW9 Web image]
    root --> dockerignore[.dockerignore]
    root --> service2[service2/]
    service2 --> subscriber[subscriber.py]
    service2 --> requirements2[requirements.txt]
    root --> deployment[deploy/]
    deployment --> startup[startup.sh]
    deployment --> forbiddenstartup[forbidden-startup.sh]
    deployment --> units[hw4-web.service<br/>hw4-forbidden.service]
    deployment --> validator[validate_resource.py]
    deployment --> loadbalancer[load-balancer.sh]
    deployment --> gke[gke.sh: HW9 image and GKE deployment]
    root --> pythonclient[client/]
    pythonclient --> zoneclient[http_client.py]
    root --> stress[stress/]
    stress --> runner[run_clients.py]
    stress --> monitor[monitor.py]
    stress --> plotting[plot_performance.py]
    stress --> plotdeps[requirements-plot.txt]
    root --> originalclient[http-client: original executable]
    root --> linuxclient[http-client_linux: Linux x86-64 client]
    root --> results[results/]
    results --> baseline[baseline-20261118T031823Z.csv]
    results --> failover[failover-20261118T032612Z.csv]
    results --> gkeclient[gke-client-500.log]
    results --> gkesubscriber[gke-subscriber.log]
    root --> figure[performance.png]
    root --> license[LICENSE]
    root --> ignore[.gitignore]
```

## 3. How to Run and Configure

### Prerequisites and Configuration

Run commands from the repository root. You need Bash, Python 3, the Google Cloud CLI, a billing-enabled project, an existing HW2 bucket containing your files, and an account authorized to provision resources and configure IAM. The bucket must use uniform bucket-level access. If it still uses ACLs, review their usage before explicitly setting `ENABLE_UNIFORM_ACCESS=true` for `deploy.sh`.

The scripts use these defaults:

| Setting | Default | Configuration |
|---|---|---|
| Project | `cs-528-508021` | `PROJECT_ID` in both scripts |
| Region | `us-central1` | `REGION` in both scripts |
| First Web zone | `us-central1-a` | `ZONE` in `deploy.sh`; `ZONE_A` in the LB script |
| Second Web zone | `us-central1-b` | `ZONE_B` in the LB script |
| First Web VM | `web-server-vm` | `SERVER_VM` in `deploy.sh`; `VM_A` in the LB script |
| Second Web VM | `web-server-vm-b` | `VM_B` in the LB script |
| Subscriber VM | `forbidden-service-vm` | `FORBIDDEN_VM` in `deploy.sh` |
| Bucket / prefix | `cs528hw2` / `pages` | `BUCKET_NAME` / `OBJECT_PREFIX` in both scripts |
| Pub/Sub topic | `forbidden-requests` | `TOPIC_ID` in both scripts |
| Subscription | `forbidden-requests-sub` | `SUBSCRIPTION_ID` in `deploy.sh` |
| VPC / Web tag | `default` / `hw4-web-server` | `NETWORK` / `WEB_TAG` in both scripts |
| Web machine type | `f1-micro` | `SERVER_MACHINE_TYPE` in `deploy.sh`; `MACHINE_TYPE` in the LB script |
| Service and frontend port | `8080` | Set in the service unit and LB script |

Keep shared settings consistent across both scripts. The first script requires an auto-mode VPC. It configures the Web service account, bucket access, Pub/Sub permissions, and Cloud Logging. Its default firewall rule permits TCP 8080 from `0.0.0.0/0` to tagged Web VMs; if you restrict it, allow both your client and GCP health-check traffic.

### Deploy the VMs and Load Balancer

For initial provisioning:

```bash
gcloud auth login
PROJECT_ID=cs-528-508021 BUCKET_NAME=cs528hw2 bash deploy.sh
PROJECT_ID=cs-528-508021 BUCKET_NAME=cs528hw2 bash deploy/load-balancer.sh
```

`deploy.sh` creates the first Web VM and the subscriber VM in zone A. `deploy/load-balancer.sh` adds the second Web VM in zone B, one unmanaged instance group per Web VM, a regional backend service, a static load-balancer IP, and a TCP 8080 forwarding rule. The subscriber is not a load-balancer backend. Startup scripts install dependencies and start services through systemd.

The LB script is for initial provisioning and stops if its named resources already exist. **Do not rerun it on the already configured experiment.** If a command fails partway through, completed resources remain; inspect the error before completing the remaining steps.

The load balancer uses TCP health checks on port 8080, a two-second interval, a one-second timeout, and healthy/unhealthy thresholds of two consecutive checks. Session affinity is `NONE`. TCP checks verify port availability; a real file request is still needed to verify GCS access.

The original deployment reuses existing VMs without updating code or restarting them by default. To update the original Web and subscriber VMs after experiments have stopped:

```bash
PROJECT_ID=cs-528-508021 UPDATE_EXISTING=true bash deploy.sh
```

This stops/starts those two VMs and does not update `web-server-vm-b`. The second Web VM must receive corresponding code updates separately before collecting comparable results.

### Verify Deployment

Wait for dependency installation and service startup. Inspect Web startup logs if needed (replace the VM name and zone to inspect the other instances):

```bash
gcloud compute ssh web-server-vm \
  --project=cs-528-508021 --zone=us-central1-a \
  --command='sudo systemctl is-active hw4-web; sudo journalctl -u google-startup-scripts -n 20 --no-pager'

gcloud compute ssh forbidden-service-vm \
  --project=cs-528-508021 --zone=us-central1-a \
  --command='sudo systemctl is-active hw4-forbidden; sudo journalctl -u hw4-forbidden -n 20 --no-pager'

gcloud compute backend-services get-health hw5-web-backend \
  --project=cs-528-508021 --region=us-central1

LB_IP=$(gcloud compute addresses describe hw5-lb-ip \
  --project=cs-528-508021 --region=us-central1 --format='value(address)')

curl --max-time 10 -sS -D - -o /dev/null "http://${LB_IP}:8080/8069.html"

curl --max-time 10 -sS -D - -o /dev/null "http://${LB_IP}:8080/" \
  -H 'Content-Type: application/json' -d '{"filename":"8069.html"}'
```

Both backends should report `HEALTHY`; GET and POST should return HTTP 200 and `X-Server-Zone: us-central1-a` or `us-central1-b`. Replace `8069.html` with an existing filename if necessary. Filenames are relative to `gs://cs528hw2/pages/` by default. `GET /` without a filename returns HTTP 400, so it is not an HTTP 200 health endpoint.

### Run the Client and Collect a Baseline

The new client uses only Python's standard library. Run it in the same terminal where `LB_IP` was set:

```bash
BASELINE_CSV="results/baseline-$(date -u +%Y%m%dT%H%M%SZ).csv"
python3 client/http_client.py \
  -d "$LB_IP" -p 8080 --filename 8069.html \
  -n 180 --output "$BASELINE_CSV"
```

Requests normally start one second apart, each using a fresh connection, with no automatic retries or redirects. Slow requests can reduce the rate. The default socket timeout is two seconds. Every result is printed and flushed to CSV; existing output files are never overwritten.

| Option | Purpose |
|---|---|
| `--method POST` | Send JSON containing the filename instead of GET |
| `--country Iran` | Add `X-country`; this example tests the expected denial and Pub/Sub event |
| `-i 999 -r 42` | Instead of `--filename`, select random files from `0.html` through `999.html` with seed 42 |
| `--interval 1 -t 2` | Request interval and socket timeout in seconds |
| `-n 0` | Continue until Ctrl+C |
| `-b none -w none` | Defaults appropriate for this server, which already supplies the GCS bucket/prefix |

CSV columns are `request_id,timestamp,completed_at,method,path,status_code,zone,latency_ms,error`. Timestamps use UTC; latency includes downloading the response body. A failure before receiving headers leaves status and zone empty. Count successful requests with known zones for the baseline ratio, and report errors separately.

### Run the Web Server Locally

```bash
python3 -m venv .venv
source .venv/bin/activate
python -m pip install -r service1/requirements.txt
gcloud auth application-default login

export GOOGLE_CLOUD_PROJECT=cs-528-508021
export BUCKET_NAME=cs528hw2
export OBJECT_PREFIX=pages
export PUBSUB_TOPIC=projects/cs-528-508021/topics/forbidden-requests
export HW4_INSTANCE_ZONE=local-test
python3 service1/server.py
```

The server listens on `http://localhost:8080`. The local ADC identity needs permission to read bucket objects and publish banned-country notifications. Cloud Logging is enabled by the VM startup script; local execution defaults to console output. On GCP, the startup script obtains the actual zone from metadata. Locally, `local-test` is a test label; omitting `HW4_INSTANCE_ZONE` returns `unknown`.

To run the subscriber locally in another terminal with the same virtual environment:

```bash
source .venv/bin/activate
python -m pip install -r service2/requirements.txt
AUTH_MODE=adc PROJECT_ID=cs-528-508021 BUCKET_NAME=cs528hw2 \
  SUBSCRIPTION_ID=forbidden-requests-sub python3 service2/subscriber.py
```

The ADC identity needs subscription-consumption permissions and read/create/delete permissions for `forbidden_requests/log.txt` in the bucket. A local subscriber on the same subscription shares messages with the VM subscriber; run it only when intentionally testing that setup.

### HW9 Start and Run

Reuse the existing bucket, Pub/Sub topic/subscription, and subscriber VM configured above. HW9 uses its own GKE LoadBalancer; the old Web VMs and regional load balancer are not required. Run the following commands from the repository root with Docker Desktop running, `gcloud` authenticated, and `kubectl` installed.

Install the GKE authentication plugin, then build/upload the Linux AMD64 image and deploy it:

```bash
gcloud components install gke-gcloud-auth-plugin
bash deploy/gke.sh image
bash deploy/gke.sh deploy
```

Start the existing subscriber VM for banned-country notifications:

```bash
gcloud compute instances start forbidden-service-vm \
  --project=cs-528-508021 --zone=us-central1-a
```

For the provided Linux client, create an Ubuntu 24.04 VM once (skip creation if `http-client-ubuntu` already exists). The executable requires `GLIBC_2.38`, which the previously tested Debian 12 image does not provide.

```bash
gcloud compute instances create http-client-ubuntu \
  --project=cs-528-508021 --zone=us-central1-a \
  --machine-type=e2-micro \
  --image-family=ubuntu-2404-lts-amd64 --image-project=ubuntu-os-cloud \
  --boot-disk-size=10GB --no-service-account --no-scopes

gcloud compute scp http-client_linux http-client-ubuntu:~/http-client_linux \
  --project=cs-528-508021 --zone=us-central1-a

gcloud compute ssh http-client-ubuntu \
  --project=cs-528-508021 --zone=us-central1-a
```

In the VM's SSH session, replace `<GKE_EXTERNAL_IP>` with the deployment's IP and run:

```bash
GKE_IP='<GKE_EXTERNAL_IP>'
chmod +x ~/http-client_linux
~/http-client_linux -d "$GKE_IP" -p 80 -b none -w none \
  -n 500 -i 11999 -r 42 -t 30 -v > ~/client-500.log 2>&1
```

The bucket contains files `0.html` through `11999.html`. The recorded run produced 474 HTTP 200 responses and 26 expected HTTP 400 banned-country refusals, covering 493 distinct requested files; the subscriber printed 26 matching notifications. Logs are saved locally in `results/gke-client-500.log` and `results/gke-subscriber.log`.

For manual verification, GET `/8069.html` should return 200, GET `/missing-gke-demo-404.html` should return 404, and PUT, DELETE, HEAD, CONNECT, OPTIONS, TRACE, and PATCH should return 501. Sending `X-country: Iran` should return 400 and produce a notification in `sudo journalctl -u hw4-forbidden` on the subscriber VM. In the browser, use the Network panel for 200/404 and a same-origin `fetch("/8069.html", {method: "PUT"})` for 501.

## 4. Stress Test Performance

![CPU, memory, and bandwidth usage with one to four concurrent clients](performance.png)

## 5. AI Disclosure

I used AI for consultant and debugging. Frankly I am really poor in writing .sh and scripts, so it took me a long time to finish and I referenced AI. I also used AI in gernerating the graph (plot_performance.py) file.
