# Mosquitto

MQTT broker for Frigate and Home Assistant. Frigate publishes events, stats and camera state under
`frigate/#`, and the Home Assistant Frigate integration subscribes to them.

| | |
|---|---|
| Namespace | `mosquitto` |
| Address | `mosquitto.mosquitto.svc.cluster.local:1883`, cluster-internal only (ClusterIP, no MetalLB, no Traefik) |
| Auth | username/password, anonymous access off; no TLS (traffic stays inside the cluster) |
| Users | `frigate` (Frigate), `homeassistant` (Home Assistant MQTT integration) |
| Persistence | off: Frigate republishes its state when it reconnects, so a restart loses nothing needed |
| Image | `eclipse-mosquitto`, pinned, updated by Dependabot |

## First setup

1. After the merge, create the Application (no app-of-apps):
   `kubectl apply -f apps/mosquitto/application.yaml`
2. Frigate connects by itself: `apps/frigate/values.yaml` (`config.mqtt`) points at this broker, with the
   password from `apps/frigate/addons/frigate-mqtt-sealedsecret.yaml`.
3. Home Assistant: *Settings → Devices & services → Add integration → MQTT*, broker
   `mosquitto.mosquitto.svc.cluster.local`, port `1883`, user `homeassistant`, password from:
   ```sh
   kubectl get secret mosquitto-users -n mosquitto -o jsonpath='{.data.passwd}' | base64 -d | grep '^homeassistant:' | cut -d: -f2-
   ```

## Users and passwords

`mosquitto-users-sealedsecret.yaml` holds a plaintext `user:password` file (key `passwd`). At start, the
init container copies it to a memory `emptyDir` and hashes it with `mosquitto_passwd -U`, so mosquitto
only ever reads hashes. The pod runs as the image's `mosquitto` user (uid 1883); as root, mosquitto would
drop to that user and could no longer read a root-owned password file.

To change a password or add a user, re-seal the whole file (kubeseal must match the controller, currently
v0.23.1) and keep Frigate's copy in sync:

```sh
kubectl create secret generic mosquitto-users -n mosquitto \
  --from-literal=passwd="$(printf 'frigate:%s\nhomeassistant:%s\n' '<frigate-pw>' '<ha-pw>')" \
  --dry-run=client -o yaml | kubeseal --format yaml > apps/mosquitto/mosquitto-users-sealedsecret.yaml

kubectl create secret generic frigate-mqtt -n surveilance \
  --from-literal=FRIGATE_MQTT_PASSWORD='<frigate-pw>' \
  --dry-run=client -o yaml | kubeseal --format yaml > apps/frigate/addons/frigate-mqtt-sealedsecret.yaml
```

The password file is only read at pod start. After Argo CD syncs a new secret, restart both:
`kubectl -n mosquitto rollout restart deploy/mosquitto` and `kubectl -n surveilance rollout restart deploy/frigate`.
Then update the password in the Home Assistant MQTT integration.

## Checks

```sh
kubectl -n mosquitto logs deploy/mosquitto        # "New client connected ... u'frigate'" and u'homeassistant'
kubectl -n surveilance logs deploy/frigate | grep -i mqtt
```

The cluster CNI (flannel) does not enforce NetworkPolicy, so there is none here; access is limited by
the passwords and by the broker not being exposed outside the cluster.
