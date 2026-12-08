# Platform support

The portable launcher requires Python 3.9+ and stock PUC Lua 5.3, 5.4 or 5.5.
Linux also has a shell launcher with deeper ELF inspection.

The Linux shell launcher requires `/bin/sh`, GNU `stat` and GNU `readelf`.

| System | Launcher | Native module checks |
| --- | --- | --- |
| Linux x86-64 | Shell or portable Python | The shell launcher checks ELF identity, entry points and Lua C API imports with GNU `readelf`. |
| Linux ARM64 | Portable Python | Identifies ELF files; export and import checks are unavailable. |
| macOS x64 and ARM64 | Portable Python | Checks Mach-O architecture and file type; inspects symbols with `/usr/bin/nm`. |
| Windows x64 and ARM64 | Portable Python | Checks PE architecture and DLL type; inspects symbols when LLVM is installed. |

The release workflow tests Lua 5.3.6, 5.4.8 and 5.5.1 on its hosted runners.
Unknown or unavailable native evidence is reported as uncertain.
