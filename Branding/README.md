# Porthole UI artwork

`porthole-icon-paths.json` contains the approved icon paths from the PC repository's `branding/porthole/source/paths.json`. The Connect tab uses that original geometry, including the cursor gap and both reflection stripes.

The sharing control uses the reviewed UI variant: a 19-unit rim in a 380-unit canvas, the original cursor outline scaled to 60%, and smaller reflection stripes. This variant does not replace the app icon or the brand master.

The light and dark PDFs in the app and widget asset catalogs retain vector paths and transparent cursor clearance. The cursor and reflection stripes use Porthole Olive `#B9C78A`. The cursor outline and main ring use black on light surfaces and white on dark surfaces. The Connect tab and widget PDFs have a 32-point canvas with 24-point artwork.

The 1024 px Home Screen icons use the transparent light and dark app-icon exports from the PC brand kit.

To rebuild the PDFs, install Pycairo and run `python3 scripts/export-brand-assets.py`. The app build does not need Python or Cairo. Add `--preview-dir <directory>` to export matching SVGs for visual review.
