# kanata

macOS (Apple Silicon) ホストを Kubernetes クラスタのワーカーノードとして参加させる Swift 製ノードエージェント。

- 1 Pod = 1 軽量 Linux VM(Apple Containerization フレームワーク)
- kubelet 互換 API(Node 登録 / Lease / Pod 実行 / logs / exec / stats)を Swift でフルスクラッチ実装
- Service (ClusterIP) / クラスタ DNS はゲートウェイ VM 内の kube-proxy + CoreDNS で実現
