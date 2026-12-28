# Third-party notices

CADQuickLook uses [Open CASCADE Technology](https://dev.opencascade.org/) 7.9.3, distributed under the GNU Lesser General Public License 2.1 with the Open CASCADE exception.

The macOS release archive dynamically links Open CASCADE libraries. The iOS development target statically links Open CASCADE built by `script/build_ios_occt.sh`. Source and build instructions for the corresponding version are available from the [Open CASCADE repository](https://github.com/Open-Cascade-SAS/OCCT/tree/V7_9_3).

The full Open CASCADE license is included with its source distribution.

The macOS app bundles [Sparkle](https://sparkle-project.org/) 2.9.6 for software updates, distributed under the MIT License. Sparkle additionally includes Ed25519 code by Daniel J. Bernstein et al. (public domain) and the bspatch/bsdiff code by Colin Percival (BSD 2-Clause); see Sparkle's LICENSE file.

Release archives also include these dynamically linked dependencies:

- [oneTBB](https://github.com/uxlfoundation/oneTBB), Apache License 2.0
- [FreeType](https://freetype.org/license.html), FreeType License or GNU GPL 2.0
- [libpng](http://www.libpng.org/pub/png/src/libpng-LICENSE.txt), libpng License
