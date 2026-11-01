# 7-Zip component

Source: https://github.com/ip7z/7zip/tree/26.05
Pinned revision: b88c6bc09339de32f7d18bbab900686b244f42ba
Upstream version: 26.05

Built from the unmodified upstream source for Apple Silicon using `make -f ../../cmpl_mac_arm64.mak -j4` in `CPP/7zip/Bundles/Alone2`. Cherry blossom invokes this independently signed component only while an archive task is active. Passwords use an anonymous stdin pipe, never command-line arguments.

7-Zip is Copyright (C) 1999-2026 Igor Pavlov, licensed under LGPL 2.1 or later with the exceptions and unRAR restriction described in DOC/License.txt. RAR code is used only for decompression, never for creating RAR archives. Full license texts are bundled in the app, and the corresponding source is included in this repository and available at the URL above.
