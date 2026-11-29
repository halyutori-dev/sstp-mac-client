// PresentationTint.swift — 表示型（計画 B WP19）が返す色の語彙と、view 側の写像。
//
// ★ 表示型は SwiftUI の色を直接持たない（真理値表で比較できる値にする）。view は
//   `tint.style` を `.foregroundStyle(...)` へ渡す。写像は WP19 前の view が推論していた
//   型をそのまま再現する:
//     * `.foregroundStyle(.secondary)` 単独 → `HierarchicalShapeStyle.secondary`
//     * `.foregroundStyle(.green)` / `.orange` / `.red`、および `x ? .green : .orange` → `Color`
//   `x ? .orange : .secondary` の三項は **`Color.secondary`** に推論される（階層スタイルとは
//   別物）。その形で書かれていた箇所（主画面の経路の説明）はこの型を通さず、view の三項を残す。

import SwiftUI

enum PresentationTint: Equatable {
    case secondary
    case green
    case orange
    case red

    var style: AnyShapeStyle {
        switch self {
        case .secondary: return AnyShapeStyle(HierarchicalShapeStyle.secondary)
        case .green:     return AnyShapeStyle(Color.green)
        case .orange:    return AnyShapeStyle(Color.orange)
        case .red:       return AnyShapeStyle(Color.red)
        }
    }
}
