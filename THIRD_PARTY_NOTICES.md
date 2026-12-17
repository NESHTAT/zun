# Сторонние компоненты

Код ZUN распространяется по [Apache License 2.0](LICENSE). У сторонних компонентов сохраняются собственные условия.

| Компонент | Условия и уведомления |
| --- | --- |
| Inter | [SIL Open Font License 1.1 и сведения об авторах](docs/inter-LICENSE.txt) |
| Source Serif 4 | [SIL Open Font License 1.1 и сведения об авторах](docs/serif-LICENSE.txt) |
| Стандартная библиотека Rust | При сборке для распространения в `Contents/Resources/Notices` включаются `COPYRIGHT-library.html` и каталог `licenses` из установленного Rust. |
| Зависимости CLI | Версии зафиксированы в [Cargo.lock](Cargo.lock). [Скрипт упаковки](apps/zun-mac/notices.py) собирает оригинальные уведомления MIT в `Rust-crates.txt`. |

Для сборки архива используйте `ZUN_PACKAGE=1 sh apps/zun-mac/build.sh`. Потребуются Python 3 и компонент документации Rust.

Веса моделей, токенизаторы и отдельно устанавливаемый движок не входят в дистрибутив. Лицензия ZUN не меняет условия их использования.
