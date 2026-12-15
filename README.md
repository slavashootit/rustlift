# Rustlift

Файловий менеджер для Mac з двома панелями, вкладками й пошуком по всіх дисках, навіть відключених. Ядро на Rust, вікно на AppKit. Зроблено для людей, які працюють з відео й великими теками на зовнішніх дисках.

### [⬇︎ Скачати Rustlift для Mac](https://github.com/slavashootit/rustlift/releases/latest/download/Rustlift.dmg) · [Сайт](https://slavashootit.github.io/rustlift/) · [English](#english)

macOS 14 або новіша, Apple Silicon. Інтерфейс поки лише українською.

## Що вміє
- **Дві панелі й вкладки.** Вкладки перетягуються між панелями й відриваються в окреме вікно. `⌘C` / `⌥⌘V` переміщує, як у Finder, `⌘Z` скасовує.
- **Пошук по всіх дисках** (`⌘F` або глобально `⌘Space` / `⌥Space`). Rustlift тримає каталог кожного диска, тож знаходить файли й на відключених: покаже, де вони лежать, і запропонує підключити диск. Розуміє звичайні слова: «відео за тиждень», «.mov >2гб», «pdf за листопад».
- **Відео-колонки.** Тривалість, роздільна здатність, fps і кодек просто в списку, режим «Медіа» (`⌘3`) з прокруткою кадрів.
- **Місце на дисках** (`⌘⇧M`): карта зайнятого місця, і для відключених дисків теж, плюс «Винести з Мака» зі звіркою копії.
- **Черга копіювань.** Копії на один диск ідуть по черзі, на різні йдуть паралельно. Є пауза й зміна порядку, а прогрес видно на значку в Dock. Якщо копіюєш на відключений диск, завдання дочекається, поки його підключать.
- **Розвантаження картки.** Вставляєш картку з камери: Rustlift копіює кліпи з перевіркою хешу й каже, чи можна її форматувати.
- **Палітра дій** (`⌘K`), стрибок до теки (`⌘P`), перейменування пачкою (`⌘⇧R`), дублікати на всіх дисках, архіви як теки, безпечне виймання з поясненням, хто тримає диск.
- **Перетворити** (правий клік): картинки, відео для месенджерів, звук, PDF, зміна швидкості звуку.
- **Відправити ▸ Telegram / Google Drive** з посиланням у буфері.
- **Підключитися до сервера** (`⌥⌘K`, меню «Перехід»): SMB, AFP, NFS і WebDAV, як у Finder, а ще **FTP і SFTP**, яких macOS як диски не вміє: їх підключає rclone, без прав адміністратора. Схему можна не писати: за портом Rustlift сам розпізнає, що за сервер. Пароль питає macOS або Rustlift і зберігає Звʼязка ключів, у списку лише адреси. Підключені теки стоять у бічному меню під дисками, `⌘E` від’єднує, при виході все закривається.

## Додаткові функції: за бажанням
Rustlift працює й без них. Кожну можна поставити в **Налаштуваннях (`⌘,`) → Додатково**: кнопка відкриває Термінал зі скриптом, і видно, що саме ставиться.

| Функція | Що ставиться | Розмір |
|---|---|---|
| Відео-колонки, «Медіа», конвертація відео й звуку | ffmpeg (Homebrew) | ≈ 100 МБ |
| Картинки, PDF, архіви 7z/rar | imagemagick, poppler, ghostscript, qpdf, sevenzip… (Homebrew) | ≈ 300 МБ |
| Google Drive | rclone (Homebrew) | ≈ 60 МБ |
| Розмова з Claude у пошуку (`⇧↵`) | Claude Code, потрібна підписка Claude | ≈ 200 МБ |
| Розшифровка мовлення в .txt і .srt | parakeet-mlx (uv) | ≈ 3 ГБ |
| Голос окремо, мінус, барабани, шумодав | audio-separator, ClearerVoice (uv) | ≈ 3,5 ГБ |

Якщо Homebrew ще нема, скрипт спершу спитає, чи його встановити.

## Встановлення
1. Скачай `Rustlift.dmg`, перетягни **Rustlift** у **Applications** і запусти.
2. macOS скаже, що не може перевірити розробника, бо програма підписана власним сертифікатом без нотаризації Apple. Відкрий **System Settings → Privacy & Security** і натисни **Open Anyway**. Це потрібно один раз.
3. Щоб Rustlift бачив усі теки, дай йому **Full Disk Access** (System Settings → Privacy & Security → Full Disk Access).

Rustlift нічого не надсилає в інтернет сам. Мережа потрібна лише для Google Drive, Claude, встановлення додаткових функцій і серверів, які ти підключаєш сам. Налаштування й каталоги дисків лежать у `~/Library/Application Support/Rustlift/`.

## Збірка з коду
```bash
./build.sh            # збирає й ставить /Applications/Rustlift.app
scripts/package.sh    # збирає dist/Rustlift.dmg і dist/Rustlift.zip, /Applications не чіпає
cargo test --release --manifest-path core/Cargo.toml
```
Потрібні Xcode Command Line Tools і Rust (rustup). Якщо в зв'язці ключів є сертифікат `Rustlift Dev`, збірка підписується ним і дозволи macOS не злітають після перезбирання, без нього підпис буде ad-hoc. Інший сертифікат: `RUSTLIFT_SIGN_IDENTITY="Назва" ./build.sh`.

Код: ядро `core/` (Rust, бібліотека `rlcore` з C ABI і JSON), вікно `app/` (Swift, AppKit), перевірки `scripts/validate-*.sh`.

## English
Rustlift is a two-pane file manager for macOS (14+, Apple Silicon) with tabs and search across every disk, including ones that are not plugged in. It also has video columns (duration, resolution, fps, codec), a disk space map, a copy queue, card offload with hash checks, an action palette, batch rename and conversions. **The interface is Ukrainian only for now.** Extra features (ffmpeg, rclone, Claude Code, speech-to-text, stem separation) are optional and installed on request from Settings → Додатково. Download: [Rustlift.dmg](https://github.com/slavashootit/rustlift/releases/latest/download/Rustlift.dmg). On first launch use System Settings → Privacy & Security → Open Anyway (self-signed, not notarised).

## Ліцензія
MIT, див. [LICENSE](LICENSE). Шрифт Fixel постачається за ліцензією OFL (`assets/fonts/Fixel-OFL.txt`).
