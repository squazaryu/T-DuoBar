# T-DuoBar 1.17.0 · build 46

- **Face Unlock on the lock screen.** Record your face once in **Settings → Face Unlock**, save your Mac password and turn the lock-screen button on. While the screen is locked, a Face ID tab waits below the notch; the camera stays off until you tap it or press ⌥⌘U (the shortcut can be changed on the page). A matched face makes T-DuoBar type the saved password into the login window. Matching uses SFace embeddings, a Vision feature print, nod geometry and a natural blink check; the thresholds are listed on the page.
- **Face Lab-styled settings window.** Twilight backdrop, capsule tabs and rounded cards, with Face Unlock, General, Notifications and Updates on one tab bar.
- **Encrypted storage.** The face sample and the password are sealed with AES-GCM using keys in the login Keychain (`com.mikeli.duobar.unlock`); the sample is restored at every launch, so it does not need to be recorded again.
- **Permission checklist** on the page — sample, password, camera, Accessibility and optional Input Monitoring — with a button to request each one.

**Requirements changed:** macOS 14 Sonoma or later, Apple Silicon only (arm64). MediaPipe 1.4.0, which builds the face landmark mesh, ships as an arm64 binary only.

Experimental build with an ad-hoc signature; available through the existing Homebrew tap and DMG.

---

# T-DuoBar 1.17.0 · сборка 46

- **Разблокировка по лицу на экране входа.** Запишите лицо один раз в **Настройки → Разблокировка**, сохраните пароль Mac и включите кнопку на экране блокировки. Пока экран заблокирован, под чёлкой ждёт вкладка Face ID; камера включается только после нажатия на неё или на ⌥⌘U (сочетание меняется на странице). При совпадении T-DuoBar вводит сохранённый пароль в окно входа. Сравнение идёт по эмбеддингам SFace, Vision-отпечатку, геометрии кивка и естественному морганию; пороги указаны на странице.
- **Окно настроек в оформлении Face Lab.** Сумеречный фон, капсульные вкладки и скруглённые карточки: «Разблокировка», «Общие», «Уведомления» и «Обновления» на одной панели.
- **Шифрованное хранилище.** Образец лица и пароль запечатаны AES-GCM ключами из связки ключей (`com.mikeli.duobar.unlock`); образец восстанавливается при каждом запуске, перезаписывать его не нужно.
- **Чек-лист доступов** на странице — образец, пароль, камера, «Универсальный доступ» и необязательный «Мониторинг ввода» — с кнопкой запроса для каждого.

**Требования изменились:** macOS 14 Sonoma или новее, только Apple Silicon (arm64). MediaPipe 1.4.0, строящий сетку лица, поставляется только для arm64.

Экспериментальная сборка с ad-hoc подписью; доступна через существующий Homebrew tap и DMG.
