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

The homepage uses a WebGL 2 mesh and three transparent WebP images. Both come from the same Blender 5.3 scene in [render_stack.py](render_stack.py). All four files are checked in, so a normal site build only needs Python and Pandoc. After changing the geometry, run

```sh
blender -b --factory-startup --python-exit-code 1 --python website/render_stack.py -- website/assets mesh
blender -b --factory-startup --python-exit-code 1 --python website/render_stack.py -- website/assets
python3 website/build.py
```

The first command uses Blender’s bundled NumPy to export `chip.bin`. The gzip stream contains a `ZXC1` header, two RGBA material maps and the vertex batches. Pins share geometry and have separate instance offsets. The exporter averages 16 samples per texel for the contacts and silicon wiring.

[chip.js](assets/chip.js) filters these maps with mipmaps and, where available, anisotropic filtering. When the contact spacing approaches two display pixels, each group of four pads gradually becomes one larger dot to suppress moiré. The drawing buffer is capped at 1600 pixels wide. It can shrink during sustained slow frames without changing the grid density, then returns to full detail when motion stops.

The second command renders the fallback images. For a quick preview, replace `website/assets` in that command with `website/dist/draft draft` to render smaller PNG files. The image stack stays interactive while the mesh loads and when WebGL is unavailable or loses its context.

## Check the interaction

The lid, die and substrate represent Sender, Operation and Receiver. [stack.js](assets/stack.js) measures the pointer against the fixed illustration area. The CSS variable `--reveal` runs from 0 (closed) to 1 (fully separated) and controls the spacing and label opacity.

- On desktop, move the pointer from the introduction to the chip and back. The layers should separate gradually, then close as you move away.
- Slowly tilt the open chip on a narrow screen and at 125% browser zoom. Check the pad grid and circuit traces for moving stripes. The lid, beveled edges and pins should stay sharp.
- On a phone, start at the top with the chip closed. Scroll down slowly. It should open gradually, reach full separation at the center of the screen and close again as it moves past the center. Hold and drag to tilt it, then release to let it settle back. A quick vertical swipe should still scroll the page. Neither gesture should highlight the artwork or select its labels.
- Tap or use Enter or Space to toggle the view. Escape closes it. With reduced motion enabled, only explicit controls should open the chip.
- Switch between examples in both directions. The underline should follow the selected label, with the explanation and code sliding into place in sequence. The section below should stay put. With reduced motion enabled, the switch should be immediate.
- Open search and the chapter list on a narrow screen. Check keyboard focus after closing search and verify that the collapsed list skips hidden links.
- Block `chip.bin` and reload to test the fallback. Check the three labels and controls again. With JavaScript disabled, the closed package and all three examples should remain visible.
