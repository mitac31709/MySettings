# NDL ログイン中継（ndl-login-relay）

ndl-mcp（Cloudflare Workers の MCP サーバー、https://github.com/mitac31709/ndl-mcp）のために、NDL デジタルコレクションへのログインだけを gmktek から送るサービスです。

## なぜ要るのか

NDL の Bot 対策（AWS WAF）は、データセンターの IP（Cloudflare Workers）から送った次の 2 つの要求に、ブラウザでの確認（チャレンジ）を求めます。家の回線（gmktek）から送ると求めません（2026-12-15 に確認）。

- `POST https://dl.ndl.go.jp/api/auth/sso/login`（ログイン）
- `POST https://dl.ndl.go.jp/api/mfa/verify`（メールで届く 6 けたのコードの確認）

トークン、ページ画像、全文検索などのほかの要求は、Workers からでもチャレンジされません。また、家の回線でログインして得たセッションの Cookie は、Workers から使っても有効でした（IP に結び付けられていない）。そこで、この 2 つだけを gmktek から送ります。

## 仕組み

1. Workers の `ndl_login_start` と `ndl_login_verify` が、中継の `POST /v1/login` と `POST /v1/verify` を呼びます。手元にある Cookie（「ログインしたままにする」の Cookie など）も一緒に送ります。
2. 要求には、HMAC-SHA256 の署名とタイムスタンプを付けます。署名の対象は `v1\n<時刻>\n<メソッド>\n<パス>\n<本文の SHA-256>` です。中継は、署名が合わないもの、60 秒より古いもの、同じ署名の使い回しを断ります。
3. 中継は、agenix から読んだ NDL の利用者 ID とパスワードを付けて、NDL に送ります。ID とパスワードは中継の外に出ません。
4. 中継が返すのは、NDL が付けた Set-Cookie、NDL の HTTP ステータス、コードを送ったかどうか、個人送信を使えるかの判定に要る項目（登録の種類、国、PERSEND の属性、制限）だけです。名前やメールアドレスは返しません。
5. Workers は、受け取った Cookie を今までどおり暗号化して KV に入れます。そのあとの要求は、Workers から NDL へ直接送ります。

## 守りと記録

- 中継が NDL に送るのは、上の 2 つの URL だけです。ほかの URL には送りません。
- 1 日（日本時間）の上限は、ログイン 5 回、コード確認 10 回です。数は `/var/lib/ndl-login-relay/usage.json` に残るので、再起動しても戻りません。
- 記録は journald に残ります（`journalctl -u ndl-login-relay`）。残すのは、時刻、パス、結果、NDL のステータスだけです。本文、Cookie、コード、ID、パスワードは残しません。
- サービスは `127.0.0.1:9130` だけで待ち受けます。DynamicUser で動き、秘密は systemd の LoadCredential で渡します。
- 外への公開は、Tailscale Funnel で手で行います（下の手順 4）。この設定では、ポートも Funnel も開けません。
- 3 つの .age ファイルがそろうまで、この設定は何もしません。なので、先に rebuild しても壊れません。

## 秘密（agenix）

| ファイル | 中身 |
| --- | --- |
| `servers/secrets/ndl-relay-user-id.age` | NDL の利用者 ID |
| `servers/secrets/ndl-relay-password.age` | NDL のパスワード |
| `servers/secrets/ndl-relay-hmac-key.age` | Workers との共通の秘密（`openssl rand -hex 32` の 64 文字） |

暗号化には公開鍵（`master-pubkey.txt`）だけを使うので、秘密鍵は要りません。gmktek には `age` が入っています。

## 手順

1. gmktek でブランチを取り込み、3 つの .age ファイルを作ります。値は画面にも履歴にも残しません。

   ```bash
   cd ~/MySettings && git fetch origin && git switch feat/ndl-login-relay
   cd servers/secrets
   read -rp 'NDL 利用者 ID: ' v; printf '%s' "$v" | age -R master-pubkey.txt -o ndl-relay-user-id.age; unset v
   read -rsp 'NDL パスワード: ' v; echo; printf '%s' "$v" | age -R master-pubkey.txt -o ndl-relay-password.age; unset v
   key=$(openssl rand -hex 32); printf '%s' "$key" | age -R master-pubkey.txt -o ndl-relay-hmac-key.age
   git add ndl-relay-*.age && git commit -m "Add NDL login relay secrets" && git push
   ```

   `$key` は、手順 5 で Workers にも入れます。このシェルを閉じる前に済ませるか、安全な方法で渡します。

2. PR をマージします。
3. gmktek で取り込み、rebuild します。

   ```bash
   cd ~/MySettings && git switch main && git pull
   sudo nixos-rebuild switch --flake ~/MySettings/servers#gmktek
   systemctl status ndl-login-relay
   curl -s http://127.0.0.1:9130/healthz   # {"ok":true}
   ```

4. Funnel で公開します。443 番は SoftEther が使っていて、8443〜8445 番は今の Serve が使っているので、10000 番にします。

   ```bash
   sudo tailscale funnel --bg --https=10000 http://127.0.0.1:9130
   tailscale funnel status
   ```

   tailnet の設定で Funnel が許されていないと、有効にするための URL が表示されます。その URL を開いて許可します。

5. Workers に中継の URL と共通の秘密を入れます（ndl-mcp のフォルダで実行します）。

   ```bash
   npx wrangler secret put NDL_LOGIN_RELAY_URL   # https://gmktek.tail60de67.ts.net:10000
   printf '%s' "$key" | npx wrangler secret put NDL_LOGIN_RELAY_KEY
   ```

6. ndl-mcp の PR をマージして、`npx wrangler deploy` でデプロイします。
7. Gemini で「NDL にログインして」と頼み、届いたコードを伝えます。`journalctl -u ndl-login-relay -f` で、`"result":"ok"` が 2 行出ることを確かめます。
8. うまく動いたら、Workers から NDL の資格情報を消します。

   ```bash
   npx wrangler secret delete NDL_PASSWORD
   npx wrangler secret delete NDL_USER_ID
   ```

## 止めるとき

- 公開だけ止めるときは、`sudo tailscale funnel --https=10000 off` を実行します。
- 中継をなくすときは、3 つの .age ファイルを消すか、`modules/gmktek/default.nix` の `./ndl-login-relay` を外して rebuild します。

## テスト

```bash
node --test servers/modules/gmktek/ndl-login-relay/relay.test.mjs
```
