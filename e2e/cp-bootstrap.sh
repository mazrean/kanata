#!/usr/bin/env bash
# cp-bootstrap.sh — M13 コントロールプレーン bootstrap スクリプト
#
# 責務:
#   1. PKI 生成: cluster CA / etcd CA / front-proxy CA / SA 鍵 および各証明書
#   2. kubeconfig 生成: admin.conf / controller-manager.conf / scheduler.conf
#   3. bootstrap token を自前 CP apiserver に登録し TOKEN_FILE へ書き出す
#   4. static pod manifest を STATIC_POD_DIR へ生成
#      - annotation kanata.io/static-pod: "true"
#      - annotation kanata.io/static-pod-ip: <固定IP>  (etcd / apiserver のみ)
#      - hostPath volume で PKI ディレクトリを /etc/kubernetes/pki にマウント
#
# 環境変数(e2e-m13.sh から export される):
#   CP_APISERVER_IP   : apiserver VM の vmnet 固定 IP (default: 192.168.200.2)
#   CP_ETCD_IP        : etcd VM の vmnet 固定 IP (default: 192.168.200.3)
#   CP_KUBECONFIG     : 生成する admin kubeconfig のパス
#   STATIC_POD_DIR    : manifest 出力先ディレクトリ
#   PKI_DIR           : PKI ファイル出力先 (default: ~/.kanata/pki)
#   TOKEN_FILE        : bootstrap token を書き出すファイル (default: ~/.kanata/m13-bootstrap-token)
#   K8S_VERSION       : K8s バージョン (default: v1.36.0)
#   ETCD_VERSION      : etcd イメージタグ (default: 3.5.16-0)
#
# 注記:
#   - openssl が必要。macOS Homebrew の openssl@3 を優先して使う。
#   - PKI_DIR はデフォルト ~/.kanata/pki (非 root 書込可)。
#     launchd 常駐時は /var/lib/kanata/pki に寄せること。
#   - bootstrap token は apiserver が起動した後にしか登録できない。
#     このスクリプトは apiserver の起動を待たず manifest と PKI だけ生成し、
#     TOKEN_FILE への token 書き出しは apiserver ヘルスチェック後に別途行う。
#     e2e-m13.sh の T1 で apiserver ready 後に token 登録を呼び出す。

set -euo pipefail

# ---------------------------------------------------------------------------
# 設定
# ---------------------------------------------------------------------------
# POD_SUBNET が与えられた場合は /24 の .2/.3 を CP IP のデフォルトとして使う。
# 明示指定(CP_APISERVER_IP/CP_ETCD_IP)があればそちらを優先する。
# これにより CP VM IP が常に netd bridge subnet と同一 /24 に収まりホストから到達可能になる。
POD_SUBNET="${POD_SUBNET:-}"
CP_APISERVER_IP="${CP_APISERVER_IP:-${POD_SUBNET:+${POD_SUBNET%.*}.2}}"
CP_APISERVER_IP="${CP_APISERVER_IP:-192.168.200.2}"
CP_ETCD_IP="${CP_ETCD_IP:-${POD_SUBNET:+${POD_SUBNET%.*}.3}}"
CP_ETCD_IP="${CP_ETCD_IP:-192.168.200.3}"
CP_KUBECONFIG="${CP_KUBECONFIG:-$HOME/.kanata/m13-cp.kubeconfig}"
STATIC_POD_DIR="${STATIC_POD_DIR:-$HOME/.kanata/static-pods}"
PKI_DIR="${PKI_DIR:-$HOME/.kanata/pki}"
TOKEN_FILE="${TOKEN_FILE:-$HOME/.kanata/m13-bootstrap-token}"
K8S_VERSION="${K8S_VERSION:-v1.36.0}"
ETCD_VERSION="${ETCD_VERSION:-3.5.16-0}"

# ---------------------------------------------------------------------------
# openssl の選択: macOS Homebrew openssl@3 を優先
# ---------------------------------------------------------------------------
if command -v /opt/homebrew/opt/openssl@3/bin/openssl >/dev/null 2>&1; then
    OPENSSL=/opt/homebrew/opt/openssl@3/bin/openssl
elif command -v /usr/local/opt/openssl@3/bin/openssl >/dev/null 2>&1; then
    OPENSSL=/usr/local/opt/openssl@3/bin/openssl
elif command -v openssl >/dev/null 2>&1; then
    OPENSSL=openssl
else
    echo "ERROR: openssl が見つかりません。Homebrew で openssl@3 をインストールしてください。" >&2
    exit 1
fi
OPENSSL_VERSION=$("$OPENSSL" version 2>/dev/null || echo "unknown")
echo "[cp-bootstrap] openssl: $OPENSSL ($OPENSSL_VERSION)"

# ---------------------------------------------------------------------------
# ディレクトリ準備
# ---------------------------------------------------------------------------
mkdir -p "$PKI_DIR" "$STATIC_POD_DIR" "$(dirname "$CP_KUBECONFIG")" "$(dirname "$TOKEN_FILE")"

# ---------------------------------------------------------------------------
# ユーティリティ
# ---------------------------------------------------------------------------
log() { echo "[cp-bootstrap] $*"; }

# CA 生成: gen_ca <output-prefix> <CN>
gen_ca() {
    local prefix="$1" cn="$2"
    if [ -f "${prefix}.crt" ] && [ -f "${prefix}.key" ]; then
        log "  CA 既存スキップ: ${prefix}.crt"
        return
    fi
    "$OPENSSL" genrsa -out "${prefix}.key" 2048 2>/dev/null
    "$OPENSSL" req -new -x509 -days 3650 -key "${prefix}.key" \
        -subj "/CN=${cn}" \
        -out "${prefix}.crt" \
        -extensions v3_ca \
        -addext "basicConstraints=critical,CA:TRUE" 2>/dev/null
    log "  CA 生成: ${prefix}.crt"
}

# 証明書生成: gen_cert <ca-prefix> <output-prefix> <CN> [SAN] [extended-key-usage] [ORG]
#
# openssl 3.x では x509 -req は -addext に非対応(req 専用フラグ)。
# 対策: CSR 生成時に -addext で SAN/EKU を埋め込み、
#       x509 署名時に -copy_extensions copy で CSR 拡張を証明書に転写する。
# ORG が指定された場合は -subj "/O=<ORG>/CN=<CN>" を使う。
#   kubeadm 準拠: admin cert は /O=system:masters/CN=kubernetes-admin が必要。
# エラー隠蔽を避けるため 2>/dev/null は鍵生成のみに限定し、
# CSR/署名の失敗は stderr に出力して set -euo pipefail で検知する。
gen_cert() {
    local ca_prefix="$1" out_prefix="$2" cn="$3"
    local san="${4:-}"
    local eku="${5:-}"
    local org="${6:-}"
    if [ -f "${out_prefix}.crt" ] && [ -f "${out_prefix}.key" ]; then
        log "  証明書既存スキップ: ${out_prefix}.crt"
        return
    fi
    "$OPENSSL" genrsa -out "${out_prefix}.key" 2048 2>/dev/null

    # -subj: ORG が指定されている場合は /O=<org>/CN=<cn>、それ以外は /CN=<cn>
    local subj="/CN=${cn}"
    [ -n "$org" ] && subj="/O=${org}/CN=${cn}"

    # CSR 生成: SAN/EKU は req 側の -addext で埋め込む(openssl 3.x 対応)
    local csr_path="${out_prefix}.csr"
    local req_extra_args=()
    [ -n "$san" ] && req_extra_args+=(-addext "subjectAltName=${san}")
    [ -n "$eku" ] && req_extra_args+=(-addext "extendedKeyUsage=${eku}")

    "$OPENSSL" req -new \
        -key "${out_prefix}.key" \
        -subj "$subj" \
        "${req_extra_args[@]}" \
        -out "$csr_path"

    # 署名: -copy_extensions copy で CSR の SAN/EKU 拡張を証明書に転写する
    "$OPENSSL" x509 -req -days 3650 \
        -CA "${ca_prefix}.crt" -CAkey "${ca_prefix}.key" \
        -CAcreateserial \
        -copy_extensions copy \
        -in "$csr_path" \
        -out "${out_prefix}.crt"

    rm -f "$csr_path"
    log "  証明書生成: ${out_prefix}.crt"
}

# kubeconfig 生成: gen_kubeconfig <output-path> <cluster-name> <apiserver-url>
#                                  <ca-cert> <client-cert> <client-key>
gen_kubeconfig() {
    local out_path="$1" cluster_name="$2" apiserver="$3"
    local ca_cert="$4" client_cert="$5" client_key="$6"
    local context_name="${cluster_name}-admin"

    local ca_b64 client_cert_b64 client_key_b64
    ca_b64=$(base64 < "$ca_cert" | tr -d '\n')
    client_cert_b64=$(base64 < "$client_cert" | tr -d '\n')
    client_key_b64=$(base64 < "$client_key" | tr -d '\n')

    cat > "$out_path" <<KUBECONFIG
apiVersion: v1
kind: Config
clusters:
- cluster:
    certificate-authority-data: ${ca_b64}
    server: ${apiserver}
  name: ${cluster_name}
contexts:
- context:
    cluster: ${cluster_name}
    user: ${context_name}
  name: ${context_name}
current-context: ${context_name}
users:
- name: ${context_name}
  user:
    client-certificate-data: ${client_cert_b64}
    client-key-data: ${client_key_b64}
KUBECONFIG
    log "  kubeconfig 生成: ${out_path}"
}

# ---------------------------------------------------------------------------
# PKI 生成
# ---------------------------------------------------------------------------
log "=== PKI 生成 === (出力先: $PKI_DIR)"

# 1. cluster CA
gen_ca "$PKI_DIR/ca" "kubernetes"

# 2. etcd CA
mkdir -p "$PKI_DIR/etcd"
gen_ca "$PKI_DIR/etcd/ca" "etcd-ca"

# 3. front-proxy CA
gen_ca "$PKI_DIR/front-proxy-ca" "front-proxy-ca"

# 4. SA 鍵ペア (RSA 2048)
if [ ! -f "$PKI_DIR/sa.key" ]; then
    "$OPENSSL" genrsa -out "$PKI_DIR/sa.key" 2048 2>/dev/null
    "$OPENSSL" rsa -in "$PKI_DIR/sa.key" -pubout -out "$PKI_DIR/sa.pub" 2>/dev/null
    log "  SA 鍵ペア生成: sa.key / sa.pub"
else
    log "  SA 鍵ペア既存スキップ"
fi

# 5. apiserver 証明書
# SAN: apiserver の固定IP, kubernetes.default.svc SAN, 127.0.0.1 (localhost fallback)
# ClusterIP range のデフォルト先頭アドレス 10.96.0.1 も含める
APISERVER_SAN="IP:${CP_APISERVER_IP},IP:127.0.0.1,IP:10.96.0.1,DNS:kubernetes,DNS:kubernetes.default,DNS:kubernetes.default.svc,DNS:kubernetes.default.svc.cluster.local"
gen_cert "$PKI_DIR/ca" "$PKI_DIR/apiserver" \
    "kube-apiserver" \
    "$APISERVER_SAN" \
    "serverAuth"

# 6. apiserver-kubelet-client 証明書 (system:masters グループで kubelet への認証)
gen_cert "$PKI_DIR/ca" "$PKI_DIR/apiserver-kubelet-client" \
    "kube-apiserver-kubelet-client" \
    "" \
    "clientAuth"

# 7. front-proxy-client 証明書
gen_cert "$PKI_DIR/front-proxy-ca" "$PKI_DIR/front-proxy-client" \
    "front-proxy-client" \
    "" \
    "clientAuth"

# 8. etcd server 証明書
mkdir -p "$PKI_DIR/etcd"
ETCD_SERVER_SAN="IP:${CP_ETCD_IP},IP:127.0.0.1,DNS:localhost"
gen_cert "$PKI_DIR/etcd/ca" "$PKI_DIR/etcd/server" \
    "etcd-server" \
    "$ETCD_SERVER_SAN" \
    "serverAuth,clientAuth"

# 9. etcd peer 証明書
gen_cert "$PKI_DIR/etcd/ca" "$PKI_DIR/etcd/peer" \
    "etcd-peer" \
    "$ETCD_SERVER_SAN" \
    "serverAuth,clientAuth"

# 10. etcd healthcheck-client 証明書
gen_cert "$PKI_DIR/etcd/ca" "$PKI_DIR/etcd/healthcheck-client" \
    "kube-etcd-healthcheck-client" \
    "" \
    "clientAuth"

# 11. apiserver-etcd-client 証明書 (apiserver が etcd に接続するため)
gen_cert "$PKI_DIR/etcd/ca" "$PKI_DIR/apiserver-etcd-client" \
    "kube-apiserver-etcd-client" \
    "" \
    "clientAuth"

# 12. controller-manager クライアント証明書
gen_cert "$PKI_DIR/ca" "$PKI_DIR/controller-manager" \
    "system:kube-controller-manager" \
    "" \
    "clientAuth"

# 13. scheduler クライアント証明書
gen_cert "$PKI_DIR/ca" "$PKI_DIR/scheduler" \
    "system:kube-scheduler" \
    "" \
    "clientAuth"

# 14. admin クライアント証明書 (kubeadm 準拠: O=system:masters/CN=kubernetes-admin)
#   admin.conf に使う。apiserver-kubelet-client 流用ではなく専用 cert を生成する。
#   system:masters グループにより cluster-admin 相当の権限が与えられる。
gen_cert "$PKI_DIR/ca" "$PKI_DIR/admin" \
    "kubernetes-admin" \
    "" \
    "clientAuth" \
    "system:masters"

log "=== PKI 生成完了 ==="

# ---------------------------------------------------------------------------
# kubeconfig 生成
# ---------------------------------------------------------------------------
log "=== kubeconfig 生成 ==="

APISERVER_URL="https://${CP_APISERVER_IP}:6443"

# admin.conf — kubectl / kanata bootstrap に使う (kubeadm 準拠: O=system:masters/CN=kubernetes-admin)
# apiserver-kubelet-client 流用は不可: O=system:masters がないため Node 登録が 403 になる。
gen_kubeconfig "$CP_KUBECONFIG" \
    "m13-cp" \
    "$APISERVER_URL" \
    "$PKI_DIR/ca.crt" \
    "$PKI_DIR/admin.crt" \
    "$PKI_DIR/admin.key"

# controller-manager.conf
gen_kubeconfig "$PKI_DIR/controller-manager.conf" \
    "m13-cp" \
    "$APISERVER_URL" \
    "$PKI_DIR/ca.crt" \
    "$PKI_DIR/controller-manager.crt" \
    "$PKI_DIR/controller-manager.key"

# scheduler.conf
gen_kubeconfig "$PKI_DIR/scheduler.conf" \
    "m13-cp" \
    "$APISERVER_URL" \
    "$PKI_DIR/ca.crt" \
    "$PKI_DIR/scheduler.crt" \
    "$PKI_DIR/scheduler.key"

log "=== kubeconfig 生成完了 ==="

# ---------------------------------------------------------------------------
# static pod manifest 生成
# ---------------------------------------------------------------------------
log "=== static pod manifest 生成 === (出力先: $STATIC_POD_DIR)"

# etcd manifest
cat > "$STATIC_POD_DIR/etcd.yaml" <<ETCD_MANIFEST
apiVersion: v1
kind: Pod
metadata:
  name: etcd
  namespace: kube-system
  annotations:
    kanata.io/static-pod: "true"
    kanata.io/static-pod-ip: "${CP_ETCD_IP}"
spec:
  containers:
  - name: etcd
    image: registry.k8s.io/etcd:${ETCD_VERSION}
    command:
    - etcd
    - --advertise-client-urls=https://${CP_ETCD_IP}:2379
    - --cert-file=/etc/kubernetes/pki/etcd/server.crt
    - --client-cert-auth=true
    - --data-dir=/var/lib/etcd
    - --experimental-initial-corrupt-check=true
    - --experimental-watch-progress-notify-interval=5s
    - --initial-advertise-peer-urls=https://${CP_ETCD_IP}:2380
    - --initial-cluster=default=https://${CP_ETCD_IP}:2380
    - --key-file=/etc/kubernetes/pki/etcd/server.key
    - --listen-client-urls=https://0.0.0.0:2379
    - --listen-metrics-urls=http://0.0.0.0:2381
    - --listen-peer-urls=https://0.0.0.0:2380
    - --name=default
    - --peer-cert-file=/etc/kubernetes/pki/etcd/peer.crt
    - --peer-client-cert-auth=true
    - --peer-key-file=/etc/kubernetes/pki/etcd/peer.key
    - --peer-trusted-ca-file=/etc/kubernetes/pki/etcd/ca.crt
    - --snapshot-count=10000
    - --trusted-ca-file=/etc/kubernetes/pki/etcd/ca.crt
    livenessProbe:
      failureThreshold: 8
      httpGet:
        host: ${CP_ETCD_IP}
        path: /health?exclude=NOSPACE&serializable=true
        port: 2381
        scheme: HTTP
      initialDelaySeconds: 10
      periodSeconds: 10
      timeoutSeconds: 15
    resources:
      requests:
        cpu: 100m
        memory: 100Mi
    volumeMounts:
    - mountPath: /var/lib/etcd
      name: etcd-data
    - mountPath: /etc/kubernetes/pki/etcd
      name: etcd-certs
      readOnly: true
  volumes:
  - name: etcd-data
    emptyDir: {}
  - name: etcd-certs
    hostPath:
      path: ${PKI_DIR}/etcd
      type: DirectoryOrCreate
  restartPolicy: Always
ETCD_MANIFEST
log "  manifest 生成: etcd.yaml"

# kube-apiserver manifest
cat > "$STATIC_POD_DIR/kube-apiserver.yaml" <<APISERVER_MANIFEST
apiVersion: v1
kind: Pod
metadata:
  name: kube-apiserver
  namespace: kube-system
  annotations:
    kanata.io/static-pod: "true"
    kanata.io/static-pod-ip: "${CP_APISERVER_IP}"
spec:
  containers:
  - name: kube-apiserver
    image: registry.k8s.io/kube-apiserver:${K8S_VERSION}
    command:
    - kube-apiserver
    - --advertise-address=${CP_APISERVER_IP}
    - --allow-privileged=true
    - --authorization-mode=Node,RBAC
    - --client-ca-file=/etc/kubernetes/pki/ca.crt
    - --enable-bootstrap-token-auth=true
    - --etcd-cafile=/etc/kubernetes/pki/etcd/ca.crt
    - --etcd-certfile=/etc/kubernetes/pki/apiserver-etcd-client.crt
    - --etcd-keyfile=/etc/kubernetes/pki/apiserver-etcd-client.key
    - --etcd-servers=https://${CP_ETCD_IP}:2379
    - --kubelet-client-certificate=/etc/kubernetes/pki/apiserver-kubelet-client.crt
    - --kubelet-client-key=/etc/kubernetes/pki/apiserver-kubelet-client.key
    - --kubelet-preferred-address-types=InternalIP,ExternalIP,Hostname
    - --proxy-client-cert-file=/etc/kubernetes/pki/front-proxy-client.crt
    - --proxy-client-key-file=/etc/kubernetes/pki/front-proxy-client.key
    - --requestheader-allowed-names=front-proxy-client
    - --requestheader-client-ca-file=/etc/kubernetes/pki/front-proxy-ca.crt
    - --requestheader-extra-headers-prefix=X-Remote-Extra-
    - --requestheader-group-headers=X-Remote-Group
    - --requestheader-username-headers=X-Remote-User
    - --secure-port=6443
    - --service-account-issuer=https://kubernetes.default.svc.cluster.local
    - --service-account-key-file=/etc/kubernetes/pki/sa.pub
    - --service-account-signing-key-file=/etc/kubernetes/pki/sa.key
    - --service-cluster-ip-range=10.96.0.0/12
    - --tls-cert-file=/etc/kubernetes/pki/apiserver.crt
    - --tls-private-key-file=/etc/kubernetes/pki/apiserver.key
    livenessProbe:
      failureThreshold: 8
      httpGet:
        host: ${CP_APISERVER_IP}
        path: /livez
        port: 6443
        scheme: HTTPS
      initialDelaySeconds: 10
      periodSeconds: 10
      timeoutSeconds: 15
    readinessProbe:
      failureThreshold: 3
      httpGet:
        host: ${CP_APISERVER_IP}
        path: /readyz
        port: 6443
        scheme: HTTPS
      periodSeconds: 1
      timeoutSeconds: 15
    resources:
      requests:
        cpu: 250m
        memory: 256Mi
    volumeMounts:
    - mountPath: /etc/kubernetes/pki
      name: k8s-certs
      readOnly: true
  volumes:
  - name: k8s-certs
    hostPath:
      path: ${PKI_DIR}
      type: DirectoryOrCreate
  restartPolicy: Always
APISERVER_MANIFEST
log "  manifest 生成: kube-apiserver.yaml"

# kube-controller-manager manifest
# ノート: --kubeconfig/--authentication-kubeconfig/--authorization-kubeconfig は
#   pki dir マウント(/etc/kubernetes/pki)内のパスを使う。
#   kanata virtiofs が複数ファイルマウントを捌けず pki dir ごと壊れるため、
#   kubeconfig 単独ファイルマウントは使わない(apiserver が単一 dir で動く根拠)。
# ノート: livenessProbe(127.0.0.1:10257)は kanata がホスト netns からプローブするため
#   VM 内 loopback に届かず crashloop になる。M13 では除去し M14 で対応。
cat > "$STATIC_POD_DIR/kube-controller-manager.yaml" <<CM_MANIFEST
apiVersion: v1
kind: Pod
metadata:
  name: kube-controller-manager
  namespace: kube-system
  annotations:
    kanata.io/static-pod: "true"
spec:
  containers:
  - name: kube-controller-manager
    image: registry.k8s.io/kube-controller-manager:${K8S_VERSION}
    command:
    - kube-controller-manager
    - --allocate-node-cidrs=true
    - --authentication-kubeconfig=/etc/kubernetes/pki/controller-manager.conf
    - --authorization-kubeconfig=/etc/kubernetes/pki/controller-manager.conf
    - --bind-address=0.0.0.0
    - --client-ca-file=/etc/kubernetes/pki/ca.crt
    - --cluster-cidr=10.244.0.0/16
    - --cluster-name=m13-cp
    - --cluster-signing-cert-file=/etc/kubernetes/pki/ca.crt
    - --cluster-signing-key-file=/etc/kubernetes/pki/ca.key
    - --controllers=*,bootstrapsigner,tokencleaner
    - --kubeconfig=/etc/kubernetes/pki/controller-manager.conf
    - --leader-elect=false
    - --requestheader-client-ca-file=/etc/kubernetes/pki/front-proxy-ca.crt
    - --root-ca-file=/etc/kubernetes/pki/ca.crt
    - --service-account-private-key-file=/etc/kubernetes/pki/sa.key
    - --service-cluster-ip-range=10.96.0.0/12
    - --use-service-account-credentials=true
    resources:
      requests:
        cpu: 200m
        memory: 128Mi
    volumeMounts:
    - mountPath: /etc/kubernetes/pki
      name: k8s-certs
      readOnly: true
  volumes:
  - name: k8s-certs
    hostPath:
      path: ${PKI_DIR}
      type: DirectoryOrCreate
  restartPolicy: Always
CM_MANIFEST
log "  manifest 生成: kube-controller-manager.yaml"

# kube-scheduler manifest
# ノート: --kubeconfig/--authentication-kubeconfig/--authorization-kubeconfig は
#   pki dir マウント(/etc/kubernetes/pki)内のパスを使う(cm と同じ理由)。
# ノート: livenessProbe(127.0.0.1:10259)は M13 では除去。M14 で対応。
cat > "$STATIC_POD_DIR/kube-scheduler.yaml" <<SCHED_MANIFEST
apiVersion: v1
kind: Pod
metadata:
  name: kube-scheduler
  namespace: kube-system
  annotations:
    kanata.io/static-pod: "true"
spec:
  containers:
  - name: kube-scheduler
    image: registry.k8s.io/kube-scheduler:${K8S_VERSION}
    command:
    - kube-scheduler
    - --authentication-kubeconfig=/etc/kubernetes/pki/scheduler.conf
    - --authorization-kubeconfig=/etc/kubernetes/pki/scheduler.conf
    - --bind-address=0.0.0.0
    - --kubeconfig=/etc/kubernetes/pki/scheduler.conf
    - --leader-elect=false
    resources:
      requests:
        cpu: 100m
        memory: 64Mi
    volumeMounts:
    - mountPath: /etc/kubernetes/pki
      name: k8s-certs
      readOnly: true
  volumes:
  - name: k8s-certs
    hostPath:
      path: ${PKI_DIR}
      type: DirectoryOrCreate
  restartPolicy: Always
SCHED_MANIFEST
log "  manifest 生成: kube-scheduler.yaml"

log "=== static pod manifest 生成完了 ==="

# ---------------------------------------------------------------------------
# 完了サマリ
# ---------------------------------------------------------------------------
echo ""
echo "[cp-bootstrap] 完了サマリ"
echo "  PKI_DIR     : $PKI_DIR"
echo "  CP_KUBECONFIG: $CP_KUBECONFIG"
echo "  STATIC_POD_DIR: $STATIC_POD_DIR"
echo "  apiserver IP: $CP_APISERVER_IP"
echo "  etcd IP     : $CP_ETCD_IP"
echo ""
echo "[cp-bootstrap] 次のステップ:"
echo "  1. kanata を --static-pod-path $STATIC_POD_DIR で起動"
echo "  2. apiserver が起動したら bootstrap token を登録:"
echo "     kubectl --kubeconfig $CP_KUBECONFIG create -f - <<EOF"
echo "     <bootstrap token Secret>"
echo "     EOF"
echo "  3. トークンを $TOKEN_FILE に書き出す"
echo ""
