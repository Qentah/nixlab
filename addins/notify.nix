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
in
{
  # Cible des directives OnFailure= des unités critiques (restic, kdrive-sync,
  # openclaw) : prévient sur Telegram en nommant l'unité en échec.
  systemd.services."telegram-failure@" = {
    description = "Notification Telegram d'échec de %i";
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = constants.telegramEnvFile;
      ExecStart = "${telegramSend} \"⚠️ ${constants.hostname} : l'unité %i est en échec. Vérifie : journalctl -u %i -n 40\"";
    };
  };

  # Rappel mensuel : mettre à jour le flake puis rebuild.
  systemd.services.nixlab-update-reminder = {
    description = "Rappel mensuel de mise à jour de nixlab";
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = constants.telegramEnvFile;
      ExecStart = "${telegramSend} \"🔔 ${constants.hostname} : rappel mensuel — mettre à jour le flake (cd /home/admin/nixlab && nix flake update) puis bash scripts/rebuild.sh\"";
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
