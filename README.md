# BooksPDFFix

Твик для Apple Books на iOS с джейлбрейком. Не даёт PDF с рукописными заметками бесконечно разрастаться.

*English summary below.*

## Проблема

Books сохраняет заметки в PDF через PDFKit в режиме дописывания (`kPDFDocumentWriteOption_UseAppendMode`). При каждом сохранении изменения добавляются в конец файла, а старые версии из него никогда не удаляются. За месяц работы учебник на 6 МБ вырос до 1,5 ГБ, после чего Books перестал его открывать.

## Что делает твик

- **Пока книга открыта**, Books сохраняет как обычно, быстро и без задержек.
- **При закрытии книги** файл один раз пересобирается без потерь. Появляется окно «Оптимизация PDF…» с процентами и полосой прогресса. При пересборке:
  - в файле остаётся только последняя версия, всё, что было дописано раньше, выбрасывается;
  - одинаковые шрифты, которые PDFKit дублирует, хранятся по одному разу;
  - данные пережимаются без потерь.

  Картинки страниц, текст и заметки не меняются. Новый файл подменяет старый, только если он прошёл проверку: совпадают число страниц и число аннотаций на каждой странице, и PDFKit его открывает. При любой ошибке остаётся исходный файл.
- **При запуске Books** твик пересобирает PDF из `/var/mobile/Media/Books/Purchases`, к которым уже успели дописать изменения. Это лечит и раздутые файлы, которые копились до установки твика.
- **Запасной механизм.** Если файл всё-таки перевалил за 150 МБ и вырос в полтора раза с последнего сжатия, он сжимается сразу, даже посреди работы с книгой. Появляется отдельное окно «Запасной механизм сжатия».

Пример: учебник 27,5 МБ с рукописными заметками на 12 страницах. После сохранения его средствами PDFKit файл весит 35,2 МБ, после сжатия твиком 30,8 МБ.

## Установка

Скачайте `.deb` из [Releases](../../releases) и установите через Sileo, Zebra или Filza. Пакет rootless (`iphoneos-arm64`), подходит для Dopamine.

Проверено на iPad 7, iOS 16.5.1, Dopamine, Books 7.6. На других версиях iOS и Books твик не проверялся.

## Логи

Откройте Консоль на Mac или любой просмотрщик системных логов и найдите подсистему `com.local.bookspdffix`. Туда пишутся размеры до и после каждого сжатия и причины, если сжатие не удалось.

## Если книга уже не открывается

Пересоберите файл на компьютере, сохранив копию оригинала:

```
qpdf --compress-streams=y --recompress-flate book.pdf fixed.pdf
```

Затем удалите книгу из Books и импортируйте `fixed.pdf`.

## Сборка

Нужен [Theos](https://theos.dev) и iPhoneOS16.5.sdk. Статические arm64-библиотеки qpdf и libjpeg-turbo уже лежат в `vendor/`. Как они собраны, описано в `vendor/README`.

```
make package FINALPACKAGE=1
```

## Как это устроено

| Файл | Что делает |
|---|---|
| `Tweak.x` | Хуки на `-[PDFDocument writeToURL:withOptions:]`, `-[PDFDocument initWithURL:]` и `-[BKPDFModernBookViewController saveStateClosing:suspending:]`, окно прогресса, очередь сжатия, сброс кэша документов Books (`AEPdfCache`) после замены файла |
| `Compactor.cpp` | Сжатие без потерь на qpdf: последняя версия, объединение одинаковых шрифтов, классическая таблица xref |

Документ, загруженный до замены файла, никогда не дописывается в новый файл, потому что его смещения относятся к старому файлу. Такой документ сохраняется целиком.

## Лицензия

MIT, см. `LICENSE`. qpdf распространяется по Apache 2.0, libjpeg-turbo по лицензиям IJG, BSD-3-Clause и zlib. Их тексты лежат в `vendor/licenses/`.

Твик не связан с Apple. Apple и Apple Books — товарные знаки Apple Inc.

---

## English summary

Apple Books saves PDF annotations with PDFKit's append mode, so every save adds an incremental update and the file grows without bound. While a book is open, this tweak leaves saving untouched. When the book is closed, it losslessly rewrites the file with qpdf: it keeps only the latest revision, merges duplicate fonts and recompresses streams. A HUD shows progress meanwhile. The result is verified before it replaces the original. PDFs that are already bloated are compacted when Books launches, and a fallback compacts any file that grows past 150 MB. Rootless (Dopamine). Tested on iOS 16.5.1 with Books 7.6.
