# ADR-0009 — CreatePod 同期モデル・init 実行中 phase 粒度・virtiofs per-container readOnly の繰り延べ

- Status: Accepted
- Date: 2026-06-13
- Deciders: team-lead, vm-track

## Context

`kanata-pod-shim` の `CreatePod` RPC は同期モデルを採用している。具体的には：

1. init containers を順序実行し、各 init が exit 0 で完了するまで次に進まない
2. 全 init 完了後に本体コンテナを全て起動する
3. 本体コンテナが起動し終えた時点で `CreatePodResponse` を返す

この設計により、`startPod` の呼び出し元 (`PodRuntimeImpl`) が応答を受け取った時点で「init 順序保証が満たされ、本体コンテナが起動済み」であることが保証される。

**失われる可視性**: init 実行中の Kubernetes `PodInitializing` phase および `Init:0/N` 中間状態がコントロールプレーンに伝わらない。kanata 側から見ると Pod は `Pending` → `Running` と遷移し、init 実行中の細粒度状態が欠落する。

**init 失敗時の挙動**: `restartPolicy: Never` の Pod で init container が非ゼロ exit した場合、shim は CreatePod RPC をエラーで返す。`PodController` がこれを受けて `failPod` を呼び、Pod は `Failed` phase になる。これは K8s の仕様通り (restartPolicy: Never では init 失敗 = 再試行なし + Pod Failed)。バックオフ再試行が必要なのは `OnFailure` / `Always` のケースであり M6 restartPolicy の領分。

**タイムアウトリスク**: init + 本体コンテナの OCI イメージを初回 pull する場合、CreatePod RPC が現在の 300s タイムアウトを超えうる。e2e では事前 pull (warm cache) 前提で回避している。

## Decision

M3 では CreatePod 同期モデルを維持する。init 順序の正しさは shim 内の `waitContainer` シーケンスで保証されており、M3 受け入れ基準 (init が app より先に完走すること) を満たす。`PodInitializing` / `Init:N` の細粒度 phase 表示は実装しない。

init 失敗時の挙動も現実装のまま: restartPolicy: Never では「1回失敗 → Pod Failed」が K8s 仕様として正しい。

## Consequences

**既知制約**:
- init 実行中は `kubectl get pod` で phase が `Pending` のまま表示される。`Init:0/1` のような中間表示はない。
- 初回イメージ pull を含む Pod では CreatePod タイムアウト (300s) を超えるリスクがある。e2e では事前 pull で回避しているが、本番利用時は shim 側タイムアウトの延長または非同期モデルへの移行を検討すること。
- **per-container readOnly は in-guest で強制されない**: virtiofs デバイスは同一 hostPath に対して 1 つ作られ ro/rw が共有される。shim は全コンテナ横断の union-rw ルール（1 つでも rw マウントがあればデバイスは rw）でデバイスの ro を決定する。そのため `readOnly: true` を指定したコンテナも、同一ボリュームを別コンテナが rw でマウントしていれば技術的には書き込める。ConfigMap / Secret のような単一消費者ボリューム（全コンテナが ro でマウント）は正しく ro になる。in-guest per-container ro 強制（bind mount に ro オプションを付ける）は将来マイルストーンで対応する。

**将来の再検討トリガー**:
- M6 restartPolicy (OnFailure / Always): init バックオフ再試行が必要になり、同期モデルでは対応しにくくなる可能性がある。非同期 CreatePod + streaming status への移行を検討。
- M6 probes (liveness / readiness / startup): status 忠実度が高まり、init 実行中の細粒度 phase が求められる。
- 大きなイメージ (数 GB) の初回 pull: タイムアウト問題が顕在化したタイミングで対処。
