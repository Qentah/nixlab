// Masque uniquement les notifications « 💾 Learned: … » envoyées au canal.
// L'apprentissage autonome (Skill Workshop) reste actif : seul le message
// Telegram est annulé via le hook message_sending.
export default {
  id: "workshop-notice-mute",
  name: "Workshop Notice Mute",
  description: "Masque les notifications « 💾 Learned: … » sans désactiver l'apprentissage autonome.",
  register(api) {
    api.on("message_sending", (event) => {
      const text = typeof event?.content === "string" ? event.content : "";
      if (text.startsWith("💾 Learned:")) {
        return { cancel: true, cancelReason: "workshop-notice-muted" };
      }
    });
  },
};
