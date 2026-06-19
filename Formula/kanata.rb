class Kanata < Formula
  desc "macOS 26 / Apple Silicon K8s node agent with VM-based pod execution"
  homepage "https://github.com/mazrean/kanata"
  url "https://github.com/mazrean/kanata/releases/download/v0.1.0/kanata-v0.1.0-arm64-macos.tar.gz"
  version "0.1.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  # macOS 26 (Tahoe) 以降が必要
  depends_on macos: :tahoe

  def install
    # Intel では動作しない
    odie "kanata は Apple Silicon 専用です。Intel Mac では動作しません。" unless Hardware::CPU.arm?

    # バイナリを bin/ にインストール
    bin.install "bin/kanata"
    bin.install "bin/kanata-pod-shim"
    bin.install "bin/kanata-netd"

    # ランタイム依存物を share/kanata/ に配置
    # tarball 内レイアウト(ADR §Decision-1): share/kanata/vm.entitlements として同梱済み
    (share/"kanata").mkpath
    (share/"kanata").install "share/kanata/vm.entitlements" => "vm.entitlements"

    # kernel / nat-kernel / gw-image / probe をそのまま share/kanata/ 配下へ
    (share/"kanata/kernel").mkpath
    (share/"kanata/kernel").install "kernel/vmlinux"

    (share/"kanata/nat-kernel").mkpath
    (share/"kanata/nat-kernel").install "nat-kernel/vmlinux"

    (share/"kanata/gw-image").mkpath
    cp_r "gw-image/.", share/"kanata/gw-image"

    (share/"kanata/probe").mkpath
    (share/"kanata/probe").install "probe/kanata-probe"

    # bin/ の 3 バイナリに ad-hoc 再署名(vm.entitlements 付き)
    ["kanata", "kanata-pod-shim", "kanata-netd"].each do |b|
      system "codesign", "--force", "--sign", "-",
             "--entitlements", (share/"kanata/vm.entitlements").to_s,
             (bin/b).to_s
    end
  end

  def post_install
    # var/kanata/ 配下の作業ディレクトリを作成(既存は維持)
    # plist の生成と launchd 登録は `kanata create cluster <name>` が行う(ADR-0021 §D-3)
    (var/"kanata/artifacts").mkpath
    (var/"kanata/run").mkpath
  end

  # `service do` ブロックは意図的に定義しない。
  # 各クラスタの launchd plist は `kanata create cluster` 時に per-cluster パスへ生成される。
  # `brew services` は採用しない(ADR-0021 §D-3)。

  def caveats
    <<~EOS
      kanata は macOS 26 (Tahoe) / Apple Silicon 専用です。他の環境では動作しません。
      また、vmnet フレームワーク(仮想ネットワーク)を使用します。

      brew install はバイナリとランタイムリソースをインストールするのみです。
      クラスタの作成・起動は `kanata create cluster` コマンドで明示的に行います。

      --- クラスタの作成 ---

      クラスタを作成するには以下を実行します:

        kanata create cluster <name>

      例:
        kanata create cluster dev
        kanata create cluster staging

      クラスタ名は [a-z0-9-]、最大 63 文字、先頭・末尾はハイフン不可です。

      作成が完了すると launchd にプロセスが登録・起動され、
      ~/.kube/config に context が非破壊追記されます(current-context は変更しません)。

      --- kubectl でクラスタを操作 ---

      作成後は以下のコマンドでノード状態を確認できます:

        kubectl --context kanata-<name> get nodes

      例:
        kubectl --context kanata-dev get nodes

      context を既定にしたい場合:

        kubectl config use-context kanata-<name>

      注意: VM 起動とコントロールプレーンの初期化が完了するまで 1〜2 分かかります。
      接続できない場合はしばらく待ってから再試行してください。
      起動状況は /tmp/kanata-<name>.log で確認できます。

      --- クラスタの一覧・削除 ---

      クラスタの一覧を確認:
        kanata get clusters

      クラスタを削除(launchd 登録解除 + 状態ディレクトリ削除):
        kanata delete cluster <name>

      --- ログ・起動状態の確認 ---

      ログの確認:
        tail -f /tmp/kanata-<name>.log        # kanata ノードプロセス
        tail -f /tmp/kanata-netd-<name>.log   # kanata-netd

      起動状態の確認:
        launchctl print gui/$(id -u)/io.kanata.kanata.<name>
        launchctl print gui/$(id -u)/io.kanata.netd.<name>

      --- アンインストール ---

      アンインストール前に全クラスタを削除してください:
        kanata get clusters
        kanata delete cluster <name>   # 各クラスタについて実行

      その後:
        brew uninstall mazrean/tap/kanata
    EOS
  end

  test do
    assert_path_exists bin/"kanata"
    assert_path_exists bin/"kanata-pod-shim"
    assert_path_exists bin/"kanata-netd"
    assert_path_exists share/"kanata/vm.entitlements"
    assert_path_exists share/"kanata/kernel/vmlinux"
    assert_path_exists share/"kanata/nat-kernel/vmlinux"
  end
end
