# Frigate NVR

NVR with AI object detection, running on the RK3588 NPU of the Orange Pi 5 nodes.

- Chart: https://artifacthub.io/packages/helm/alekc/frigate (source: https://gitlab.com/alexander-chernov/helm/frigate)
- Docs: https://docs.frigate.video/
- URL: https://frigate.germanium.cz

## Why this chart

| Chart | State (2026-12) |
|---|---|
| `alekc/frigate` 8.3.4 (**used**) | Current (Frigate 0.18.4), signed, `config` as a YAML object, `extraVolumes`, `affinity`, `envFromSecrets` |
| `blakeblackshear/frigate` (official) | Stale: 7.8.0 from 2025-03, Frigate 0.14.1, go2rtc service maps to the wrong port |
| bjw-s app-template | Works, but everything (shm, devices, PVCs) written by hand |

The alekc chart has no Gateway API support, so routing is a hand-written HTTPRoute in `addons/`
(same as motioneye). Dependabot already covers `charts.alekc.dev` and bumps `image.tag` in `values.yaml`.

## Hardware acceleration: NPU, not Coral

All nodes are Orange Pi 5 (RK3588S) on the Rockchip BSP kernel 5.10, which ships the drivers Frigate needs:

| Device | Purpose |
|---|---|
| `/dev/dri/renderD129` | NPU (6 TOPS): object detection, `rknn` detector |
| `/dev/dri/renderD128`, `/dev/mpp_service` | VPU: H.264/H.265 hardware decode, `preset-rkmpp` |
| `/dev/rga`, `/dev/dma_heap` | 2D scaling/format conversion, DMA buffers |

- The image is the Rockchip build (`0.18.4-rk`).
- The detector is `rknn` with the `frigate-fp16-yolov9-t` model, which is downloaded to `/config/model_cache/rknn_cache` on first start. Inference takes about 25–35 ms per frame. YOLOX nano/tiny models run at 14–18 ms if needed.
- Google Coral is **not used**. Frigate's docs no longer recommend it for new installs, and the RK3588 NPU is comparable. Also, the Orange Pi 5 M.2 slot (M-key) holds the NVMe boot disk.
- The devices are mounted with `hostPath` and the container is `privileged`. There is no device plugin in the cluster.

### Node pinning

Frigate needs RKNPU driver **v0.9.2 or newer** (`sudo cat /sys/kernel/debug/rknpu/version`):

| Node | RKNPU | Frigate |
|---|---|---|
| orange1 | v0.8.5 | excluded (also control plane, 8 GB) |
| orange2 | v0.9.2 | allowed |
| orange3 | v0.9.2 | preferred (orange2's memory requests are ~75 %) |

## Sizing

- `/dev/shm` is 256Mi. That's about 15 MB per camera at a 640x360 detect resolution, or about 40 MB at 1280x720, plus about 50 MB for logs. The formula is in the [docs](https://docs.frigate.video/frigate/installation#calculating-required-shm-size).
- `/tmp` (including `/tmp/cache`, where recording segments are written before they're moved to `/media`) is a 1Gi memory tmpfs. Never put it on NFS.
- Both of these count toward the 3Gi memory limit.
- Per camera: use the **substream** (low resolution, 5 fps) with role `detect`, and the main stream with role `record`. Recording is a stream copy with no re-encode, so it costs almost no CPU.

## Storage

Both PVCs use `nfs-atlas` (NAS atlas):

- `frigate-config` (2Gi): `frigate.db` (SQLite) and the model cache. `config.yml` is copied from the ConfigMap at
  every start (`ephemeralWritableConfigYaml`), so changes made in the UI don't survive a restart. Change `values.yaml` instead.
- `frigate-media` (100Gi, expandable): recordings, clips and snapshots. Only footage around alerts and detections is
  kept (no continuous or motion-only recording): 14 days, snapshots 14 days. Not included in the nightly backup.

Frigate runs as root (like home-assistant). **After the first sync**, new PVC folders inherit the UGOS
`ug.archive_bit` flag of the share root. Clear it on atlas for both folders:

```sh
ssh atlas
ls /volume1/nfs | grep frigate      # surveilance-frigate-config-pvc-..., surveilance-frigate-media-pvc-...
sudo python3 /root/acl-pilot/unflag.py /volume1/nfs/<folder>
```

## Networking

Traffic comes through the Cloudflare Tunnel, the same way as motioneye and home-assistant (see `apps/motioneye/readme.md`):
`addons/httproute-https.yaml` attaches to `traefik/traefik-gateway-tls-tunnel` and is flagged
`cloudflare-proxied`, so external-dns creates `frigate.germanium.cz` as a proxied CNAME to the tunnel.

- The backend is port **8971**, Frigate's authenticated UI and API. Frigate's own TLS is off (`tls.enabled: false`),
  because TLS ends at Traefik.
- Port 5000 (no authentication) is never routed.
- RTSP restream (8554) and WebRTC (8555) are only on the ClusterIP Service. Live view in the browser works over the
  UI (MSE/jsmpeg over websocket). WebRTC from outside would need a MetalLB LoadBalancer on 8555 TCP/UDP.

## First login

On first start, Frigate creates the `admin` user and prints the password in the log:

```sh
kubectl -n surveilance logs deploy/frigate | grep -i -A2 password
```

To reset it, set `config.auth.reset_admin_password: true`, sync, read the new password from the log, then set it back to false.

## Detection

`detect.enabled: true` is set globally. It's off by default in Frigate, and without it there is no motion data, no tracked
objects, no review items and no snapshots. Recording retention in `motion` mode also depends on it.

How a detect frame is processed, on the substream at 5 fps:

1. **Decode:** the VPU decodes the stream (`preset-rkmpp`).
2. **Motion (CPU, cheap):** Frigate compares consecutive downscaled frames. Motion masks exclude areas that always move,
   like the camera timestamp, trees and the road.
3. **Objects (NPU, only where there is motion):** the motion region is scaled to 320x320 and run through YOLOv9 (about 10 ms per
   inference on RK3588). Only `objects.track` labels count. An object is confirmed when its median score is above `threshold`
   (0.7), and tracked until it leaves. Objects that stop moving (parked cars) are marked stationary and not re-detected.

Review items:

| Review | Labels | Retention |
|---|---|---|
| Alerts | `person` | 14 days |
| Detections | `car`, `dog`, `cat` | 14 days |

Cars are detections, not alerts, because cars are parked at both cameras all the time.

Each camera also has a car-only **object filter mask** (`cameras.<cam>.objects.filters.car.mask`) over the
spots where our cars park. Frigate drops a car whose bounding-box bottom centre lies inside the mask, so parked cars
create no detections. Cars elsewhere in the frame, and all other labels (people), are still detected. Don't use a
*motion* mask for this: it would also stop people walking around the cars from being detected.

Both cameras have a **motion mask** (`cameras.<cam>.motion.mask`) over the timestamp overlay, so its ticking seconds don't
count as motion.

Mask coordinates are relative (0–1). Frigate 0.18 checks for old pixel coordinates by comparing strings against `"1.0"`,
so write 1 as `1.0`, never `1.000` (that puts Frigate into safe mode with `invalid literal for int()`).

To do in the UI (*Settings → Masks/Zones*), then copy the generated YAML into `values.yaml`:

- a motion mask over the road behind the gate (`brana`), if passing cars trigger too much detection
- zones (e.g. driveway, door) if alerts should come only from parts of the image

## Cameras

The same 2 cameras as motioneye. motioneye has them as 4 entries, one per stream:

| Frigate camera | IP | `record` stream | `detect` stream |
|---|---|---|---|
| `brana` | 172.31.2.100 | `/11`: H.264 1920x1080 | `/12`: H.264 640x352 |
| `vchod` | 172.31.2.101 | `stream=0`: H.264 1920x1080 @25 | `stream=1`: H.264 704x576 @10 |

- The RTSP URLs are in `addons/frigate-cameras-sealedsecret.yaml` as `FRIGATE_<CAM>_MAIN` / `FRIGATE_<CAM>_SUB` and are passed in
  through `envFromSecrets`. This repo is public, so camera IPs and credentials stay out of `values.yaml`.
- `go2rtc.streams` reads the URLs. Frigate's `detect` and `record` inputs and the live view all use the local restream
  (`rtsp://127.0.0.1:8554/<stream>`, `preset-rtsp-restream`), so each camera stream gets only one connection from Frigate.
- The audio is G.711 (`pcm_alaw`), which MP4 can't hold, so recordings use `preset-record-generic-audio-aac`. The video is not re-encoded.
- `vchod`'s substream (704x576) is anamorphic: a 16:9 picture squeezed into 4:3. `detect` scales it back to 16:9
  (1024x576), because the UI's camera tiles take their aspect ratio from the detect size. Setting the substream to 5 fps in the
  camera's web UI would save decoding (Frigate drops the extra frames anyway).
- `vchod` currently uses `admin` with an empty password. Set a password on both cameras, then reseal the secret.

### Changing camera URLs or adding a camera

kubeseal (matching the controller, currently v0.23.1) and cluster access are needed. Env var names must start with `FRIGATE_`.
Sealing replaces the whole secret, so pass **all** keys every time:

```sh
kubectl create secret generic frigate-cameras -n surveilance \
  --from-literal=FRIGATE_BRANA_MAIN='rtsp://<user>:<pass>@172.31.2.100:554/11' \
  --from-literal=FRIGATE_BRANA_SUB='rtsp://<user>:<pass>@172.31.2.100:554/12' \
  --from-literal=FRIGATE_VCHOD_MAIN='rtsp://172.31.2.101:554/user=admin&password=<pass>&channel=1&stream=0.sdp?real_stream' \
  --from-literal=FRIGATE_VCHOD_SUB='rtsp://172.31.2.101:554/user=admin&password=<pass>&channel=1&stream=1.sdp?real_stream' \
  --dry-run=client -o yaml | kubeseal --format=yaml > addons/frigate-cameras-sealedsecret.yaml
```

Pods only read env vars at start, so after Argo CD syncs the new secret, restart:
`kubectl -n surveilance rollout restart deploy/frigate`.

For a new camera, also add its `go2rtc.streams` entries and a `cameras.<name>` block in `values.yaml` (copy `brana`), and
commit the secret and values together.

motioneye's motion masks can't be imported. Redraw masks and zones in the UI (*Settings → Masks/Zones*) and copy the generated
config back into `values.yaml`, because UI changes are lost on restart.

## Home Assistant

Frigate publishes events, stats and camera switches over MQTT to the cluster's Mosquitto broker
(`apps/mosquitto`), as user `frigate`. The password comes from `addons/frigate-mqtt-sealedsecret.yaml`
(`FRIGATE_MQTT_PASSWORD`, substituted into `config.mqtt.password`). See `apps/mosquitto/readme.md` to rotate it.

In Home Assistant (a container install, so there are no add-ons; the Frigate integration comes from HACS):

1. MQTT integration pointed at the same broker, as user `homeassistant` (see `apps/mosquitto/readme.md`).
2. HACS, then the **Frigate** integration from HACS, then restart Home Assistant.
3. *Add integration → Frigate*, URL `http://frigate.surveilance.svc.cluster.local:5000`, with no username or password.
   Port 5000 has no auth, but it is only reachable inside the cluster. Live view uses the RTSP restream at
   `frigate.surveilance.svc.cluster.local:8554`, which is also on the ClusterIP Service.

## Verification

- `kubectl -n surveilance get pod -l app.kubernetes.io/name=frigate -o wide`: the pod should be on orange3 or orange2.
- The log should show the `rknn` detector loaded with no errors on `/dev/dri` or `/dev/rga`.
- *System* page in the UI: detector inference speed (about 30 ms), and ffmpeg CPU kept low by `preset-rkmpp`.
- NPU load on the node: `sudo cat /sys/kernel/debug/rknpu/load`.

## Follow-ups

- Upgrade orange1's RKNPU driver (v0.8.5), then allow it in the node affinity.
- Replace `privileged` with a device plugin (e.g. squat/generic-device-plugin advertising the RK devices).
