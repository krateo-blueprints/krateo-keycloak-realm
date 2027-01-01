#!/usr/bin/env bash
# Kind end-to-end of oidcConfig.discoveryUrl and oidcConfig.tlsCA with the charts docs/usage.md names under "In-cluster": cert-manager, approver-policy, trust-manager,
# krateo-private-ca, the keycloak chart with one instance, keycloak-config-kog, authn, and THIS chart from the working tree.
#
#   hack/e2e/internal-address.sh      (from the repo root; needs kind, kubectl, helm, jq, openssl, docker)
#
# Env: OUT (artifact dir, ./out), plus the versions below. Credentials are generated inside this run and never printed. Exit status: the number of FAIL lines.
# The client (hack/e2e/internal-address.py) runs in a pod. It reaches Keycloak's public host at a TLS proxy in the cluster whose certificate another authority signed;
# authn trusts that authority as its system roots (SSL_CERT_FILE), and can reach the public host only after the step that gives it an address in the cluster's DNS.
# Order: the public address (not reachable) -> the in-cluster address -> both wrong authorities, no authority, no Secret -> the certificate renewed -> the public address
# reachable, for the sign-out -> the way back -> an authn-crds without the field.
set -uo pipefail
CMV=${CERT_MANAGER_VERSION:-v1.21.3} APV=${APPROVER_POLICY_VERSION:-v0.29.0} TMV=${TRUST_MANAGER_VERSION:-v0.26.0} PCAV=${PRIVATE_CA_VERSION:-0.2.2}
KCCHARTV=${KC_CHART_VERSION:-0.16.0} KOGV=${KOG_VERSION:-0.37.0} AUTHNV=${AUTHN_VERSION:-0.117.0} AUTHN_OLD=${AUTHN_CRDS_OLD:-0.92.0}
OASGENV=${OASGEN_VERSION:-1.18.0} SNOWV=${SNOWPLOW_VERSION:-1.12.102} ESOV=${ESO_VERSION:-2.15.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
NAME=${CLUSTER_NAME:-kc-internal-address}
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
WK=$(mktemp -d); KCFG=$(mktemp)
export HELM_CONFIG_HOME=$WK/helm/config HELM_CACHE_HOME=$WK/helm/cache HELM_DATA_HOME=$WK/helm/data
kc() { kubectl --kubeconfig "$KCFG" "$@"; }
hm() { helm --kubeconfig "$KCFG" "$@"; }
step() { echo; echo "== $(date -u +%H:%M:%SZ) $* =="; }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
NS=krateo-system KNS=keycloak-system CNS=e2e-client REL=krateo-keycloak-realm
KC_HOST=keycloak.example.com
KC_PUBLIC_URL=https://$KC_HOST
INSIDE=https://keycloak-service.$KNS.svc:8443/realms/krateo/.well-known/openid-configuration
CA=keycloak-ca
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(date -u +%H:%M:%SZ)"
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > $OUT/pods.txt 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -150 > $OUT/events.txt
    kc get certificate,certificaterequest,bundle -A > $OUT/certificates.txt 2>&1
    kc -n $NS get oidcconfig -o yaml > $OUT/oidcconfigs.yaml 2>&1
    kc -n $NS logs deploy/authn --tail=400 > $OUT/authn.log 2>&1
    kc -n $KNS logs keycloak-0 --tail=300 > $OUT/keycloak.log 2>&1
    kc -n $KNS logs deploy/keycloak-operator --tail=200 > $OUT/keycloak-operator.log 2>&1
    kc -n cert-manager logs deploy/trust-manager --tail=100 > $OUT/trust-manager.log 2>&1
    kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -rf "$KCFG" "$WK"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
must() { local what=$1; shift; "$@" > $WK/step.log 2>&1 && pass "$what" || { fail "$what"; tail -20 $WK/step.log; exit 1; }; }
# answers WEBHOOK : waits until the admission webhook refuses the object on stdin, which its kind's schema accepts. helm --wait ends when the pod is ready; the API server may
# not reach its Service yet, or not trust its certificate. Only a refusal by the webhook counts: a dry run that passes may not have asked it.
answers() {
  cat > $WK/asked.yaml
  refused() { kc apply --dry-run=server --request-timeout=15s -f $WK/asked.yaml > $WK/answer.log 2>&1; grep -qF "admission webhook \"$1\" denied the request" $WK/answer.log; }
  waitfor 24 refused "$1" && pass "the webhook $1 answers" || { fail "the webhook $1 gave no answer in 24 tries; the last one said:"; cat $WK/answer.log; exit 1; }
}
py() { kc -n $CNS exec client -- python3 -I -u /e2e/internal-address.py "$@" < /dev/null; }
rows() { local o; o=$(py "$@" 2>&1); echo "$o"; local n; n=$(grep -c '^FAIL' <<<"$o"); FAILS=$((FAILS+n)); grep -q '^\(PASS\|FAIL\)' <<<"$o" || fail "no verdict from: $*"; }

step "kind cluster"
echo "$(uptime); $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name $NAME --kubeconfig "$KCFG" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }

step "pull charts"
mkdir -p $WK/pull; cd $WK/pull; : > $OUT/versions.txt
pull() { hm pull "$@" > $WK/pull.log 2>&1 || { fail "pull $*"; cat $WK/pull.log; exit 1; }; echo "$* $(grep -i '^Digest' $WK/pull.log)" | tee -a $OUT/versions.txt; }
P=oci://ghcr.io/krateo-platformops/charts B=oci://ghcr.io/krateo-blueprints/charts J=https://charts.jetstack.io
pull cert-manager --repo $J --version $CMV; pull cert-manager-approver-policy --repo $J --version $APV; pull trust-manager --repo $J --version $TMV
pull $B/krateo-private-ca --version $PCAV; pull $B/keycloak-operator --version $KCCHARTV; pull $B/keycloak --version $KCCHARTV; pull $B/keycloak-config-kog --version $KOGV
pull $P/authn-crds --version $AUTHN_OLD; pull $P/authn-crds --version $AUTHNV; pull $P/authn --version $AUTHNV
pull $P/snowplow-crds --version $SNOWV; pull $P/snowplow --version $SNOWV; pull $P/oasgen-provider-crds --version $OASGENV; pull $P/oasgen-provider --version $OASGENV
pull oci://ghcr.io/external-secrets/charts/external-secrets --version $ESOV
cp -R $ROOT/helm/krateo-keycloak-realm $WK/realm && sed -i "s/CHART_VERSION/0.0.0-ci/g" $WK/realm/Chart.yaml
echo "krateo-keycloak-realm: this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)" | tee -a $OUT/versions.txt

step "cert-manager $CMV (no automatic approval), approver-policy $APV, trust-manager $TMV, krateo-private-ca $PCAV, external-secrets $ESOV"
for n in $NS $KNS $CNS; do kc create ns $n > /dev/null; done
must "cert-manager" hm install cert-manager ./cert-manager-$CMV.tgz -n cert-manager --create-namespace --set crds.enabled=true --set disableAutoApproval=true --wait --timeout 8m
must "approver-policy" hm install approver-policy ./cert-manager-approver-policy-$APV.tgz -n cert-manager --wait --timeout 8m
# trust-manager's chart brings a CertificateRequestPolicy. This one selects nothing, which the webhook refuses.
answers policy.cert-manager.io <<YAML
apiVersion: policy.cert-manager.io/v1alpha1
kind: CertificateRequestPolicy
metadata:
  name: webhook-answers
spec:
  selector: {}
YAML
must "trust-manager, allowed to write Secrets named $CA" hm install trust-manager ./trust-manager-$TMV.tgz -n cert-manager --set app.trust.namespace=cert-manager \
  --set app.webhook.tls.approverPolicy.enabled=true --set secretTargets.enabled=true --set "secretTargets.authorizedSecrets={$CA}" --wait --timeout 8m
# krateo-private-ca brings Bundles. This one has its own target as its source, which the webhook refuses.
answers trust.cert-manager.io <<YAML
apiVersion: trust.cert-manager.io/v1alpha1
kind: Bundle
metadata:
  name: webhook-answers
spec:
  sources:
    - configMap:
        name: webhook-answers
        key: ca.crt
  target:
    configMap:
      key: ca.crt
YAML
cat > $WK/private-ca.yaml <<YAML
issuance:
  - name: keycloak
    namespaces:
      - $KNS
    dnsNames:
      - keycloak-service.$KNS.svc
      - keycloak-service.$KNS.svc.cluster.local
bundle:
  namespaces:
    - $CNS
  secret:
    enabled: true
    name: $CA
    namespaces:
      - $NS
YAML
must "krateo-private-ca" hm install private-ca ./krateo-private-ca-$PCAV.tgz -n cert-manager -f $WK/private-ca.yaml
waitfor 60 kc -n $NS get secret $CA && pass "the authority's certificate is a Secret in authn's namespace" || { fail "no Secret $CA in $NS"; kc describe bundle; exit 1; }
[ "$(kc -n $NS get secret $CA -o json | jq -r '.data|keys|join(",")')" = ca.crt ] && [ "$(kc -n $NS get secret $CA -o jsonpath='{.data.ca\.crt}' | base64 -d | grep -c 'PRIVATE KEY')" = 0 ] \
  && pass "that Secret holds ca.crt and no private key" || fail "the Secret $CA holds more than the certificate"
must "external-secrets" hm install external-secrets ./external-secrets-$ESOV.tgz -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m

step "Keycloak $KCCHARTV, one instance, its certificate from the private authority"
openssl rand -hex 16 | tr -d '\n' | kc -n $KNS create secret generic keycloak-db --from-literal=username=keycloak --from-file=password=/dev/stdin > /dev/null
kc -n $KNS apply -f $HERE/fixtures/postgres.yaml > /dev/null
must "postgres" kc -n $KNS rollout status deploy/keycloak-postgres --timeout=300s
must "keycloak-operator chart" hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n $KNS --set watchNamespaces=$KNS --set startupProbe.failureThreshold=60
must "keycloak operator" kc -n $KNS rollout status deploy/keycloak-operator --timeout=600s
cat > $WK/keycloak.yaml <<YAML
keycloak:
  hostname: $KC_PUBLIC_URL
  http:
    tlsSecretName: keycloak-tls
    certificate:
      enabled: true
      issuerRef:
        kind: ClusterIssuer
        name: krateo-private-ca
  additionalOptions:
    - name: hostname-backchannel-dynamic
      value: "true"
  ingress:
    enabled: false
db:
  provider: external
  host: keycloak-postgres
  secret:
    create: false
    name: keycloak-db
YAML
must "keycloak chart" hm install keycloak ./keycloak-$KCCHARTV.tgz -n $KNS -f $WK/keycloak.yaml
waitfor 60 kc -n $KNS wait --for=condition=Ready certificate/keycloak-tls --timeout=5s && pass "Keycloak's certificate was approved and issued" || { fail "no certificate"; kc -n $KNS describe certificaterequest | tail -30; exit 1; }
waitfor 240 kc -n $KNS wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak Ready" || { fail "Keycloak not Ready"; kc -n $KNS get pods,keycloak; exit 1; }
kc -n $KNS get pods -o json | jq -r '.items[]|.metadata.name as $n|.status.containerStatuses[]?|[$n,.image,.imageID]|@tsv' | tee -a $OUT/versions.txt

step "the public host: a TLS proxy in front of Keycloak, its certificate from another authority"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Public test authority" -addext "keyUsage=critical,keyCertSign" -keyout $WK/public.key -out $WK/public.crt 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=$KC_HOST" -keyout $WK/tls.key -out $WK/tls.csr 2>/dev/null
printf 'basicConstraints=critical,CA:FALSE\nsubjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' $KC_HOST > $WK/tls.ext
openssl x509 -req -in $WK/tls.csr -CA $WK/public.crt -CAkey $WK/public.key -CAcreateserial -days 2 -extfile $WK/tls.ext -out $WK/tls.crt 2>/dev/null
openssl verify -CAfile $WK/public.crt $WK/tls.crt > /dev/null && pass "the public host's certificate" || { fail "the public host's certificate"; exit 1; }
kc -n $KNS create secret tls public-proxy-tls --cert=$WK/tls.crt --key=$WK/tls.key > /dev/null
for n in $NS $CNS; do kc -n $n create configmap public-authority --from-file=ca.crt=$WK/public.crt > /dev/null; done
kc -n $KNS apply -f - > /dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: public-proxy-conf
data:
  nginx.conf: |
    events {}
    http {
      server {
        listen 443 ssl;
        server_name $KC_HOST;
        ssl_certificate /tls/tls.crt;
        ssl_certificate_key /tls/tls.key;
        proxy_connect_timeout 3s;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_buffer_size 16k;
        proxy_buffers 8 16k;
        location / { proxy_pass http://keycloak-service.$KNS.svc.cluster.local:8080; }
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: public-proxy
spec:
  selector:
    matchLabels:
      app: public-proxy
  template:
    metadata:
      labels:
        app: public-proxy
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          args:
            - nginx
            - -c
            - /conf/nginx.conf
            - -g
            - daemon off;
          volumeMounts:
            - name: conf
              mountPath: /conf
            - name: tls
              mountPath: /tls
      volumes:
        - name: conf
          configMap:
            name: public-proxy-conf
        - name: tls
          secret:
            secretName: public-proxy-tls
---
apiVersion: v1
kind: Service
metadata:
  name: public-proxy
spec:
  selector:
    app: public-proxy
  ports:
    - port: 443
YAML
must "TLS proxy" kc -n $KNS rollout status deploy/public-proxy --timeout=300s

step "authn $AUTHNV, snowplow $SNOWV, oasgen-provider $OASGENV, keycloak-config-kog $KOGV"
openssl genrsa 2048 2>/dev/null | kc -n $NS create secret generic authn-jwt-signing-key --from-file=private.pem=/dev/stdin > /dev/null
must "authn-crds" hm install authn-crds ./authn-crds-$AUTHNV.tgz -n $NS --wait
cat > $WK/authn.yaml <<YAML
volumes:
  - name: public-authority
    configMap:
      name: public-authority
volumeMounts:
  - name: public-authority
    mountPath: /public-authority
    readOnly: true
YAML
must "authn chart" hm install authn ./authn-$AUTHNV.tgz -n $NS -f $WK/authn.yaml
must "authn takes the public test authority as its system roots" kc -n $NS set env deploy/authn SSL_CERT_FILE=/public-authority/ca.crt
must "authn Ready" kc -n $NS rollout status deploy/authn --timeout=600s
must "snowplow-crds" hm install snowplow-crds ./snowplow-crds-$SNOWV.tgz -n $NS --wait
must "snowplow chart" hm install snowplow ./snowplow-$SNOWV.tgz -n $NS --set service.type=ClusterIP --set resources.limits.cpu=2 --set resources.limits.memory=2Gi \
  --set resources.requests.cpu=250m --set resources.requests.memory=512Mi
must "snowplow Ready" kc -n $NS rollout status deploy/snowplow --timeout=900s
cat > $WK/oasgen.yaml <<YAML
rdc:
  env:
    URL_SNOWPLOW: http://snowplow.$NS.svc.cluster.local:8081
    URL_AUTHN: http://authn.$NS.svc.cluster.local:8082
  volumes:
    - name: authn-token
      projected:
        sources:
          - serviceAccountToken:
              audience: authn
              expirationSeconds: 3600
              path: token
  volumeMounts:
    - name: authn-token
      mountPath: /var/run/secrets/krateo.io/serviceaccount
      readOnly: true
YAML
must "oasgen-provider-crds" hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENV.tgz -n $NS --wait
must "oasgen-provider" hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n $NS -f $WK/oasgen.yaml --wait --timeout 10m
must "keycloak-config-kog" hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS \
  --set keycloak.baseUrl=http://keycloak-service.$KNS.svc.cluster.local:8080 --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=$KNS
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "the provider has its token" || { fail "no keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RestDefinitions not Ready"; kc -n $NS get restdefinitions; exit 1; }

# values DISCOVERY AUTHORITY : this chart's values; an empty argument leaves the key out
values() {
  cat <<YAML
parentClient:
  redirectUris:
    - https://portal.example.com/auth?kind=oidc
publicClients:
  - clientId: example-cli
    redirectUris:
      - http://127.0.0.1:8250/callback
    oidcConfig:
      enabled: true
      name: example-cli
      redirectURI: http://127.0.0.1:8250/callback
realm:
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
stepUpLadder:
  enabled: true
oidcConfig:
  keycloakUrl: $KC_PUBLIC_URL
  stepUp:
    acrValues:
      - gold
    maxAge: 5m
    ttl: 15m
  providerSignOut:
    sessions: Current
YAML
  [ -z "$1" ] || echo "  discoveryUrl: $1"
  [ -z "$2" ] || printf '  tlsCA:\n    name: %s\n' "$2"
}
realm() { # realm DISCOVERY AUTHORITY
  values "$1" "$2" > $WK/values.yaml
  must "this chart: discoveryUrl ${1:-left out}, tlsCA ${2:-left out}" hm upgrade --install $REL $WK/realm -n $NS -f $WK/values.yaml
}
specs() { kc -n $NS get oidcconfig -o json | jq -S '[.items[]|{name:.metadata.name,spec}]|sort_by(.name)'; }

step "the public address, which authn cannot reach"
realm "" ""
specs > $OUT/specs-before.json
for k in keycloakrealm keycloakgroup keycloakclient keycloakrequiredaction keycloakauthenticationflow keycloakauthenticationexecution keycloakclientflowbinding; do
  waitfor 90 kc -n $NS wait --for=condition=Ready $k.keycloak.ogen.krateo.io -l app.kubernetes.io/name=krateo-keycloak-realm --timeout=5s && pass "$k Ready" || { fail "$k not Ready"; kc -n $NS get $k.keycloak.ogen.krateo.io; exit 1; }
done
kc -n $CNS create configmap e2e --from-file=$HERE/internal-address.py > /dev/null
kc -n $CNS apply -f - > /dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: client
spec:
  terminationGracePeriodSeconds: 1
  containers:
    - name: client
      image: python:3.13-alpine
      command:
        - sleep
        - infinity
      volumeMounts:
        - name: e2e
          mountPath: /e2e
        - name: public
          mountPath: /public
        - name: private
          mountPath: /private
  volumes:
    - name: e2e
      configMap:
        name: e2e
    - name: public
      configMap:
        name: public-authority
    - name: private
      configMap:
        name: krateo-private-ca
YAML
must "the client" kc -n $CNS wait --for=condition=Ready pod/client --timeout=300s
B=$(kc -n $KNS get secret keycloak-bootstrap-service -o json | jq -c '.data|{id:(."client-id"|@base64d),secret:(."client-secret"|@base64d)}' | kc -n $CNS exec -i client -- python3 -I -u /e2e/internal-address.py setup 2>&1); echo "$B"; grep -q '^FAIL' <<<"$B" && { fail "accounts"; exit 1; }
rows unresolved
rows signin keycloak OIDCDiscoveryFailed

step "the in-cluster address with the private authority"
realm $INSIDE $CA
kc -n $NS get oidcconfig -o json | jq -e --arg n $NS --arg c $CA '[.items[].spec.tlsCA]==[{name:$c,namespace:$n,key:"ca.crt"},{name:$c,namespace:$n,key:"ca.crt"}]' > /dev/null \
  && pass "both OIDCConfigs carry spec.tlsCA in the API server" || fail "spec.tlsCA is not in both OIDCConfigs"
rows documents
rows signin keycloak ok
rows signin example-cli ok
rows issuer
rows stepup
echo "the sign-out while authn cannot reach the public address:"
rows signout unconfirmed out1

step "controls: another authority, none, no such Secret"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Another authority" -keyout $WK/other.key -out $WK/other.crt 2>/dev/null
kc -n $NS create secret generic other-ca --from-file=ca.crt=$WK/other.crt > /dev/null
realm $INSIDE other-ca; rows signin keycloak OIDCDiscoveryFailed
realm $INSIDE ""; rows signin keycloak OIDCDiscoveryFailed
realm $INSIDE no-such-secret; rows signin keycloak OIDCConfigLookupFailed
realm $INSIDE $CA; rows signin keycloak ok

step "Keycloak's certificate is renewed, one instance"
secret_fp() { kc -n $KNS get secret keycloak-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -outform DER | sha256sum | cut -d' ' -f1; }
served_fp() { kc -n $CNS exec client -- python3 -I /e2e/internal-address.py serving 2>/dev/null | grep -E '^[0-9a-f]{64}$'; }
OLDFP=$(secret_fp) OLDPOD=$(kc -n $KNS get pod keycloak-0 -o jsonpath='{.metadata.uid}')
[ "$(served_fp)" = "$OLDFP" ] && pass "Keycloak serves the certificate of its Secret" || fail "Keycloak serves another certificate"
py loop /tmp/stop /tmp/loop.log > $OUT/loop.out 2>&1 & LP=$!
sleep 40
SINCE=$(kc -n $CNS exec client -- date +%s)
# what cmctl renew does: the condition Issuing on the Certificate
kc -n $KNS get certificate keycloak-tls -o json | jq --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '.status.conditions=[(.status.conditions[]|select(.type!="Issuing")),{type:"Issuing",status:"True",reason:"ManuallyTriggered",message:"renewal asked for by the test",lastTransitionTime:$t,observedGeneration:.metadata.generation}]' \
  | kc replace --subresource=status -f - > $WK/renew.log 2>&1 && pass "a renewal is asked for" || { fail "renewal"; cat $WK/renew.log; }
changed() { [ "$(secret_fp)" != "$OLDFP" ]; }
waitfor 36 changed && pass "the Secret holds a new certificate after $(( $(date +%s) - SINCE )) s" || fail "the certificate was not renewed"
new_served() { [ "$(served_fp)" = "$(secret_fp)" ]; }
if waitfor 120 new_served; then pass "Keycloak serves the new certificate $(( $(date +%s) - SINCE )) s after the renewal began"; else fail "Keycloak still serves the old certificate after 10 minutes"; fi
waitfor 120 kc -n $KNS wait --for=condition=Ready keycloak/keycloak --timeout=5s || fail "Keycloak not Ready after the renewal"
[ "$(kc -n $KNS get pod keycloak-0 -o jsonpath='{.metadata.uid}')" = "$OLDPOD" ] && echo "INFO  the Keycloak pod is the same one: it read the new certificate while running" || echo "INFO  the operator replaced the Keycloak pod"
sleep 40; kc -n $CNS exec client -- touch /tmp/stop; wait $LP
kc -n $CNS exec client -- cat /tmp/loop.log > $OUT/loop.log
rows away /tmp/loop.log $SINCE
rows signin keycloak ok

step "the sign-out once authn can reach the public address"
PROXYIP=$(kc -n $KNS get svc public-proxy -o jsonpath='{.spec.clusterIP}')
kc -n kube-system get cm coredns -o json | jq --arg ip "$PROXYIP" --arg h $KC_HOST '.data.Corefile |= sub("\n    ready"; "\n    hosts {\n        \($ip) \($h)\n        fallthrough\n    }\n    ready")' | kc replace -f - > /dev/null
kc -n kube-system rollout restart deploy/coredns > /dev/null; must "the public host has an address in the cluster's DNS" kc -n kube-system rollout status deploy/coredns --timeout=180s
resolves() { kc -n $CNS exec client -- python3 -I -c "import socket,sys; sys.exit(socket.gethostbyname('$KC_HOST')!='$PROXYIP')"; }
waitfor 24 resolves && pass "it resolves to the proxy" || fail "the public host does not resolve"
echo "only the private authority in the Secret:"
rows signout unconfirmed out2
# A certificate may come without a line break at its end (trust-manager writes it so). Joined like that, two certificates share a line and authn can read neither.
kc -n $NS get secret $CA -o jsonpath='{.data.ca\.crt}' | base64 -d > $WK/private.crt
[ -z "$(tail -c1 $WK/private.crt)" ] && echo "INFO  the Secret $CA ends with a line break" || echo "INFO  the Secret $CA ends without a line break"
{ printf %s "$(cat $WK/private.crt)"; cat $WK/public.crt; } > $WK/joined.crt
{ cat $WK/private.crt; echo; cat $WK/public.crt; } > $WK/both.crt
[ "$(grep -cx -e '-----BEGIN CERTIFICATE-----' $WK/joined.crt)" = 1 ] && [ "$(grep -cx -e '-----BEGIN CERTIFICATE-----' $WK/both.crt)" = 2 ] && pass "two certificates, once joined on one line and once on lines of their own" || fail "the two files of certificates are not what this step needs"
echo "both authorities in the Secret, joined on one line:"
kc -n $NS create secret generic both-authorities --from-file=ca.crt=$WK/joined.crt > /dev/null
realm $INSIDE both-authorities
rows signin keycloak OIDCConfigInvalid
echo "the same Secret put right, each certificate on lines of its own; the next sign-in must work, without a wait:"
kc -n $NS create secret generic both-authorities --from-file=ca.crt=$WK/both.crt --dry-run=client -o yaml | kc replace -f - > /dev/null && pass "the Secret was replaced" || fail "the Secret was not replaced"
rows signout ended out3

step "the way back: both keys out together"
realm "" ""
specs > $OUT/specs-after.json
cmp -s $OUT/specs-before.json $OUT/specs-after.json && pass "the OIDCConfigs are those from before" || { fail "the OIDCConfigs differ from before"; diff $OUT/specs-before.json $OUT/specs-after.json; }
rows signin keycloak ok
rows signin example-cli ok

step "an OIDCConfig kind without spec.tlsCA (authn-crds $AUTHN_OLD)"
must "authn-crds $AUTHN_OLD" hm upgrade authn-crds ./authn-crds-$AUTHN_OLD.tgz -n $NS --wait
specs > $OUT/specs-old-kind.json
values "$INSIDE" $CA > $WK/values.yaml
if hm upgrade $REL $WK/realm -n $NS -f $WK/values.yaml > $WK/refused.log 2>&1; then fail "this chart with tlsCA was accepted"
else grep -q 'has no spec.tlsCA.*Install authn-crds >= 0.93.0 first' $WK/refused.log && pass "refused, naming authn-crds >= 0.93.0" || { fail "refused with another message"; tail -5 $WK/refused.log; }; fi
specs | cmp -s - $OUT/specs-old-kind.json && pass "nothing was changed by it" || fail "the OIDCConfigs changed"

echo; echo "SUMMARY internal-address FAIL=$FAILS keycloak chart $KCCHARTV, keycloak-config-kog $KOGV, authn $AUTHNV"
exit $(( FAILS > 100 ? 100 : FAILS ))
