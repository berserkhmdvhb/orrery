# Alerts on Telegram

Alertmanager sends the lab's alerts to Telegram, through a bot made for this alone. The settings are in `gitops/values/monitoring.yaml`.

| Level | Sent |
|---|---|
| `critical` | at once; again every 12 hours while it lasts; the end within 5 minutes |
| `warning` | 30 minutes after the first one, all together; then at most once a day, ended ones included. When all have ended and that was said, a new one starts over |
| `info`, `Watchdog`, `InfoInhibitor`, no level | never |

A message holds `FIRING` or `ENDED`, the alert's name, the namespace and the runbook's link. Nothing else. It names at most 12 firing and 6 ended
alerts; with more, a line such as `FIRING, more: 60 in all` follows, and Alertmanager's page has them all ([uis](uis.md)).

The token and the chat's number come from OpenBao (`platform/monitoring/telegram-bot-token` and `-chat-id`) into the Secret
`alertmanager-telegram`. They start in `~/.config/orrery/telegram.env`, and a rebuild takes them from there again. Without them
Alertmanager runs and nothing is sent. Then the ExternalSecret is not ready: `ExternalSecretNotReady` and
`AlertmanagerFailedToSendAlerts` show in the UI.

Alertmanager itself may reach the cluster's DNS and `api.telegram.org`, nothing else (`alertmanager-egress`, a CiliumNetworkPolicy).

## Make the bot (owner, once)

1. In Telegram open `@BotFather`, send `/newbot` and answer the two questions. *Expected:* a message with the new bot's token.
   Use a new bot: never one that another program uses.
2. Open the new bot's chat and press **Start**. *Expected:* your `/start` in the chat. A bot cannot write to you before that.
3. Make the file, then open it in an editor and add the line `TELEGRAM_BOT_TOKEN=` followed by the token:

```
mkdir -p "$HOME/.config/orrery"
(umask 077 && touch "$HOME/.config/orrery/telegram.env")
nano "$HOME/.config/orrery/telegram.env"
```

*Expected:* the file, mode 600, with that one line.

4. Find the chat's number. The token goes from the file to `curl` by a pipe: it is not shown and is on no command line.

```
sed -n 's|^TELEGRAM_BOT_TOKEN=\(.*\)$|url = "https://api.telegram.org/bot\1/getUpdates"|p' \
  "$HOME/.config/orrery/telegram.env" | curl -sS -K - |
  jq -r '.description // empty, .result[].message.chat.id' | sort -u
```

*Expected:* one number. Nothing: send the bot another message and run it again. `Unauthorized` or `Not Found`: the token in the file is wrong.

5. Add the line `TELEGRAM_CHAT_ID=` followed by that number to the same file. The number names your chat: keep it out of every
   other file.

## Turn it on

With the lab running and `main` pulled:

```
make gitops-up
```

*Expected, among its lines:* `platform/monitoring/telegram-bot-token: taken from the file`, the same for `telegram-chat-id`, and
`every Application is Synced and Healthy`.

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n monitoring get externalsecret alertmanager-telegram
```

*Expected:* `SecretSynced`, `True`. Alertmanager reads the files about a minute later, without a restart.

## Test it

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n monitoring exec alertmanager-monitoring-kube-prometheus-alertmanager-0 -c alertmanager -- \
  amtool --alertmanager.url=http://127.0.0.1:9093 alert add alertname=TelegramTest severity=critical namespace=monitoring
```

*Expected:* no output; within a minute the bot writes `FIRING TelegramTest in monitoring`, and 5 to 10 minutes later
`ENDED TelegramTest in monitoring`. No message: [troubleshooting](troubleshooting.md#no-alert-message-comes-on-telegram).

## Change the token

1. In `@BotFather` send `/revoke` and pick the bot. *Expected:* a new token; the old one stops working.
2. Put it in `telegram.env` with the editor, then into OpenBao, typed twice and not shown, and have the Secret read now:

```
scripts/openbao.sh put platform/monitoring/telegram-bot-token
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n monitoring annotate externalsecret alertmanager-telegram force-sync=token --overwrite
```

*Expected:* it asks before it replaces, then `wrote platform/monitoring/telegram-bot-token, version 2` (or higher) and
`externalsecret.external-secrets.io/alertmanager-telegram annotated`. After about a minute, [test it](#test-it).

## Turn it off

1. In `@BotFather` send `/revoke` for the bot, so nothing can be sent with the old token. *Expected:* a new token; do not store it.
2. Remove the file and the Secret:

```
rm "$HOME/.config/orrery/telegram.env"
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n monitoring delete secret alertmanager-telegram
```

*Expected:* `secret "alertmanager-telegram" deleted`. OpenBao still holds the dead token, so within an hour the Secret is made
again and every send fails; `AlertmanagerFailedToSendAlerts` shows in the UI. A rebuild brings neither back.

To turn it on again, make the file again (above) and write both values with `scripts/openbao.sh put`.
