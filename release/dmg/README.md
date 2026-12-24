# Tivano installer window

The Finder window people see when they open a Tivano DMG. `scripts/package_dmg.sh` stages these pre-baked
files into every release DMG; nothing is rendered at release time.

| File | On the DMG | Purpose |
| --- | --- | --- |
| `installer-background.tiff` | `/.background.tiff` | 1x and 2x window artwork (a static picture) |
| `installer-DS_Store.base64` | `/.DS_Store` | Window size, icon positions, background link |
| `applications-icon.png` | icon of `/Applications` | Applications, drawn as part of the scene |
| `applications_alias.swift` | creates `/Applications` | Finder alias that carries the icon; a symlink cannot |

Keep these in step, or Finder falls back to a plain window:

- The volume is named `Tivano`, the app `Tivano.app` and the alias `Applications`.
- Do not add other visible files to the DMG root: they would land on the artwork. License texts ship inside the app.
- Never hide the app's extension on the DMG: that writes metadata onto the bundle and breaks strict signature checks.

The artwork, layout and this packaging script are shared by the Hushwood apps and generated from
`scripts/installer` in the `hushwood-studio` repository. Change them there, then re-bake:

```bash
scripts/installer/bake.sh tivano <this directory>
```
