import json
import sys


def check(obj, key, raw):
    hex_key = key + "_hex"
    if hex_key in obj:
        assert bytes.fromhex(obj[hex_key]) == raw, (key, obj[hex_key], raw)
    else:
        assert obj[key].encode("utf-8") == raw, (key, obj[key], raw)


with open(sys.argv[1], "rb") as handle:
    doc = json.loads(handle.read().decode("utf-8"))
with open(sys.argv[2], "rb") as handle:
    raw_path = handle.read()
with open(sys.argv[3], "rb") as handle:
    raw_executable = handle.read()

assert doc["candidates"], "test report has no candidate"
check(doc["candidates"][0], "path", raw_path)
check(doc["runtime"], "executable", raw_executable)
json.dumps(doc, ensure_ascii=False)
