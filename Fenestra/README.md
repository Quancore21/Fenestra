# Fenestra — запуск macOS-приложений на iOS/iPadOS

Fenestra — это форк LiveContainer, который добавляет слой совместимости с macOS.
Оригинальный `.app`-бандл (Apple Silicon, arm64) распаковывается, перестраивается в
гибридный iOS-бандл, а его Mach-O-файлы переписываются так, чтобы их можно было
загрузить в процессе LiveContainer. Никакого стриминга, облака, macOS-VM или
Windows-хоста: приложение исполняется на устройстве.

Название «Fenestra» — продуктовое. Идентичность хоста LiveContainer (bundle id,
entitlements, app groups, подпись, установка `.ipa`/`.tipa`) не переименовывается.

## Что уже реализовано

| Компонент | Файл | Назначение |
|---|---|---|
| Разбор и патч Mach-O | `LiveContainerSwiftUI/Fenestra/FNMachO.c/.h` | fat/thin, load commands, dylib/rpath, symtab и chained fixups, encryption/code-signature, arm64-срез, перепаковка команд, rewrite/weak-link/rpath/install-name |
| Переносимые ABI-структуры | `LiveContainerSwiftUI/Fenestra/FNCompat.h` | Mach-O/Darwin-константы без macOS SDK |
| Конвертер бандла | `LiveContainerSwiftUI/Fenestra/FNMacAppConverter.m/.h` | гибридная раскладка, копирование с symlink’ами, шимы, замены, Info.plist, отчёт |
| Шим AppKit | `Fenestra/Shims/AppKit.m` | NSApplication/NSWindow/NSView поверх UIKit, запуск через UIApplicationMain |
| Импорт `.zip` | `LiveContainerSwiftUI/Views/AppList/LCAppListView.swift` | свежий каталог распаковки, вызов конвертера при отсутствии `Payload/` |
| Диагностика | `LiveContainerSwiftUI/Views/AppList/AppSettings/LCAppSettingsView.swift` | показывает `FNCompatibilityReport.json` |
| Тесты | `Fenestra/Tests/test_macho.c` | синтетические Mach-O, без Apple SDK |

## Гибридная раскладка

```
Name.app/
  Info.plist                 ← iOS-версия Contents/Info.plist
  Name                       ← пропатченная копия Contents/MacOS/Name
  Resources -> Contents/Resources
  Frameworks/                ← настоящий каталог (перенесён из Contents/Frameworks)
  Contents/
    Info.plist               ← оригинальный macOS-plist
    MacOS/Name               ← оригинальный executable (тоже патчится)
    Frameworks -> ../Frameworks
    Resources/, PlugIns/, XPCServices/, Helpers/, Library/ ...
  FNCompatibilityReport.json
```

Такая схема сохраняет оба контракта:

* `NSBundle.executablePath` и `LCBootstrap` видят executable в корне бандла;
* `LCAppInfo` и ZSign видят `<app>/<CFBundleExecutable>` и корневой `Info.plist`;
* оригинальная macOS-структура остаётся доступной гостевому приложению.

## Что происходит при импорте

1. `.zip` распаковывается в уникальный временный каталог (старые `.app` не мешают).
2. Если `Payload/` нет, ищется macOS `.app` (в корне или на один уровень ниже).
3. `FNMacAppConverter` копирует `Contents/` с сохранением symlink’ов, переносит
   `Contents/Frameworks` в корень и ставит обратную ссылку.
4. Устанавливаются шимы из `<LiveContainer.app>/Fenestra/Shims` и замены из
   `Fenestra/Replacements` (например, iOS-сборка SDL2).
5. Каждый Mach-O (кроме шимов) анализируется и патчится:
   * платформа macOS → iOS, minimumOS 15.0;
   * зависимости AppKit/Cocoa → `@rpath/AppKit.framework/AppKit`;
   * системные фреймворки нормализуются к путям, существующим на устройстве;
   * отсутствующие macOS-only фреймворки weak-link’аются;
   * встроенные зависимости → `@rpath/Foo.framework/Foo` или `@loader_path/...`;
   * добавляются rpath’ы для корневого executable и `Contents/MacOS`;
   * install name встроенных framework’ов приводится к `@rpath/...`.
6. Пишется iOS-овый `Info.plist` и `FNCompatibilityReport.json`.
7. Дальше работает штатный конвейер LiveContainer: `LCPatchExecSlice`,
   TweakLoader, ZSign, JIT/StikDebug, запуск `main()`.

## Сборка

Нужен Mac или GitHub Actions (macOS runner) с Xcode и iOS SDK.

```sh
# обычная сборка LiveContainer
xcodebuild archive -scheme LiveContainer -sdk iphoneos -arch arm64

# шимы (CI делает это автоматически в .github/build_github.sh)
bash Fenestra/Shims/build.sh "$PATH_TO_LiveContainer.app/Fenestra/Shims"
```

## Тесты

Host-side тесты не требуют Xcode и macOS SDK:

```sh
cc -std=c11 -Wall -Wextra -Wno-unused-parameter \
  -I LiveContainerSwiftUI/Fenestra \
  LiveContainerSwiftUI/Fenestra/FNMachO.c \
  Fenestra/Tests/test_macho.c -o fn_test
./fn_test
```

Проверяются: path-хелперы, анализ и патч, prefix-rewrite, нехватка места в
load-command-таблице, fat-срезы и файловый I/O, chained fixups, version-min и
encryption, удаление подписи, отбрасывание macOS-only load commands, битые входы.

Для конвертера есть отдельный macOS-интеграционный тест
`Fenestra/Tests/test_converter.m`: CI создаёт синтетический `Test.app` с
настоящим arm64-бинарником, конвертирует его и проверяет гибридную раскладку,
root `Info.plist`, symlink’и, `FNCompatibilityReport.json` и отчёт о патче.
Он требует macOS SDK, поэтому не запускался на этой Windows-машине.

В `.github/workflows/fenestra-tests.yml` три job’а: Linux-тест `FNMachO`,
сборка `AppKit.framework` под iOS arm64 и macOS-интеграционный тест конвертера.

## Честный статус

* **Реализовано и собрано локально:** только `FNMachO.c` и host-тесты
  (Windows, clang/llvm-mingw 23.1.6). Все тесты проходят.
* **Реализовано, но не собрано в этой среде:** `FNMacAppConverter.m`,
  `AppKit.m`, Swift-интеграция. На этой машине нет Xcode/iOS SDK, поэтому
  ObjC/Swift-части не компилировались.
* **Написано, но не запускалось:** GitHub Actions workflow с Linux-тестами,
  сборкой шима и macOS-интеграционным тестом конвертера. Локально эти job’ы
  не выполнялись.
* **Не проверено на симуляторе/устройстве:** запуск реального macOS-приложения.
  CI-успех не считается доказательством запуска на iPhone.
* **Экспериментально:** гибридная раскладка и шим AppKit. Первый запуск
  реального приложения, скорее всего, потребует нескольких итераций.

## Ограничения

* Только arm64 (Apple Silicon). Intel-only бинарники отклоняются.
* Зашифрованный (FairPlay) main executable не поддерживается.
* `.pkg`, DMG и установщики — вне области.
* Шим AppKit покрывает только базовые NSApplication/NSWindow/NSView. Приложения,
  которые наследуются от классов AppKit и добавляют ivar’ы, могут пострадать от
  ABI-несовместимости: layout суперкласса в шиме не совпадает с настоящим AppKit.
  Для игр предпочтительны iOS-сборки SDL2/GLFW/OpenAL в `Fenestra/Replacements`.
* Нет поддержки `.nib`/`.xib`, Carbon, AppKit-контролов (NSTableView, NSButton и т.п.),
  десктопного OpenGL, macOS app extensions и `.icns`-иконок.
* iOS-лимиты памяти (jetsam), отсутствие некоторых macOS-фреймворков и
  несовместимые символы остаются.
* Подпись и установка выполняются штатными средствами LiveContainer; Fenestra
  не меняет bundle id, entitlements, app groups и механизм подписи.

## Следующие задачи

1. Собрать проект в CI на macOS и исправить ошибки компиляции ObjC/Swift.
2. Проверить на устройстве простое arm64-приложение (например, SDL2-игру с
   iOS-заменой SDL2) и собрать отчёт о первом запуске.
3. Расширить AppKit-шим по реальным missing symbols из `Fenestra/tools/missing_symbols.sh`.
4. Добавить конвертацию иконок `.icns` → PNG и `CFBundleIcons`.
5. Поддержать helper-процессы/PlugIns или явно отклонять их с диагностикой
   (сейчас они сохраняются, но не запускаются).
6. Прогнать `Fenestra/Tests/test_converter.m` на macOS CI и исправить найденные
   ошибки конвертера.
