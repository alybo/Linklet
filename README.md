# Linklet

**Браузер для Mac с быстрым просмотром ссылок.**

Открывайте веб-ссылки в компактном окне. Посмотрите страницу, закройте её клавишей `Esc` или откройте ссылку в нужном браузере.

**[Скачать Linklet для macOS](https://github.com/alybo/Linklet/releases)** · macOS 14 и новее

![Компактное окно Linklet со статьёй Wikipedia о мосте Golden Gate](Linklet/docs/media/linklet-compact-preview.png)

<sub><a href="https://en.wikipedia.org/wiki/Golden_Gate_Bridge">Статья в Wikipedia</a> · <a href="https://commons.wikimedia.org/wiki/File:Golden_Gate_Bridge_as_seen_from_Battery_East.jpg">Фото Frank Schulenburg, CC BY-SA 4.0</a></sub>

## Нужный браузер под рукой

Кнопку «Открыть в» можно показывать постоянно или скрыть. Список браузеров открывается по стрелке рядом с адресом.

![Слева панель с кнопкой «Открыть в Safari», справа раскрытый список браузеров](Linklet/docs/media/linklet-browser-controls.png)

## Быстрый поиск

Вызовите поиск горячей клавишей и введите запрос, вставьте адрес или выберите закладку. Панель открывается в чёлке MacBook или в отдельном окне.

![Быстрый поиск Linklet с запросом и закладками](Linklet/docs/media/linklet-quick-search.png)

## Закладки, окна и загрузки

<table>
  <tr>
    <td align="center" width="192">
      <a href="Linklet/docs/media/linklet-sidebar.png"><img src="Linklet/docs/media/linklet-sidebar.png" width="164" alt="Боковая панель Linklet с открытой страницей, папкой закладок и недавними сайтами"></a>
    </td>
    <td valign="middle">
      <p>Наведите курсор на левый край экрана, чтобы открыть боковую панель.</p>
      <ul>
        <li>Храните закладки в папках.</li>
        <li>Переключайтесь между открытыми страницами.</li>
        <li>Следите за загрузками.</li>
      </ul>
    </td>
  </tr>
</table>

- **Перевод страниц** прямо в окне Linklet на macOS 15 и новее.
- **Приватность по умолчанию.** Данные сайтов временные. Включите «Режим браузера», чтобы сохранять историю и оставаться в аккаунтах.
- **Блокировка рекламы.** Её можно включить в настройках. Linklet использует фильтры AdGuard.

## Установка

Скачайте `.dmg`, перетащите Linklet в «Программы» и назначьте его браузером по умолчанию.

---

## Для разработчиков

Linklet использует SwiftUI, AppKit и WebKit. Для локального запуска откройте `Linklet/Linklet.xcodeproj`, выберите схему **Linklet** и нажмите `⌘R`.

[Техническая документация](Linklet/README.md) · [Интеграция с Raycast](integrations/raycast-linklet/README.md) · [Процесс выпуска](RELEASING.md) · [Лицензия GPL-3.0](LICENSE)

<details>
<summary>Сборка, тесты и устройство проекта</summary>

Зависимости SwiftPM зафиксированы в `Package.resolved`. Обновления доставляет Sparkle, а SafariConverterLib преобразует фильтры AdGuard для WebKit.

Эта команда открывает ссылку в локальной сборке.

```sh
open -a Linklet "https://example.com"
```

Эта команда запускает проверки обработки ссылок через Xcode.

```sh
xcodebuild -project Linklet/Linklet.xcodeproj -scheme Linklet -sdk macosx \
  -only-testing:LinkletTests/URLPolicyTests test CODE_SIGNING_ALLOWED=NO
```

| Путь | Назначение |
| --- | --- |
| `Linklet/Linklet/App` | Точка входа, строка меню и жизненный цикл приложения. |
| `Linklet/Linklet/State` | Состояние приложения и сессии предпросмотра. |
| `Linklet/Linklet/Services` | Ссылки, браузеры, данные сайтов, AdGuard и Sparkle. |
| `Linklet/Linklet/UI` | Интерфейс предпросмотра, поиска и настроек. |
| `Linklet/LinkletTests` | Тесты приложения и WebKit. |
| `integrations/raycast-linklet` | Расширение Raycast на TypeScript. |
| `updates/` и `scripts/` | Лента Sparkle и подготовка подписанного обновления. |
| `Linklet/docs/` | Документация, дизайн и заметки версий. |

[Правила работы с репозиторием](AGENTS.md) · [Обновления](Linklet/docs/UPDATES.md) · [Передача подписи](Linklet/docs/SIGNING-HANDOFF.md)

</details>
