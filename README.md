<div align="center">

<img src="docs/mark.svg" width="56" alt="">

# ZUN

**Локальный AI на Apple Silicon**

ZUN Studio проверяет файлы модели и помогает оценить, хватит ли памяти на вашем Mac.<br>
В основе проекта — собственный движок на Rust и Metal.

[Сайт](https://zun.neshtat.ru/?lang=ru) · [Скачать Studio](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.1) · [Быстрый старт](#быстрый-старт) · [Движок](ENGINE.md) · [Apache 2.0](LICENSE)

![ZUN — локальный AI на Apple Silicon](docs/preview.png)

</div>

## Быстрый старт

**Без установки.** Выберите чип, объём памяти и длину контекста в [калькуляторе](https://zun.neshtat.ru/?lang=ru#memory). Для расчёта не нужны файлы модели.

**На Mac с Apple Silicon и macOS 14 или новее:**

1. Скачайте ZIP и `SHA256SUMS.txt` из [релиза ZUN Studio](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.1). В папке загрузки выполните `shasum -a 256 -c SHA256SUMS.txt`.
2. Распакуйте архив и откройте **ZUN Studio**. Нажмите на лисёнка в строке меню.
3. В разделе «Модели» выберите папку с моделями. По умолчанию ZUN ищет их в `~/Models/`. Каждая модель должна находиться в отдельной подпапке.

**Версия 0.1.0-alpha.1** включает каталог и расчёт памяти. Веса поставляются отдельно. Для чата в Studio нужен отдельно установленный совместимый движок. Сборка подписана локально и не прошла нотариальную проверку Apple.

<details>
<summary><b>Собрать из исходников</b></summary>

Нужны стабильная версия Rust и Xcode Command Line Tools.

```sh
git clone https://github.com/NESHTAT/zun.git
cd zun
sh apps/zun-mac/build.sh
open "target/ZUN Studio.app"
```

Для каталога и токенизации достаточно Rust. Из корня проекта:

```sh
cargo run --locked -- ls
cargo run --locked -- inspect "Inkling-2-Mini-Uncensored-ZUN_q4" --with-plan
cargo run --locked -- tokenize "Inkling-2-Mini-Uncensored-ZUN_q4" "Привет, мир!"
cargo run --locked -- tokenize "Inkling-2-Mini-Uncensored-ZUN_q4" --chat "Only one digit: 2+2?"
```

Подставьте имя своей папки. Для другого расположения моделей задайте `ZUN_MODELS` — абсолютный путь к родительской папке.

Команда `tokenize` при сборке из исходников разбивает обычный текст на токены Inkling без запуска GPU. Для `Привет, мир!` результат — `{"count":5,"ids":[71168,68399,11,158322,0]}`.

Флаг `--chat` добавляет роли и заголовок прямого ответа. Команда возвращает ID токенов и маркер остановки.

**Экспериментальный `zun chat`** доступен при сборке из исходников на macOS с Xcode Command Line Tools. Сначала проверьте запрос без запуска GPU:

```sh
cargo run --locked -- chat "Inkling-2-Mini-Uncensored-ZUN_q4" --check "Сколько будет 2+2?"
```

`checked: true` означает, что ZUN подготовил схему вычислений. Поле `memory` отдельно показывает состояние памяти. При `swap` генерация блокируется.

Для одного короткого вопроса запустите `cargo run --locked -- chat "Inkling-2-Mini-Uncensored-ZUN_q4"` и введите строку. Лимиты: 45 входных токенов с заголовками и 12 выходных со служебными маркерами. В [сквозном запуске CLI](ENGINE.md#experimental-cli-chat) Inkling ZUN Q4 ответила `4` на `Only one digit: 2+2?`.

Для двух коротких вопросов в одной сессии добавьте `--interactive`. CLI печатает по одному JSON-объекту на реплику. Для выхода после первого ответа нажмите Enter или введите `/exit`. В [проверке интерактивного CLI](ENGINE.md#experimental-cli-chat) Inkling ответила `4`, затем `5` на просьбу прибавить единицу. Второй вопрос добавил 15 токенов без повторного вычисления первого запроса.

</details>

## ZUN для iPhone

В [проекте SwiftUI](apps/zun-ios) есть два экрана: просмотр ответов с Mac и расчёт памяти для Inkling Mini ZUN Q4 с контекстом 4K. Для сборки откройте `apps/zun-ios/ZUN.xcodeproj` в Xcode с SDK iOS 17 или новее. Сборка для iPhone пока не проверена.

На Mac сохраните ответ командой `zun chat Inkling-2-Mini-Uncensored-ZUN_q4 "Only one digit: 2+2?" > reply.json`. Передайте файл на iPhone и выберите «Ответы» → «Открыть файл». Поддерживаются одна или две строки JSON общим размером до 64 КиБ. Генерация выполняется на Mac, на телефоне отчёт читается локально.

## Что уже работает

| Задача | Результат |
| --- | --- |
| Проверить модель | CLI читает индекс Safetensors, проверяет размеры тензоров и границы данных до загрузки весов. |
| Оценить память | Для Inkling 2 Mini с контекстом 4K расчёт учитывает веса, KV-кеш, историю свёрток и резерв. |
| Проверить вычисления | На M5 Max входной токен `Hello` прошёл все 48 вызовов трансформера Inkling. CPU и Metal совпали во всех 384 выборах экспертов. |
| Продолжить текст | В [тесте с KV-кешем](ENGINE.md#cached-continuation) после `Hello` CPU и Metal выбрали запятую, затем два перевода строки. Максимальная разница по 400 116 оценкам — 6,68 × 10⁻⁶. |
| Проверить диалог | В [тесте двух реплик](ENGINE.md#follow-up-question) Inkling ответила `4` на вопрос `2+2?`, затем `5` на просьбу прибавить единицу без повторной обработки первого запроса. |

Вычислительные тесты запускаются отдельно. [Архивные замеры](https://zun.neshtat.ru/?lang=ru#benchmarks) относятся к предыдущему движку. Цель нового ядра — больше полезных токенов на джоуль при сохранении качества ответа.

[Планы разработки](https://zun.neshtat.ru/?lang=ru#roadmap) · [Как устроен движок](ENGINE.md) · [История изменений](CHANGELOG.md)

## Участие в проекте

Об ошибках и идеях можно написать в [Issues](https://github.com/NESHTAT/zun/issues). Для изменений кода откройте Pull Request. Об уязвимостях сообщайте [приватно](SECURITY.md).

[Разработка](CONTRIBUTING.md) · [Безопасность](SECURITY.md) · [Apache 2.0](LICENSE) · [Сторонние компоненты](THIRD_PARTY_NOTICES.md) · [НЕШТАТ](https://github.com/NESHTAT)
