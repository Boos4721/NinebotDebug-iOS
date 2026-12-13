# App icon

`AppIcon.svg` is the editable source for the navy and cyan instrument icon. The final 1024 × 1024 opaque PNG is in `Assets.xcassets/AppIcon.appiconset/AppIcon.png`.

Render on macOS with Quick Look, then remove the alpha channel for the iOS asset:

```sh
qlmanage -t -s 1024 -o /tmp Design/AppIcon.svg
magick /tmp/AppIcon.svg.png -background '#091927' -alpha remove -alpha off -strip PNG24:Assets.xcassets/AppIcon.appiconset/AppIcon.png
```

Image generation was attempted through the requested `gpt-image-2` API, which returned HTTP 554. The shipped icon is the original SVG artwork rendered locally. The requested direction was a cyan display frame, white speedometer needle and electric pulse on midnight navy, with no text, watermark, or rounded outer corners.
