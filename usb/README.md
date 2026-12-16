# Tiny Ubuntu (USB 版)

このフォルダは USB 版イメージの成果物とビルド一式です。
手順と使い方の正本はワークスペース直下の `../README.md` です。
このファイルには手順を重複して書きません (二重に書くと
食い違うためです)。現在の検証範囲と未確認事項の正本は
`VERIFICATION.md`、不具合の原因と対策は `../docs/KNOWLEDGE.md`
にあります。検証の区切りは VM 検証で、実機起動・実機への
インストールと Secure Boot の実機受理は未検証です。

このフォルダの内容:

- `tiny-ubuntu.img` — USB 用ライブイメージ (成果物)
- `tiny-ubuntu.img.sha256` — 上記イメージの sha256 側ファイル
- `build.sh` — イメージ作成スクリプト
- `verify.sh` — 機械検証スクリプト
- `config/` — 起動設定とカスタマイズ一式
- `PACKAGES.txt` — 収録パッケージ一覧
- `VERIFICATION.md` — 検証範囲と未確認事項

イメージの sha256 とサイズは `VERIFICATION.md` にあります
(ここに写すと古くなるためです)。作業データはこのフォルダの外
(`../workdata/`) に置きます。配布する場合は `workdata/` を
含めないでください。

ライセンスは `../LICENSE`、第三者構成要素の権利表示は
`../NOTICE` を参照してください。ISO 版は `../iso/` にあります。
