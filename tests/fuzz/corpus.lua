-- Small regression seed corpus for the bounded Lua and ELF text parsers.
return {
  "\127ELF",
  "\127ELF\2\1\1" .. string.rep("\0", 12),
  "\27Lua",
  "\27LJ\2",
  "--[=[ unterminated long comment",
  "local s = [====[unterminated long string",
  "require(\"a.b\") require(name) require[[bad\\x]]",
  "Dynamic section at offset 0x10 contains 4 entries:\n"
    .. " 0x0000000000000001 (NEEDED) Shared library: [libx.so]\n",
  "Symbol table '.dynsym' contains 2 entries:\n"
    .. "   Num: Value Size Type Bind Vis Ndx Name\n"
    .. "     0: 0000000000000000 0 NOTYPE LOCAL DEFAULT UND\n",
}
