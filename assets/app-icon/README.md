# MuxHaven app icon

The selected **Session Layers** design uses three teal terminal panes and an ivory prompt on an ivory tile. `master.png` is the approved opaque artwork; `GENERATION.md` records its generation prompt and provenance. `preview.png` is the exported 1024px transparent macOS icon.

## Regenerate

On macOS, from the repository root:

```sh
bash scripts/app/export-icon.sh
bash scripts/build-app.sh
```

The exporter applies a smooth rounded tile mask and transparent margins, then produces the standard 16, 32, 128, 256 and 512 point representations at 1x and 2x, including the 1024px representation. It updates `scripts/app/AppIcon.icns.base64`, the resource consumed by the existing signed application packaging workflow. Normal application builds do not require regenerating the artwork.

The source artwork was generated with the built-in image_gen tool. Export uses only macOS CoreGraphics, ImageIO and iconutil; no third-party imaging dependencies are required.
