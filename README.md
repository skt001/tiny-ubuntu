# Tiny Ubuntu — USB / ISO ライブイメージ

USB メモリまたは ISO イメージから UEFI 起動するだけで、最小の
Ubuntu デスクトップが立ち上がるライブイメージです。

- ベースは Ubuntu 26.04 (resolute) です。
- UEFI 起動バイナリは Ubuntu の署名済み shim と署名済み GRUB です。
  Secure Boot 有効機での起動を意図していますが、実機での受理は
  未検証です (署名チェーンは機械検証のみ。後述の検証範囲を参照)。
- レガシー BIOS 起動には対応していません。
- 起動後の画面には Chromium とコンソール (xterm) だけが表示されます
  (Chromium の初回導入が終わるまではコンソールのみで、導入は
  窓なしで裏で進み、終わると Chromium が自動で開きます)。
  パネル、ファイルマネージャ、設定アプリはありません。
- ライブ中の変更は再起動で消えます。永続化したい場合は後述の
  ディスクへのインストールを明示的に実行してください。

## 成果物

| 成果物 | 場所 | 用途 |
|---|---|---|
| USB 用 raw イメージ | `usb/tiny-ubuntu.img` | USB メモリへ書き込む |
| ISO イメージ | `iso/tiny-ubuntu.iso` | VM の CD 起動、または USB へ書き込む |

現在の成果物 (2026-12-16 再生成版):

- `usb/tiny-ubuntu.img` — 1478492160 bytes
  sha256 `16ecc159bb36a24dfc90e236bc5d041e9fa7e07d73a87aa16793eac02ae5df0e`
- `iso/tiny-ubuntu.iso` — 1216137216 bytes
  sha256 `71a43ce11a501c67b306c99d91ef8f26fa66a200022c22b15ac203aec5242e8f`

各成果物の横にある `.sha256` ファイルでも整合を確認できます
(`diff` ではなく `sha256sum -c <ファイル>` で確認してください)。

## 検証範囲の概要

このワークスペースの区切りは VM 検証です。実機起動・実機への
インストールと Secure Boot の実機受理は未検証として扱います。
詳細な正本は `usb/VERIFICATION.md` です (この章は概要のみで、
細部の履歴はそちらと `docs/KNOWLEDGE.md` にあります)。

| 対象 | 状態 |
|---|---|
| 機械検証 (`verify.sh` / `verify-iso.sh`) | 現版 sha に対して通過記録あり (182 件 / 102 件)。実行結果が常に正本です |
| VM での起動とデスクトップ到達 | 確認済み (QEMU + OVMF、VirtualBox VM。起動経路を共通とする版まで) |
| 現版 sha 単体での VM 再起動 | 未確認です (前回の記録では最終版の起動は未実施) |
| 実機でのライブ起動 | 未検証です |
| Secure Boot 有効な実機での受理 | 未検証です (署名のダイジェストとチェーンは機械検証済み) |
| 現版インストーラの実機完走とインストール後の起動 | 未検証です |
| インストール側 Tailscale のログイン持続、SSH 鍵ログイン | 未検証です (導入構造と生成内容の機械検証まで) |
| ISO 版の VirtualBox VM での起動 | 未確認です (QEMU での起動は確認済み) |
| パスワード入力式 sudo での通常ビルド | 未検証です (参照イメージは無権限ビルドの産物) |

初めて使う場合は VM (スナップショットを取れる環境) で試すことを
推奨します。対象ディスクを消去するインストールは、検証用環境で
のみ実行してください。

## クイックスタート

### USB メモリへ書き込む

書き込み先デバイスの取り違えに注意してください (対象デバイスの
データは消えます)。

```sh
lsblk
sudo dd if=usb/tiny-ubuntu.img of=/dev/sdX bs=4M status=progress conv=fsync
sync
```

`/dev/sdX` は対象の USB デバイスに置き換えてください。
ISO も同様に `dd` で USB へ書き込めます (UEFI 起動の USB として
使えます)。VM では ISO を CD-ROM として接続して起動してください。

### 起動する

1. USB を挿すか ISO を接続して UEFI 起動します。
2. GRUB メニューで `Tiny Ubuntu (live)` を選びます。
   画面が真っ黒になる端末では `nomodeset` 側の項目を試してください。
3. 自動ログインで Openbox が開き、コンソールが表示されます。
   初回起動時は裏で Chromium の導入が進み、終わると Chromium が
   自動で開きます。

## 起動後の使い方

デスクトップ以外の操作はコンソールから行います。

- ネットワーク (有線): NetworkManager が自動接続します。
  DHCP でアドレス、経路、DNS を取得します。インターフェース名に
  依存しません。インストールしたシステムにも同じ自動接続設定が
  入ります。
- ネットワーク診断: ライブ側とインストール側の両方に
  `ping`、`ip`、`ss`、`dig`、`traceroute`、`tcpdump`、`ethtool`、
  `ifconfig`、`curl`、`wget` などが入っています。アドレス・
  経路・DNS が付かない場合はコンソールで
  `ip addr`、`ip route`、`cat /etc/resolv.conf`、`ping <ゲートウェイ>`、
  `dig <ホスト名>` の順に確認できます。
- ネットワーク (Wi-Fi): コンソールで実行します。

  ```sh
  nmcli dev wifi list
  sudo nmcli dev wifi connect <SSID> password <PASS>
  ```

- Chromium: 初回起動時にバックグラウンドで導入されます。
  導入の実行主体は1つだけです (ロックで排他し、重複要求で窓や
  エラー表示は出ません)。進捗と失敗の記録は
  `/var/log/tiny-firstboot.log` で確認できます。開かない場合は
  ネットワーク接続後にコンソールで次を実行するか、デスクトップの
  Chromium をクリックして再試行してください。

  ```sh
  sudo snap install chromium
  ```

- Tailscale: コンソールで次を実行し、表示される URL を
  Chromium で開いてログインします。起動ごとにログインが
  必要です。

  ```sh
  sudo tailscale up
  ```

- SSH: 公開鍵運用のみです (`PasswordAuthentication no`)。
  コンソールで `~/.ssh/authorized_keys` (mode 600) に自分の
  公開鍵を置いてください。ホスト鍵は起動ごとに再生成されるため
  指紋が毎回変わります。クライアント側で `known_hosts` の警告が
  出たら対象行を削除してください (ライブ起動ごとの再生成です)。
- `apt` はそのまま使えます (`sudo apt-get update` など)。
  ライブ中の変更は再起動で消えます。

### ディスクへのインストール (任意・手動のみ)

自動ではインストールされません。コンソールから明示的に実行した
場合のみ、ネットワーク経由で Ubuntu を内蔵ディスクにインストール
します。対象ディスクのデータはすべて消えます。

**現版インストーラの実機での完走とインストール後の起動は
未検証です。** 実行する場合は検証用環境 (VM のスナップショット
など) で行ってください。確認済みの範囲はインストーラが書き込む
内容と生成ファイルの構造 (機械検証) と、スクラッチ対象での
セグメント実行までです。詳細は `usb/VERIFICATION.md` の
未確認事項を参照してください。

```sh
sudo tiny-install-to-disk /dev/sdX
# インストール先のユーザー名を指定する場合 (任意、既定は live):
sudo tiny-install-to-disk /dev/sdX taro
```

GPT (512 MiB ESP + ext4 root) を作り、署名済み shim / GRUB を
含む最小構成を作成します。インストールされるのは指定した
ユーザー (省略時は `live`) のみで、そのユーザーはパスワードなし
sudo が使え、`sudo` および `netdev` グループに所属し、ホーム
ディレクトリを持ちます。`root` はロックされ、自動ログイン先も
そのユーザーになります。任意のユーザー名を指定した場合も
`live` アカウントが別途残ることはなく、自動ログインや sudo が
`live` に紐付くこともありません。ユーザー名は 32 文字以内で、小文字の英字または
アンダースコアで始まり、小文字・数字・ハイフン・アンダースコア
のみを使えます。`root` や `nobody`、`systemd-*` などのシステム
アカウント名は使えません。不正な名前を指定した場合は、ディスクを
書き換える前に停止します。
インストール中にそのユーザーのパスワード設定を求められます
(Enter を押すと未設定のまま進み、パスワードはロックされた状態で、
初回起動時の自動ログインとパスワードなし sudo からそのまま
使えます。パスワードを設定した場合はコンソールへの
パスワードログインもできます。SSH は下記の通り鍵専用です)。
回線速度により数十分かかることが
あります。実行前の注意事項と詳細は
`usb/config/install-to-disk.sh` を参照してください。

ブートメニューは往復できます。ライブ側のメニューには
インストール済みディスクからブート、USB からブート、CD から
ブート (CD がある場合) と UEFI 設定 (ファームウェア設定画面)
への項目があり、媒体の項目はその媒体が接続されている場合に
だけ表示されます。インストール側のメニューにも USB から
ブート、CD からブート、UEFI 設定への項目が入ります。
デスクトップのメニューからも UEFI 設定画面へ再起動できます。

インストール側にもライブ側と同じ有線自動接続 (DHCP でアドレス・
経路・DNS を取得。インターフェース名に依存しません) と
ネットワーク診断ツール一式 (`ping` を含む) が入り、
ライブ側の `/usr/local/bin` の補助コマンド
(`tiny-install-to-disk` 等) はフルパスなしの名前で使えます
(インストール側にも同じ PATH 設定が入ります)。インストールの最後に
対象ツリーのアンマウントで busy が出ても、同期済みの完了した
インストールとして扱われ、エラーで終了しません (警告が出て
そのまま完了します)。

インストール側にも Tailscale が入ります (ライブ側と同じ公式
apt リポジトリ方式で、ログイン状態は同梱されません)。インストーラは
完了表示を出す前に、インストール先のディスク上で `tailscale`
コマンドと `tailscaled` の実在と有効化を確認し、欠落時は完了にせず
エラーで終了します。なお実機での導入完走とログイン後の同一
ノードとしての接続は未検証です (スクラッチ対象での導入確認と
構造の機械検証まで)。初回起動後に
コンソールで次を実行し、表示される URL を開いてログインして
ください。ログイン状態はインストール側の
`/var/lib/tailscale` に保持されるため、同じマシンとして再起動後も
同じ Tailscale ノードとして接続できます (ライブ側は起動ごとに
ログインが必要です)。

```sh
sudo tailscale up
```

インストール側の SSH も使えます。`openssh-server` と
`ssh.socket` の有効化、インストール時に生成される永続的な
ホスト鍵、鍵専用設定 (`PasswordAuthentication no` 等、ライブ側と
同じ方針) が入ります。パスワードを設定した場合も SSH は
パスワードログインを受け付けません。初回起動後のコンソールで
`~/.ssh/authorized_keys` (mode 600) に自分の公開鍵を置いてください。
ホスト鍵は永続的なので指紋は再起動後も変わりません
(ライブ側は起動ごとに再生成されます)。
実機での SSH 鍵ログインは未検証です (設定の書き込みとホスト鍵・
`sshd` の実在確認の機械検証まで)。

いずれもブート順序 (NVRAM) 自体は変更しません。各媒体の
フォールバック (EFI/BOOT/BOOTX64.EFI) はそのまま残るため、
ISO や USB を選べなくなることはありません。

## イメージの作り方

### USB 版 (通常の作り方: sudo が使える Ubuntu ホスト)

```sh
sudo apt-get install debootstrap squashfs-tools gdisk dosfstools \
  mtools cpio xz-utils zstd python3 wget gnupg \
  shim-signed grub-efi-amd64-signed
cd usb/
./build.sh
./verify.sh
```

パスワード入力式の sudo 環境でもそのまま使えます。`build.sh` は
起動時に一度だけ `sudo -v` で認証をキャッシュします。端末なしで
実行する場合は、先に `sudo -v` しておいてください。
成果物は `tiny-ubuntu.img` (と `tiny-ubuntu.img.sha256`) です。

主な環境変数:

| 変数 | 既定 | 意味 |
|---|---|---|
| `DISTRO` | `resolute` | Ubuntu のスイート |
| `ARCH` | `amd64` | アーキテクチャ (amd64 以外は即エラー終了) |
| `MIRROR` | `http://archive.ubuntu.com/ubuntu` | apt ミラー |
| `WORK` | `.work` | 作業ディレクトリ (rootfs 等) |
| `OUT_IMG` | `tiny-ubuntu.img` | 出力イメージのパス |
| `CACHE_DIR` | (なし) | debootstrap 用パッケージキャッシュ |
| `SHIM_EFI` | (自動検出) | 署名済み shim バイナリのパス |
| `GRUB_SIGNED_EFI` | (自動検出) | 署名済み GRUB バイナリのパス |

パス系の変数の相対値は、スクリプトの場所ではなく呼び出し元の
ディレクトリ基準で解決されます。2回目以降のビルドは
`WORK` の rootfs を再利用します (`PKGS`、`DISTRO`、`ARCH`、
`MIRROR` が変わった場合は自動で作り直します)。

このワークスペースで作り直す場合は、作業データを成果物の外に
置くため次を指定します。

```sh
cd usb/
WORK=../workdata CACHE_DIR=../workdata/debcache ./build.sh
```

`linux-firmware` はイメージに含みます (カーネルメタパッケージの
必須依存のため除外できません)。イメージサイズ約 1.4 GiB の
大きな要因は firmware (約 680 MiB)、Tailscale、Mesa / X.Org、
snapd などです。

### sudo が使えない環境 (無権限ビルド)

root / sudo が無い環境でも、fakechroot + fakeroot にフォール
バックしてビルドできます (参照イメージはこの経路で作成しました)。
必要なホストツールを `.deb` のまま取得して展開し、`PATH` と
`LD_LIBRARY_PATH`、`DEBOOTSTRAP_DIR`、`SHIM_EFI`、
`GRUB_SIGNED_EFI` を展開先に合わせます。所有権の復元など
無権限ビルド特有の回避策の詳細は `docs/KNOWLEDGE.md` の
無権限ビルドの章を参照してください。

### ISO 版

ISO は完成した USB 版イメージから作ります。USB 版の
`tiny-ubuntu.img` が正本で、ISO ビルドはそれを読み専用で使います。

このワークスペースの ISO ビルドと検証には、USB 版ビルドの
作業データ (`workdata/rootfs` のカーネルモジュールツリーなど) が
前提として必要です。スクリプトは既定で `~/tiny-ubuntu`
(`TINY_SRC` で変更可) を起点にします。したがって `usb/` と
`iso/` だけを別の場所へコピーした環境や、クリーンな第三者環境での
ISO 再ビルドは未確認です。再利用する場合はこのワークスペースの
配置のまま、USB 版ビルド後に ISO 版を実行してください。

ISO ビルドに使う xorriso、mtools、dosfstools、cpio はこの
リポジトリには同梱していません。ホストに入れてください
(詳細は `iso/tools/README.md` と `NOTICE` 第3項)。

```sh
sudo apt-get install xorriso mtools dosfstools cpio sgdisk zstd
cd iso/
./build-iso.sh
./verify-iso.sh
```

成果物は `tiny-ubuntu.iso` (と `tiny-ubuntu.iso.sha256`) です。
中間作業は `../workdata/iso-work/` に出ます。ISO の構成は
UEFI only (El Torito の FAT イメージ) で、GPT の EF00
パーティションと対応付けています。USB へ `dd` で書き込んだ場合も
UEFI 起動できます。BIOS 起動は提供しません。

## 検証

ブートせずに機械検証ができます。件数は本書執筆時点 (現版 sha) の
記録で、実際に実行した結果が常に正本です。

```sh
cd usb/ && ./verify.sh        # USB 版: 182 件
cd iso/ && ./verify-iso.sh    # ISO 版: 102 件
```

機械検証は「イメージの構造と内容が設計どおりか」を確かめる
もので、実機で起動できることや Secure Boot で受理されることは
証明しません。その区別は前章と `usb/VERIFICATION.md` を
参照してください。

`verify.sh` は GPT と FAT の整合、EFI バイナリの署名
(Authenticode ダイジェストの再計算と、固定したアンカーへの
チェーン検証)、ESP と initrd と squashfs の内容が `config/` と
一致すること、カーネル設定と initrd モジュールの整合、所有権と
モード、systemd リンクの解決、SSH ホスト鍵や秘密情報の混入が
無いこと、sha256 側ファイルの一致を検査します。実行する
ディレクトリに依存せず、必須ツールの欠落も FAIL として
終了コードに反映します。

通常の Ubuntu ホストでは次で足ります。

```sh
sudo apt-get install gdisk mtools file coreutils python3 \
  squashfs-tools gzip cpio diffutils openssl dosfstools
```

ISO が存在して ISO 検査が走る場合は、さらに `xorriso` が
必要です (無い場合は FAIL になります)。このワークスペースの
作業データにある展開済みツールを使う場合は、例として次を
`PATH` の先頭に置いてください。

```sh
export PATH="$PWD/workdata/hosttools/usr/bin:$PWD/workdata/hosttools/usr/sbin:$PATH"
```

検証範囲の詳細と未確認事項は `usb/VERIFICATION.md` にあります。

## フォルダ構成

```text
tiny-ubuntu/                  ワークスペース直下
  README.md                   このマニュアル
  LICENSE                     本体とドキュメントのライセンス
  NOTICE                      第三者ライセンスと権利表示のまとめ
  usb/                        USB 版の成果物とビルド一式
    tiny-ubuntu.img           USB 用イメージ (成果物)
    build.sh / verify.sh      作成と機械検証
    config/                   起動設定とカスタマイズ一式
    PACKAGES.txt              収録パッケージ一覧
    VERIFICATION.md           検証範囲と未確認事項
  iso/                        ISO 版の成果物とビルド一式
    tiny-ubuntu.iso           ISO イメージ (成果物)
    build-iso.sh / verify-iso.sh
    config/                   ISO 用 init と GRUB 設定
    tools/                    ローカル展開ツールの置場 (バイナリは同梱しない。tools/README.md 参照)
  docs/
    KNOWLEDGE.md              蓄積した知見 (不具合と対策の記録)
  records/                    作業記録 (wip と done の履歴、レビュー)
  workdata/                   作業データ (配布対象外)
    rootfs/ debcache/ 等      再ビルド用のキャッシュと抽出物
    logs/                     ビルドと検証のログ
    backups/                  旧成果物の退避
    boot-evidence/            起動テストの証拠
    iso-work/                 ISO ビルドの中間作業
```

配布する場合は、成果物とビルド一式 (`usb/`、`iso/`) を渡して
ください。`workdata/` は大きく再生成可能な作業データのため
含めないでください。`records/` は作業記録で、配布には不要です。
`iso/tools/` のバイナリと `*.img` / `*.iso` 成果物自体も
`.gitignore` で除外しています。イメージを別途配布する場合は
`LICENSE` と `NOTICE` も添付してください (条件は `NOTICE`
第6項と第7項)。

## セキュリティ上の注意

- ライブユーザーにはパスワードなし sudo が付いています。
  物理コンソールに触れる人は root 権限を得られます。信頼できる
  場所でのみ使ってください。
- パスワードなし sudo のため、ライブユーザーとして実行される
  コード (悪性ページや悪性スクリプト) は、そのまま root 昇格に
  直結します。信頼できないネットワークや未知のプログラムの
  実行には使わないでください。
- イメージ自体には認証情報も SSH ホスト鍵も Tailscale の
  ログイン状態も含まれません。各起動で生成・ログインする設計です。

## 既知の制限と未確認事項

概要は「検証範囲の概要」の表が正本です。要点だけを繰り返します。

- VM (QEMU + OVMF / VirtualBox VM) では起動、有線 DHCP、DNS、
  Chromium 起動、Tailscale 接続まで確認しています
  (2026-12-15 時点の動作検証で、起動経路を共通とする版まで)。
  現版 sha 単体での再起動は未確認です。
- 実機でのライブ起動、Secure Boot 有効な実機での受理、
  現版インストーラの実機完走とインストール後の起動、
  インストール側 Tailscale のログイン持続と SSH 鍵ログインは
  いずれも未検証です。
- BIOS 起動は非提供です。
- `tiny-install-to-disk` は対象ディスクを消去します。検証用
  環境でのみ実行してください。
- パスワード式 sudo での通常ビルド (sudo 経路) は未検証です
  (参照イメージは無権限経路の産物です)。
- クリーンな第三者環境での ISO 再ビルドは未確認です
  (ISO ビルドの前提を参照してください)。
- 詳細は `usb/VERIFICATION.md` の未確認事項を参照してください。
  原因と対策の記録は `docs/KNOWLEDGE.md` にあります。

## ライセンスと権利表示

- 本体スクリプトと設定: MIT License
- ドキュメント: CC BY 4.0
- 正式な文面: `LICENSE`
- 第三者構成要素 (Ubuntu パッケージ、署名済み shim / GRUB、
  カーネル、ファームウェア、フォント、Tailscale、ツール類)
  のライセンス、再配布時の表示、ソースの入手先:
  `NOTICE`
- ISO ビルド用ツールの取得方法 (バイナリは同梱しません):
  `iso/tools/README.md`

イメージ自体は多数の第三者パッケージを含む複合成果物です。
各パッケージの著作権表示はイメージ内の
`/usr/share/doc/<パッケージ名>/copyright` が正本で、収録
パッケージと版数の一覧は `usb/PACKAGES.txt` です。Tailscale
バイナリの再配布条件は未確認です (`NOTICE` 第7項)。

## 関連ドキュメント

- ライセンス: `LICENSE`、権利表示: `NOTICE`
- ISO ツールの取得方法: `iso/tools/README.md`
- 検証範囲と未確認事項: `usb/VERIFICATION.md`
- 蓄積した知見: `docs/KNOWLEDGE.md`
- 作業記録: `records/`
- ISO 内の説明: ISO イメージ内 `/README-ISO.txt`
