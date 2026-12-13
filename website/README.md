# zigexec website

[English site](https://perdixky.github.io/zigexec/) · [中文网站](https://perdixky.github.io/zigexec/zh/)

## Preview

Use Python 3.11+ and Pandoc 3.11. From the repository root, run

```sh
python3 website/build.py
python3 -m http.server 8000 --bind 127.0.0.1 --directory website/dist
```

Visit [localhost](http://127.0.0.1:8000/). Rebuild after edits. The generator checks links, section anchors and repository file paths before deployment.

## Update a chapter

Edit the matching Markdown files in [docs](../docs). Keep a title, a blank line, the language links and another blank line above the chapter. Add new bilingual chapters to `GROUPS` in [build.py](build.py). English routes start at `/` and Chinese routes at `/zh/` relative to the project site.

The site documents the development version. The release badge and compiler version come from `build.zig.zon` and `.zigversion`. Source links point to the commit used by GitHub Actions (`GITHUB_SHA`) and default to `main` in local previews. The homepage extracts its pipeline example from the first code block in each language's pipeline guide. Update both guides and the migration notes when the API changes.

## Publish

[GitHub Actions](../.github/workflows/pages.yml) builds the site from changes on `main` and publishes the static artifact to Pages. The workflow can also be run manually. Keep `dist/` out of Git.

The Latin font subsets come from Fontsource. The [Geist](assets/geist-LICENSE.txt) and [Geist Mono](assets/geist-mono-LICENSE.txt) licenses travel with the font files.

## Rebuild the illustration

The homepage shows an exploded chip package. Blender 5.3 renders the metal lid, patterned silicon die and substrate with a pin grid as three transparent WebP files. The images are checked in, so a normal site build only needs Python and Pandoc. To change the geometry, materials or lighting, edit [render_stack.py](render_stack.py) and run

```sh
blender -b --factory-startup --python-exit-code 1 --python website/render_stack.py -- website/assets
python3 website/build.py
```

For a quick preview, replace `website/assets` with `website/dist/draft draft` to render smaller PNG files. Keep the shared camera angle and aspect ratio across the three layers. The highlights in [site.css](assets/site.css) use the lid and die images as masks.

## Check the interaction

The lid, die and substrate represent Sender, Operation and Receiver. [stack.js](assets/stack.js) measures the pointer against the fixed illustration area. The CSS variable `--reveal` runs from 0 (closed) to 1 (fully separated) and controls the spacing and label opacity.

- On desktop, move the pointer from the introduction to the chip and back. The layers should separate gradually, then close as you move away.
- On a phone, start at the top with the chip closed. Scroll down slowly. It should open gradually, reach full separation at the center of the screen and close again as it moves past the center. Hold and drag to tilt it, then release to let it settle back. A quick vertical swipe should still scroll the page. Neither gesture should highlight the artwork or select its labels.
- Tap or use Enter or Space to toggle the view. Escape closes it. With reduced motion enabled, only explicit controls should open the chip.
- Switch between examples in both directions. The underline should follow the selected label, with the explanation and code sliding into place in sequence. The section below should stay put. With reduced motion enabled, the switch should be immediate.
