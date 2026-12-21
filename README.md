# tc4mac Markdown plugin (viewer sample)

A [tc4mac](https://tc4mac.com) viewer plugin built against
[tc4mac-plugin-sdk](https://github.com/lagueux/tc4mac-plugin-sdk) 3.0.0:
Markdown files render as a formatted page in Lister (F3) and Quick View (⌃Q).

## Build and install

```
./make-plugin.sh
```

That produces `Markdown.tc4mplugin`. In tc4mac open **Configuration ▸ Plugins ▸
Install…**, choose it, then switch it on.

## What to look at

A viewer plugin does **not** draw. It converts the file into something the
host already renders and hands that back, which is why it inherits Lister's
find, print, copy and appearance instead of reimplementing them — and why no
view is ever shared across the process boundary.

- `main.swift` — implements `ViewerPlugin` (`priority(forFileAt:prefix:)` and
  `render(fileAt:options:)`) and hands it to `PluginServer`, which runs the
  wire framing, `hello` handshake, request dispatch and `cancel` handling.
- `MarkdownRenderer.swift` — the conversion on Foundation's CommonMark parser,
  kept pure and tested, checking `Task.checkCancellation()` across lines and
  runs so a host `cancel` aborts a long render cleanly.

A few decisions worth copying into your own viewer:

**Answer honestly about files you half-recognise.** `.md` returns
`.preferred`; a file that merely *starts* like Markdown returns `.fallback`,
which beats a hex dump but loses to anything that really knows the format.

**Quick View shares the converted page here — or you can return a cheaper
one.** `render(fileAt:options:)` receives `ViewerOptions.quickView` when the
preview follows the panel cursor; conversion is fast enough that this sample
returns the same HTML in both modes, while heavier viewers can return `.text`
or a summary for Quick View.

**Support cancellation on long renders.** When tc4mac abandons a request and
sends `cancel`, `PluginServer` cancels the Swift task running `render` and
maps `CancellationError` to `PluginError.cancelled`. (`ViewerPlugin.render`
receives no `PluginHostServices` in SDK 3.0, so keep-alive progress frames are
not available to viewers yet.)

The renderer strips raw HTML outside code spans and escapes everything it
emits, so a document containing markup cannot inject it into the rendered
page — a viewer plugin sees untrusted files by definition.

## Licence

MIT. See `LICENSE`.
