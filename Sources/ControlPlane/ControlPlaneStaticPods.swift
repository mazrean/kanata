import Foundation
import Logging

// MARK: - ControlPlaneStaticPods

/// 埋め込みテンプレートを展開し、static pod manifest を destDir へ書き出す。
public struct ControlPlaneStaticPods {
    public struct Parameters {
        public var apiserverIP: String
        public var etcdIP: String
        public var pkiDir: String
        public var k8sVersion: String
        public var etcdVersion: String
        public var coreDNSIP: String
        public var coreDNSConfigDir: String
        public var coreDNSVersion: String

        public init(
            apiserverIP: String,
            etcdIP: String,
            pkiDir: String,
            k8sVersion: String,
            etcdVersion: String,
            coreDNSIP: String,
            coreDNSConfigDir: String,
            coreDNSVersion: String
        ) {
            self.apiserverIP = apiserverIP
            self.etcdIP = etcdIP
            self.pkiDir = pkiDir
            self.k8sVersion = k8sVersion
            self.etcdVersion = etcdVersion
            self.coreDNSIP = coreDNSIP
            self.coreDNSConfigDir = coreDNSConfigDir
            self.coreDNSVersion = coreDNSVersion
        }
    }

    /// テンプレートが見つからない、または書き込みに失敗した場合に throw される。
    public struct CPManifestError: Error, CustomStringConvertible {
        public let description: String
    }

    // MARK: - Public API

    /// テンプレート文字列内の {{TOKEN}} をプレースホルダ置換する純関数。
    /// Bundle 非依存のため、テスト側から直接呼び出せる。
    public static func render(template: String, parameters: Parameters) -> String {
        template
            .replacingOccurrences(of: "{{CP_APISERVER_IP}}", with: parameters.apiserverIP)
            .replacingOccurrences(of: "{{CP_ETCD_IP}}", with: parameters.etcdIP)
            .replacingOccurrences(of: "{{PKI_DIR}}", with: parameters.pkiDir)
            .replacingOccurrences(of: "{{K8S_VERSION}}", with: parameters.k8sVersion)
            .replacingOccurrences(of: "{{ETCD_VERSION}}", with: parameters.etcdVersion)
            .replacingOccurrences(of: "{{CP_DNS_IP}}", with: parameters.coreDNSIP)
            .replacingOccurrences(of: "{{COREDNS_CONFIG_DIR}}", with: parameters.coreDNSConfigDir)
            .replacingOccurrences(of: "{{COREDNS_VERSION}}", with: parameters.coreDNSVersion)
    }

    /// 埋め込みテンプレート(Bundle.module の control-plane/*.yaml)を読み、
    /// {{TOKEN}} を parameters で置換し destDir に *.yaml を書き出す。
    /// 書き出したファイルパスの配列を返す。テンプレート不在や書込失敗時は throw。
    public static func materialize(
        into destDir: String,
        parameters: Parameters,
        logger: Logger
    ) throws -> [String] {
        // control-plane ディレクトリを Bundle から解決
        guard let bundleDir = Bundle.module.url(forResource: "control-plane", withExtension: nil) else {
            throw CPManifestError(
                description: "Bundle.module に control-plane ディレクトリが見つからない。Package.swift の resources 設定を確認してください。"
            )
        }

        // destDir が無ければ作成
        let fm = FileManager.default
        try fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)

        let templateNames = ["etcd", "kube-apiserver", "kube-controller-manager", "kube-scheduler", "coredns"]
        var written: [String] = []

        for name in templateNames {
            let templateURL = bundleDir.appendingPathComponent("\(name).yaml")

            // テンプレート読み込み
            guard let rawContent = try? String(contentsOf: templateURL, encoding: .utf8) else {
                throw CPManifestError(
                    description: "テンプレートが見つからない: \(templateURL.path)"
                )
            }

            // プレースホルダ置換
            let rendered = render(template: rawContent, parameters: parameters)

            // 書き出し
            let destPath = (destDir as NSString).appendingPathComponent("\(name).yaml")
            guard let data = rendered.data(using: .utf8) else {
                throw CPManifestError(description: "UTF-8 エンコード失敗: \(name).yaml")
            }
            try data.write(to: URL(fileURLWithPath: destPath), options: .atomic)

            written.append(destPath)
        }

        logger.info(
            "ControlPlaneStaticPods: \(written.count) 件を書き出した",
            metadata: ["destDir": "\(destDir)"]
        )

        return written
    }
}
