<img src="Resources/Mewty.svg" width="64" alt="Mewty">

# Mewty

*Many agents. One little cat.*

A native macOS terminal built on [Ghostty](https://ghostty.org).

Claude Code · Pi · Agy

## Your first agent

Run the command you already know.

`claude` · `pi` · `agy`

End of tutorial.

Mewty organizes your sessions and leaves your agents alone.

## The little cat 🐈‍⬛

It sits beside your terminal and keeps you company.

It never touches your configs or plants hooks. It only watches.

Yellow breathes while working; steady yellow waits on background scripts. Green means done. Red brings a gentle tap when you're needed.

- **Two dark themes**: **One Dark** (solid default) and **Ink Mist** (warm ivory on ink charcoal with subtle frosted-glass chrome; terminal canvas stays solid).
- **Shell & SSH tabs**: plain tabs show the current working directory; connecting over `ssh` switches to a server icon and hostname automatically.
- **Ghostty inheritance**: inherits your Ghostty config (including `config-file` includes); Mewty only overrides font family/size (when set), cursor blink, scrollback limit, and active theme colors.
- **Core shortcuts**: `⌘T` / `⌘N` new tab · `⌘⇧T` new agent tab · `⌘1–9` jump tab · `⌘⇧P` command palette (`!` needs attention, `>` commands) · `⌘⇧U` next needing attention · `⌘⇧I` Inbox · `⌘⇧R` Details (`Info` & `Prompts`) · `⌘,` Settings · `⌘K` clear screen.

## Install

Requires **macOS 14+** on **Apple Silicon (`arm64`)**.

1. Download `Mewty-<version>-macos-arm64.dmg` (or `.zip`) from [GitHub Releases](https://github.com/mintmilk/mewty/releases).
2. Drag `Mewty.app` into `/Applications`.
3. Releases are currently ad-hoc signed (not notarized with an Apple Developer ID). Before opening the first time, clear the macOS quarantine attribute:

```sh
xattr -dr com.apple.quarantine /Applications/Mewty.app
```

Optional — link the `mew` launcher into your `PATH` to open directories from any terminal (`mew .` or `mew /path/to/project`):

```sh
mkdir -p "$HOME/.local/bin"
ln -sf /Applications/Mewty.app/Contents/Resources/mew "$HOME/.local/bin/mew"
```

### Build from source

Requires Apple Swift 6.2+ (`xcode-select --install`, no local Zig toolchain needed):

```sh
./scripts/bundle-app.sh install
```

## License

[MIT](LICENSE). Terminal emulation is powered by [Ghostty](https://ghostty.org).
