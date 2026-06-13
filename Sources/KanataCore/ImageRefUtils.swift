/// Kubernetes の image 参照を containerization の ImageStore が受け入れる
/// 完全修飾 OCI 参照(registry/name:tag)に正規化する。
///
/// ルール(OCI Distribution Spec に準拠):
///   "nginx:1.27-alpine"           → "docker.io/library/nginx:1.27-alpine"
///   "myuser/myapp:latest"         → "docker.io/myuser/myapp:latest"
///   "ghcr.io/foo/bar:v1"          → そのまま(domain あり)
///   "localhost:5000/foo:latest"   → そのまま
///   "docker.io/nicolaka/netshoot:latest" → そのまま(完全修飾済み)
public func normalizeImageReference(_ ref: String) -> String {
    // タグ/ダイジェスト部分を除いた名前部分を取得
    let nameAndTag: String
    let suffix: String
    let hasDigest: Bool
    if let atIdx = ref.firstIndex(of: "@") {
        nameAndTag = String(ref[ref.startIndex..<atIdx])
        suffix = String(ref[atIdx...])
        hasDigest = true
    } else {
        nameAndTag = ref
        suffix = ""
        hasDigest = false
    }

    // ":" より前の部分でドメインを判断
    let namePart: String
    let tagPart: String
    // ダイジェスト参照の場合はタグ不要
    if hasDigest {
        namePart = nameAndTag
        tagPart = ""
    } else if let colonIdx = nameAndTag.lastIndex(of: ":") {
        // 最後の ":" の前にスラッシュがあれば、コロンはタグではなくポート番号かもしれないが
        // 通常の OCI 参照では "name:tag" の形式を優先する。
        let beforeColon = String(nameAndTag[nameAndTag.startIndex..<colonIdx])
        let afterColon = String(nameAndTag[nameAndTag.index(after: colonIdx)...])
        // afterColon がポート番号(数字のみ)かどうかを判断
        // "localhost:5000/foo" の "5000" はポート番号なのでスキップ
        if afterColon.allSatisfy({ $0.isNumber }) && !beforeColon.contains("/") {
            // "host:port" 形式(ドメイン+ポートでタグなし) → suffix 追加なし
            namePart = nameAndTag
            tagPart = ""
        } else {
            namePart = beforeColon
            tagPart = ":\(afterColon)"
        }
    } else {
        namePart = nameAndTag
        tagPart = ":latest"
    }

    // ドメインを含むか判断: 最初のコンポーネントに "." か ":" があるか、または "localhost"
    let firstComponent = namePart.split(separator: "/", maxSplits: 1).first.map(String.init) ?? namePart
    let hasDomain = firstComponent.contains(".") ||
                    firstComponent.contains(":") ||
                    firstComponent == "localhost"

    if hasDomain {
        // すでに domain を含む → tagPart を付ける。
        // namePart は既にタグを除去した名前部分なので常に tagPart を追加する。
        let base = namePart + tagPart
        return base + suffix
    }

    // docker Hub の shorthand
    let slashCount = namePart.filter { $0 == "/" }.count
    if slashCount == 0 {
        // "nginx" → "docker.io/library/nginx"
        return "docker.io/library/\(namePart)\(tagPart)\(suffix)"
    } else {
        // "user/image" → "docker.io/user/image"
        return "docker.io/\(namePart)\(tagPart)\(suffix)"
    }
}
