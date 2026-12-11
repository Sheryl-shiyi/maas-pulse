#!/usr/bin/env bash
# maas-pulse: install the demo on an OpenShift AI platform.
#
# The platform comes first, from rhoai-auto-install
# (https://github.com/Sheryl-shiyi/rhoai-auto-install): OpenShift AI with Models-as-a-Service,
# Red Hat Connectivity Link, the MaaS Gateway, GPU nodes and monitoring. This script checks that
# platform, then installs the chart: the models, the subscription tiers and the traffic UI.
#
#   ./all-in-one.sh
#
# Settings, from the environment or from .env (gitignored):
#   GEMINI_API_KEY, OPENAI_API_KEY  provider keys for the two external models. Unset: the keys the
#                       cluster already has are kept, or you are asked on a terminal
#   ADMIN_API_KEY       the traffic UI's admin key. Unset: the key the cluster already has is
#                       kept, or one is minted for the user running this script
#   OIDC=false          no OIDC tab, even when the cluster has a Keycloak
#   RELEASE_NAME        default maas-pulse
#   TRAFFIC_UI_IMAGE    another traffic UI image
#   SKIP_VERSION_CHECK=true  go ahead on Red Hat Connectivity Link older than 1.4.4
# environment.yaml (gitignored), if present, is passed last, so its values win.
# Works with macOS's own bash 3.2.
set -euo pipefail
cd "$(dirname "$0")"
# .env first: RELEASE_NAME, OIDC and SKIP_VERSION_CHECK are used before anything else.
if [ -r .env ]; then . ./.env; fi

die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }
PLATFORM_HINT="Install the platform first with rhoai-auto-install: https://github.com/Sheryl-shiyi/rhoai-auto-install"
RELEASE_NAME="${RELEASE_NAME:-maas-pulse}"
RELEASE_NS=default
UI_NS=maas-pulse

oc whoami >/dev/null 2>&1 || die "not logged in: oc login first"
[ "$(oc auth can-i '*' '*' --all-namespaces 2>/dev/null)" = yes ] || die "$(oc whoami) is not cluster-admin"
echo "Cluster $(oc whoami --show-server), user $(oc whoami)"

#################################################################################################
# Clusters installed by the all-in-one.sh from before the platform split. Its charts also owned
# platform objects (Keycloak and the cluster login, monitoring, the Gateway), which this chart no
# longer has: an upgrade from here would delete them.
LEGACY_HINT="Upgrade this cluster from the tag pre-platform-split instead:
  git worktree add ../maas-pulse-legacy pre-platform-split && cd ../maas-pulse-legacy && ./all-in-one.sh"
if [ -n "$(helm list -A -q -f '^dependency-operators$' 2>/dev/null)" ]; then
  die "this cluster was installed by the earlier all-in-one.sh (Helm release dependency-operators). $LEGACY_HINT"
fi
if helm status "$RELEASE_NAME" -n "$RELEASE_NS" >/dev/null 2>&1; then
  OLD=$(helm get values "$RELEASE_NAME" -n "$RELEASE_NS" -a -o json 2>/dev/null | python3 -I -c \
    'import json,sys; v=json.load(sys.stdin); print(" ".join(k for k in ("keycloak","clusterMonitoring") if (v.get(k) or {}).get("enabled")))')
  [ -z "$OLD" ] || die "release $RELEASE_NAME still manages $OLD, which this version leaves to the platform. $LEGACY_HINT"
fi

#################################################################################################
# The platform contract (rhoai-auto-install README, "For apps on top").
installed_csv() { oc get subscriptions.operators.coreos.com -A -o jsonpath="{range .items[?(@.spec.name==\"$1\")]}{.status.installedCSV}{end}" 2>/dev/null; }
csv_version()   { printf '%s' "$1" | sed 's/^[^.]*\.//; s/^v//'; }
version_lt()    { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }

RHOAI_CSV=$(installed_csv rhods-operator)
[ -n "$RHOAI_CSV" ] || die "OpenShift AI is not installed. $PLATFORM_HINT"
if version_lt "$(csv_version "$RHOAI_CSV")" 3.5.2; then die "OpenShift AI $RHOAI_CSV: 3.5.2 or later is needed. $PLATFORM_HINT"; fi
RHCL_CSV=$(installed_csv rhcl-operator)
[ -n "$RHCL_CSV" ] || die "Red Hat Connectivity Link is not installed. $PLATFORM_HINT"
if version_lt "$(csv_version "$RHCL_CSV")" 1.4.4; then
  echo "ERROR: Red Hat Connectivity Link $RHCL_CSV. The demo needs 1.4.4 or later, on channel stable-1.4" >&2
  echo "(not 'stable'): earlier versions hold gateway responses open on upstream errors and compressed" >&2
  echo "bodies. Set SKIP_VERSION_CHECK=true to go ahead anyway." >&2
  [ "${SKIP_VERSION_CHECK:-}" = true ] || exit 1
fi
DSC=$(oc get datasciencecluster -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
[ -n "$DSC" ] || die "no DataScienceCluster. $PLATFORM_HINT"
if [ "$(oc get datasciencecluster "$DSC" -o jsonpath='{.spec.components.aigateway.modelsAsAService.managementState}')" = Managed ]; then
  MAAS_PATH=aigateway.modelsAsAService
elif [ "$(oc get datasciencecluster "$DSC" -o jsonpath='{.spec.components.kserve.modelsAsService.managementState}')" = Managed ]; then
  MAAS_PATH="kserve.modelsAsService (deprecated in 3.5)"
else
  die "Models-as-a-Service is not Managed in DataScienceCluster $DSC. $PLATFORM_HINT"
fi
oc get namespace models-as-a-service >/dev/null 2>&1 || die "no namespace models-as-a-service (the MaaS tenant). $PLATFORM_HINT"
[ "$(oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null || true)" = True ] \
  || die "the MaaS Gateway (maas-default-gateway in openshift-ingress) is missing or not Programmed. $PLATFORM_HINT"
MAAS_HOST=$(oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.spec.listeners[0].hostname}')
oc get secret authorino-server-cert -n kuadrant-system >/dev/null 2>&1 \
  || warn "Authorino has no serving certificate (authorino-server-cert): MaaS calls may hang. See rhoai-auto-install's docs/troubleshooting.md"
oc get configmap cluster-monitoring-config -n openshift-monitoring -o jsonpath='{.data.config\.yaml}' 2>/dev/null | grep -q 'enableUserWorkload: *true' \
  || warn "user-workload monitoring is off: the traffic UI's metrics and the chargeback view will stay empty"
echo "Platform: $RHOAI_CSV, $RHCL_CSV, MaaS via $MAAS_PATH, gateway https://$MAAS_HOST"

#################################################################################################
# What the chart needs to know about this cluster, in a values file of its own.
INGRESS_DOMAIN=$(oc get ingresscontroller -n openshift-ingress-operator default -o jsonpath='{.status.domain}')
if [ "$(oc get config.imageregistry cluster -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)" = True ]; then
  TOOLS_IMAGE=image-registry.openshift-image-registry.svc:5000/openshift/tools:latest
else
  TOOLS_IMAGE=quay.io/openshift-release-dev/ocp-v4.0-art-dev@sha256:e850f92068d8365e68bab663ae7b76be22c0af33f6a7803c5c95f5ee3f3748f4
fi
if [ -f environment.yaml ] && ! grep -qF "$INGRESS_DOMAIN" environment.yaml; then
  die "environment.yaml is for another cluster (it does not mention $INGRESS_DOMAIN). Move it away, or log in to the cluster it is for."
fi

WORK=$(mktemp -d)
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT
DETECTED="$WORK/detected.yaml"
SECRETS="$WORK/secrets.yaml"
cat > "$DETECTED" <<EOF
global:
  wildcardDomain: $INGRESS_DOMAIN
  toolsImage: $TOOLS_IMAGE
# The admin subscription's group, with the user running this script in it.
adminGroup:
  users: ["$(oc whoami)"]
EOF

# OIDC tab: the maas realm goes into a Keycloak the cluster already has (maas-pulse installs none).
KC=""
if [ "${OIDC:-true}" != false ]; then
  KC=$(oc get keycloaks.k8s.keycloak.org -A -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name} {.spec.hostname.hostname}{"\n"}{end}' 2>/dev/null | head -1 || true)
fi
KC_HOST=""
if [ -n "$KC" ]; then
  read -r KC_NS KC_NAME KC_HOST <<<"$KC"
  KC_HOST=${KC_HOST#https://}; KC_HOST=${KC_HOST%%/*}
fi
if [ -n "$KC_HOST" ]; then
  printf 'oidc:\n  enabled: true\n  keycloakNamespace: %s\n  keycloakName: %s\n  issuerUrl: https://%s/realms/maas\n' \
    "$KC_NS" "$KC_NAME" "$KC_HOST" >> "$DETECTED"
  echo "OIDC tab: realm maas on Keycloak $KC_NS/$KC_NAME (https://$KC_HOST)"
else
  printf 'oidc:\n  enabled: false\n' >> "$DETECTED"
  if [ "${OIDC:-true}" = false ]; then echo "OIDC tab: off (OIDC=false)"
  elif [ -n "$KC" ]; then warn "Keycloak $KC_NS/$KC_NAME sets no hostname: OIDC tab off"
  else echo "OIDC tab: off (no Red Hat build of Keycloak instance on the cluster)"; fi
fi

#################################################################################################
# Secrets go in a values file only this user can read, not on the command line: they stay out
# of `ps`, and a --set on one externalModels entry would replace the whole list.
# Provider keys: the environment or .env, else the keys already on the cluster (so a re-run without
# them keeps the external models), else asked once on a terminal and kept in .env (mode 600).
cluster_key() {  # cluster_key <external model Secret>: its api-key, unless the chart's placeholder
  local k; k=$(oc get secret "$1" -n llm -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d 2>/dev/null || true)
  [ "$k" = CHANGEME ] || printf '%s' "$k"
}
ask() {  # ask <variable> <prompt>: not echoed
  [ -n "${!1:-}" ] && return 0
  [ -t 0 ] || return 0
  read -rsp "$2" "$1" || true; echo
  if [ -n "${!1:-}" ]; then printf '%s="%s"\n' "$1" "${!1}" >> .env; chmod 600 .env; fi
}
# Say where each key came from: an OPENAI_API_KEY exported by a shell profile once replaced the
# cluster's working key with a dead one, unnoticed.
key_source() {  # key_source <variable> <external model Secret> <label> <prompt>
  local src
  if [ -n "${!1:-}" ]; then src="the environment or .env"
  else
    printf -v "$1" '%s' "$(cluster_key "$2")"
    if [ -n "${!1}" ]; then src="the key already on the cluster"; else ask "$1" "$4"; src=${!1:+"what you typed"}; fi
  fi
  echo "External model $3: ${src:-no key}"
}
key_source GEMINI_API_KEY gemini-3-1-flash-lite-api-key Gemini 'Google Gemini API key for the external model (optional, Enter to skip): '
key_source OPENAI_API_KEY gpt-5-4-nano-api-key GPT 'OpenAI API key for the GPT external model (optional, Enter to skip): '
GEMINI_API_KEY=${GEMINI_API_KEY:-}; OPENAI_API_KEY=${OPENAI_API_KEY:-}

# The gateway's verdict on a MaaS API key. curl reads the header from stdin (printf is a shell
# builtin), so the key never shows in a process list.
key_status() {  # key_status <key>: HTTP code of /v1/models, 000 when unreachable
  printf 'header = "Authorization: Bearer %s"\n' "$1" \
    | curl -sk -o /dev/null -w '%{http_code}' --max-time 15 -K - "https://$MAAS_HOST/v1/models" || true
}
ADMIN_KEY=""
if [ -n "${ADMIN_API_KEY:-}" ]; then
  S=$(key_status "$ADMIN_API_KEY")
  case "$S" in
    401|403) warn "this cluster's gateway refuses ADMIN_API_KEY ($S): ignored" ;;
    200) ADMIN_KEY=$ADMIN_API_KEY ;;
    *) ADMIN_KEY=$ADMIN_API_KEY; warn "the gateway answered $S for ADMIN_API_KEY; using it anyway" ;;
  esac
fi
if [ -z "$ADMIN_KEY" ]; then
  K=$(oc get secret maas-pulse-ui-apikeys -n "$UI_NS" -o jsonpath='{.data.api-keys}' 2>/dev/null | base64 -d 2>/dev/null | cut -d, -f1 || true)
  if [ -n "$K" ]; then
    # Only a refusal means the key is dead: a 503 or a timeout is the gateway, not the key.
    S=$(key_status "$K")
    case "$S" in
      401|403) echo "Traffic UI admin key: the cluster's key is refused ($S), minting a new one" ;;
      *) ADMIN_KEY=$K; echo "Traffic UI admin key: the one already on the cluster"
         [ "$S" = 200 ] || warn "the gateway answered $S checking it; kept anyway" ;;
    esac
  fi
fi

write_secrets() {
  : > "$SECRETS"; chmod 600 "$SECRETS"
  if [ -z "$GEMINI_API_KEY" ] && [ -z "$OPENAI_API_KEY" ]; then
    echo "externalModels: []" >> "$SECRETS"
  else
    echo "externalModelKeys:" >> "$SECRETS"
    [ -z "$GEMINI_API_KEY" ] || echo "  \"gemini-3.1-flash-lite\": \"$GEMINI_API_KEY\"" >> "$SECRETS"
    [ -z "$OPENAI_API_KEY" ] || echo "  \"gpt-5.4-nano\": \"$OPENAI_API_KEY\"" >> "$SECRETS"
  fi
  # Keys line up with trafficUI.userNames: admin's first, then an empty entry for each tier user
  # (their ServiceAccount tokens are minted by the UI itself).
  if [ -n "$ADMIN_KEY" ]; then
    local count keys i=1
    count=$(sed -n 's/^[[:space:]]*userNames:[[:space:]]*"\(.*\)".*/\1/p' charts/maas-pulse/values.yaml | head -1 | tr ',' '\n' | wc -l | tr -d ' ')
    keys=$ADMIN_KEY
    while [ "$i" -lt "$count" ]; do keys="$keys,"; i=$((i + 1)); done
    printf 'trafficUI:\n  apiKeys: "%s"\n' "$keys" >> "$SECRETS"
  fi
}
if [ -z "$GEMINI_API_KEY" ] && [ -z "$OPENAI_API_KEY" ]; then echo "External models: skipped (no provider keys)"
else
  [ -n "$GEMINI_API_KEY" ] || warn "no GEMINI_API_KEY: Gemini is deployed with a placeholder key, so its calls will fail"
  [ -n "$OPENAI_API_KEY" ] || warn "no OPENAI_API_KEY: GPT is deployed with a placeholder key, so its calls will fail"
fi

install_chart() {
  write_secrets
  local extra=()
  [ ! -f environment.yaml ] || extra+=(-f environment.yaml)
  [ -z "${TRAFFIC_UI_IMAGE:-}" ] || extra+=(--set "trafficUI.image=$TRAFFIC_UI_IMAGE")
  echo "+ helm upgrade --install $RELEASE_NAME charts/maas-pulse -n $RELEASE_NS -f values-demo.yaml -f <detected> -f <secrets> ${extra[*]+${extra[*]}}"
  helm upgrade --install -n "$RELEASE_NS" --timeout 20m0s "$RELEASE_NAME" charts/maas-pulse \
    -f charts/maas-pulse/values-demo.yaml -f "$DETECTED" -f "$SECRETS" ${extra[@]+"${extra[@]}"}
}
install_chart

#################################################################################################
# No working admin key yet: mint one now that the admin group and subscription exist, as the user
# running this script, then install again with it.
if [ -z "$ADMIN_KEY" ]; then
  TOKEN=$(oc whoami -t 2>/dev/null || true)
  RESP=""; EXPIRES=""
  if [ -n "$TOKEN" ]; then
    for attempt in 1 2 3 4 5 6; do
      RESP=$(printf 'header = "Authorization: Bearer %s"\nheader = "Content-Type: application/json"\n' "$TOKEN" \
        | curl -sk --max-time 20 -X POST "https://$MAAS_HOST/maas-api/v1/api-keys" -K - \
          -d '{"name":"maas-pulse-ui-admin","description":"the maas-pulse traffic UI admin user (all-in-one.sh)"}' || true)
      read -r ADMIN_KEY EXPIRES <<<"$(printf '%s' "$RESP" | python3 -I -c 'import json,sys
try: d=json.load(sys.stdin); print(d.get("key") or "-", d.get("expiresAt") or "")
except Exception: print("-")')"
      [ "$ADMIN_KEY" = - ] && ADMIN_KEY=""
      [ -z "$ADMIN_KEY" ] || break
      sleep 10
    done
  fi
  if [ -n "$ADMIN_KEY" ]; then
    echo "Traffic UI admin key: minted for $(oc whoami)${EXPIRES:+, expires $EXPIRES} (a re-run mints a new one once it stops working)"
    install_chart
  elif [ -z "$TOKEN" ]; then
    warn "could not mint the traffic UI's admin key: this login has no token (oc whoami -t). Log in with a token, or set ADMIN_API_KEY, and re-run. Until then admin's requests are refused (401)."
  else
    warn "could not mint the traffic UI's admin key. maas-api said: $(printf '%s' "$RESP" | head -c 300). Set ADMIN_API_KEY and re-run; until then admin's requests are refused (401)."
  fi
fi

echo ""
echo "Traffic UI: https://pulse.${INGRESS_DOMAIN}"
echo "The internal models need the GPU nodes: scale up the GPU MachineSets (see rhoai-auto-install's README)."
echo "Check the deployment with: ./scripts/verify-deployment.sh --skip-paid"
