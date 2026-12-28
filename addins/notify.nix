{ pkgs, ... }:

let
  constants = import ../constants.nix;

  # Envoi d'un message Telegram (texte passé en argument). Le jeton et le
  # chat_id sont fournis par EnvironmentFile (secret hors store).
  telegramSend = pkgs.writeShellScript "nixlab-telegram-send" ''
    set -euo pipefail
    token="''${TELEGRAM_BOT_TOKEN:-}"
    chat="''${TELEGRAM_ALLOWED_USER_ID:-}"
    [ -n "$token" ] && [ -n "$chat" ] || {
      echo "telegram-send: TELEGRAM_BOT_TOKEN ou TELEGRAM_ALLOWED_USER_ID manquant" >&2
      exit 1
    }
    [ "$#" -gt 0 ] || exit 0
    ${pkgs.curl}/bin/curl -fsS --max-time 15 -X POST \
      "https://api.telegram.org/bot''${token}/sendMessage" \
      --data-urlencode "chat_id=''${chat}" \
      --data-urlencode "text=$*" >/dev/null
  '';

  # Envoi d'un mail via l'API Zoho Mail (OAuth refresh token). Sert de dernier
  # recours quand Telegram est indisponible. Variables : ZOHO_CLIENT_ID,
  # ZOHO_CLIENT_SECRET, ZOHO_REFRESH_TOKEN, ZOHO_DC, ZOHO_FROM.
  mailSend = pkgs.writeShellScript "nixlab-mail-send" ''
    set -euo pipefail
    subject="''${1:-Alerte ${constants.hostname}}"
    body="''${2:-}"
    for v in ZOHO_CLIENT_ID ZOHO_CLIENT_SECRET ZOHO_REFRESH_TOKEN ZOHO_FROM; do
      [ -n "''${!v:-}" ] || { echo "mail-send: $v manquant" >&2; exit 1; }
    done
    dc="''${ZOHO_DC:-com}"
    tok=$(${pkgs.curl}/bin/curl -fsS --max-time 20 -X POST \
      "https://accounts.zoho.''${dc}/oauth/v2/token" \
      --data-urlencode "grant_type=refresh_token" \
      --data-urlencode "client_id=''${ZOHO_CLIENT_ID}" \
      --data-urlencode "client_secret=''${ZOHO_CLIENT_SECRET}" \
      --data-urlencode "refresh_token=''${ZOHO_REFRESH_TOKEN}" \
      | ${pkgs.jq}/bin/jq -r '.access_token // empty')
    [ -n "$tok" ] || { echo "mail-send: échec du refresh token Zoho" >&2; exit 1; }
    acct=$(${pkgs.curl}/bin/curl -fsS --max-time 20 \
      -H "Authorization: Zoho-oauthtoken $tok" \
      "https://mail.zoho.''${dc}/api/accounts" \
      | ${pkgs.jq}/bin/jq -r '.data[0].accountId // .data[0].zuid // empty')
    [ -n "$acct" ] || { echo "mail-send: compte Zoho introuvable" >&2; exit 1; }
    payload=$(${pkgs.jq}/bin/jq -n --arg from "$ZOHO_FROM" --arg to "$ZOHO_FROM" \
      --arg subject "$subject" --arg content "$body" \
      '{fromAddress:$from,toAddress:$to,subject:$subject,content:$content,mailFormat:"plaintext"}')
    ${pkgs.curl}/bin/curl -fsS --max-time 20 -X POST \
      -H "Authorization: Zoho-oauthtoken $tok" \
      -H "Content-Type: application/json" \
      "https://mail.zoho.''${dc}/api/accounts/$acct/messages" \
      --data-binary "$payload" >/dev/null
  '';

  # Alerte : Telegram d'abord, repli sur le mail si l'envoi échoue.
  alertSend = pkgs.writeShellScript "nixlab-alert-send" ''
    set -uo pipefail
    msg="''${1:-}"
    [ -n "$msg" ] || exit 0
    if ${telegramSend} "$msg" 2>/dev/null; then
      exit 0
    fi
    echo "alert-send: Telegram injoignable, repli sur le mail" >&2
    exec ${mailSend} "⚠️ ${constants.hostname} : alerte" "$msg"
  '';
in
{
  # Cible des directives OnFailure= des unités critiques (restic, kdrive-sync,
  # openclaw) : prévient sur Telegram en nommant l'unité en échec.
  systemd.services."telegram-failure@" = {
    description = "Notification Telegram d'échec de %i";
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = [ constants.telegramEnvFile constants.zohoEnvFile ];
      ExecStart = "${alertSend} \"⚠️ ${constants.hostname} : l'unité %i est en échec. Vérifie : journalctl -u %i -n 40\"";
    };
  };

  # Rappel mensuel : mettre à jour le flake puis rebuild.
  systemd.services.nixlab-update-reminder = {
    description = "Rappel mensuel de mise à jour de nixlab";
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = [ constants.telegramEnvFile constants.zohoEnvFile ];
      ExecStart = "${alertSend} \"🔔 ${constants.hostname} : rappel mensuel — mettre à jour le flake (cd /home/admin/nixlab && nix flake update) puis bash scripts/rebuild.sh\"";
    };
  };
  systemd.timers.nixlab-update-reminder = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "monthly";
      Persistent = true;
    };
  };
}
