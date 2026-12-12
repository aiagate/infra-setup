# infra-setup

Proxmox VE ホスト上で Ubuntu Server の VM を作り、初回起動だけで SSH 接続や開発環境の準備を済ませます。ホスト側は Bash と Proxmox の標準コマンド、ゲスト側は Cloud-init を使います。対象は Proxmox VE 9 系と Ubuntu Server 26.04 LTS（amd64）です。[Ubuntu のリリース表](https://ubuntu.com/about/release-cycle)・[公式 Cloud Image](https://cloud-images.ubuntu.com/releases/26.04/release/)

| 段階 | 実行場所 | 処理 |
| --- | --- | --- |
| テンプレート作成 | Proxmox ホスト | 公式イメージの取得・SHA-256 照合、ディスク取り込み、Cloud-init ドライブの設定、テンプレート変換の開始 |
| VM 作成 | 同じホスト | フルクローン、VM ごとのリソース・ネットワーク・公開鍵の設定、起動 |
| 初回セットアップ | Ubuntu ゲスト | 共通パッケージ、Guest Agent、追加 apt パッケージ、選択した VM の開発ツールの導入 |

## ホストと設定の準備

対象ノードにリポジトリを配置し、以降のホスト側コマンドはそのルートで root として実行します。標準の qm・pvesm などが使える環境、Ubuntu 公式サイトへの HTTPS 接続、イメージキャッシュの空き領域を用意します。ゲストからも DNS、Ubuntu の apt リポジトリ、開発ツールを利用する場合はツール配布元への接続が必要です。

1. VM ディスク用のストレージとネットワークブリッジを確認します。共通設定と VM ごとの設定ファイルを保存するファイルストレージでは、Datacenter → Storage から **Snippets** を有効にします。クラスタで VM を移動する場合は移行先からも同じスニペットが参照できるようにします。
2. サンプルを環境用のディレクトリにコピーします。実運用の設定を Git 管理する場合、このディレクトリをコミットします。試用だけならコピー先として Git 管理外の `.local` も使えます。
3. 設定ファイルは **root の Bash で読み込まれます**。管理者が内容と書き込み権限を管理してください。SSH 秘密鍵は接続元に置き、ホストにはゲストに登録する公開鍵を用意します。

```bash
cp -R providers/proxmox/examples production
```

`production/site.conf` にテンプレート ID・名前、ストレージ、ブリッジ、既定の CPU・メモリ、キャッシュ先と Snippets ストレージを指定します。実行するホストはコマンドを起動したノードです。

VM は `production/machines/<VMID>.conf` に1台ずつ定義します。設定例の 101.conf は、2 コア・4 GiB・32 GiB の開発 VM に tmux を追加します。VM 名は重複可能です。一台を選ぶときは数値 ID を使います。

| マシンごとの設定 | 意味 |
| --- | --- |
| VM_NAME、CI_USER、SSH_PUBLIC_KEY_FILE | ホスト名、初回ログインユーザー、ホスト上の公開鍵ファイル |
| CORES、MEMORY_MIB、DISK_SIZE_GIB | CPU コア数、メモリ MiB、起動ディスクの最終容量 GiB。ディスクはテンプレート以上の容量を指定 |
| IP_CONFIG、DNS_SERVERS | DHCP は `ip=dhcp`。固定 IPv4 の例は `ip=192.0.2.20/24,gw=192.0.2.1`。DNS は空白区切りで指定 |
| DEVELOPMENT、EXTRA_PACKAGES | 開発ツール一式を導入する場合は `true`、共通設定のみなら `false`。追加パッケージの例は `EXTRA_PACKAGES=(tmux ripgrep)` |

## テンプレートを作る

```bash
providers/proxmox/create-template.sh production/site.conf
```

公式の SHA256SUMS と一致するイメージを使用し、取り込み後もキャッシュを保持します。対象テンプレートが既に存在する場合はスキップします。変換の開始後、**Proxmox のタスク画面で終了状態が OK になってから** VM を作成してください。テンプレートを新しい OS イメージで作り直すときは別のテンプレート ID を指定します。

## VM を作る

次のどちらかを実行します。1 行目は一括作成、2 行目は ID 101 だけの作成です。

```bash
providers/proxmox/create-vms.sh production/site.conf production/machines
providers/proxmox/create-vms.sh production/site.conf production/machines 101
```

一致する既存 VM はスキップし、一括作成では次の定義に進みます。クローン後に設定が失敗すると VM が残る場合があります。同じ ID の再実行もスキップ対象になるため、ノードのタスクログと `qm config 101` を確認し、手動で復旧してください。スクリプトは新規 VM を起動した時点で終了します。

## 初回起動を確認する

Cloud-init が en_US.UTF-8、Asia/Tokyo、US キーボードを設定し、apt 更新と共通パッケージ・QEMU Guest Agent の導入を行います。開発用 VM には uv・fnm・ghq の初回導入時点の最新版、apt の gh、SHA-256 を照合した chezmoi 2.75.0 を導入します。新しい対話 Bash セッションでは fnm が有効になり、ディレクトリ移動時の Node.js バージョン切り替えを利用できます。

DHCP を使った場合は、DHCP リース一覧か Guest Agent 起動後の Proxmox 画面で IP を確認します。指定したユーザーと公開鍵に対応する秘密鍵でゲストに SSH 接続し、以下を実行します。

```bash
sudo cloud-init status --wait --long
systemctl is-active qemu-guest-agent
```

完了の目安は Cloud-init が `done`、Guest Agent が `active` です。開発用 VM では `uv --version`、`fnm --version`、`ghq --version`、`gh --version`、`chezmoi --version` も確認できます。失敗時はゲストの `/var/log/cloud-init-output.log` を参照してください。

個人設定を配布する場合は、開発ユーザーとして Git の認証を済ませ、`chezmoi init <リポジトリURL>`、`chezmoi diff` の順に確認し、配布元の手順で適用します。秘密鍵やトークンは Cloud-init に含めません。

## 共通設定の変更と拡張

全 VM のパッケージや開発ツールの処理は `cloud-init/ubuntu/vendor.yaml` にあります。変更を対象ホストに取得した後、共通設定だけを公開するには次を実行します。

```bash
providers/proxmox/publish-cloud-init.sh production/site.conf
```

テンプレート作成・VM 作成時にも共通設定を公開します。同じ Snippets ストレージを使う各テンプレートは同じファイルを参照します。変更した共通設定は、新たに Cloud-init データを生成して初回起動する VM に使われます。稼働中 VM のユーザー・鍵・パッケージやハードウェアの変更は個別に行います。

別の仮想化基盤に対応する場合は `providers/` にその基盤の作成処理を追加し、別の OS に対応する場合は `cloud-init/` に OS 用の初期設定を追加します。[Proxmox の Cloud-init 手順](https://github.com/proxmox/pve-docs/blob/master/qm-cloud-init.adoc)・[Cloud-init モジュール](https://docs.cloud-init.io/en/latest/reference/modules.html)
