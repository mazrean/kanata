/// Normalizes a Kubernetes image reference to a fully-qualified OCI reference
/// (registry/name:tag) accepted by the containerization ImageStore.
///
/// Rules (conforming to the OCI Distribution Spec):
///   "nginx:1.27-alpine"           → "docker.io/library/nginx:1.27-alpine"
///   "myuser/myapp:latest"         → "docker.io/myuser/myapp:latest"
///   "ghcr.io/foo/bar:v1"          → unchanged (already has a domain)
///   "localhost:5000/foo:latest"   → unchanged
///   "docker.io/nicolaka/netshoot:latest" → unchanged (already fully qualified)
public func normalizeImageReference(_ ref: String) -> String {
    // Separate the name part from the tag/digest.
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

    // Determine the domain from the part before ":".
    let namePart: String
    let tagPart: String
    // No tag needed for digest references.
    if hasDigest {
        namePart = nameAndTag
        tagPart = ""
    } else if let colonIdx = nameAndTag.lastIndex(of: ":") {
        // If there is a slash before the last ":", the colon might be a port number rather than a tag separator,
        // but standard OCI references prefer the "name:tag" form.
        let beforeColon = String(nameAndTag[nameAndTag.startIndex..<colonIdx])
        let afterColon = String(nameAndTag[nameAndTag.index(after: colonIdx)...])
        // Determine whether afterColon is a port number (digits only).
        // For example, "5000" in "localhost:5000/foo" is a port, so skip it as a tag.
        if afterColon.allSatisfy({ $0.isNumber }) && !beforeColon.contains("/") {
            // "host:port" form (domain + port, no tag) → do not append a suffix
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

    // Determine whether the reference already includes a domain:
    // the first component contains "." or ":", or equals "localhost".
    let firstComponent = namePart.split(separator: "/", maxSplits: 1).first.map(String.init) ?? namePart
    let hasDomain = firstComponent.contains(".") ||
                    firstComponent.contains(":") ||
                    firstComponent == "localhost"

    if hasDomain {
        // Already contains a domain → append tagPart.
        // namePart already has the tag stripped, so always append tagPart.
        let base = namePart + tagPart
        return base + suffix
    }

    // Docker Hub shorthand
    let slashCount = namePart.filter { $0 == "/" }.count
    if slashCount == 0 {
        // "nginx" → "docker.io/library/nginx"
        return "docker.io/library/\(namePart)\(tagPart)\(suffix)"
    } else {
        // "user/image" → "docker.io/user/image"
        return "docker.io/\(namePart)\(tagPart)\(suffix)"
    }
}
