# Portal Web Push

По умолчанию отправка и регистрация веб-уведомлений отключены. Для самостоятельной настройки размести эти файлы на своём HTTPS-сайте, затем передай один и тот же HTTPS URL каталога с завершающим `/` в переменной `PORTAL_WEB_PUSH_SETUP_URL` при сборке Mac и через одноимённый User-Defined Build Setting в Xcode для iOS. Никаких URL, ключей или аккаунтов автора не требуется.

Publish the contents of this directory at a stable HTTPS URL. The service worker belongs next to the page.

On a paired Mac, choose **Set Up iPhone Notifications** and scan the QR code. On iPhone, you can also use **Set Up Notifications** in the Portals menu. Add the page to the Home Screen and open its icon. If needed, allow notifications. The web app then opens Portal and connects the subscription to the paired Mac over the local network.

The Mac sends Web Push through Apple. Tapping an alert opens the receive page, which tries to launch Portal. **Open Portal** appears after one second as a fallback. Portal receives the files directly once both devices reconnect.
