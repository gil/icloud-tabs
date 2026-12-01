# icloud-tabs

Lists the Safari tabs open on your other Apple devices (iCloud Tabs) from the command line.

```
$ icloud-tabs
My iPhone	Example Domain	https://example.com/
My iPad	Example Page	https://example.org/page
```

## Safety

This tool never closes, opens, or changes tabs.

- It never opens Safari's real database. It copies `CloudTabs.db` and its `-wal`/`-shm` files to a temp folder, reads the copy read-only, then deletes the copy.
- It does not use AppleScript or accessibility to control Safari.
- The only things it does to Safari: with `--refresh`, when Safari is not running, it launches Safari hidden, then quits it after reading. Quitting works like Cmd+Q, so Safari saves its state as usual.
- It only quits the Safari it launched (same process ID), and only while that Safari is still hidden and in the background. If you open Safari during the refresh, it stays open.

Closing a tab on another device works by writing a row to the `cloud_tab_close_requests` table. This tool never writes to any database.

## Usage

```
icloud-tabs [--refresh [--keep-safari]] [--format tsv|urls|json] [--json]
```

| Option | What it does |
| --- | --- |
| `--refresh` | If Safari is not running, launches it hidden in the background (`open -g -j -a Safari`), waits for it to pull fresh tabs from iCloud, reads, then quits Safari. If Safari is already running, it skips this, because a running Safari already syncs on its own. |
| `--keep-safari` | With `--refresh`, leaves the Safari it launched running. |
| `--format tsv` | Default. One tab per line: device, title, URL, separated by tabs. |
| `--format urls` | URLs only, one per line. |
| `--format json`, `--json` | A JSON array with one object per tab: `{"device": ..., "title": ..., "url": ...}`. |

### How `--refresh` knows the sync finished

When nothing changed in iCloud, Safari's fetch writes nothing to the database, so the files can't tell you it finished. Instead, the tool reads Safari's `CloudTabs` log entries with `log show`. It is done when every `Fetching data from CloudKit` has a matching `devices and close requests were updated from CloudKit`, and nothing new shows up for 3 seconds. It gives up after 30 seconds and prints the last synced tabs.

## Requirements

- macOS with Safari and iCloud Tabs turned on.
- Xcode or the Command Line Tools, for `swiftc`.

### Tested on

| | Version |
| --- | --- |
| macOS | 27.0 (build 26A428), Apple Silicon |
| Safari | 27.0 (22625.1.29.11.27) |
| Swift | 6.4.2 |

The tool depends on things Apple doesn't document: the layout of `CloudTabs.db`, Safari's log messages, and a private macOS function. Any of these can change in another macOS or Safari version.

## Build

```
./build.sh
```

This compiles `Sources/main.swift` into `bin/icloud-tabs` and signs it ad hoc. "Ad hoc" means signed locally, with no Apple developer certificate.

## Give it permission

Safari keeps iCloud Tabs in `~/Library/Containers/com.apple.Safari/Data/Library/Safari/CloudTabs.db`. macOS protects that folder, so the tool needs Full Disk Access.

1. Run `bin/icloud-tabs` in a terminal. It adds itself to the Full Disk Access list (turned off) and opens System Settings on that page.
2. Turn on **icloud-tabs**.
3. Run it again. Your terminal does **not** need Full Disk Access.

Settings only opens when you run the tool by hand in a terminal. When the output is piped or the tool runs from a script, it just prints the error.

If it's missing from the list, click **+**, press Cmd+Shift+G, paste the full path to `bin/icloud-tabs`, and add it.

**After every rebuild, give permission again.** Each build gets a new ad hoc signature, and macOS treats it as a different program. Remove the old entry with **−**, then run the tool to add it back.

Don't move or copy the binary after granting access. The permission is tied to that exact file. To run it from anywhere, add its `bin` folder to your `PATH`.

### Why your terminal doesn't need access

macOS normally checks privacy permissions against the app that started a process. When you run a command in a terminal, macOS checks the terminal's permissions, not the command's.

To avoid that, the tool re-launches itself once at startup using `responsibility_spawnattrs_setdisclaim`. That's a private macOS function, also used by Chromium and LLDB. It tells macOS to check the tool's own permission instead of the terminal's. Because it's private, a future macOS update could break it. If that happens, the tool will print an error instead of reading the tabs.

## Troubleshooting

| Message | Fix |
| --- | --- |
| `No access to .../Safari.` | Give Full Disk Access to `bin/icloud-tabs`. If you just rebuilt it, remove the old entry and add it again. |
| `Safari did not finish an iCloud fetch within 30s.` | Check that you're online and iCloud Tabs is on (System Settings > Apple Account > iCloud > Safari). The output shows the last synced tabs. |
| `Leaving Safari open because it is in use.` | Not an error. You brought Safari forward during the refresh, so the tool left it alone. |
| `Safari is already running ... Skipping refresh.` | Not an error. To force a fresh pull, quit Safari (Cmd+Q) and run with `--refresh` again. |
