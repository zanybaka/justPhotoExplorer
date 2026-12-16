# Сторонние компоненты

## Связь с iPhone

PhotoLink динамически загружает библиотеки для Apple Silicon. Версии пакетов Homebrew и контрольные суммы записаны в [списке зависимостей](helper/native/bottles.lock). В архив приложения входят уведомления и полные тексты лицензий в `Contents/Resources/licenses`.

| Библиотека | Лицензия | Исходники |
| --- | --- | --- |
| libimobiledevice | LGPL 2.1 или новее | [1.4.0](https://github.com/libimobiledevice/libimobiledevice/tree/1.4.0) |
| libimobiledevice-glue | LGPL 2.1 или новее | [1.3.3](https://github.com/libimobiledevice/libimobiledevice-glue/tree/1.3.3) |
| libplist | LGPL 2.1 или новее | [2.8.1](https://github.com/libimobiledevice/libplist/tree/2.8.1) |
| libusbmuxd | LGPL 2.1 или новее | [2.1.1](https://github.com/libimobiledevice/libusbmuxd/tree/2.1.1) |
| OpenSSL | Apache 2.0 | [4.1.1](https://github.com/openssl/openssl/tree/openssl-4.1.1) |

Скрипт подготовки меняет пути загрузки динамических библиотек и подписывает их заново. Для замены библиотек сохраните совместимые имена и ABI, затем повторите подпись и упаковку. Условия лицензий компонентов сохраняются.

## GitHub Octicons

Значок GitHub в приложении распространяется по [лицензии MIT для Octicons](Resources/licenses/LICENSE-Octicons).
