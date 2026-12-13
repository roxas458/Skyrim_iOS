# Частная сборка iPhoneOS в Codemagic

Свой Mac для компиляции не нужен. Mac mini с Xcode запускается вручную в Codemagic. Сборка для iPhone и iPad использует ARM64 и требует iOS или iPadOS 18 и новее. GitHub Actions для этого не требуется.

| Сценарий | Что проверяет | Что нужно |
| --- | --- | --- |
| `ios-host` | Хост iPhoneOS, диагностический IPA, тесты UIKit под Catalyst | Только исходный код порта |
| `ios-audio` | Сборка Ogg/Vorbis, FFmpeg с xWMA и хоста | Только исходный код порта |
| `ios-game` | Компиляция и проверка игрового IPA | Совместимый TESV.exe и его трансляция |

## Как получить готовую сборку

1. В своём аккаунте Codemagic откройте успешный запуск **Private game IPA**. В разделе **Artifacts** скачайте `Skyrim_iOS.ipa` и `game-validation.json`. Храните их в закрытом месте. В IPA есть код, полученный из вашего экземпляра игры.
2. До подписи сравните размер и SHA-256 IPA с полями `bytes` и `sha256` отчёта. В PowerShell используйте `(Get-Item .\Skyrim_iOS.ipa).Length` и `(Get-FileHash .\Skyrim_iOS.ipa -Algorithm SHA256).Hash`. Регистр букв хеша не имеет значения. Проверьте поля `target` (`game`), `platform` (`iPhoneOS`) и `build_source_commit`.
3. [Подпишите и установите приложение](INSTALL.md#device-build) на зарегистрированное устройство. На Windows подойдёт AltServer с AltStore Classic. В AltStore откройте **My Apps**, нажмите **+** и выберите IPA из «Файлов». Для обновлений используйте тот же Apple ID и идентификатор приложения. До обновления экспортируйте сохранения за пределы приложения.
4. Откройте приложение один раз. В «Файлы → На iPhone → Skyrim_iOS → Skyrim» поместите исходный `TESV.exe`, `Skyrim_default.ini` и всю папку `Data` из той же установки Skyrim 2011. Файл `Skyrim.esm` должен лежать в `Skyrim/Data/`. Лишний вложенный каталог `Skyrim` помешает обнаружению игры.
5. Нажмите **Recheck Folder**. Если файл не совпадает, верните именно ту копию EXE, по которой получена трансляция. Дождитесь подготовки кэша, проверьте **Game Files** и запустите **Play** без модов. При сбое сохраните `Documents/fnv.log` до следующего открытия приложения.

## Как повторить сборку

В Codemagic выберите приложение с репозиторием исходного кода порта. Используйте доверенную ветку с проверенным `codemagic.yaml`. Не разрешайте гостевым веткам и сборкам запросов на слияние доступ к секретам. Сценарии не настроены на автоматический запуск.

Подготовьте трансляцию от своего EXE с помощью соответствующей версии `tools/translate/emit.py`. Параметр `--generator` записывает идентификаторы инструментов, поэтому укажите фактически использованный генератор. Задайте `SKYRIM_EXE` и `SKYRIM_GENERATED` по [инструкции](../README.md#building-from-source). В переменной `PRIVATE_DIR` укажите новый закрытый каталог за пределами репозитория.

```sh
umask 077
: "${PRIVATE_DIR:?Set PRIVATE_DIR outside the checkout}"
mkdir -p "$PRIVATE_DIR"
python3 tools/game_inputs.py pack --exe "$SKYRIM_EXE" \
  --generated "$SKYRIM_GENERATED" --generator tools/translate/emit.py \
  --out "$PRIVATE_DIR/fnv-game-inputs.zip" > "$PRIVATE_DIR/inputs.json"
```

Зашифруйте ZIP локально. Для этой операции нужен пакет Python `cryptography`. Укажите новый каталог вывода.

```sh
python3 tools/codemagic_input.py --seal "$PRIVATE_DIR/fnv-game-inputs.zip" \
  --receipt "$PRIVATE_DIR/inputs.json" --out "$PRIVATE_DIR/sealed"
```

Создайте черновик релиза в закрытом репозитории GitHub и прикрепите **только** `sealed/input.bin`. Оставьте релиз в состоянии **Draft**. Файл `local-key.json` должен остаться на локальной машине. Укажите в `PRIVATE_REPO` имя в формате `owner/repo`, а в `ASSET_ID` числовой идентификатор вложения. При наличии локального доступа на чтение через `GH_TOKEN` запросите ссылку для одного вложения. Сам токен GitHub остаётся на локальной машине.

```sh
python3 tools/codemagic_input.py --repo "$PRIVATE_REPO" --asset "$ASSET_ID" \
  --local-key "$PRIVATE_DIR/sealed/local-key.json" \
  --receipt "$PRIVATE_DIR/inputs.json" --out "$PRIVATE_DIR/codemagic-input.txt"
```

Сборщик также принимает зашифрованный файл `input.bin` по временной ссылке GitHub с зафиксированной ревизией. Для такого варианта требуется AES-256-GCM в формате CryptoKit combined, 32-байтовый ключ в Base64 в поле `key` и SHA-256 зашифрованного файла в поле `sealed_sha256` того же описания. Поле `mirror` позволяет передать резервную подписанную ссылку GitHub на ZIP той же ревизии. В этой ревизии должен быть только `input.bin`. Резервная загрузка разрешена при сетевой ошибке. Несовпадение контрольной суммы останавливает сборку. Код получения ссылки на вложение выше предназначен для первого варианта.

В настройках приложения Codemagic откройте **Environment variables**. Сохраните содержимое файла как **Secret** с именем `SKYRIM_INPUT_B64` в группе `skyrim_private`. Сразу выберите **Start new build → Build branch → Private game IPA**. Если во время ожидания ссылка истекла, подготовьте новый секрет перед повторным запуском.

После сообщения `Private archive verified and unpacked` удалите временное вложение или временную ветку, переменную Codemagic и локальный файл с секретом. Удаление ветки не гарантирует немедленную очистку объектов на сервере. Храните исходные файлы и экземпляр IPA приватно.
