// この定数は make generate-version によって上書きされる。
// 素の swift build(generate-version 未実行)でも壊れないようデフォルト値を置く。
enum KanataVersion {
    static let current = "v0.0.0-dev"
}
