<p align="center">
  <img src="assets/logo.svg" width="160" alt="логотип mevscope">
</p>

<h1 align="center">mevscope</h1>

<p align="center"><a href="README.md">English</a> · <b>Русский</b></p>

**Mac Entertainment Virtual Scope** — апскейлер для игр на macOS в духе [gamescope](https://github.com/ValveSoftware/gamescope), без виртуальной машины. Игра рендерится в небольшом разрешении на невидимом виртуальном мониторе, а mevscope показывает её на твоём экране, увеличив через FSR, NIS, MetalFX или другие фильтры. Ещё в нём есть ограничитель FPS, профили для игр и оверлей с плагинами на Luau.

> Раньше проект назывался macscope. Папка настроек `~/Library/Application Support/macscope` переносится автоматически при первом запуске, а плагины, которые обращаются к таблице `macscope`, продолжат работать.

## Как это работает

1. Через приватный `CGVirtualDisplay` создаётся невидимый виртуальный дисплей с разрешением игры.
2. Окна игры переносятся на этот дисплей через Accessibility API и разворачиваются на весь экран.
3. ScreenCaptureKit захватывает дисплей прямо в GPU-текстуры.
4. Окно mevscope на реальном мониторе апскейлит картинку. Отрисовка идёт в отдельном потоке, на каждый новый кадр игры.
5. Мышь остаётся свободной. Когда курсор заходит на картинку, настоящий курсор переносится в соответствующую точку виртуального дисплея, поэтому игра получает настоящие события мыши. Если упереться в край картинки, курсор выходит обратно на экран. Курсор над игрой mevscope рисует сам, без задержки захвата.
6. Клавиатура работает в игре, потому что игра остаётся активным приложением.
7. Поверх картинки рисуется оверлей из плагинов на Luau, включая встроенный HUD.

## Скачать

Скачай `mevscope-<версия>-macos-universal.zip` из [Releases](https://github.com/wexelsdev/mevscope/releases) (Apple Silicon и Intel, macOS 14+). Бинарник не нотаризован, поэтому после распаковки один раз сними флаг карантина:

```sh
unzip mevscope-*-macos-universal.zip
xattr -d com.apple.quarantine mevscope/mevscope
sudo cp mevscope/mevscope /usr/local/bin/
mevscope --version
```

## Сборка

Нужны macOS 14+ и Xcode или Command Line Tools.

```sh
git clone https://github.com/wexelsdev/mevscope.git
cd mevscope
swift build -c release
cp .build/release/mevscope /usr/local/bin/   # по желанию
```

Исходники Luau (`Sources/Luau`) и NVIDIA Image Scaling (`third_party/nis`) уже лежат в репозитории. Чтобы обновить их:

```sh
sh scripts/fetch-luau.sh            # последний релиз Luau; LUAU_TAG=0.749 закрепляет версию
sh scripts/fetch-nis.sh             # исходники NIS
python3 scripts/gen-nis.py          # заново собрать Sources/mevscope/NISShader.swift
```

## Разрешения

Выдаются приложению, из которого запускаешь mevscope (Terminal, iTerm, Steam):

- **Запись экрана** — обязательно.
- **Универсальный доступ** — для переноса окон, мыши, жестов, хоткеев и переключения Space.

После выдачи прав приложение нужно перезапустить.

## Примеры

Без `-w/-h` разрешение игры равно половине нативного разрешения экрана: на MacBook Pro 16" это 1470×956, ровное увеличение в 2 раза без полос. Игра разворачивается на весь виртуальный монитор через системный полноэкранный режим, без строки меню и заголовка; отключается флагом `--no-game-fullscreen`.

```sh
# самый простой вариант
mevscope -- /Applications/Roblox.app

# с HUD и FSR 1, резкость чуть сильнее стандартной
mevscope --hud -F fsr --sharpness 1 -- /Applications/Roblox.app

# NVIDIA Image Scaling, ровные 60 FPS
mevscope -F nis --fps 60 -- /Applications/Roblox.app

# игра в 1280x720, апскейл MetalFX
mevscope -w 1280 -h 720 -F metalfx -- /Applications/SomeGame.app

# пиксель-арт: целочисленный масштаб
mevscope -w 640 -h 360 -F pixel -S integer -- /Applications/Celeste.app

# CrossOver / Wine: процессы у них свои, поэтому прицепляемся по имени
mevscope -w 1600 -h 900 --attach "Hollow Knight"
```

Параметры запуска в Steam (укажи полный путь к бинарнику; права нужны самому Steam):

```
/usr/local/bin/mevscope -F fsr -- %command%
```

Все флаги: `mevscope --help`.

## Фильтры

| `-F` | Что это |
|---|---|
| `linear` | билинейный, по умолчанию |
| `nearest` | без сглаживания |
| `fsr` | AMD FidelityFX Super Resolution 1: EASU (апскейл с учётом краёв) и RCAS (резкость) |
| `nis` | NVIDIA Image Scaling: 6-тапный фильтр с направленными фильтрами и адаптивной резкостью. До 2x; если масштаб больше, остаток добирается линейно |
| `pixel` | для пиксель-арта: квадратные чёткие пиксели, мягкие только края |
| `metalfx` | MetalFX Spatial от Apple |

`--sharpness 0–20` задаёт резкость для `fsr` и `nis`, как в gamescope: 0 — максимум, по умолчанию 2. Режим масштабирования задаёт `-S auto|fit|fill|stretch|integer`.

## Ограничитель FPS

`--fps 60` (то же, что `--framerate-limit 60`):

- виртуальный монитор работает на 60 Гц, поэтому игры с вертикальной синхронизацией сами ограничиваются 60 кадрами;
- захват берёт не больше 60 кадров в секунду;
- mevscope выводит кадры не чаще чем раз в 1/60 секунды, ровным темпом.

Подойдёт любое значение: например, `--fps 40` на экране 120 Гц даёт ровные 40 кадров. Если частоту виртуального монитора нужно задать отдельно, используй `-r`.

## Профили для игр

Настройки для каждой игры лежат в `~/Library/Application Support/mevscope/profiles.json5`. Файл с примером создаётся при первом запуске.

```json5
{
  default: { hud: false },                                   // для всех игр
  Roblox:  { filter: "nis", sharpness: 2, fps: 60, hud: true },
  "com.example.SomeGame": { width: 1280, height: 720, filter: "pixel", scaler: "integer" },
}
```

- Профиль срабатывает, если его имя совпадает с названием `.app`, bundle id, именем исполняемого файла или значением `--attach` (регистр не важен).
- Сначала применяется `default`, затем профиль игры.
- **Флаги командной строки важнее профиля.**
- `--profile <имя>` выбирает профиль вручную, `--no-profile` отключает профили.
- Ключи: `width`, `height`, `refresh`, `fps`, `output_width`, `output_height`, `filter`, `sharpness`, `scaler`, `screen`, `windowed`, `game_fullscreen`, `hud`, `plugins`, `no_plugins`, `gestures`, `disable_low_power`, `vsync`, `present`.

Какой профиль применился, видно в логе (`profile: …`) и в HUD.

## Окно, фокус и жесты

По умолчанию окно mevscope открывается в системном полноэкранном режиме, в своём Space, и экран сразу переключается на него. С `--windowed` это обычное окно, которое можно двигать и менять ему размер. Полноэкранный режим также переключается зелёной кнопкой окна.

- **Discord и другие приложения** работают как обычно: Cmd+Tab, свайпы, клики мимо окна.
- **Вернуться в игру**: клик по картинке (клик сразу уходит в игру) или Cmd+Tab на mevscope или на игру.
- **Системные жесты трекпада** (рабочие столы, Mission Control, App Exposé) работают и над игрой, пока окно mevscope в полноэкранном режиме и на экране. Как только на трекпаде 3 пальца или больше, курсор переносится на настоящий экран раньше, чем система распознает свайп. Когда пальцы убраны, курсор возвращается в игру в ту же точку. Касания одним и двумя пальцами (клики, прокрутка, щипок) уходят в игру. `--no-gestures` отключает чтение трекпада.
- **Режим энергосбережения** снижает частоты процессора и видеокарты, и с ним игра вместе с захватом и апскейлом часто не держит 60 кадров. Пока он включён, в HUD есть строка `Power  Low Power Mode`. `--disable-low-power` выключает его на время сессии: macOS один раз спросит пароль администратора, а после выхода из mevscope режим включится обратно, даже если программа упала.
  - Без выключения: при энергосбережении macOS даёт окну фонового приложения (mevscope в фоне, активна игра) новый кадр только на каждом втором обновлении экрана, и вывод застревает на 30 кадрах. Поэтому mevscope выводит кадры через обычный слой Core Animation (`--present surface`, по умолчанию). `--present metal` возвращает вывод через буферы Metal. Строка `Screen` в HUD показывает, сколько кадров реально дошло до экрана.
- **Закрытие окна** mevscope (а также Ctrl+Opt+Cmd+Q, Ctrl+C в терминале или «Завершить» в Dock) закрывает и игру. Сначала её мягко просят выйти, через 3 секунды завершают принудительно. Игры, подключённые через `--attach`, не закрываются.

### Хоткеи

| Комбинация | Действие |
|---|---|
| Ctrl+Opt+Cmd+H | показать / скрыть HUD |
| Ctrl+Opt+Cmd+Q | выход (и закрыть игру) |
| Ctrl+C в терминале | выход (и закрыть игру) |

## Оверлей и плагины (Luau)

Оверлей рисуют плагины на [Luau](https://luau.org) (диалект Lua от Roblox). Плагины лежат в
`~/Library/Application Support/mevscope/plugins/*.luau`; другую папку задаёт флаг `--plugins <dir>`. Они подхватываются при запуске и перезагружаются при сохранении файла. Каждый плагин работает в своей виртуальной машине Luau, в отдельном потоке, примерно 30 раз в секунду.

Если плагин падает с ошибкой или 5 кадров подряд выполняется дольше 16 мс, он отключается до следующего изменения файла, а причина выводится в лог. Первым 10 кадрам даётся больше времени: при первом измерении текста загружаются шрифты.

Встроенный **HUD** — тоже плагин на этом API: FPS, время кадра с графиком, просадки, кадры mevscope, GPU, разрешения, фильтр, лимит FPS и профиль. Включается флагом `--hud` или сочетанием Ctrl+Opt+Cmd+H. Чтобы его изменить, положи свой `hud.luau` в папку плагинов: он заменит встроенный. Исходник встроенного HUD лежит в `Sources/mevscope/HUDPlugin.swift`.

Пример плагина: [`examples/plugins/crosshair.luau`](examples/plugins/crosshair.luau).

### API

Координаты задаются в точках, отсчёт идёт от левого верхнего угла окна. Цвета задаются числами вида `0xRRGGBBAA`.

```lua
function on_frame(ctx)
    -- ctx.width, ctx.height  размер окна в точках
    -- ctx.time               секунды
    -- ctx.stats              статистика, см. ниже
end

draw.rect(x, y, w, h, color)
draw.outline(x, y, w, h, color, thickness = 1)
draw.line(x1, y1, x2, y2, color, thickness = 1)
draw.text(x, y, text, size = 13, color = 0xFFFFFFFF, align = 0) --> ширина
                                         -- align: 0 слева, 1 по центру, 2 справа (x — центр / правый край)
draw.measure(text, size = 13)            --> ширина, высота
draw.polyline({x1, y1, x2, y2, ...}, color, thickness = 1)
draw.graph(x, y, w, h, values, min, max, color, thickness = 1)
mevscope.log(...)                        -- в лог mevscope с именем плагина
```

Фигуры рисуются раньше текста, поэтому текст всегда оказывается сверху. Шрифт моноширинный (Menlo Bold).

### ctx.stats

| Поле | Что это |
|---|---|
| `game_fps`, `frame_time_ms`, `frame_time_max_ms` | кадры игры, по меткам времени захвата |
| `frame_times` | массив интервалов между кадрами (мс), пришедших с прошлого вызова: для графиков |
| `dropped` | сколько из них заметно длиннее обычного (больше 1,5 медианы) |
| `target_fps` | оценка целевой частоты игры |
| `shown_fps` | сколько кадров в секунду выводит mevscope |
| `gpu_ms`, `gpu_max_ms` | сколько GPU занимает mevscope (за последние 0,5 с) |
| `skipped` | кадры, пропущенные mevscope, потому что GPU был занят |
| `game_width`, `game_height`, `refresh` | виртуальный дисплей |
| `output_width`, `output_height` | размер вывода в пикселях |
| `filter`, `scaler`, `sharpness`, `title`, `profile` | настройки, название игры, применённый профиль |
| `fps_limit` | значение `--fps` (0, если ограничения нет) |
| `cursor_inside` | 1, если курсор сейчас в игре |

## Ограничения

- Задержка: примерно на 1 кадр больше за счёт захвата и повторного вывода.
- В игре лучше выбрать оконный или borderless-режим.
- `CGVirtualDisplay` и MultitouchSupport — приватные API: с ними нельзя в App Store, и обновление macOS может их сломать. Если сломается MultitouchSupport, в логе будет предупреждение, а всё остальное продолжит работать.
- MetalFX Temporal снаружи игры недоступен: ему нужны motion vectors. Здесь только пространственные апскейлеры, как в gamescope.

## Планы

- [x] FSR 1 (EASU + RCAS), NIS, `pixel`, `--sharpness`
- [x] Оверлей-плагины на Luau, HUD
- [x] Ограничитель FPS (`--fps`)
- [x] Профили для игр (`profiles.json5`)
- [ ] GUI-лаунчер

## Релизы (для мейнтейнеров)

CI (`.github/workflows/ci.yml`) собирает каждый push и pull request. Чтобы выпустить релиз, запушь тег версии:

```sh
git tag v0.1.0
git push origin v0.1.0
```

Тогда `.github/workflows/release.yml` соберёт универсальный бинарник, впишет в него версию, упакует его в zip вместе с README, лицензией и примерами плагинов и создаст GitHub Release с автоматическими заметками и контрольной суммой SHA-256. Теги с дефисом (`v0.2.0-beta.1`) становятся пре-релизами.

Подпись Developer ID и нотаризация включаются сами, если в репозитории заданы секреты: `MACOS_CERT_P12` (.p12 в base64), `MACOS_CERT_PASSWORD`, `MACOS_SIGN_IDENTITY` (например `Developer ID Application: Name (TEAMID)`), `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD`. Без них бинарник подписывается ad-hoc.

## Лицензия

mevscope распространяется под [лицензией MIT](LICENSE).

### Сторонние компоненты

- Luau — MIT, © Roblox Corporation (`Sources/Luau/LICENSE.txt`).
- NVIDIA Image Scaling — MIT, © 2022 NVIDIA CORPORATION & AFFILIATES (уведомление в `third_party/nis/*.h` и `Sources/mevscope/NISShader.swift`).
- Алгоритм FSR 1 — MIT, © Advanced Micro Devices.
