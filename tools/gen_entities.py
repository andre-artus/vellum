"""Generates src/entities_data.zig from WHATWG HTML5 tests/spec/entities.json."""
import json
from pathlib import Path

root = Path(__file__).resolve().parent.parent
data = json.loads((root / "tests/spec/entities.json").read_text(encoding="utf-8"))

items = []
for k, v in data.items():
    if k.startswith("&") and k.endswith(";"):
        name = k[1:-1].encode("ascii")
        val = "".join(chr(cp) for cp in v["codepoints"]).encode("utf-8")
        items.append((name, val))
items.sort(key=lambda x: x[0])

names = bytearray()
vals = bytearray()
entries = []
for name, val in items:
    entries.append((len(names), len(name), len(vals), len(val)))
    names.extend(name)
    vals.extend(val)

def zig_bytes(b: bytes) -> str:
    lines = []
    for i in range(0, len(b), 24):
        chunk = b[i : i + 24]
        s = "".join(
            chr(c) if 32 <= c < 127 and c not in (34, 92) else f"\\x{c:02x}"
            for c in chunk
        )
        lines.append(f'    "{s}"')
    return " ++\n".join(lines)

out = root / "src/entities_data.zig"
with out.open("w", encoding="utf-8", newline="\n") as f:
    f.write("//! Generated from WHATWG HTML5 entities.json (semicolon-terminated entities only).\n")
    f.write("//! Flat byte tables with sorted u16 offsets: zero pointer relocations, ~36 KB total.\n\n")
    f.write("pub const Entry = struct { name_off: u16, name_len: u8, val_off: u16, val_len: u8 };\n\n")
    f.write("pub const names: []const u8 =\n" + zig_bytes(bytes(names)) + ";\n\n")
    f.write("pub const values: []const u8 =\n" + zig_bytes(bytes(vals)) + ";\n\n")
    f.write("pub const entries = [_]Entry{\n")
    for no, nl, vo, vl in entries:
        f.write(f"    .{{ .name_off = {no}, .name_len = {nl}, .val_off = {vo}, .val_len = {vl} }},\n")
    f.write("};\n")

print(f"Generated {len(entries)} entities: names={len(names)}B values={len(vals)}B")
