# Публикация ZUN

[Стандарт НЕШТАТ](https://github.com/NESHTAT/.github/blob/main/STANDARDS.md) · [Репозиторий](https://github.com/NESHTAT/zun) · [Сайт](https://zun.neshtat.ru/) · [Версии](https://github.com/NESHTAT/zun/releases)

Первый сценарий: пользователь открывает каталог ZUN, выбирает локальную модель и видит расчёт памяти до запуска. На сайте этот расчёт можно попробовать без установки. Веса распространяются отдельно.

## Исходники

Для локальной сводки скачиваний пакетов ZUN по версиям: `python3 -I scripts/download-count.py`. Источник — общедоступный GitHub Releases API; файлы контрольных сумм не учитываются. Это число скачиваний, а не пользователей. Приложение статистику не отправляет.

В чистом каталоге проверьте конкретный коммит, инструкции [README](README.md) и `sh scripts/check-fast.sh`. Для проверки CLI без весов выполните:

```sh
empty=$(mktemp -d)
ZUN_MODELS="$empty" cargo +stable run --locked -j 1 -p zun-cli -- ls
rmdir "$empty"
```

Ожидается пустой каталог в JSON. В PR укажите SHA, платформу, пройденные и пропущенные проверки. Проверьте авторство, лицензии, историю и список файлов. Согласуйте публикацию исходников с владельцем.

## Сайт

GitHub Pages использует `main:/docs`. Слияние правок `docs/` обновляет сайт, поэтому согласуйте их **до слияния**. Проверьте обе языковые версии, калькулятор, отображение на телефоне и ссылки на точный тег без авторизации. Для отката верните содержимое `docs/` предыдущей проверенной версии отдельным PR.

## ZUN

Для выпуска используйте проверенный коммит `main` на Mac с Apple Silicon. Сверьте номер версии в `Cargo.toml`, `Cargo.lock`, `apps/zun-mac/Info.plist` и `CHANGELOG.md`. Подготовьте Rust stable с `rust-docs`, Command Line Tools и Python 3. После проверок соберите приложение и архив в новом каталоге:

```sh
set -eu
ZUN_PACKAGE=1 sh apps/zun-mac/build.sh
app="target/ZUN.app"
python3 -I scripts/verify-studio.py "$app"
out=$(mktemp -d target/release-check.XXXXXXXX)
version=$(plutil -extract CFBundleGetInfoString raw "$app/Contents/Info.plist" | awk '{print $NF}')
zip="ZUN-$version-macos-arm64.zip"
ditto -c -k --keepParent "$app" "$out/$zip"
(
  cd "$out"
  cp "$zip" "ZUN-Studio-$version-macos-arm64.zip"
  shasum -a 256 *.zip > SHA256SUMS.txt
  shasum -a 256 -c SHA256SUMS.txt
  ditto -x -k "$zip" unpacked
)
python3 -I scripts/verify-studio.py "$out/unpacked/ZUN.app"
```

Скрипт сверяет состав приложения, копии ресурсов с текущими исходниками, идентификатор и подписи. Он ищет типовые маркеры личных путей и закрытых ключей, не запуская приложение. Дополнительно проверьте лицензии в `Contents/Resources/Notices`, отсутствие моделей и секретов. Откройте распакованную ZUN и проверьте первый сценарий. Локальная подпись не означает нотариального заверения Apple.

После отдельного согласования выпуска создайте тег `vMAJOR.MINOR.PATCH` на проверенном SHA. Для предварительного выпуска используйте суффикс `-alpha.N` и отметку **Pre-release**. Приложите ZIP, `SHA256SUMS.txt`, требования и ограничения. Скачайте их без авторизации и повторите проверку установки. При проблеме верните ссылки на предыдущую проверенную версию, не перемещая теги.
