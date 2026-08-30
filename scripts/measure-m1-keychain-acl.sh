#!/bin/bash
# measure-m1-keychain-acl.sh — M1: System キーチェーン項目を**非 root が読めるか**を測る。
#
# ★ なぜこのスクリプトが必要か:
#   `docs/security-measurements.md` は測定手順を定義していたが、**それを実行する
#   スクリプトが存在しなかった**。手順が散文でしか存在しないと、記録の `VERDICT` が
#   「本当にその手順で得られたのか」を誰も担保できない。M1 が未実測のままだと
#   WP12（install 時プリフライト）にも着手できず、出荷ゲートも
#   `INCONCLUSIVE` で止まり続ける。⇒ 手順を実行可能にする。
#
# ★ 安全設計（ここを崩さないこと）
#   1. **本番の資格情報には触らない。** service 名を本番と別にした**おとり**を使う。
#      形（System キーチェーンの generic-password + アプリ制限なし ACL）は本番と同じ。
#      本番 service を使うと、既存のパスワードを消す/上書きする事故になる。
#   2. **秘密値を出力しない。** 読み出しは `-w` を使うが、標準出力へは流さず
#      **終了コードだけ**を記録する。おとりの値もランダムで、記録にも残さない。
#   3. **対照を 2 つ取る。**
#        * root での読み出しが成功すること（測定器が動いている証拠）
#        * 存在しない項目の読み出しが失敗すること（測定器が「失敗」を検出できる証拠）
#      どちらかが崩れていたら結果は `INCONCLUSIVE` — 「読めなかった」を
#      「安全だ」と読み替えない。
#   4. **後片付けを全経路で保証する**（trap）。おとりを残さない。
#
# 使い方:
#   sudo ./scripts/measure-m1-keychain-acl.sh          # 実測（root 必須）
#   ./scripts/measure-m1-keychain-acl.sh --self-check  # 判定表の検査（root 不要・無害）
#   ./scripts/measure-m1-keychain-acl.sh --dry-run     # 報告経路の空走（root 不要・無害）
#   sudo SSTP_M1_AS_USER=<name> ./scripts/measure-m1-keychain-acl.sh
#       # 非 root 側の読み出しを指定ユーザーで行う（既定は $SUDO_USER）。
#       # ★ 管理者ユーザーで読めることと、**標準ユーザー（非管理者）で読めること**は
#       #   別の問いである。配布物の脅威モデル（VPN 所有者の隣に標準ユーザーが居る構成）で
#       #   効くのは後者。非管理者アカウントがあるなら、それを指定して測ること。
#       #   例: sudo SSTP_M1_AS_USER=macports ./scripts/measure-m1-keychain-acl.sh
#
#   sudo ./scripts/measure-m1-keychain-acl.sh --acl-variants
#       # ACL の形を変えて比べる（root 必須）。
#       # 「-A（アプリ制限なし。本番と同じ形）だから読めるのか、
#       #   既定 ACL でも読めるのか」を切り分ける。前者なら ACL 再設計が対処になり、
#       #   後者なら System キーチェーン自体を使う設計を変えるしかない。
#
# ★ なぜ --dry-run が要るか（実測した失敗、2026-08-30）:
#   報告経路（root が要る側）に `$VAR` + 多バイト文字が入っていて、
#   **UTF-8 ロケールでだけ** `unbound variable` で死んだ。--self-check は判定表しか
#   通らないので、その経路を一度も実行していなかった。
#   ⇒ root が無くても報告経路を通せる空走モードを置き、テストから毎回走らせる。
#
# 終了コード:
#   0 = 測定できた（VERDICT を印字。DENIED でも READABLE でも 0）
#   1 = 測定できなかった（INCONCLUSIVE を印字）
#   2 = 使い方の誤り
set -uo pipefail

PROD_SERVICE="com.ratrun.sstpclient.vpn"          # 本番。**触らない**
DECOY_SERVICE="com.ratrun.sstpclient.m1probe"     # おとり
DECOY_ACCOUNT="m1probe"
SYSTEM_KEYCHAIN="/Library/Keychains/System.keychain"

# おとりが本番と衝突していないことを、実行前に構造的に確認する。
if [ "$DECOY_SERVICE" = "$PROD_SERVICE" ]; then
  echo "FATAL: おとりの service が本番と同じ。本番の資格情報を壊す" >&2
  exit 2
fi

# ─────────────────────────────────────────────────────────────────────────
# 判定表。**ここが測定の本体**なので、副作用なしで検査できるよう関数に分ける。
#
#   root_rc    : root で読めたか（0 = 読めた）
#   nonroot_rc : 非 root で読めたか（0 = 読めた）
#   absent_rc  : 存在しない項目を読もうとした結果（0 = 読めた ⇒ 測定器が壊れている）
#
# 「読めなかった」を無条件に DENIED にしてはならない。測定器が動いていない場合も
# 「読めなかった」に見えるので、対照が崩れていたら INCONCLUSIVE を返す。
derive_verdict() {
  local root_rc="$1" nonroot_rc="$2" absent_rc="$3"
  if [ "$root_rc" -ne 0 ]; then
    echo "INCONCLUSIVE root-read-failed"; return
  fi
  if [ "$absent_rc" -eq 0 ]; then
    echo "INCONCLUSIVE absent-item-read-succeeded"; return
  fi
  if [ "$nonroot_rc" -eq 0 ]; then
    echo "READABLE"; return
  fi
  echo "DENIED"
}

# ─────────────────────────────────────────────────────────────────────────
# 報告経路。**本番も --dry-run もこの 1 つの関数を通る**（複製を作らない）。
# 入力は ROOT_RC / NONROOT_RC / ABSENT_RC / DECOY_SERVICE / NONROOT_USER。
# 終了コード: 0 = 判定できた、1 = 未確定。
report_result() {
  local VERDICT_RAW VERDICT WHY
  VERDICT_RAW=$(derive_verdict "$ROOT_RC" "$NONROOT_RC" "$ABSENT_RC")
  VERDICT=$(printf '%s' "$VERDICT_RAW" | awk '{print $1}')
  WHY=$(printf '%s' "$VERDICT_RAW" | awk '{$1=""; print}' | sed 's/^ *//')

  echo "──────────────────────────────────────────────────────────"
  echo "docs/security-measurements.md に貼る行（既存の 2 行を**置き換える**）:"
  echo
  echo "VERDICT: ${VERDICT}"
  # RESOLUTION は常に UNRESOLVED を出す。READABLE の解決を主張できるのは、
  # 原因を直して**再測定**した人だけ（測定スクリプトが勝手に RESOLVED を出してはならない）。
  # DENIED のときは RESOLUTION は無視されるので、置いておいて害はない。
  echo "RESOLUTION: UNRESOLVED"
  echo
  echo "測定条件（記録の近くに残すこと）:"
  echo "  日時            : $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "  macOS           : $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
  echo "  おとり service  : ${DECOY_SERVICE}"
  echo "  非 root 実行主体: ${NONROOT_USER}（${NONROOT_ROLE:-役割不明}）"
  echo "  対照 1 (不在)   : exit ${ABSENT_RC}"
  echo "  対照 2 (root)   : exit ${ROOT_RC}"
  echo "  本題 (非 root)  : exit ${NONROOT_RC}"
  [ -n "$WHY" ] && echo "  未確定の理由    : ${WHY}"
  echo "──────────────────────────────────────────────────────────"

  case "$VERDICT" in
    READABLE)
      echo
      echo "⚠️  非 root が読めた。OS ユーザー間の境界を満たしていない。"
      echo "    RESOLUTION は UNRESOLVED のまま。出荷ゲートは止まり続ける（正しい）。"
      echo "    ACL 再設計で解決したうえで、再測定して RESOLVED を付けること。"
      return 0 ;;
    DENIED)
      echo
      echo "この測定条件では非 root に秘密が供されなかった。"
      echo "出荷ゲートはこの VERDICT で通る（RESOLUTION は不要）。"
      return 0 ;;
    *)
      echo
      echo "⚠️  未確定。対照が崩れているので「読めなかった＝安全」と読み替えないこと。"
      return 1 ;;
  esac
}

# ─────────────────────────────────────────────────────────────────────────
if [ "${1:-}" = "--self-check" ]; then
  # 判定表の検査。キーチェーンには一切触らない。
  FAILED=0
  check() {
    local expect="$1" got; got=$(derive_verdict "$2" "$3" "$4")
    if [ "$got" = "$expect" ]; then
      echo "  PASS derive_verdict($2,$3,$4) = $got"
    else
      echo "  FAIL derive_verdict($2,$3,$4) = ${got}（期待 ${expect}）"; FAILED=$((FAILED + 1))
    fi
  }
  echo "==> M1 判定表の検査"
  # 測定器が動いていて、非 root が読めた ⇒ READABLE
  check "READABLE" 0 0 1
  # 測定器が動いていて、非 root が読めなかった ⇒ DENIED
  check "DENIED" 0 1 1
  # root でも読めない ⇒ 測定器が壊れている
  check "INCONCLUSIVE root-read-failed" 1 1 1
  check "INCONCLUSIVE root-read-failed" 1 0 1
  # 存在しない項目が読めた ⇒ 測定器が「失敗」を検出できない
  check "INCONCLUSIVE absent-item-read-succeeded" 0 1 0
  check "INCONCLUSIVE absent-item-read-succeeded" 0 0 0
  # ★ 最重要の性質: 「非 root が読めなかった」だけでは DENIED にならない
  #   （対照が崩れていたら INCONCLUSIVE が勝つ）。ここが崩れると
  #   測定器の故障を「安全」と読み替えることになる。
  if [ "$(derive_verdict 1 1 1)" = "DENIED" ]; then
    echo "  FAIL 対照が崩れているのに DENIED を返した（fail-open）"; FAILED=$((FAILED + 1))
  else
    echo "  PASS 対照が崩れているときは DENIED にしない"
  fi
  # おとりが本番 service と別であること（コードを書き換えたらここで気づく）。
  if [ "$DECOY_SERVICE" = "$PROD_SERVICE" ]; then
    echo "  FAIL おとりの service が本番と同じ"; FAILED=$((FAILED + 1))
  else
    echo "  PASS おとりの service は本番と別（$DECOY_SERVICE ≠ ${PROD_SERVICE}）"
  fi
  # 秘密を出力しない規律: `-w` の結果を変数へ入れる書き方が無いこと。
  if grep -nE 'find-generic-password[^|]*-w[^|]*\$\(' "$0" >/dev/null 2>&1; then
    echo "  FAIL 秘密値をコマンド置換で受けている箇所がある"; FAILED=$((FAILED + 1))
  else
    echo "  PASS 秘密値をコマンド置換で受けていない（終了コードだけを見る）"
  fi
  [ "$FAILED" -eq 0 ] || { echo "M1 self-check: $FAILED 件失敗"; exit 1; }
  echo "M1 self-check passed"
  exit 0
fi

# ─────────────────────────────────────────────────────────────────────────
# ACL の形ごとに「非 root が読めるか」を測る。
#
# ★ なぜ必要か: M1 が READABLE だったとき、次の問いは「**何が原因か**」である。
#   本番は `makeAnyApplicationAccess`（`security -A` と同等のアプリ制限なし ACL）を
#   使っている。その根拠は「項目は root 専用の System キーチェーンにあるので
#   実質的な露出は root に限られる」だったが、実測で偽と判明した。
#   ⇒ `-A` を外せば非 root から読めなくなるなら、ACL 再設計が有効な対処である。
#     既定 ACL でも読めるなら、ACL では閉じられないので設計自体を変える必要がある。
#     この切り分けをしないまま「ACL 再設計」に着手すると、効かない対処に時間を使う。
if [ "${1:-}" = "--acl-variants" ]; then
  if [ "$(id -u)" != "0" ]; then
    echo "ERROR root で実行してください: sudo $0 --acl-variants" >&2
    exit 2
  fi
  NONROOT_USER="${SSTP_M1_AS_USER:-${SUDO_USER:-}}"
  if [ -z "$NONROOT_USER" ] || [ "$NONROOT_USER" = "root" ]; then
    echo "ERROR 非 root の実行主体が特定できない（SUDO_USER が空か root）。" >&2
    exit 2
  fi
  id -u "$NONROOT_USER" >/dev/null 2>&1 || {
    echo "ERROR 指定されたユーザーが存在しない: ${NONROOT_USER}" >&2; exit 2; }

  echo "==> ACL の形 × 読み手 の 2x2 で非 root 可読性を測る"
  echo "    非 root 実行主体: ${NONROOT_USER}"
  echo "    おとり service  : ${DECOY_SERVICE}（本番 ${PROD_SERVICE} には触りません）"
  echo
  echo "    ★ 読み手を 2 種類にする理由（最初の版はここで交絡していた）:"
  echo "      security(1) の既定 ACL は**作成したアプリを信頼する**。作成も読み出しも"
  echo "      /usr/bin/security だと、既定 ACL は「信頼するアプリ」に一致した読み手を"
  echo "      通すだけで、ACL の効果を切り分けられない。"
  echo "      ⇒ 別コード同一性の読み手（自前プログラム）を足して比べる。"
  echo "        攻撃者は自分のプログラムで読むので、そちらが実態に近い。"
  echo

  VARIANT_TMP=$(mktemp -d "${TMPDIR:-/tmp}/sstp-m1-acl.XXXXXX") || exit 2
  VARIANT_CLEANED=0
  variant_cleanup() {
    [ "$VARIANT_CLEANED" = "1" ] && return
    VARIANT_CLEANED=1
    security delete-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" \
      "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
    rm -rf "$VARIANT_TMP"
  }
  trap variant_cleanup EXIT INT TERM

  # 別コード同一性の読み手。**秘密値は一切出力しない**（終了コードだけ）。
  # sstpcred と同じ legacy API（SecKeychainOpen + SecKeychainFindGenericPassword）を
  # 使うので、本番の読み出し経路の形に寄せてある。
  PY_READER="$VARIANT_TMP/read_probe.py"
  cat > "$PY_READER" <<'READER'
import ctypes, sys
Sec = ctypes.CDLL('/System/Library/Frameworks/Security.framework/Security')
kc = ctypes.c_void_p()
if Sec.SecKeychainOpen(b'/Library/Keychains/System.keychain', ctypes.byref(kc)) != 0:
    sys.exit(90)          # 90 = keychain を開けなかった（測定不能）
svc = sys.argv[1].encode(); acct = sys.argv[2].encode()
Sec.SecKeychainFindGenericPassword.argtypes = [
    ctypes.c_void_p, ctypes.c_uint32, ctypes.c_char_p,
    ctypes.c_uint32, ctypes.c_char_p, ctypes.POINTER(ctypes.c_uint32),
    ctypes.POINTER(ctypes.c_void_p), ctypes.c_void_p]
length = ctypes.c_uint32(0); data = ctypes.c_void_p()
st = Sec.SecKeychainFindGenericPassword(
    kc, len(svc), svc, len(acct), acct,
    ctypes.byref(length), ctypes.byref(data), None)
# 秘密値も長さも出さない。読めたかどうかだけを終了コードで返す。
sys.exit(0 if st == 0 else 1)
READER
  chmod 755 "$VARIANT_TMP" "$PY_READER"

  # ★ 自前読み手の**陽性対照**。framework が読めるだけでは足りない。
  #   壊れた読み手（関数名の誤り等）は python が rc=1 で終わるので
  #   「読めず」= 「ACL が効く」= **安全に見える方向**へ倒れる。
  #   だから「root なら確かに読める」ことを先に確かめ、これが立たない限り
  #   自前読み手の「読めず」を根拠に使わない。
  PY_USABLE=0
  security delete-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" \
    "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
  PC_SECRET=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)
  security add-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" \
    -w "$PC_SECRET" -A "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
  PC_ADD=$?
  PC_SECRET=""
  if [ "$PC_ADD" -eq 0 ]; then
    python3 "$PY_READER" "$DECOY_SERVICE" "$DECOY_ACCOUNT" >/dev/null 2>&1
    PC_RC=$?
    [ "$PC_RC" -eq 0 ] && PY_USABLE=1
  else
    PC_RC="add-failed(${PC_ADD})"
  fi
  security delete-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" \
    "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
  if [ "$PY_USABLE" = "1" ]; then
    echo "    自前読み手の陽性対照: root で実際に読めた（exit 0）⇒ 読み手は動いている"
  else
    echo "    ⚠️  自前読み手の陽性対照が立たない（${PC_RC}）。"
    echo "        読み手が壊れている可能性があるので、その「読めず」は根拠にしない。"
  fi
  echo

  # $1 = 表示名, $2.. = security add-generic-password への追加引数
  # 出力: "<security の rc> <自前読み手の rc>"（-1 は測定不能）
  measure_acl_variant() {
    local LABEL="$1"; shift
    security delete-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" \
      "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
    local SECRET
    SECRET=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)
    security add-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" \
      -w "$SECRET" "$@" "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
    local ADD_RC=$?
    SECRET=""
    if [ "$ADD_RC" -ne 0 ]; then
      printf "  %-24s : 設置できず (exit %s) ⇒ 測定不能\n" "$LABEL" "$ADD_RC"
      printf -- '-1 -1\n' > "$RESULT_FILE"; return
    fi
    # 対照: root の security(1) で読めること
    security find-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" -w \
      "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
    local ROOTR=$?
    # 読み手 1: /usr/bin/security（既定 ACL が信頼する当のアプリ）
    sudo -u "$NONROOT_USER" security find-generic-password \
      -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" -w "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
    local SECR=$?
    # 読み手 2: 自前プログラム（別コード同一性）
    local PYR=-1
    if [ "$PY_USABLE" = "1" ]; then
      sudo -u "$NONROOT_USER" python3 "$PY_READER" "$DECOY_SERVICE" "$DECOY_ACCOUNT" \
        >/dev/null 2>&1
      PYR=$?
    fi
    security delete-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" \
      "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
    if [ "$ROOTR" -ne 0 ]; then
      printf "  %-24s : root でも読めず (exit %s) ⇒ 測定不能\n" "$LABEL" "$ROOTR"
      printf -- '-1 -1\n' > "$RESULT_FILE"; return
    fi
    local S_TXT N_TXT
    [ "$SECR" -eq 0 ] && S_TXT="読めた" || S_TXT="読めず(exit ${SECR})"
    if [ "$PYR" = "-1" ]; then N_TXT="未測定"
    elif [ "$PYR" -eq 0 ]; then N_TXT="読めた"
    elif [ "$PYR" -eq 90 ]; then N_TXT="keychain を開けず(測定不能)"
    else N_TXT="読めず(exit ${PYR})"; fi
    printf "  %-24s : security(1)=%-14s 自前読み手=%s\n" "$LABEL" "$S_TXT" "$N_TXT"
    # ★ 機械可読値は**ファイルへ**書く。以前は stdout に echo して呼び出し側で
    #   `$( ... | tail -1 )` で受けたが、それだと上の表（=結論の根拠）が
    #   コマンド置換に吸われて**画面に出ないまま結論だけ出る**。
    printf '%s %s\n' "$SECR" "$PYR" > "$RESULT_FILE"
  }

  RESULT_FILE="$VARIANT_TMP/result"
  measure_acl_variant "-A（本番と同じ形）" -A
  read -r U_SEC U_PY < "$RESULT_FILE"
  measure_acl_variant "既定 ACL（-A なし）"
  read -r D_SEC D_PY < "$RESULT_FILE"

  variant_cleanup
  echo
  echo "──────────────────────────────────────────────────────────"
  echo "観測値: -A → security(1) rc=${U_SEC} / 自前読み手 rc=${U_PY}"
  echo "        既定 → security(1) rc=${D_SEC} / 自前読み手 rc=${D_PY}"
  echo "        （rc=0 が「読めた」。-1 は測定不能）"
  echo
  if [ "$PY_USABLE" != "1" ]; then
    echo "結論: **判定しない**。自前読み手の陽性対照が立っていないので、"
    echo "      その「読めず」は読み手の故障と区別できない（安全側に誤読する形）。"
    echo "      読み手を直してから測り直すこと。"
  elif [ "$U_PY" = "-1" ] || [ "$D_PY" = "-1" ]; then
    echo "結論: 自前読み手で測れていないので、**ACL の効果は切り分けられていない**。"
    echo "      security(1) だけの比較は交絡する（既定 ACL は security(1) を信頼する）。"
  elif [ "$U_PY" = "0" ] && [ "$D_PY" = "0" ]; then
    echo "結論: **ACL では閉じられない**。別コード同一性の読み手でも、"
    echo "      -A の有無に関係なく非 root から読めた。"
    echo "      ⇒ ACL 再設計は対処にならない。System キーチェーンに置く設計自体を"
    echo "        変える必要がある（root 所有 0600 のファイル、"
    echo "        provider configuration 経由の受け渡し等）。"
  elif [ "$U_PY" = "0" ] && [ "$D_PY" != "0" ]; then
    echo "結論: **ACL が効く**。-A をやめれば別コード同一性の読み手からは読めなくなる。"
    echo "      ⇒ ACL 再設計が対処になりうる。ただし拡張（root・実体パスが版ごとに"
    echo "        変わる）から読めることを同時に満たす必要があるので、そこは別途実測する。"
  else
    echo "結論: 想定外の組み合わせ。上の表と exit を見て条件差を確定すること。"
    echo "      「読めなかった＝安全」と読み替えないこと。"
  fi
  echo
  echo "参考（機構）: /Library/Keychains/System.keychain は -rw-r--r--（world-readable）だが、"
  echo "  マスターキー /var/db/SystemKey は -r--------（root のみ）。"
  echo "  したがってファイルを直接復号はできず、securityd が仲介して可否を決めている。"
  echo "──────────────────────────────────────────────────────────"
  exit 0
fi

# ─────────────────────────────────────────────────────────────────────────
# 報告経路の空走。キーチェーンにも root にも触らず、印字だけを通す。
# 3 つの終了コードを注入して、READABLE / DENIED / INCONCLUSIVE の全枝を歩く。
if [ "${1:-}" = "--dry-run" ]; then
  DRY_FAILED=0
  for CASE in "0 0 1 READABLE" "0 1 1 DENIED" "1 1 1 INCONCLUSIVE"; do
    set -- $CASE
    ROOT_RC="$1"; NONROOT_RC="$2"; ABSENT_RC="$3"; EXPECT="$4"
    NONROOT_USER="dryrun"; NONROOT_ROLE="dry-run"
    OUT=$(report_result 2>&1)
    RC=$?
    if printf '%s' "$OUT" | grep -qF "VERDICT: ${EXPECT}"; then
      echo "  PASS dry-run($ROOT_RC,$NONROOT_RC,$ABSENT_RC) → VERDICT: ${EXPECT} (rc=${RC})"
    else
      echo "  FAIL dry-run($ROOT_RC,$NONROOT_RC,$ABSENT_RC) が ${EXPECT} を出さない (rc=${RC})"
      printf '%s\n' "$OUT" | sed 's/^/       | /' | head -6
      DRY_FAILED=$((DRY_FAILED + 1))
    fi
  done
  [ "$DRY_FAILED" -eq 0 ] || { echo "M1 dry-run: ${DRY_FAILED} 件失敗"; exit 1; }
  echo "M1 dry-run passed"
  exit 0
fi

if [ "${1:-}" != "" ]; then
  echo "usage: sudo $0            # 実測" >&2
  echo "       $0 --self-check    # 判定表の検査（root 不要）" >&2
  echo "       $0 --dry-run       # 報告経路の空走（root 不要）" >&2
  echo "       sudo $0 --acl-variants  # ACL の形ごとの可読性（root 必須）" >&2
  exit 2
fi

# ─────────────────────────────────────────────────────────────────────────
# ここから実測。root が必要。
if [ "$(id -u)" != "0" ]; then
  echo "ERROR このスクリプトは root で実行してください: sudo $0" >&2
  echo "      非 root 側の読み出しは内部で \$SUDO_USER に降格して行います。" >&2
  exit 2
fi
# 非 root 側の実行主体。既定は sudo を呼んだ本人。
# SSTP_M1_AS_USER で別ユーザー（標準ユーザー等）を指定できる。
NONROOT_USER="${SSTP_M1_AS_USER:-${SUDO_USER:-}}"
if [ -z "$NONROOT_USER" ] || [ "$NONROOT_USER" = "root" ]; then
  echo "ERROR 非 root の実行主体が特定できない（SUDO_USER が空か root）。" >&2
  echo '      sudo 経由で実行してください（su - では測れません）。' >&2
  echo '      あるいは SSTP_M1_AS_USER=<name> で明示してください。' >&2
  exit 2
fi
id -u "$NONROOT_USER" >/dev/null 2>&1 || {
  echo "ERROR 指定されたユーザーが存在しない: ${NONROOT_USER}" >&2
  exit 2
}
# 管理者かどうかを記録に残す（管理者で読めることと標準ユーザーで読めることは別の問い）。
if dscl . -read /Groups/admin GroupMembership 2>/dev/null \
   | tr ' ' '\n' | grep -qx "$NONROOT_USER"; then
  NONROOT_ROLE="管理者"
else
  NONROOT_ROLE="標準ユーザー（非管理者）"
fi

echo "==> M1 測定: System キーチェーン項目の非 root 可読性"
echo "    おとり service : ${DECOY_SERVICE}（本番 $PROD_SERVICE には触りません）"
echo "    非 root 実行主体: $NONROOT_USER"
echo

CLEANED=0
cleanup() {
  [ "$CLEANED" = "1" ] && return
  CLEANED=1
  security delete-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" \
    "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
  echo "    (おとりを削除しました)"
}
trap cleanup EXIT INT TERM

# 念のため、前回の残骸を落としてから始める。
security delete-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" \
  "$SYSTEM_KEYCHAIN" >/dev/null 2>&1

# ── 対照 1: 存在しない項目の読み出しは失敗するか（測定器が失敗を検出できるか）───
security find-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" -w \
  "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
ABSENT_RC=$?
echo "    対照 1（不在項目の読み出し）: exit $ABSENT_RC  ← 非 0 であるべき"

# ── おとりを置く。値はランダムで、**どこにも出力しない**。────────────────────
#   ACL は本番と同じ「アプリ制限なし」にする（-A）。本番と違う ACL で測ると
#   測定対象が本番と別物になる。
DECOY_SECRET=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)
security add-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" \
  -w "$DECOY_SECRET" -A "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
ADD_RC=$?
DECOY_SECRET=""      # 変数からも落とす
if [ "$ADD_RC" -ne 0 ]; then
  echo
  echo "VERDICT: INCONCLUSIVE"
  echo "RESOLUTION: UNRESOLVED"
  echo
  echo "理由: おとりを System キーチェーンに置けなかった (exit $ADD_RC)。"
  echo "      測定器が動いていないので、結果は未確定。"
  exit 1
fi
echo "    おとりを設置しました（値は出力していません）"

# ── 対照 2: root で読めるか（測定器が動いている証拠）──────────────────────────
security find-generic-password -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" -w \
  "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
ROOT_RC=$?
echo "    対照 2（root での読み出し）  : exit $ROOT_RC  ← 0 であるべき"

# ── 本題: 非 root で読めるか ─────────────────────────────────────────────────
#   `sudo -u` で降格する。**秘密値は標準出力に出さず**、終了コードだけを見る。
sudo -u "$NONROOT_USER" security find-generic-password \
  -s "$DECOY_SERVICE" -a "$DECOY_ACCOUNT" -w "$SYSTEM_KEYCHAIN" >/dev/null 2>&1
NONROOT_RC=$?
echo "    本題（非 root での読み出し）  : exit $NONROOT_RC"
echo

cleanup
report_result
exit $?
