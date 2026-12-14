const receivePage = new URL("./?receive", self.registration.scope).href;

self.addEventListener("push", (event) => {
  let title = "Incoming files";
  let body = "Tap here to receive";
  try {
    const message = event.data?.json();
    if (typeof message?.notification?.title === "string") title = message.notification.title;
    if (typeof message?.notification?.body === "string") body = message.notification.body;
  } catch {
    // Older browsers still need a visible notification for every delivered push.
  }
  event.waitUntil(self.registration.showNotification(title, {
    body,
    icon: new URL("./portal-icon.png", self.registration.scope).href,
  }));
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  event.waitUntil(clients.openWindow(receivePage));
});
