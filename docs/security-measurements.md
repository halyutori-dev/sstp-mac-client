# セキュリティ測定記録

このファイルの機械判定行は、Developer ID / distribution の出荷ゲートが読む。
`VERDICT` と `RESOLUTION` はそれぞれ 1 行だけ残し、測定をやり直したときは古い行を
追記せず置き換えること。

★ 書き方の規約（`scripts/release-security-gate.sh` が機械的に強制する）:
ゲートが通す形は、行頭の空白を除いて次の 5 つに**完全一致**する行だけである
（`VERDICT` = `READABLE` / `DENIED` / `INCONCLUSIVE`、`RESOLUTION` = `RESOLVED` /
`UNRESOLVED`）。それ以外の行がコロン付きの `VERDICT` / `RESOLUTION` の字面を
含んでいたら、**記録不正として出荷を止める**（exit 2）。
だから散文・凡例・引用・見出し・コード例の中でコロン付きの字面を書いてはならない。
以前はインデントされた判定行を黙って無視していたため、
「インデントした新しい判定 + 行頭に残った古い判定」で出荷が通る穴があった。

## M1 — System キーチェーン秘密の非 root 可読性

合成おとりを本番と同じ service/account 形式で System キーチェーンに置き、秘密値を
標準出力へ出さず、非 root の `security find-generic-password -w` の終了コードだけを
記録する。root 読み出し成功と不在項目の失敗を対照にして、測定器の故障と区別する。

**2026-08-30 に実測した。非 root プロセスが秘密を読めた。**

VERDICT: READABLE
RESOLUTION: UNRESOLVED

### 実測の条件と結果（2026-08-30）

`scripts/measure-m1-keychain-acl.sh` を `sudo` で実行:

| 項目 | 値 |
|---|---|
| 日時 | 2026-08-30 21:55:01 JST |
| macOS | 26.5.1 (25F80) |
| おとり service | `com.ratrun.sstpclient.m1probe` |
| 非 root 実行主体 | `hal-macbookpro-2021`（**管理者ユーザー**） |
| 対照 1 — 不在項目の読み出し | exit 44（非 0。測定器は失敗を検出できる） |
| 対照 2 — root での読み出し | exit 0（測定器は動いている） |
| **本題 — 非 root での読み出し** | **exit 0（読めた）** |

対照が両方成立しているので、この `READABLE` は測定器の故障ではない。

### この結果が意味すること

* 秘密は System キーチェーンにあるが、**root だけの秘密ではない。**
  非 root プロセスから読める。
* したがって `makeAnyApplicationAccess`（`-A` 相当のアプリ制限なし ACL）を
  採用したときの根拠 —「項目は root 専用の System キーチェーンにあるので、
  実質的な露出は root に限られる」— は**偽である**。その記述は訂正した。
* 項目のキーは `(固定 service, username)` で uid を含まないので、
  **この Mac のどの OS ユーザーからでも同じ 1 件に到達できる**。

### 測定していない範囲（重要）

測定した非 root 主体は `SUDO_USER`、つまり**管理者ユーザー**である。
**標準ユーザー（非管理者）から読めるかは測っていない。** 両者は別の問いで、
配布物の脅威モデル（VPN 所有者の隣に標準ユーザーが居る構成）で効くのは後者。

また「`-A` が原因なのか」も未測定である。

この 2 つは測れるようにしてある:

```
# 標準ユーザー（非管理者）から読めるか。この Mac には macports (uid 502, 非管理者) が居る。
sudo SSTP_M1_AS_USER=macports ./scripts/measure-m1-keychain-acl.sh

# -A（アプリ制限なし。本番と同じ形）が原因なのか、既定 ACL でも読めるのか。
sudo ./scripts/measure-m1-keychain-acl.sh --acl-variants
```

後者の結果で対処の道が決まる:

* `-A` で読めて既定 ACL で読めない ⇒ **ACL が原因**。ACL 再設計が有効な対処。
  ただし「拡張（root、実体パスが版ごとに変わる）から読める」ことを同時に満たす必要が
  あるので、そこは別途実測する。
* 両方読める ⇒ **ACL では閉じられない**。System キーチェーンに置く設計自体を変える
  必要がある（root 所有 0600 のファイル、provider configuration 経由の受け渡し等）。

この切り分けをしないまま「ACL 再設計」に着手すると、効かない対処に時間を使う。

### 出荷ゲートの状態

`READABLE` かつ `RESOLUTION` が解決済みでないので、**notarize 可能な成果物の生成は
停止する**（`scripts/release-security-gate.sh` が rc=1 を返す）。これは正しい挙動。
`RESOLVED` を書けるのは、原因を解消して**再測定**した後だけ。

### 判定値

* `READABLE` — 非 root に秘密が供される。OS ユーザー間の境界を満たさないため、ACL
  を再設計し、実測で解決を確認するまで Developer ID / distribution の出荷を止める。
  **← 2026-08-30 の実測はこれ。**
* `DENIED` — この測定条件では非 root に秘密が供されなかった。
* `INCONCLUSIVE` — 測定器または許可が不足し、結論を出せなかった。
  未確定のため出荷ゲートは停止する。
* `RESOLUTION` = `RESOLVED` — `READABLE` の原因を解消した証拠をこの記録の近くに残した
  場合だけ設定する。説明文を書き換えただけでは出荷ゲートを通してはならない。

### install 時の挙動（出荷ゲートとは別）

`sstpcred --install` は M1 の判定に**関係なく続行する**。復旧経路
（新しい資格情報を保存する唯一の手段）を塞がないためで、配布物の出荷ゲートとは別の話。

★ 実装状況を正確に書く（2 段に分かれている）:

* **実装済み** — `--install` は保存の前に、**設計上つねに真な事実**を警告として出す:
  項目のキーが uid を含まないので、この Mac の全 OS ユーザーで資格情報が共有される。
  root 権限の確認より**前**に出るので、非 root の試行でも見える。回帰は
  `scripts/test-sstpcred-warning.sh` が実バイナリを走らせて固定しており、文言だけでなく
  **「未実施の測定を実測したように書いていない」**ことも検査する。
* **未実装** — 測定に基づく分岐。すなわち「install 時に非 root 可読性を実測し、
  `READABLE` なら実測値を添えて警告、**判定不能なら die**（`--allow-unverified-acl`
  明示時のみ続行）」は存在しない。これは WP12（M1 の実測結果が出てから着手する
  条件付き work package）の仕事で、M1 が未実測の間は着手できない。

つまり現状の警告は「測っていないので、この Mac 上の任意のプロセスから読めるものとして
扱え」という趣旨であり、`READABLE` を観測したことの報告ではない。

### 測定の実行方法

上の手順は `scripts/measure-m1-keychain-acl.sh` が実行する。

```
sudo ./scripts/measure-m1-keychain-acl.sh
```

このスクリプトは:

* **本番の資格情報に触らない** — service 名を別にしたおとり
  （`com.ratrun.sstpclient.m1probe`）を使う。形（System キーチェーンの
  generic-password + アプリ制限なし ACL）は本番と同じ。
* **秘密値を出力しない** — 読み出しの終了コードだけを見る。おとりの値はランダムで、
  記録にも残らない。
* **対照を 2 つ取る** — root で読めること（測定器が動いている証拠）と、
  不在項目の読み出しが失敗すること（測定器が失敗を検出できる証拠）。
  どちらかが崩れていたら `INCONCLUSIVE` を返す。
  ⇒ **「非 root が読めなかった」を無条件に `DENIED` と読み替えない。**
* **おとりを必ず片付ける**（trap）。
* 貼るべき `VERDICT` / `RESOLUTION` の 2 行と、測定条件（日時・macOS 版・各終了コード）を
  印字する。**このファイルの既存 2 行を置き換える**こと（追記しない — 行が 2 つになると
  出荷ゲートが記録不正として止める）。

`RESOLUTION` に `RESOLVED` を書けるのは、`READABLE` の原因を直して**再測定した人だけ**。
測定スクリプトは常に `UNRESOLVED` を出す（自分で解決を主張しない）。

判定表そのものは `--self-check`（root 不要・キーチェーンに触らない）で検査でき、
`scripts/test.sh` がそれを毎回走らせる。
