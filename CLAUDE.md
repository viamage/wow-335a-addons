# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

The live `Interface/AddOns` directory of a World of Warcraft **3.3.5a (WotLK, Interface 30300)** client run through Lutris/Wine, version-controlled as the shared addon set of the Ciemnosc guild. It is not one project: each top-level directory is an independent third-party addon (Lua 5.1 + XML, loaded by the game client), vendored as-is from its upstream release.

Git history consists of two kinds of commits: adding whole addons, and small local compatibility patches to them.

## Working here

- There is no build, lint, or test suite. The game client is the only real runtime; changes take effect after `/reload` in game (or a client restart when a `.toc` or the file list changes). Lua errors are caught in game by `!Swatter`; the client also writes to `../../Logs` and `../../Errors`.
- The only offline check available is a syntax check with the matching Lua version: `luac5.1 -p path/to/File.lua` (or `lua5.1`). Do not use the default `lua`/`luac` — WoW 3.3.5a is Lua 5.1, and code must not use later syntax or stdlib (no `goto`, no integer division, no `table.unpack`; use `unpack`, `strsplit`, `tinsert`, etc.).
- The WoW API available is the 3.3.5a one. Do not use APIs introduced in Cataclysm or later (e.g. `C_*` namespaces, `C_Timer`), and do not assume later-era globals exist.
- Per-user settings (SavedVariables) live outside the repo in `../../WTF/Account/...`; they are not versioned and should not be edited as part of addon changes.

## Conventions for changes

- **Keep local patches minimal and surgical.** These are upstream addons; the existing fixes (`GearScore`, `HealBot`, `Chatter`) are small nil-guards and defensive checks around the failing line, not refactors. Follow that style so a patch stays easy to re-apply if an addon is replaced with a newer upstream copy.
- **Preserve each file's existing line endings.** Most addon files are CRLF, a sizeable minority are LF, and a few are mixed. Do not normalize; a whole-file EOL change buries the real diff.
- **Do not edit `Blizzard_*` directories.** They contain only `.pub` signature files belonging to the client's built-in UI modules.
- Existing local patches report problems with `print("|cffff0000<Addon> Error: ...|r")` and return early rather than raising.

## How the addons fit together

- **Load unit = `.toc` file.** `<Addon>/<Addon>.toc` lists metadata (`## Interface`, `## Dependencies`/`## RequiredDeps`, `## OptionalDeps`, `## LoadOnDemand`, `## SavedVariables`) followed by the ordered list of `.lua`/`.xml` files to load. A new file does nothing until it is added to the `.toc` (or to an `.xml` the `.toc` includes). Paths use backslashes.
- **Out-of-date TOCs.** A handful of addons (`GearScore`, `BonusScanner`, `Gatherer`, `Gatherer_HUD`, `SlideBar`, `!Swatter`) declare `## Interface: 40000`; they only load with "Load out of date AddOns" enabled, and they are the usual suspects for code that expects Cataclysm-era globals. The `GearScore/Frame.xml` patch (guarding `PAPERDOLL_STAT*` tables and dropping `StatGroupTemplate`) is exactly this kind of fix.
- **Shared libraries are duplicated, not shared by path.** `Ace3/` is a standalone copy, but most addons also embed their own `Libs/` (or `libs/`) with LibStub, CallbackHandler, Ace3 modules, LibSharedMedia, etc. LibStub resolves these at runtime to the highest version loaded by any addon, so editing one embedded copy is unreliable — the version that actually runs may come from another addon. Fix bugs in addon code, not in an embedded library copy.
- **Suites with a core + modules**, wired by TOC dependencies and often load-on-demand:
  - `DBM-Core` + `DBM-GUI` + per-instance `DBM-*` modules
  - `Atlas` + `Atlas_*` map packs; `AtlasLoot` + `AtlasLoot_*` loot tables + `AtlasLootFu`
  - `Auc-Advanced` (Auctioneer core) + `Auc-*` modules, `BeanCounter`, with `Stubby`, `SlideBar`, `!Swatter` as Norganna support addons
  - `Bagnon` + `Bagnon_*`; `TidyPlates` + theme addons; `Scrap` + `Scrap_*`; `Overachiever` + `Overachiever_*`; `OmniCC` + `OmniCC_Config`; `VuhDo` + `VuhDoOptions`; `Carbonite` + `Carbonite*` data addons
  - `GearScore` hard-depends on `BonusScanner`
- Addons span three framework generations: Ace3/LibStub (most), Ace2/Dongle (`Clique`, `ExplorerCoords`' Astrolabe, FuBar plugins), and plain global-function style with XML frames (`HealBot`, `GearScore`, `MoveAnything`). Match the style of the addon being edited.
