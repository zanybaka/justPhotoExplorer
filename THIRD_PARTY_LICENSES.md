# Сторонние компоненты

## Связь с iPhone

Программа связи использует [pymobiledevice3 11.75.0](https://pypi.org/project/pymobiledevice3/11.75.0/) для чтения файлов по USB. Авторы распространяют [исходный код](https://github.com/doronz88/pymobiledevice3) по лицензии GPL-3.0-or-later. В репозитории есть [текст GNU GPL версии 3](Resources/licenses/pymobiledevice3-GPL-3.0.txt).

Скрипт сборки загружает [Python Build Standalone](https://github.com/astral-sh/python-build-standalone) и устанавливает [пакеты Python](helper/requirements.txt). В приложении интерпретатор и пакеты с лицензионными файлами находятся в `Contents/Resources/helper/python`. Перед распространением готового приложения проверьте условия для всех включённых компонентов.

## GitHub Octicons

Значок GitHub в приложении распространяется по [лицензии MIT для Octicons](Resources/licenses/LICENSE-Octicons).
