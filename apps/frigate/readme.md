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
- `frigate-media` (100Gi, expandable): recordings, clips and snapshots. Retention: motion recordings 7 days,
  alerts/detections 14 days, snapshots 14 days.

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

## Adding a camera

1. Create the secret with the RTSP URLs. Env vars must start with `FRIGATE_`. You need `kubeseal` and access to the cluster:

   ```sh
   kubectl create secret generic frigate-cameras -n surveilance \
     --from-literal=FRIGATE_CAM1_RTSP_MAIN='rtsp://user:pass@<ip>:554/<main-stream-path>' \
     --from-literal=FRIGATE_CAM1_RTSP_SUB='rtsp://user:pass@<ip>:554/<sub-stream-path>' \
     --dry-run=client -o yaml | kubeseal --format=yaml > addons/frigate-cameras-sealedsecret.yaml
   ```

2. In `values.yaml`:
   - uncomment `envFromSecrets: [frigate-cameras]`
   - replace the `cam1` placeholder paths with `"{FRIGATE_CAM1_RTSP_MAIN}"` / `"{FRIGATE_CAM1_RTSP_SUB}"`
   - set `detect.width/height` to the substream resolution
   - set `enabled: true`
3. Commit both files together. The secret and the `envFrom` must arrive in the same sync, otherwise the pod can't start.

Then add motion masks and zones in the UI (*Settings → Masks/Zones*) and copy the generated config back into `values.yaml`,
because UI changes are lost on restart.

## Verification

- `kubectl -n surveilance get pod -l app.kubernetes.io/name=frigate -o wide`: the pod should be on orange3 or orange2.
- The log should show the `rknn` detector loaded with no errors on `/dev/dri` or `/dev/rga`.
- *System* page in the UI: detector inference speed (about 30 ms), and ffmpeg CPU kept low by `preset-rkmpp`.
- NPU load on the node: `sudo cat /sys/kernel/debug/rknpu/load`.

## Follow-ups

- Home Assistant integration needs an MQTT broker (e.g. Mosquitto), then `config.mqtt` and the Frigate HA integration.
- Upgrade orange1's RKNPU driver (v0.8.5), then allow it in the node affinity.
- Replace `privileged` with a device plugin (e.g. squat/generic-device-plugin advertising the RK devices).
- Retire motioneye once Frigate is proven.
