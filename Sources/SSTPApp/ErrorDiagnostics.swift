// ErrorDiagnostics.swift — 計画 C C15（S14）: `lastError` / 診断文言へ出すエラーの縮約。
//
// ★ エラーの文字列補間（`\(error)`）をそのまま画面・ログへ出さない。`CocoaError` は利用者のホームの
//   パスを、`DecodingError` は coding path（キー名）と元データの断片を運ぶ。
//   出すのは **case 名だけ**（値・パス・キー名は一切含めない）。

import Foundation

/// `CustomStringConvertible` で日本語の説明文を返す自前 enum は、
/// `String(describing:)` から case 名を取れない。case 名を自分で名乗るための口。
protocol CaseNamedError: Error {
    var caseName: String { get }
}

enum ErrorDiagnostics {

    static func errorCaseName(_ error: Error) -> String {
        if let cocoa = error as? CocoaError {
            return "CocoaError.\(cocoa.code.rawValue)"
        }
        if let decoding = error as? DecodingError {
            switch decoding {
            case .keyNotFound:    return "keyNotFound"
            case .typeMismatch:   return "typeMismatch"
            case .valueNotFound:  return "valueNotFound"
            case .dataCorrupted:  return "dataCorrupted"
            @unknown default:     return "DecodingError"
            }
        }
        if let named = error as? CaseNamedError { return named.caseName }
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum {
            // 付随値のある case は Mirror が case 名を持つ。無い case は
            // `String(describing:)` が case 名そのもの（説明文を持たない enum に限る）。
            if let label = mirror.children.first?.label { return label }
            if !(error is CustomStringConvertible), !(error is CustomDebugStringConvertible) {
                return String(describing: error)
            }
        }
        return "\(type(of: error))"
    }
}
