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

    # launchd plist を生成して share/kanata/ に配置
    # Makefile の kanata-install / netd-install の python3 生成ロジックを移植
    _generate_kanata_plist
    _generate_netd_plist

    # bin/ の 3 バイナリに ad-hoc 再署名(vm.entitlements 付き)
    ["kanata", "kanata-pod-shim", "kanata-netd"].each do |b|
      system "codesign", "--force", "--sign", "-",
             "--entitlements", (share/"kanata/vm.entitlements").to_s,
             (bin/b).to_s
    end
  end

  def _generate_kanata_plist
    kanata_plist_content = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
          <key>Label</key>
          <string>io.kanata.kanata</string>
          <key>ProgramArguments</key>
          <array>
              <string>#{opt_bin}/kanata</string>
              <string>--kernel-path</string>
              <string>#{opt_share}/kanata/kernel/vmlinux</string>
              <string>--nat-kernel-path</string>
              <string>#{opt_share}/kanata/nat-kernel/vmlinux</string>
              <string>--shim-binary</string>
              <string>#{opt_bin}/kanata-pod-shim</string>
              <string>--artifacts-dir</string>
              <string>#{var}/kanata/artifacts</string>
              <string>--run-dir</string>
              <string>#{var}/kanata/run</string>
              <string>--pod-subnet</string>
              <string>192.168.210.0</string>
              <string>--netd-service</string>
              <string>io.kanata.netd</string>
              <string>--kubelet-port</string>
              <string>10250</string>
          </array>
          <key>RunAtLoad</key>
          <true/>
          <key>KeepAlive</key>
          <true/>
          <key>StandardOutPath</key>
          <string>/tmp/kanata.log</string>
          <key>StandardErrorPath</key>
          <string>/tmp/kanata.log</string>
          <key>WorkingDirectory</key>
          <string>#{var}/kanata</string>
          <key>EnvironmentVariables</key>
          <dict>
              <key>HOME</key>
              <string>#{Dir.home}</string>
          </dict>
      </dict>
      </plist>
    XML

    (share/"kanata/io.kanata.kanata.plist").write(kanata_plist_content)
  end

  def _generate_netd_plist
    netd_plist_content = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
          <key>Label</key>
          <string>io.kanata.netd</string>
          <key>ProgramArguments</key>
          <array>
              <string>#{opt_bin}/kanata-netd</string>
              <string>--subnet</string>
              <string>192.168.210.0</string>
              <string>--mask</string>
              <string>255.255.255.0</string>
          </array>
          <key>MachServices</key>
          <dict>
              <key>io.kanata.netd</key>
              <true/>
          </dict>
          <key>RunAtLoad</key>
          <true/>
          <key>KeepAlive</key>
          <true/>
          <key>StandardOutPath</key>
          <string>/tmp/kanata-netd.log</string>
          <key>StandardErrorPath</key>
          <string>/tmp/kanata-netd.log</string>
      </dict>
      </plist>
    XML

    (share/"kanata/io.kanata.netd.plist").write(netd_plist_content)
  end

  def post_install
    # var/kanata/ 配下の作業ディレクトリを作成(既存は維持)
    (var/"kanata/artifacts").mkpath
    (var/"kanata/run").mkpath

    uid = `id -u`.strip

    # netd を先に登録(kanata が io.kanata.netd Mach service に依存するため)
    # 冪等性: bootout → bootstrap の順。bootout は未登録時に非0を返すが正常なので quiet_system で警告を抑制。
    netd_plist = (share/"kanata/io.kanata.netd.plist").to_s
    quiet_system "launchctl", "bootout", "gui/#{uid}", netd_plist
    system "launchctl", "bootstrap", "gui/#{uid}", netd_plist

    # kanata を登録(同上)
    kanata_plist = (share/"kanata/io.kanata.kanata.plist").to_s
    quiet_system "launchctl", "bootout", "gui/#{uid}", kanata_plist
    system "launchctl", "bootstrap", "gui/#{uid}", kanata_plist
  end

  # `service do` ブロックは意図的に定義しない。
  # kanata と kanata-netd は post_install で gui domain に直接登録する。
  # `brew services` は homebrew.mxcl.kanata ラベルで別プロセスを起動し、
  # io.kanata.kanata との二重起動(両方 KeepAlive)で vmnet/VM が競合するため採用しない。
  # 停止・アンインストール前の操作は caveats に記載の launchctl bootout 手順を使うこと。

  def caveats
    <<~EOS
      kanata は macOS 26 (Tahoe) / Apple Silicon 専用です。他の環境では動作しません。
      また、vmnet フレームワーク(仮想ネットワーク)を使用します。

      brew install により kanata-netd と kanata は launchd に自動登録・起動されています。
      初回起動時、macOS がシステム権限(vmnet フレームワーク)の許可を求める場合があります。
      システム環境設定 → プライバシーとセキュリティ で許可してください。

      --- kubectl context の自動設定 (self-host モード) ---

      kanata はデフォルト(--control-plane on / --kubeconfig 未指定)で self-host モードで
      動作します。このモードでは kanata の初回起動時に次の処理が自動的に行われます:

        1. PKI 一式を ~/.kanata/pki に生成(2 回目以降はスキップ)
        2. admin kubeconfig を ~/.kanata/admin.kubeconfig に生成
        3. ~/.kube/config に context "kanata" を非破壊追記
           (既存の cluster / context / ユーザーはすべて温存。current-context は変更しない)

      context が追記された後は次のコマンドで kanata クラスタを操作できます:

        kubectl --context kanata get nodes

      context を既定にしたい場合:

        kubectl config use-context kanata

      注意: VM 起動とコントロールプレーンの初期化が完了するまで 1〜2 分かかります。
      kubectl が接続できない場合はしばらく待ってから再試行してください。
      起動状況は /tmp/kanata.log で確認できます。

      --- ログ・起動状態の確認 ---

      ログの確認:
        tail -f /tmp/kanata.log        # kanata メインデーモン
        tail -f /tmp/kanata-netd.log   # kanata-netd

      起動状態の確認:
        launchctl print gui/$(id -u)/io.kanata.kanata
        launchctl print gui/$(id -u)/io.kanata.netd

      --- アンインストール ---

      アンインストール前に launchd 登録を必ず解除してください:
        launchctl bootout gui/$(id -u) \\
          #{opt_share}/kanata/io.kanata.kanata.plist
        launchctl bootout gui/$(id -u) \\
          #{opt_share}/kanata/io.kanata.netd.plist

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
    assert_path_exists share/"kanata/io.kanata.kanata.plist"
    assert_path_exists share/"kanata/io.kanata.netd.plist"
  end
end
