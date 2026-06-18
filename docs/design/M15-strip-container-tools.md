# M15: コンテナイメージ内ツール依存の剥離 (kanata-probe)

## ゴール

probe (httpGet/tcpSocket) と resolv.conf 注入が、コンテナイメージに
`sh` / `curl` / `wget` / `nc` / `printf` がバンドルされている前提になっている。
distroless / scratch ベースのイメージでは probe が偽陰性・resolv.conf 注入が無音失敗する。

**これらコンテナイメージ内ツールへの依存を完全に剥がす。**

## アーキ制約 (調査済み・前提)

- shim は **macOS host プロセス**。`pod.execInContainer` は host shim → gRPC(UDS)
  → vsock → VM 内 vminitd → コンテナ netns 内で execve、という経路。
- host から podIP への直結は **ADR-0005 の非対称ルーティングで不可** → host ネイティブ probe 不可。
- vminitd は Apple 公開 OCI イメージ (`vminit:0.33.4`) で **改変不可**。
- よって「Pod netns 内で TCP を張る」手段は `execInContainer` のみ。
- Pod 内コンテナは VM root netns を共有 (pause コンテナは無い)。
- virtiofs 共有 (`Mount.share`) で hostPath を VM にマウントする機構は既存
  (`KanataPodShim.swift:883-902`, PKI 用 share が M13 にある)。

## 採用方針

**kanata 製の小さな静的バイナリ `kanata-probe` を virtiofs で全 Pod VM に注入し、
`execInContainer` で絶対パス起動する。** コンテナイメージのバイナリ・PATH に一切依存しない。

- 言語: **Go** (`CGO_ENABLED=0 GOOS=linux GOARCH=arm64`)。追加ツール無しで完全静的 ARM64。
  net/http・net 標準で http/tcp probe が自然。起動数 ms。
- probe も resolv.conf 書き込みも **この 1 バイナリのサブコマンド**で実行する。

## kanata-probe バイナリ仕様

単一マルチコールバイナリ。exit code で結果を返す (0=成功, 非0=失敗)。

```
kanata-probe httpget --url <URL> --timeout <sec> [--insecure] [--header 'K: V']...
    HTTP/HTTPS GET。ステータス 200-399 で exit 0、それ以外/接続失敗で exit 1。
    --insecure で TLS 検証スキップ (kubelet 同等; https のとき付与)。

kanata-probe tcp --host <H> --port <P> --timeout <sec>
    TCP connect 成立で exit 0、失敗/タイムアウトで exit 1。

kanata-probe writefile --path <PATH>
    stdin の内容を <PATH> へ書き込む (resolv.conf 用)。成功で exit 0。
    親ディレクトリ作成・既存上書き。
```

- 引数は execve 直叩き (シェルを介さない) → クォート/エスケープ不要。
- ビルド: `-ldflags '-s -w'` でサイズ最小化。出力 1 ファイル。

## 注入方式

- 配置先 (host): ビルド成果物を固定パス (例 `.build/kanata-probe/kanata-probe`) に置く。
- shim は全 Pod VM に、そのバイナリを含むディレクトリを **ro virtiofs share** でマウント。
  - destination 例: `/run/kanata/bin/` (各コンテナの mnt ns から見えること)。
  - 既存 `buildVolumeMounts` / `Mount.share` の隣に kanata 専用 share を 1 本追加する。
- 起動は絶対パス: `/run/kanata/bin/kanata-probe httpget ...`。

### ⚠ 最大リスク: virtiofs mount したバイナリを execve できるか

- virtiofs マウントが noexec の可能性 / 実行ビットの扱いを **Phase 0 で先行検証する**。
- NG の場合の代替 (優先順):
  1. mount オプションで exec 許可できるか
  2. initfs (vminit ext4) 側にバイナリを焼き込む
  3. コンテナ rootfs overlay の lowerdir に追加投入
- このスパイクが全体の前提。**ここを最初に潰す。**

## Swift 側 書き換え点

### `Sources/PodController/ProbeRunner.swift`
- `httpGetProbeCommand` / `tcpSocketProbeCommand` を `sh -c ...` から
  `["/run/kanata/bin/kanata-probe", "httpget"/"tcp", ...]` に置換。
- `shSingleQuote` ヘルパは不要化 (execve 直叩き)。
- バイナリ絶対パスは定数化 (注入 destination と一致させる)。

### `Sources/kanata-pod-shim/KanataPodShim.swift`
- `injectResolvConf` (904-942) を `sh -c "printf ... > /etc/resolv.conf"` から
  `["/run/kanata/bin/kanata-probe", "writefile", "--path", "/etc/resolv.conf"]`
  + stdin に内容、へ置換。
- VM 構築/コンテナ mount 構築箇所に kanata-probe virtiofs share 注入を追加。

## ビルド / 配布

- `kanata-probe` の Go module を新設 (Swift Package 外、例 `tools/kanata-probe/`)。
- Makefile に static ARM64 ビルドターゲット追加。kanata 本体ビルドの依存に組み込む。
- 成果物パス・`.gitignore` を調整。

## 検証 (e2e)

- **distroless / scratch ベース** (sh/curl/nc/printf 無し) の Pod で:
  - httpGet probe / tcpSocket probe が PASS する。
  - resolv.conf 注入が成功する (コンテナ内 /etc/resolv.conf に内容が入る)。
- 既存の probe e2e がリグレッションしない。

## チーム分担 (5 / 実装は全員 Sonnet)

- **P0-spike (inject 担当)**: virtiofs mount バイナリの execve 可否スパイク検証 (最優先)。
- **probe-bin**: kanata-probe Go バイナリ実装 + Makefile static ARM64 ビルド。
- **shim-inject**: shim 側 virtiofs 注入配線 + injectResolvConf 置換。
- **probe-rewrite**: ProbeRunner.swift の http/tcp コマンド生成置換。
- **e2e**: distroless/scratch 検証 e2e + テスト + リグレッション確認。

### フェーズ
- Phase 0: execve 可否スパイク (前提リスク潰し) + probe-bin 最小版を並行。
- Phase 1: 検証 OK 後、本実装を並行 (probe-bin 完成 / shim-inject / probe-rewrite)。
- Phase 2: 結線・ビルド通し・e2e。
