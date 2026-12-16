# tiny-ubuntu 成果物レビュー（第5回）

- 対象: 「tiny-ubuntu/build.sh」（952行）、「tiny-ubuntu/verify.sh」
  （1111行）、「tiny-ubuntu/config/」一式（「pe-verify.py」421行を含む）、
  「tiny-ubuntu/README.md」（365行）、「tiny-ubuntu/PACKAGES.txt」
  （453件）、「tiny-ubuntu/VERIFICATION.md」（162行）、実イメージ
  「tiny-ubuntu/tiny-ubuntu.img」（1478492160 bytes、sha256
  「7de311596069dcc1ffb979682cc223556c5c927dde6a349db6bcbfe9202754c8」、
  側ファイルと一致を実測）
- 前提: 第4回レビュー（旧review.md）で中程度2件（F1、F2）と軽微5件
  （F3からF7）を指摘し、その修正後の再ビルド産物が対象である。
  本レビューは修正の有効性をコードと実イメージと反証実験で再確認
  することと、新たな欠陥や残存する弱さを独立に探すことの二つである。
- 自ら決めた観点: （1）起動経路の完結性（ESPからGRUB、カーネル、
  initrdの同梱モジュールとロード順序とvermagic、initのメディア
  探索、switch_rootまで）、（2）Secure Boot署名検証の実効性
  （証明書の有効期間と改ざん・環境変数の反証実験を含む）、
  （3）verify.shの検査範囲と実効性（モードと実行ビット、vermagic、
  入力パスの解決）、（4）ビルドの堅牢性と再現性（指紋、成功条件の
  隠蔽、経路ごとの能力差）、（5）ディスクインストーラの安全性と
  対象側の構成、（6）文書の主張と実物の一致、（7）イメージの衛生
  （所有権、秘密情報、パッケージ、作業残骸）。
- 実施方法: 全ファイルを精読した。実イメージからGPT確認、ESPの
  抽出（FATチェック、grub.cfg 3箇所のバイト比較、CSVの内容確認、
  証明書の有効期間の抽出）、initrdの抽出（initのバイト一致、
  busyboxアプレットの実行確認、同梱19モジュールのvermagic確認）、
  squashfsの単一一覧と部分抽出による独立監査（数値所有権とモード、
  切れリンクの分類、PACKAGES.txtとdpkg statusの突合、設定9件の
  バイト比較、秘密情報の広めの走査）を行った。verify.shは正規cwd、
  誤cwdとアンカー環境変数付き、ツール欠落の3条件で再実行し、ISO
  守り検査はBIOSとUEFIの両方のダミーISOで反証実験した。build.shの
  PRODUCE_ISO=1とARCH不正の即時終了、指紋の再計算も実測した。
  コードと設定の修正はしていない。コミットとプッシュもしていない。
  一時抽出物はワークスペース直下の「.rev5-scratch/」に置き、
  レビュー完了時に削除する。成果物「tiny-ubuntu/」のsha256は
  レビュー前後で不変であることを確認する。
- 表記: 「根拠」はファイルと行、またはイメージ内確認結果である。
  「確認方法」は再現手順である。重大度は重大、中程度、軽微の
  三段階で各指摘に付ける。

## 総評

既定の成果物であるrawイメージについて、重大な欠陥も中程度の
欠陥も見つからなかった。前回F1（生成されるISOから起動できない）
はISO生成経路の除去で解消され、前回F2（verifyのISO検査がBIOS
でも合格する）はUEFIプラットフォーム検査で解消されたことを、
本レビューで作った2種類のダミーISOにより独立に再現した。前回
F3からF7の修正（アンカーの環境変数無効化、所有権検査の18件化、
インストーラのenable後検証、partprobe条件付き化、作業領域の
成果物外移動）も現行コードと実イメージで有効であることを確認した。

残る問題はすべて軽微であり、現行イメージの値が壊れている指摘は
ない。将来のカーネル更新で黙って壊れうる分岐が1件（G1）、
verify.shが見ていない範囲が3件（G2の実行ビットとvermagic、
G3のビルド時検査の範囲、G7の入力パス解決）、ビルド経路の能力差
と失敗の隠蔽が1件（G4）、文書の不正確さが1件（G5）、インストーラ
の対象側の所有権の不整合が1件（G6）、失敗の表面化の遅さが1件
（G8）である。これらは「今のイメージは正しいが、退化時の検出や
別経路での再現が弱い」という種類の問題であり、読み手が優先度を
付ける際の目安として重大度はすべて軽微に留めた。

## 前回指摘 F1からF7 の対応状況

| 前回 | 内容 | 現行の状態 |
|---|---|---|
| F1 | 生成されるISOからは起動できない | 修正済み（生成経路を除去しPRODUCE_ISO=1は即時終了することを「build.sh:125-127」のコードと実行で確認。検証用のダミーISO実験は下記F2の反証実験で実施） |
| F2 | verifyのISO検査がBIOSでも合格する | 修正済み（UEFIプラットフォームとesp.img対応付けを「verify.sh:1086-1098」で要求。本レビューでBIOSのみISOは129 passed／2 failedで終了コード1、UEFIダミーISOは131 passed／0 failedであることを再現） |
| F3 | アンカー指紋を環境変数で上書きできる | 修正済み（「config/pe-verify.py:55-56」の定数化、buildとverifyの警告表示。不正確な値を設定した正規shimでもrc=0で通過し、改ざんバイナリはrc=1になることを実測） |
| F4 | 所有権検査の文書表現が実態より広い | 修正済み（own_is呼び出しは「verify.sh:534-579」の18件で「.bashrc」と「.bash_logout」を含み、「VERIFICATION.md:101-104」が固定範囲を明記。ツール欠落時の17 FAILも再現） |
| F5 | インストーラのenable失敗を検出しない | 修正済み（対象chroot内の検証ループを「config/install-to-disk.sh:192-203」でコード確認。完走そのものは未確認U4） |
| F6 | partprobeがイメージに無い | 修正済み（条件付き呼び出しとpartx代替を「install-to-disk.sh:100-104」、verifyの構造検査を「verify.sh:719-724」で確認。PACKAGES.txtにpartedが無いことも確認） |
| F7 | 作業領域.workが成果物内に同居 | 修正済み（「tiny-ubuntu/」内に「.work/」は無く、作業領域は「tiny-ubuntu-workdata/」にあることを実測。READMEの構成表記の残りはG5） |

---

## 軽微な指摘

### G1. SEEDSで非criticalに分類されたFATとXZが「未設定」でもビルドと検証を通る（将来のカーネルで黙って起動不能になりうる）

- 重大度: 軽微
- 根拠:
  - 「build.sh:589-614」のSEEDSでは、「CONFIG_SQUASHFS_XZ」
    （xz_dec）、「CONFIG_NLS_CODEPAGE_437」「CONFIG_FAT_FS」
    「CONFIG_VFAT_FS」がcritical=Falseである。選択スクリプトは
    「=y」なら組込み、「=m」なら同梱、「未設定」ならcriticalな
    seedだけをエラーにする（「build.sh:624-634」）。
  - しかしビルドはsquashfsをxz圧縮で作り（「build.sh:887」の
    「-comp xz」）、initはESPをvfatでマウントする
    （「config/initramfs-init:67」）。どちらの機能も「未設定」で
    は起動に到達できない。コメント「build.sh:571-575」の
    「unset for a critical feature means die」という原則とは
    分類がずれ、verify側のSEEDS複製（「verify.sh:867-892」、
    判定は「同:900-905」）も同じ分類を共有するため、両者は
    揃って見逃す。
  - 現行カーネルでは「CONFIG_SQUASHFS_XZ=y」「CONFIG_FAT_FS=y」
    「CONFIG_VFAT_FS=y」「CONFIG_NLS_CODEPAGE_437=y」を
    squashfs内の「boot/config-7.0.0-14-generic」で実測した。
    したがって現行イメージに欠陥はない。問題は将来カーネルが
    これらを「=m」ではなく「未設定」へ変えた場合に、生成も
    機械検査も成功するのに起動時にメディアが見つからない
    （FAT）ことと、squashfsがマウントできない（XZ）ことが
    起きる点だけである。
- 影響: 現行イメージには影響しない。将来のカーネル更新時に、
  意図したはずの安全弁（criticalな未設定での即時失敗）が
  FATとXZについては働かず、失敗が実機起動時まで表面化しない。
  発現にはUbuntuカーネルが起動必須機能を落とすことが必要で、
  可能性は低いため軽微に留める。
- 再現・確認方法: 静的確認は上記のとおりである。模擬確認は、
  SEEDSの当該4行とカーネル設定の当該4キーを「未設定」にした
  入力で選択スクリプト（build.sh内のpythonブロック）を実行し、
  エラーにならずに同梱集合が空で進むことを示すことである。

### G2. verify.sh は配布スクリプトの実行ビットとinitrdモジュールのvermagicを見ていない

- 重大度: 軽微
- 根拠:
  - モード検査はown_isの固定18件（「verify.sh:534-579」）だけ
    であり、その中に配布スクリプトは含まれない。スクリプト群は
    存在のneed_path（「verify.sh:331-333」）と内容のcmp_config
    （「同:614-622」）で見ており、実行ビットは見ていない。
    initrdのinitについても内容一致（「verify.sh:224-228」）だけ
    で、実行ビットの検査はbusybox実体の「-x」判定
    （「同:240」）のみである。vermagicについてはbuild.shと
    verify.shの双方に文字列が無く（grepで0件を実測）、
    initrdモジュール検査は名前と閉包と順序だけである
    （「verify.sh:861-972」）。
  - 現行イメージの実測値はすべて正しい。squashfs一覧では
    「tiny-browser」「tiny-install-browser」「tiny-install-to-disk」
    とopenbox autostartはすべて「-rwxr-xr-x」であり、initrdの
    initも「-rwxr-xr-x」である。同梱19モジュール全件の
    vermagicは「7.0.0-14-generic」でカーネルと一致した。
    したがって現行イメージに欠陥はない。
- 影響: 将来の退化、例えばcustomizeのinstallのモード変更で
  autostartの実行ビットが落ちても、verify.shは127件すべて
  PASSしうる。Openboxのautostartは実行ビットが無いと走らず
  コンソールが開かないが、右クリックメニュー自体はデータ
  ファイルとして読み込まれるため、利用者はメニューから
  コンソールを開いて対処できる。vermagicのずれは、同梱元が
  同一rootfsのコピーである現行方式では起きにくい。
- 再現・確認方法: 静的確認は上記のとおりである。退化の模擬は、
  autostartのモードを落としたsquashfsでverify.shがPASSする
  ことを示すことである（本レビューでは現行イメージを変更
  していないため模擬は実施していない）。

### G3. build.sh は shim補助ファイル（mmx64.efiとfbx64.efi）の署名をビルド時に検証しない

- 重大度: 軽微
- 根拠: ビルド時の署名検証はshimとGRUBの2件だけである
  （「build.sh:201-202」）。補助ファイルは存在確認のうえで
  コピーされるだけである（「build.sh:911-919」）。一方で
  verify.shは両補助ファイルをcanonicalで検証する
  （「verify.sh:183-190」）。現行イメージの両補助ファイルは
  canonical判定でOKであることを本レビューで実測した。
- 影響: verify.shを省略して配布した場合、未署名のfbx64.efi
  （shimのフォールバックGRUB）がそのままESPに入り、Secure
  Boot環境でのフォールバック起動だけが失敗しうる。READMEの
  通常手順はverify.shの実行を含んでおり（「README.md:63-65」）、
  その手順どおりなら検出されるため軽微に留める。
- 再現・確認方法: 静的確認は上記のとおりである。実測は、
  ESPから抽出した両補助ファイルへのpe-verify.py canonical
  判定（rc=0）と、build.sh内に補助ファイル向けの検証呼び出しが
  無いこと（grepで2件のみ）の対照である。

### G4. run_in_rootfsのrootとsudo経路はマウント失敗を隠し、prootとunshare経路は回避策を持たない

- 重大度: 軽微
- 根拠:
  - root経路とsudo経路はprocとsysとdevのbindマウントと
    3件のumountをすべて「2>/dev/null || true」で隠す
    （「build.sh:295-303」と「同:310-315」）。bindが失敗しても
    chrootは継続し、失敗は内部のaptやdpkgの不分明なエラーと
    して遅れて表面化しうる。umountが失敗しても続行するため、
    ビルドホストにbindマウントが残留しうる。
  - proot経路（「build.sh:351-355」）とunshare経路
    （「同:357-362」）は、fakechroot経路にある監査shimの
    LD_PRELOAD（「同:320-325」）とldconfigラッパーの再作成
    （「同:334-350」）を持たない。監査ソケットが作れない環境
    ではgroupaddの失敗がこの経路で再発しうる。またstage 1は
    無権限の新規ビルドでfakechrootとfakerootの両方を要求して
    終了するため（「build.sh:413-414」）、fakechrootのみの
    経路（「同:342-350」）はrootfs再利用時にしか到達しない。
  - なお参照イメージは無権限fakechroot経路の産物であり、
    rootとsudoとprootとunshareの各経路のビルドは未確認である
    （未確認U5）。
- 影響: 通常のsudo経路でbindマウントが正常に失敗しない限り、
  現行の手順への影響は無い。マウント権限の無いコンテナ等で
  rootやsudo経路を選んだ利用者は、原因の切り分けにくい失敗を
  受けうる。prootとunshareはREADMEに記載の手順ではなく、
  影響範囲は狭い。
- 再現・確認方法: 静的確認は上記のとおりである。実測は、
  bindマウントが失敗する環境でroot経路を選び、chrootの
  失敗箇所と残留マウントを確認すること、およびproot経路で
  監査ソケットが作れない環境を再現することである（本レビュー
  ではいずれも実施していない）。

### G5. READMEの検証に必要なツールの記載が不足し、ファイル構成に旧.workが残る

- 重大度: 軽微
- 根拠:
  - 「README.md:313-314」は「検証には dosfstools (fsck.vfat)
    と openssl が必要です」と書くが、verify.shが要求する
    ツールは12件である（「verify.sh:54」: sgdisk、mdir、
    mcopy、file、sha256sum、python3、unsquashfs、zcat、cpio、
    cmp、openssl、fsck.vfat）。本レビューの再現では、この
    2件だけを足した環境では17件FAILになる（ただし無言合格には
    ならない）。
  - 「README.md:351」のファイル構成は「.work/」を
    「tiny-ubuntu/」の配下として列挙するが、実際の作業領域は
    成果物外の「tiny-ubuntu-workdata/」にあり、このことは
    「同:361-365」に注記される。構成一覧だけを読むと旧来の
    同居状態に見える。
- 影響: どちらも現行イメージの欠陥ではない。前者はツールを
  揃える手間に関する誤解であり、後者は配布時に含めるものと
  除くものの判断を迷わせうる。配布時の注意は「同:354-359」に
  明記されているため、実害は限定的である。
- 再現・確認方法: 静的確認は上記の表記の対照である。ツール件数
  は、最小PATH（sgdiskのみ在る状態）でverify.shを実行し、
  17 FAILと終了コード1を確認することであり、本レビューで
  実測した。

### G6. インストーラの対象側に ssl-cert グループと /etc/ssl/private のstock所有権の再現が無い

- 重大度: 軽微
- 根拠: ライブ側のcustomizeはssl-certグループを作成し
  「/etc/ssl/private」をrootのグループssl-certと0710に整える
  （「config/hooks/customize-in-chroot.sh:57-66」）。この理由は
  pseudoファイルでstock所有権を復元するためである
  （「同:58-62」）。一方インストーラは対象側にssl-certパッケージも
  グループ作成も入れず（「config/install-to-disk.sh:160-167」
  の導入一覧にssl-certは無く、ファイル全体にssl-certの文字列は
  無いことをgrepで実測）、「/etc/ssl/private」への言及も無い。
  対象側の所有権はdebootstrapとca-certificatesの既定に委ねられる。
- 影響: 対象側に導入されるサービスはssl-certグループを必要と
  しない（sshdとlightdmとNetworkManagerはrootで起動する）。
  stock所有権からのずれはあるが、機能への影響はないと判断する。
- 再現・確認方法: 静的確認は上記の対照である。実測は、
  検証用VMでインストーラを完走させ、対象側の
  「/etc/group」と「/etc/ssl/private」の所有権とモードを
  確認することである（未確認U4に含む）。

### G7. verify.shの相対パス解決が、呼び出し元に無いファイルをスクリプト側で探すため、誤指定が別イメージの合格として見える余地がある

- 重大度: 軽微
- 根拠: 相対パスの引数は、呼び出し元のcwdに実在する場合だけ
  そちらを採り、実在しなければスクリプトのディレクトリ側を
  採る（「verify.sh:40-50」）。OUT_ISOの解決も同じ構造である
  （「verify.sh:1051-1055」）。両方に無い場合は終了コード2で
  終わる（「同:53」と「同:1102-1103」）ため、存在しない
  パスは見逃されない。ただし、呼び出し元での誤指定パスが
  スクリプト側の同名ファイル（既定名tiny-ubuntu.img等）と
  一致する場合、利用者は自分の意図したファイルでなく
  成果物側のイメージが検証され、合格表示を見る。本レビューの
  ISO実験でも、存在しない相対パスを受けたときの失敗表示は
  スクリプト側の候補パスを示していた（実測）。
- 影響: 既定名での呼び出し（READMEの手順）は意図された挙動
  であり、誤指定が既定ファイルと衝突する狭い条件でだけ
  起きる。検証自体は実在のイメージに対して正しく行われる。
- 再現・確認方法: スクリプトディレクトリに既定イメージが
  ある状態で、別のcwdから存在しない相対パス
  （例: 「./tiny-ubuntu.img」）を渡して実行し、表示される
  検証対象パスがスクリプト側であることを確認すること。

### G8. PACKAGES.txt はスクリプトディレクトリへ書き込み、読み取り専用の配置では長時間ビルドの最後で失敗する

- 重大度: 軽微
- 根拠: build.shは先頭でスクリプトのディレクトリへ移動し
  （「build.sh:56」）、マニフェスト生成は相対名の
  「PACKAGES.txt」へ書く（「同:508」と「同:530」）。WORKや
  OUT_IMGを別場所へ向けても、この書き込み先だけは
  スクリプトディレクトリに固定である。読み取り専用の配置
  （例: 読み取り専用マウントやCD-ROMからの実行）では、
  debootstrapとcustomizeの完了後にこの書き込みで失敗する。
- 影響: 通常の配置（書き込み可能な成果物フォルダ）では問題は
  起きない。読み取り専用の配置で使う利用者だけが、長い処理の
  後に失敗を受け、再実行時も同じ地点で失敗する。
- 再現・確認方法: 静的確認は上記のとおりである。実測は、
  スクリプトディレクトリを読み取り専用にしてビルドを実行し、
  失敗箇所がマニフェスト生成であることを確認することである
  （本レビューでは実施していない）。

---

## 問題なしと確認できた点（本レビューで実測した範囲）

- 整合性: イメージのsha256は側ファイルと一致した。GPTは
  「sgdisk -v」で「No problems found」であり、パーティションは
  EF00の1件（2048から2885631、名前もFATラベルもTINYUBUNTU）で
  ある。最終イメージから切り出したESPパーティションのsha256は
  作業領域の「esp.img」と一致し、「fsck.vfat -n」はrc=0
  （18ファイル、エラーなし）であった。ESP内は29ファイルで、
  実行バイナリ4件、grub.cfg 3件、カーネルとinitrdとsquashfsが
  揃っていた。
- Secure Bootチェーン: ESPの「BOOTX64.EFI」とrootfs内の
  「shimx64.efi.signed.latest」は同一ハッシュであり、ESPの
  「grubx64.efi」とrootfs内の「grubx64.efi.signed」も同一
  ハッシュであった。4つのESPバイナリ（shim、GRUB、mmx64.efi、
  fbx64.efi）は正しいモードでpe-verify.pyに合格し、モードを
  入れ替えた判定（shimをcanonical、GRUBをmicrosoft）は両方とも
  拒否された。shimとGRUBへの1バイト改ざんはダイジェスト不一致で
  拒否され、不正確なアンカー環境変数を設定しても正規shimは
  通過した（F3の修正の再現）。「BOOTX64.CSV」はUTF-16の
  「shimx64.efi,ubuntu,,This is the boot entry for ubuntu」と
  いうstockの内容であった。grub.cfg 3箇所はすべて
  「config/grub.cfg」とバイト一致した。
- 証明書の期間: shimのリーフは2023年10月19日から2024年10月16日、
  中間のMicrosoft UEFI CA 2011は2011年6月27日から2026年6月27日、
  署名時刻は2024年9月17日で期間内であった。GRUBのリーフは
  2022年11月3日から2052年11月1日、署名時刻は2026年2月13日で
  期間内であった。pe-verify.pyは署名時刻で判定するため、
  現在日付（2026年12月15日）で中間証明書が満了していても
  機械検査は通過する。ファームウェア側の扱いは未確認U2である。
- 起動経路: initrdの「/init」は「config/initramfs-init」と
  バイト一致し、実行ビットは755であった。busyboxのアプレット
  （sh、mount、umount、insmod、switch_root、sleep、ls、cat、
  mkdir）はすべて「busybox --list」の実行で実在を確認した。
  カーネル設定から独立に引いた「=m」シードのmodules.dep依存
  閉包と同梱19モジュールは集合一致し、initのinsmod順序への
  違反は0件、全19件のvermagicは「7.0.0-14-generic」でカーネルと
  一致した。閉包に含まれる依存で同梱外のものは無く、残りの
  起動必須機能（loop、squashfs、xz、fat、vfat、nls_cp437）は
  すべて「=y」であった。ESPの「/boot/vmlinuz」とsquashfs内
  カーネルは同一ハッシュであった。
- 所有権とリンク: pseudo 18件の数値所有権とモードは独立突合で
  一致した（dbus helperの4754とjournalの2755を含む）。
  pseudo外の非root所有は0件であった。全4895リンク中58件が
  切れリンクであり、内訳はprocfs向け5件、locale未生成など46件、
  docとmanとfont向け5件、rootfs内「boot/initrd.img」向け2件で
  あり、systemd wantsとrequiresとdisplay-managerの切れは0件で
  あった。「VERIFICATION.md:69-76」の分類と一致する。
- パッケージと設定: 独立パーサ（継続行を正しく展開するもの）に
  よる「PACKAGES.txt」453件とイメージ内dpkg status
  （インストール済みスタンザのみ）の集合は完全一致した。
  設定ファイル9件のsquashfs内実体は「config/」とバイト一致し、
  hostnameは「tiny-ubuntu」、fstabはコメントのみ、shadowの
  ロック状態（rootは「*」、liveは「!」）、sudoersの内容、
  machine-idとresolv.confの0バイト、apt listsの空、SSHホスト鍵と
  authorized_keys本体とTailscale状態の不在、ldconfigラッパー
  残骸の不在を確認した。statoverrideはdbus helper 1件のみで、
  pseudoにも一致した。成果物テキストとイメージ内主要ツリー
  （etc、home、root、Tailscale状態）への広めの秘密走査でも
  混入は無かった。
- 指紋: 「PKGS」（36語）「DISTRO」「ARCH」「MIRROR」
  「TAILSCALE_DEBS」（7件の.debのbasenameハッシュ）
  「AUDIT_SHIM」から独立に再計算した指紋は、作業領域の
  「rootfs.fingerprint」と一致した。rootfsのファイル時刻が
  イメージ生成より前であることから、再利用ビルドの産物である
  ことも確認した。
- verifyの再現性: 正規cwdと誤cwd（「/tmp」から絶対パス実行し、
  不正確なアンカー環境変数を設定）の両方で127 passed、0 failed、
  終了コード0を再現した（警告表示つき）。ツール欠落では
  14 passed、17 failedで終了コード1となり、無言合格には
  ならなかった。「VERIFICATION.md:48-63」の記録と一致する。
  ISO込みの検査は、UEFIダミーISOで131 passed／0 failed、
  BIOSのみISOで129 passed／2 failedを本レビューで再現した。
- ビルドの早期終了: 「PRODUCE_ISO=1」と「ARCH=arm64」は
  いずれも即時エラー終了（rc=1）することを実行で確認した。
- initの失敗時シェル: 「config/initramfs-init:83-120」の
  失敗時シェルは意図的な設計としてコメントに明記され、
  物理コンソールに触れる者は自動ログインとパスワードなしsudoで
  もroot権限を得られるというREADMEの前提
  （「README.md:258-273」）と整合するため、権限境界の拡大とは
  判断しなかった。
- 構文: 「build.sh」と「verify.sh」の「bash -n」、config内sh
  スクリプト6本の「sh -n」、「pe-verify.py」のAST構文確認は
  合格した。成果物内に「.iso」と「.work」と「__pycache__」は
  無かった。

## 未確認事項（この環境では確認できなかったこと）

- U1. 実機・VMでのUEFI起動一連: GRUB表示、initのメディア発見
  （USB、NVMe、eMMC、AHCI、virtioの各構成）、overlayマウントと
  「mount --move」後のswitch_root、systemd起動、LightDM自動
  ログイン（パスワードがロックされたliveでのPAMの扱いを含む）、
  Openboxと2つのxtermの表示。本レビューでは起動実験をして
  いない。このマシンには「qemu-system-x86_64」（aarch64版のみ
  存在）と「/dev/kvm」が無いことを実測した（前回U5からの継続）。
- U2. Secure Boot有効機での受理可否。ダイジェストとチェーンと
  署名時刻は機械確認したが、Microsoft側の証明書は現在日付で
  満了しており（上記の期間参照）、ファームウェアとshimが
  署名時刻で判定するかは実機で確認する必要がある。
- U3. 起動後のランタイム: SSHの起動（ホスト鍵生成と「sshd -t」）、
  aptとdbusの実働、Chromium snapの初回導入と表示（snapdの
  シード、AppArmor、overlay上でのsnapマウント、デスクトップ側
  「sudo snap install」のNOPASSWD動作）、Tailscaleログイン、
  右クリックメニューからの再起動と電源オフ（ポリシーキットが
  入っていないことの影響を含む）、Wi-Fi接続とNetworkManager
  によるresolv.conf生成。
- U4. 「tiny-install-to-disk」の完走とインストール後の起動。
  対象ディスクを消去するため未実行であり、ESPの最終形、NVRAM
  項目、fstabの効き、対象側enable（F5の修正）の実結果、
  対象側の「/etc/ssl/private」所有権（G6）はすべて未確認である。
- U5. ビルド経路ごとの確認。参照イメージは無権限fakechroot
  経路（rootfs再利用を含む）の産物であり、パスワード式sudo、
  root、proot、unshareの各経路のビルドは未確認である
  （G4の静的指摘とは別に、完走自体が未確認である）。

## 付記

- 本レビューで指摘したG1からG8は、すべて将来の退化時の検出の
  弱さ、別経路での再現の弱さ、文書の不正確さに分類される。
  現行イメージの起動可能性を静的に否定する根拠は得られな
  かった。修正の要否と方法は成果物の所有者の判断に委ねる。
  本レビューはコードと設定を変更していない。
- 一時抽出物「.rev5-scratch/」はレビュー完了時に削除する。
  成果物「tiny-ubuntu/」のイメージsha256はレビュー前後で
  同一であることを最終確認のうえで報告する。


