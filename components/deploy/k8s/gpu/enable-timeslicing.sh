#!/usr/bin/env bash
set -euo pipefail

NS="${NS:-kube-system}"
DS="${DS:-nvidia-device-plugin-daemonset}"
REPLICAS="${REPLICAS:-4}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

kubectl -n "$NS" get ds "$DS" >/dev/null 2>&1 || {
  echo "no DaemonSet $NS/$DS — install the static plugin first (see header)" >&2
  exit 1
}

echo "── ConfigMap (replicas=$REPLICAS)"
if [ "$REPLICAS" = "4" ]; then
  kubectl apply -f "$HERE/timeslicing-configmap.yaml"
else
  sed "s/replicas: 4/replicas: $REPLICAS/" "$HERE/timeslicing-configmap.yaml" | kubectl apply -f -
fi

echo "── runtimeClassName + drop the capabilities conflict (constraint 1)"
kubectl -n "$NS" patch ds "$DS" --type json -p '[
  {"op":"add","path":"/spec/template/spec/runtimeClassName","value":"nvidia"}
]' 2>/dev/null || true
# Absent on a already-patched DS; a failure here is not fatal.
kubectl -n "$NS" patch ds "$DS" --type json -p '[
  {"op":"remove","path":"/spec/template/spec/containers/0/securityContext/capabilities"}
]' 2>/dev/null || true

echo "── mount the config (NOT under /etc/nvidia — constraint 1)"
kubectl -n "$NS" get ds "$DS" -o json | python3 -c '
import json,sys
d=json.load(sys.stdin); spec=d["spec"]["template"]["spec"]; c=spec["containers"][0]
c.setdefault("volumeMounts",[])
c["volumeMounts"]=[m for m in c["volumeMounts"] if m.get("name")!="tslice"]
c["volumeMounts"].append({"name":"tslice","mountPath":"/opt/tslice"})
spec.setdefault("volumes",[])
spec["volumes"]=[v for v in spec["volumes"] if v.get("name")!="tslice"]
spec["volumes"].append({"name":"tslice","configMap":{"name":"nvidia-plugin-tslice"}})
print(json.dumps({"spec":{"template":{"spec":{
  "containers":[{"name":c["name"],"volumeMounts":c["volumeMounts"]}],
  "volumes":spec["volumes"]}}}}))
' > /tmp/tslice-patch.json
kubectl -n "$NS" patch ds "$DS" --type strategic -p "$(cat /tmp/tslice-patch.json)"

echo "── point the plugin at it via env (constraint 2)"
kubectl -n "$NS" set env "ds/$DS" CONFIG_FILE=/opt/tslice/config.yaml

echo "── scheduling check BEFORE trusting rollout status (constraint 3)"
desired="$(kubectl -n "$NS" get ds "$DS" -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null || echo 0)"
if [ "${desired:-0}" -eq 0 ]; then
  echo "DaemonSet wants ZERO pods — it will never advertise a GPU, and rollout status would still call that success. Check nodeSelector/affinity/taints." >&2
  exit 1
fi
echo "desired pods: $desired"

kubectl -n "$NS" rollout status "ds/$DS" --timeout=180s
sleep 5

echo "── advertised capacity"
cap="$(kubectl get node -o jsonpath='{.items[0].status.capacity.nvidia\.com/gpu}' 2>/dev/null || true)"
echo "nvidia.com/gpu: ${cap:-<absent>}"
case "${cap:-0}" in
  0|"") echo "Plugin is not registering devices — NVML likely not reaching the pod. Check: kubectl -n $NS logs -l name=nvidia-device-plugin-ds --tail=40" >&2; exit 1 ;;
  1)    echo "Plugin ran but ignored the sharing config — check CONFIG_FILE and the mounted /opt/tslice/config.yaml." >&2; exit 1 ;;
esac
echo "OK — up to $cap pods can each request nvidia.com/gpu: 1 on this GPU."
echo "Next: deploy with values-gpu-shared.yaml, then nvidia-smi should show BOTH q and the MCP python."
