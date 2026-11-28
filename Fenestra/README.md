# Fenestra — macOS-приложения и игры на iOS (форк LiveContainer, AGPL-3.0)

## Как это работает
1. В «Install» выбираете `.zip` с macOS `.app` (или `.ipa` как раньше).
2. `FNMacAppConverter` (LiveContainerSwiftUI/Fenestra) раскладывает бандл `Contents/MacOS|Resources|Frameworks`
   в плоский iOS-вид, разворачивает версионные фреймворки, подкладывает шимы и iOS-замены библиотек.
3. `FNPatchThinMachO` в каждом Mach-O меняет платформу macOS→iOS и перенаправляет зависимости AppKit/Cocoa на шим.
4. Дальше работает обычный конвейер LiveContainer: патч exec→dylib, подпись, JIT (StikDebug), запуск `main()`.

## Сборка (нужен Mac или GitHub Actions)
- Обычная сборка LiveContainer; `.github/build_github.sh` дополнительно собирает `Fenestra/Shims` и кладёт
  `Fenestra/Shims` и `Fenestra/Replacements` внутрь `LiveContainer.app`.
- Юнит-тест патчера (без Xcode): `cd Fenestra/Tests && gcc -DFN_COMPAT_MACHO -I. -I../../LiveContainerSwiftUI/Fenestra ../../LiveContainerSwiftUI/Fenestra/FNMachO.c test_macho.c -o t && ./t`

## Что проверено, а что нет
- Проверено: логика `FNPatchThinMachO` (юнит-тест на Linux).
- НЕ проверено (не было Xcode и устройства): компиляция ObjC/Swift-частей, шим AppKit, запуск на iPhone.
  Ожидайте несколько итераций исправления ошибок сборки и запуска.

## Известные ограничения
- Только arm64 (Apple Silicon) приложения. Intel-only отклоняются.
- Шим AppKit покрывает минимум (NSApplication, NSWindow, NSView). Приложение, импортирующее больше символов,
  не загрузится: `Fenestra/tools/missing_symbols.sh App.app AppKit` покажет недостающие.
- Самый быстрый путь к рабочей игре: положить iOS-сборку SDL2/GLFW/OpenAL в `Fenestra/Replacements`
  под тем же именем файла, что у игры (см. README в папке).
- Нет поддержки .nib/.xib, иконка `.icns` не конвертируется, лимит памяти iOS (jetsam) остаётся.
- Внутренние идентификаторы и название бандла пока LiveContainer; переименование в Fenestra не делалось.
