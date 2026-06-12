# 01 — S1 スパイク: LinuxPod で 1 VM 複数コンテナ

- 対象: containerization 0.33.4 / LinuxPod (experimental)
- 実装: `Sources/spikes/spike-s1-pod/`
- 実行日: 2026-06-12
- 状態: **実行完了**

## 検証目的

1. `LinuxPod` + `shareProcessNamespace=true` で 2 コンテナ(nginx + alpine sidecar)が 1 VM 内で動くことを確認
2. net ns 共有(sidecar から `wget http://127.0.0.1` で nginx に到達)
3. PID ns 共有(sidecar の `ps aux` に nginx が見える)
4. cgroup limits(各コンテナに個別 memoryInBytes 設定が反映)
5. **最重要**: `stopContainer` 後の `startContainer` 再起動可否 → K8s `restartPolicy` の実装方式を決める
6. Phase 2: `VmnetNetwork` 1 枚アタッチ → Mac から `curl http://<vm-ip>` — entitlement のみで vmnet が動くかの初検証

## 実行方法

```bash
# CLT 26.5 (Swift 6.3.2) を使用
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
make build      # swift build + codesign
make spike-s1   # release ビルドで実行 (ArgumentParser の DEBUG チェック回避のため)
```

### 補足: Makefile の BUILD_DIR について

`swift build` (CLT 環境) は `.build/arm64-apple-macosx/{debug,release}/` に出力する。
`spike-sN` ターゲットは ArgumentParser の `#if DEBUG` 時の `AsyncParsableCommand` チェック
(`failAsyncPlatform`) を回避するため release ビルドで実行する。

## 結果 (2026-06-12 実行)

### GO/NO-GO 判定

| 検証項目 | 結果 | 備考 |
|---|---|---|
| net ns 共有 | **PASS** | sidecar から `wget http://127.0.0.1` → nginx HTML 返却 (exit=0) |
| PID ns 共有 | **PASS** | sidecar `ps aux` に `nginx: master process` が見える |
| cgroup 制限反映 | **PASS** | cgroup v2: sidecar の `memory.max=67108864` (64 MiB 設定通り) |
| コンテナ再起動 | **FAIL** | `invalidState: "container sidecar must be in created state to start"` |
| Phase 2: vmnet curl | **PASS** | VM IP 192.168.65.2 に Mac から `curl` 成功、entitlement のみで動作 |

**判定: GO (条件付き)** — LinuxPod を Pod 基盤として採用。
net/PID ns・cgroup v2・vmnet は全 PASS。コンテナ単位再起動は不成立だが、ADR-0006 の代替 A (VM 再起動) で対応済み。

### 計測結果 (3 回目実行: Measurement バグ修正後・キャッシュあり)

| 項目 | 時間 |
|---|---|
| vminit pull | 0.6 ms (キャッシュ) |
| initfs 作成 | 391 ms |
| nginx pull | 1225 ms (キャッシュ) |
| nginx EXT4 unpack | 198 ms |
| alpine pull | 1300 ms (キャッシュ) |
| alpine EXT4 unpack | 76 ms |
| VM ブート (create) | **333 ms** |
| startContainer(web) | 27 ms |
| startContainer(sidecar) | 28 ms |

VM ブート 333 ms は M3 Mac 上の実測値。目標値 (1 s 以内) を達成。
pull 時間はローカルキャッシュのため参考値。初回は数 GB のネットワーク転送が発生する。

## 引っかかり・判明事項(実装時)

### API 確認済み事項(ソース精読)

- `LinuxPod.init(_ id:, vmm:, logger:, configuration:)` — vmm に `VZVirtualMachineManager` を渡す
- `LinuxPod.Configuration.shareProcessNamespace: Bool = false` — true で pause コンテナを介した PID ns 共有
- `LinuxPod.ContainerConfiguration.cpus: Int?` / `.memoryInBytes: UInt64?` — cgroup 制限。Pod 合計を超えてオーバーコミット可能
- `addContainer` は `create()` 前のみ呼び出し可能(HotplugProvider 未実装)
- `Platform(arch: "arm64", os: "linux")` — `ContainerizationOCI.Platform` の init は `arch:` が先
- `EXT4Unpacker(blockSizeInBytes: UInt64)` — `init` は instance method 版のみ(static なし)
- `InitImage.initBlock(at:for:) -> Mount` — `for` は `SystemPlatform`(`.linuxArm`)
- `VmnetNetwork.createInterface(_ id:) throws -> Interface?` — Optional を返す

### 実行時判明事項

- **cgroup v2** で動作: `memory.max` パスが存在、v1 パスは不要
- **vmnet は entitlement のみで動作**: root 不要。VM に割り当てた IP への疎通が Mac ホストから可能
- **コンテナ再起動**: `stopContainer` は成功するが `startContainer` は `"must be in created state"` エラー。
  `stopContainer` 後のコンテナ状態は `created` に遷移しない — **LinuxPod には再起動 API がない**
- **SIGSEGV の根本原因判明**: `Measurement.swift:34` の `String(format: "%-40s", row.label)` で
  `%s` (C 文字列) に Swift `String` を渡していたことが原因。`_platform_strlen` で無効アドレス参照。
  containerization バグではなく spike コード側のバグ。`%s` → `%@` + `NSString` キャストで修正済み。
  クラッシュログ: `~/Library/Logs/DiagnosticReports/spike-s1-pod-2026-06-12-091527.ips`

## ADR-0006: LinuxPod 採用とコンテナ再起動戦略 → 昇格済み

この草案は `docs/adr/0006-linuxpod-as-pod-substrate.md` に昇格した。詳細はそちらを参照。

主要決定:
- LinuxPod を Pod 基盤として採用 (GO 条件付き)
- M0-M5 は代替 A (Pod VM ごと再起動)
- M6 で代替 B (vminitd CreateProcess) を 30 分プローブして最終判断

## 出典

- [LinuxPod.swift@0.33.4](https://github.com/apple/containerization/blob/0.33.4/Sources/Containerization/LinuxPod.swift)
- [EXT4Unpacker.swift@0.33.4](https://github.com/apple/containerization/blob/0.33.4/Sources/Containerization/Image/Unpacker/EXT4Unpacker.swift)
- [InitImage.swift@0.33.4](https://github.com/apple/containerization/blob/0.33.4/Sources/Containerization/Image/InitImage.swift)
- 計画書: `/Users/mazrean/.claude/plans/refactored-finding-rabbit.md` § S1
