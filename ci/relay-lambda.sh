#!/bin/bash
# Deploys the push relay (agentd relay) to AWS Lambda behind a function URL, creating what's
# missing: the role, the function (arm64, 128 MB) and its public URL. Prints the URL, which
# is agentd's default relay. Safe to rerun: it updates the code and the APNs settings.
#   AWS_PROFILE=personal APNS_DIR=~/.config/handy-relay ci/relay-lambda.sh [region]
# handyrelay.yashanand.dev is a CloudFront distribution in front of the function URL (ACM
# certificate in us-east-1, caching off, all viewer headers but Host forwarded), set up once;
# a redeploy keeps the same function URL, so it needs no change.
set -euo pipefail
region=${1:-us-east-1}
name=handy-push-relay
dir=$(cd "$(dirname "$0")/.." && pwd)
apns=${APNS_DIR:-$HOME/.config/handy-relay}
aws() { command aws --region "$region" --output json "$@"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
(cd "$dir/agentd" && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -tags lambda.norpc -trimpath -ldflags=-s -o "$tmp/bootstrap" .)
(cd "$tmp" && zip -q relay.zip bootstrap)

# APNs: the key and its ids, from the same files agentd reads
. <(grep -E '^(APNS_KEY_ID|APNS_TEAM_ID)=' "$apns/apns.env")
env=$(jq -n --arg k "$(cat "$apns/apns.p8")" --arg id "$APNS_KEY_ID" --arg team "$APNS_TEAM_ID" \
    '{Variables: {APNS_KEY: $k, APNS_KEY_ID: $id, APNS_TEAM_ID: $team}}')

role=$(aws iam get-role --role-name "$name" --query Role.Arn --output text 2>/dev/null || true)
if [ -z "$role" ] || [ "$role" = None ]; then
    role=$(aws iam create-role --role-name "$name" --query Role.Arn --output text --assume-role-policy-document \
        '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}')
    aws iam attach-role-policy --role-name "$name" --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
    sleep 10 # a new role takes a moment before Lambda can assume it
fi

if aws lambda get-function --function-name "$name" >/dev/null 2>&1; then
    aws lambda update-function-code --function-name "$name" --zip-file "fileb://$tmp/relay.zip" >/dev/null
    aws lambda wait function-updated --function-name "$name"
    aws lambda update-function-configuration --function-name "$name" --environment "$env" >/dev/null
else
    aws lambda create-function --function-name "$name" --runtime provided.al2023 --architectures arm64 \
        --handler bootstrap --memory-size 128 --timeout 15 --role "$role" \
        --zip-file "fileb://$tmp/relay.zip" --environment "$env" >/dev/null
    aws lambda wait function-active --function-name "$name"
fi

url=$(aws lambda get-function-url-config --function-name "$name" --query FunctionUrl --output text 2>/dev/null || true)
if [ -z "$url" ] || [ "$url" = None ]; then
    url=$(aws lambda create-function-url-config --function-name "$name" --auth-type NONE --query FunctionUrl --output text)
    aws lambda add-permission --function-name "$name" --statement-id public-url --action lambda:InvokeFunctionUrl \
        --principal '*' --function-url-auth-type NONE >/dev/null
fi
# A public URL also needs lambda:InvokeFunction, granted only for calls through the URL
aws lambda add-permission --function-name "$name" --statement-id public-url-invoke --action lambda:InvokeFunction \
    --principal '*' --invoked-via-function-url >/dev/null 2>&1 || true
# Lambda logs nothing of a push's content (the relay only logs Apple's status); keep a week
aws logs put-retention-policy --log-group-name "/aws/lambda/$name" --retention-in-days 7 2>/dev/null || true
echo "${url%/}/push"
