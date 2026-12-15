#!/bin/bash
# Puts Handy's push relay on the cluster kubectl points at, published at https://$HOST through
# a Cloudflare tunnel. Needs cloudflared logged in (~/.cloudflared/cert.pem) and the APNs key
# in ~/.config/agentd (apns.p8, apns.env). Safe to rerun; it restarts the relay (new agentd).
#   KUBECONFIG=~/code/scripts/k8s/kubeconfig deploy/relay/install.sh
set -euo pipefail
cd "$(dirname "$0")"
HOST=${HOST:-handyrelay.yashanand.dev}
TUNNEL=relay-handy # not handy-*: agentd lists those as your machines
apns=~/.config/agentd

id=$(cloudflared tunnel list --name "$TUNNEL" --output json | jq -r '.[0].id // empty')
[ -n "$id" ] || cloudflared tunnel create "$TUNNEL" >/dev/null
id=$(cloudflared tunnel list --name "$TUNNEL" --output json | jq -r '.[0].id')
creds=~/.cloudflared/$id.json
[ -s "$creds" ] || cloudflared tunnel token --cred-file "$creds" "$TUNNEL" >/dev/null
cloudflared tunnel route dns --overwrite-dns "$TUNNEL" "$HOST"

kubectl apply -f relay.yaml
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/config.yaml" <<YML
tunnel: $id
credentials-file: /etc/cloudflared/credentials.json
ingress:
  - hostname: $HOST
    path: ^/push$
    service: http://relay.handy-relay.svc:8080
  - service: http_status:404
YML
kubectl -n handy-relay create secret generic tunnel --from-file=config.yaml="$tmp/config.yaml" \
    --from-file=credentials.json="$creds" --dry-run=client -o yaml | kubectl apply -f -
. <(grep -E '^(APNS_KEY_ID|APNS_TEAM_ID)=' "$apns/apns.env")
kubectl -n handy-relay create secret generic apns --from-file=APNS_KEY="$apns/apns.p8" \
    --from-literal=APNS_KEY_ID="$APNS_KEY_ID" --from-literal=APNS_TEAM_ID="$APNS_TEAM_ID" \
    --dry-run=client -o yaml | kubectl apply -f -
kubectl -n handy-relay rollout restart deploy/relay deploy/cloudflared
kubectl -n handy-relay rollout status deploy/relay --timeout=180s
kubectl -n handy-relay rollout status deploy/cloudflared --timeout=180s
echo "Waiting for https://$HOST/push"
for _ in $(seq 30); do
    curl -fsS "https://$HOST/push" && exit 0
    sleep 5
done
echo "https://$HOST/push doesn't answer yet (DNS can take a few minutes)" >&2
exit 1
