# 03 — S3: K8s 1.36 WebSocket exec パススルー検証

- 調査日: 2026-06-12
- 状態: 完了
- 環境: CLT 26.5 / Swift 6.3.2 / kind v0.32.0 / K8s v1.36.1 / kubectl v1.36.1 / macOS 26 Apple Silicon

## GO / NO-GO 判定

**GO** — K8s 1.36 の `ExtendWebSocketsToKubelet` / `NodeDeclaredFeatures` フィーチャーゲートによる WebSocket パススルーは実動作が確認された。テスト (1)-(5) 全成立。

### 確認項目

| # | テスト内容 | 結果 | 実行コマンド / 実出力 |
|---|---|---|---|
| コーデックユニットテスト | `KubeletServerTests` 12 テスト全成功 | ✅ PASS | `swift test --filter KubeletServerTests` → 12 tests passed / exit=0 |
| Node 登録 | `kanata-spike` が `Ready` / InternalIP=192.168.1.33 | ✅ PASS | `kubectl get node kanata-spike -o wide` → STATUS=Ready / exit=0 |
| declaredFeatures | `["ExtendWebSocketsToKubelet"]` が apiserver に反映 | ✅ PASS | `kubectl get node kanata-spike -o jsonpath='{.status.declaredFeatures}'` → `["ExtendWebSocketsToKubelet"]` / exit=0 |
| Pod 登録 | `kanata-spike-pod` が `Running` 1/1 | ✅ PASS | `kubectl get pod kanata-spike-pod -n default` → STATUS=Running / exit=0 |
| テスト [1] non-tty stdout | `hello` が stdout に返ってきた | ✅ PASS | `kubectl exec -- echo hello` → stdout=`hello` / exit=0 |
| テスト [2] stderr 分離 | ch2 で受信、ch1 は空 | ✅ PASS | `kubectl exec -- sh -c 'echo err >&2'` → stdout='' / stderr=`err` / exit=0 |
| テスト [3] stdin half-close | プロセスが cat 出力を返して正常終了 | ✅ PASS | `printf 'hello-stdin' \| kubectl exec -i -- cat` → stdout=`hello-stdin` / exit=0 |
| テスト [4] -it tty + resize | PTY 割り当て・resize ch4 受信 | ✅ PASS | `script -q /dev/null kubectl exec -it -- sh -c 'tty; exit 0'` → `/dev/ttys003` / exit=0。サーバーログ: `tty=true`, `resize 0x0` |
| テスト [5] exit code 伝播 | kubectl が exit code 3 で終了 | ✅ PASS | `kubectl exec -- sh -c 'exit 3'` → `command terminated with exit code 3` / exit=3 |
| テスト [6] 10MB 大出力 | 10485760 バイト欠損なく受信 | ✅ PASS | `kubectl exec -- dd if=/dev/zero bs=1048576 count=10 \| wc -c` → `10485760` / exit=0 |
| テスト [7] ネガティブ: declaredFeatures 削除 | SPDY フォールバックが起動し exec が失敗 | ✅ PASS | 下記参照 |

### テスト [7] ネガティブ確認の詳細

```
# declaredFeatures を [] に patch (WebSocket パススルー無効化)
$ kubectl --context kind-kanata-dev patch node kanata-spike \
    --subresource=status --type=merge -p '{"status":{"declaredFeatures":[]}}'
node/kanata-spike patched  (exit=0)

# exec を実行 (apiserver が SPDY で接続しようとする)
$ kubectl --context kind-kanata-dev exec -n default kanata-spike-pod \
    --request-timeout=15s -- echo neg-test
error: Internal error occurred: error sending request: Post \
  "https://192.168.1.33:10250/exec/default/kanata-spike-pod/spike?command=echo&command=neg-test&error=1&output=1": \
  unexpected EOF  (exit=1)
```

**解釈**: `declaredFeatures` が空になると apiserver は WebSocket パススルーを使わず SPDY プロトコルで接続しようとする。kanata は WebSocket のみ対応しているため、SPDY upgrade リクエストが `unexpected EOF` で失敗する。これは「declaredFeatures が無いと WebSocket パススルーが発動しない」ことの直接証拠。

apiserver デフォルトログレベル (verbosity=0) では exec トランザクションの詳細行は記録されない。上記の kubectl 側エラーメッセージがフォールバック発動の証拠として記録する。

### 確認できた技術的事実

1. **featureGates 設定**: `e2e/kind/cluster.yaml` のトップレベル `featureGates` フィールドが apiserver/kubelet の両方に配布される
2. **declaredFeatures 型**: `[]string` — SwiftkubeModel 非対応のため `kubectl patch --subresource=status --type=merge` で対処
3. **TLS**: apiserver は `--kubelet-certificate-authority` を使わず自己署名証明書を許容する
4. **到達性**: kind コンテナ→Mac の IPv4 直接接続が成立(Mac 実 IP: 192.168.1.33/en0)
5. **サブプロトコル**: apiserver は `v5.channel.k8s.io` ヘッダーを持つ WebSocket リクエストをそのままパススルーする
6. **コーデック**: 先頭 1 バイトがチャネル ID(0=stdin, 1=stdout, 2=stderr, 3=error, 4=resize, 255=StreamClose)
7. **stdout/stderr 分離**: non-tty exec では stdout→ch1 / stderr→ch2 が正しく分離される(PTY では混在するため tty フラグで分岐が必要)
8. **stdin half-close**: kubectl が stdin EOF を StreamClose(ch255, payload=0x00)として送信。サーバーがこれを受け取って stdin を閉じると、子プロセスが EOF を検出して正常終了する。kubectl stderr に `Unknown stream, discarding message id=255` の警告が出るが、これは kubectl v1.36.1 が StreamClose を受信側では使わないためで、データ受信には影響しない
9. **exit code**: ch3 `metav1.Status` JSON の `causes[].message` に文字列として埋め込まれた exit code を apiserver が解釈し、kubectl の終了コードとして伝播される
10. **query string**: kubectl は `command` パラメータの値を `application/x-www-form-urlencoded` 形式(`+` = スペース)で送信する。サーバーは `+` を `%20` に置換してから percent-decode する必要がある(Hummingbird の `URI.queryParameters` はこれを自動では行わない)

## 1. クラスタセットアップ

### 1.1 クラスタ起動

```bash
mise exec -- kind create cluster --name kanata-dev --config e2e/kind/cluster.yaml
# または
make kind-up
```

`e2e/kind/cluster.yaml` のトップレベル `featureGates` フィールドで `ExtendWebSocketsToKubelet: true` / `NodeDeclaredFeatures: true` を指定。

**確認結果**:
- ノード `kanata-dev-control-plane` が `Ready` になることを確認
- apiserver の起動フラグに `--feature-gates=ExtendWebSocketsToKubelet=true,NodeDeclaredFeatures=true` が渡っていることを確認

```
$ kubectl --context kind-kanata-dev -n kube-system get pod -l component=kube-apiserver \
    -o jsonpath='{.items[0].spec.containers[0].command}' | tr ',' '\n' | grep feature
"--feature-gates=ExtendWebSocketsToKubelet=true
NodeDeclaredFeatures=true"
```

### 1.2 survey 未検証事項の解消結果

#### #4 — `Node.status.declaredFeatures` のフィールド形状 ✅ 解消

```
$ kubectl explain node.status.declaredFeatures
KIND:       Node
VERSION:    v1

FIELD: declaredFeatures <[]string>

DESCRIPTION:
    DeclaredFeatures represents the features related to feature gates that are
    declared by the node.
```

**型: `[]string`**。kind 組み込みの kubelet が自動で宣言した値:
```
["ExtendWebSocketsToKubelet", "InPlacePodLevelResourcesVerticalScaling",
 "InPlacePodVerticalScalingInitContainers", "RestartAllContainersOnContainerExits"]
```

kanata が fake Node を作成する際は `status.declaredFeatures: ["ExtendWebSocketsToKubelet"]` を JSON 配列文字列として PUT すればよい(SwiftkubeModel に無ければ raw JSON で PUT)。

#### #5 — apiserver に `--kubelet-certificate-authority` が無いことの確認 ✅ 解消

```
$ kubectl -n kube-system get pod -l component=kube-apiserver \
    -o jsonpath='{.items[0].spec.containers[0].command}' | tr ',' '\n' \
    | grep -E 'kubelet|certificate'
```

出力:
```
"--kubelet-client-certificate=/etc/kubernetes/pki/apiserver-kubelet-client.crt"
"--kubelet-client-key=/etc/kubernetes/pki/apiserver-kubelet-client.key"
"--kubelet-preferred-address-types=InternalIP,ExternalIP,Hostname"
```

`--kubelet-certificate-authority` は**存在しない**。kanata の自己署名証明書で HTTPS :10250 を提供すれば apiserver からの接続が通る。

#### #6 — kind ノード → Mac :10250 の到達性 ✅ 解消

- kind ノード IP: `172.18.0.2`(kind ブリッジ `172.18.0.0/16`)
- Mac IP: `192.168.1.33`(en0)、ゲートウェイ: `172.18.0.1`
- `host.docker.internal`: IPv6 のみ解決(`fdc4:f303:9324::254`)。IPv4 未解決

到達性確認:
```
$ docker exec kanata-dev-control-plane curl -v -m 3 http://192.168.1.33:1
* connect to 192.168.1.33 port 1 from 172.18.0.2 port 58512
* connect failed: Connection refused (2ms)
```

`Connection refused`(タイムアウトではなく即時拒否)= TCP 層での到達は成立。**kanata の HTTPS サーバは `0.0.0.0:10250` でリッスンすれば kind ノードから `192.168.1.33:10250` で接続できる**。

`host.docker.internal` は IPv4 未解決のため、fake Node の InternalIP には Mac の実 IP(`192.168.1.33`)を指定すること。

## 2. Swift 実装

### 2.1 実装ファイル

- `Sources/KubeletServer/WebSocketCodec.swift` — v5.channel.k8s.io コーデック本実装(捨てない)
- `Tests/KubeletServerTests/WebSocketCodecTests.swift` — 12 ユニットテスト
- `Sources/spikes/spike-s3-exec-server/main.swift` — スパイク本体

### 2.2 v5.channel.k8s.io コーデック仕様

| ch | 方向 | 内容 |
|---|---|---|
| 0 | →サーバ | stdin |
| 1 | →クライアント | stdout |
| 2 | →クライアント | stderr |
| 3 | →クライアント | `metav1.Status` JSON(終了コード伝播) |
| 4 | 双方向 | resize JSON `{"Width":w,"Height":h}` |
| 255 | 双方向 | StreamClose。ペイロード 1 バイト = 閉じたチャネル ID |

終了時 ch3 ペイロード:
- 成功: `{"metadata":{},"status":"Success"}`
- 非ゼロ: `{"status":"Failure","reason":"NonZeroExitCode","details":{"causes":[{"reason":"ExitCode","message":"<code>"}]}}`

### 2.3 テストマトリクス(make spike-s3-test)

| # | テスト | GO 条件 | 実結果 |
|---|---|---|---|
| 1 | non-tty stdout: `echo hello` | stdout に `hello` | PASS: stdout=`hello` / exit=0 |
| 2 | stderr 分離: `echo err >&2` | ch2 で受信、ch1 は空 | PASS: stdout='' / stderr=`err` / exit=0 |
| 3 | stdin half-close: `printf data \| kubectl exec -i -- cat` | StreamClose(ch 255)後にプロセス終了 | PASS: stdout=`hello-stdin` / exit=0 |
| 4 | `-it` 対話 + resize | ch4 受信ログに Width/Height | PASS: tty=`/dev/ttys003` / サーバーログ `resize 0x0` / exit=0 |
| 5 | exit code 伝播: `exit 3` | kubectl が exit code 3 で終了 | PASS: exit=3 |
| 6 | 10MB 大出力 | 欠損なく受信 | PASS: 10485760 bytes / exit=0 |
| 7 | ネガティブ: declaredFeatures 削除 | SPDY フォールバック発動で exec 失敗 | PASS: `unexpected EOF` / exit=1 |

GO 基準: テスト (1)-(5) 全成立。 **→ GO 確定**

## 3. 解消済み事項 / M1 への引き継ぎ事項

| # | 内容 | 結果 |
|---|---|---|
| 1 | v5 コーデックの Swift 実装 | ✅ `WebSocketCodec.swift` として実装済み |
| 2 | SwiftkubeClient 0.26.0 が Swift 6.3.2 でビルドできるか | ✅ CLT 26.5 でビルド成功 |
| 3 | fake Node PUT 時の `status.declaredFeatures` フィールドの SwiftkubeModel 有無 | SwiftkubeModel 非対応。M1 では raw HTTP(AsyncHTTPClient + x509 クライアント証明書)で実装すること |
| 4 | tty/non-tty の exec ハンドラ分岐 | PTY モード(tty=true)と Pipe モード(tty=false)を実装。Pipe モードで stdout/stderr を ch1/ch2 に分離 |
| 5 | query string の URL デコード | kubectl が `+` をスペースとして送信するため、`+`→`%20` 変換後に percent-decode が必要 |
| 6 | exec server ポート競合(前プロセス残留) | スパイク固有の問題。`make spike-s3-test` で起動前に `lsof -ti:10250 | xargs kill -9` を実行して対処済み |

## 再現手順

```bash
# クラスタ起動(Docker 必要)
make kind-up

# featureGates 確認
kubectl --context kind-kanata-dev -n kube-system get pod \
  -l component=kube-apiserver \
  -o jsonpath='{.items[0].spec.containers[0].command}' | tr ',' '\n' | grep feature

# テストマトリクス全実行
make spike-s3-test
```
