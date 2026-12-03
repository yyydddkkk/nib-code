# libvaxis cell storage overlays

`Screen.zig` and `InternalScreen.zig` are based on libvaxis 0.6.0 (`0620b34`), under the adjacent license. `patchedVaxis` in `build.zig` overlays them and routes renderer reads, fills and copies through their storage API. Reconcile both files with upstream when updating the pin.

The live grid stays dense. It retains the original grapheme slice, width, style, wrapping and scale. An entry keyed by cell position holds the full hyperlink and image placement only when present. The diff loop compares plain cells in place and expands them only when drawing; writes, fills and copies go through `Screen` to keep metadata in sync; direct `buf` access is for style and flags only. The previous frame still owns copies of grapheme and hyperlink bytes. It allocates hyperlink storage only for cells that have held a link. Image placement remains a live-frame operation, and nib's separate Kitty placement ownership is unchanged.

On x86-64 the live backing cell is 56 bytes (was 136) and the previous-frame backing cell is 72 bytes (was 128), excluding out-of-line data. These overlays serve nib's Zig module, not the dependency's C ABI. The storage and renderer tests are in `src/tui/cell_storage_test.zig`.
