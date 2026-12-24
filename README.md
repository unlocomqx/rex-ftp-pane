# FTP Pane for Rex

A side panel for SFTP, FTP and FTPS in the [Rex](https://www.superlogical.com/rex) terminal. A port of [tern-ftp-pane](https://github.com/unlocomqx/tern-ftp-pane).

```
 Test  sftp://demo@localhost:2222
  Esc Hosts   ⌫ Up   r Refresh   ~ Root   l Go to   / Filter   n New file   N New folder
  U Upload files   s SSH   E Edit host   ? Keys
 /upload/site
 Name ↑                                                         Size  Modified
 assets/                                                              2026-12-24 16:09
›index.html                                                     1.2 KB  2026-12-24 16:13
 readme.txt                                                       96 B  2026-12-24 16:09

  ⏎ Open   d Download   u Upload local copy   e Edit local   c Compare with local   R Rename
  x Delete   y Copy path
 ~/Sites/site  ⇄  /upload/site  · upload on save
  D Download all   P Upload all   C Compare   L Log
```

- Saved hosts, with passwords in the macOS Keychain (service `rex-ftp-pane`), never in plugin files
- Browse, filter and sort; mark several rows and download, upload or delete them in one go
- Open a file to edit it; with **Upload on save**, changes go back to the server
- Create files and folders, rename, upload new files from your Mac
- Compare a file with its local copy, or a whole mapped folder both ways
- **Download all** and **Upload all** between a remote folder and a local one. They never delete anything
- Warns before an upload replaces a file that changed on the server since you had it
- Transfers show progress and can be stopped. A stopped download never replaces your local copy
- SSH session in the open folder (SFTP hosts)

## Install

Needs macOS and Rex server **1.1.0-preview.4** or later (Rex: Settings → Server → Server Version → Preview). Rex's block API is experimental, so a Rex update can break this.

```sh
git clone https://github.com/unlocomqx/rex-ftp-pane.git
cd rex-ftp-pane
./install.sh --link
```

The script installs `lftp` with Homebrew if it's missing, links `lua/rex_ftp_pane` into `~/.config/rex`, adds one line to your `init.lua`, and reloads Rex's configuration. Without `--link` it keeps its own clone in `~/.local/share/rex-ftp-pane`; run it again to update.

Open the panel from the command palette with **FTP: Open panel**, or:

```sh
rex block new com.unlocomqx.ftp.panel
```

To open it with a key, add this to `init.lua`:

```lua
rex.bind("cmd+shift+u", "ftp_open_panel")
```

### Settings

Press `,` in the panel:

- **Open files with**: the Mac's default app, an installed editor, or your own command, in its own window or in a split. At first, `$VISUAL`, `$EDITOR` or `vi` in a split
- **Upload on save**, **Warn before overwriting** and **Exclude**: what new hosts start with

To set what opens files in `init.lua` instead (a choice made in the panel wins):

```lua
require("rex_ftp_pane").setup({ open = { "zed" } })
```

## Keys

Press `?` in the panel for this list. Everything also works with the mouse: click, double-click, right-click, ⌘-click, ⇧-click, wheel, and column headers to sort.

| Files | |
| --- | --- |
| ↑ ↓, `j` `k` | Move. With Shift, extend the selection |
| Space, `a` | Mark a row, mark all |
| Return | Open a folder, or download a file and open it |
| ⌫, `h` | Parent folder |
| `l`, `:` | Type a path. Tab completes folder names |
| `/` | Filter |
| `d`, `u` | Download, upload local copy |
| `U` | Upload files from your Mac |
| `e`, `c` | Edit local copy, compare with local |
| `n`, `N` | New file, new folder |
| `R`, `x` | Rename, delete (asks first) |
| `y`, `Y` | Copy path, copy folder path |
| `s` | SSH session here |
| `D`, `P`, `C` | Download all, upload all, compare both ways |
| `t`, `L` | Stop transfers, show the log |
| `1` `2` `3` | Sort by name, size, modified |
| `,` | Settings |
| `E`, `r`, `~` | Edit host, refresh, host's remote folder |
| Esc | Clear marks, then the filter, then back to hosts |

| Hosts | |
| --- | --- |
| Return, `+` | Connect, add |
| `E`, `D`, `x` | Edit, duplicate, delete |
| `,` | Settings |

## Scripting

```sh
rex block call -b BLOCK connect '{"host":"Test"}'
rex block call -b BLOCK go_to '{"path":"/var/www"}'
rex block call -b BLOCK status
```

## Notes

- Transfers run through `lftp`. Passwords reach `lftp` and the Keychain on standard input, not as arguments.
- SFTP checks host keys. A new key shows its fingerprint and asks before trusting it; a changed key is refused. Keys in `~/.ssh/known_hosts` count too.
- Blank password with SFTP uses your SSH keys.
- FTP sends passwords and files unencrypted. Use SFTP or FTPS where you can.
- Closing the panel or reloading Rex's configuration ends its transfers within about a minute and a half.
- Data is in `~/Library/Application Support/rex-ftp-pane`.
- Upload on save misses files saved while a folder download is running.

## Tests

```sh
docker run -d --name ftp-pane-demo -p 2222:22 atmoz/sftp demo:demo:::upload
tests/e2e.sh
```

Starts its own Rex server in a temporary folder; your Rex sessions, hosts and Keychain items aren't touched.

## License

MIT. See [LICENSE](LICENSE).
