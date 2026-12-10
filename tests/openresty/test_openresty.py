"""Exercise the adapter in a real, isolated OpenResty HTTP worker."""
from __future__ import annotations

import argparse
import http.client
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[2]
SUPPORTED = "1.31.9.1"


def request(port: int, path: str) -> dict:
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        connection.request("GET", path)
        response = connection.getresponse()
        body = response.read(1024 * 1024 + 1)
        if len(body) > 1024 * 1024:
            raise AssertionError("OpenResty response exceeded 1 MiB")
        if response.status != 200:
            raise AssertionError("OpenResty returned %d: %r" %
                                 (response.status, body[:8000]))
        return json.loads(body)
    finally:
        connection.close()


def lua_quote(value: str) -> str:
    return json.dumps(value)


def run_fixture(binary: Path, code_cache: bool) -> None:
    with tempfile.TemporaryDirectory(prefix="require-lens-openresty-") as name:
        root = Path(name)
        first = root / "first"
        second = root / "second"
        first.mkdir()
        second.mkdir()
        logs = root / "logs"
        logs.mkdir()
        marker = root / "module-ran.txt"
        (first / "rl_openresty_fixture.lua").write_text(
            "local f = assert(io.open(%s, 'ab'))\n"
            "f:write('first\\n')\n"
            "f:close()\n"
            "return 'first-path'\n" % lua_quote(str(marker)), encoding="utf-8")
        (second / "rl_openresty_fixture.lua").write_text(
            "return 'second-path'\n", encoding="utf-8")

        probe = root / "nginx.conf"
        port_socket = socket.socket()
        port_socket.bind(("127.0.0.1", 0))
        port = port_socket.getsockname()[1]
        port_socket.close()
        enabled = "on" if code_cache else "off"
        diagnostics = ROOT / "src/diagnostics.lua"
        adapter_path = ROOT / "examples/adapters/openresty.lua"
        probe.write_text(
            "worker_processes 1;\n"
            "master_process off;\n"
            "daemon off;\n"
            "error_log stderr notice;\n"
            "pid %s;\n"
            "events { worker_connections 32; }\n"
            "http {\n"
            "  lua_code_cache %s;\n"
            "  lua_shared_dict require_lens_probe 1m;\n"
            "  lua_package_path %s;\n"
            "  server {\n"
            "    listen 127.0.0.1:%d;\n"
            "    access_by_lua_block {\n"
            "      local package_table = rawget(_G, 'package')\n"
            "      if not package_table.loaded.require_lens_test_searcher then\n"
            "        package_table.preload.rl_openresty_preloaded = function()\n"
            "          ngx.shared.require_lens_probe:incr('preload_calls', 1, 0)\n"
            "          return 'preloaded'\n"
            "        end\n"
            "        table.insert(package_table.loaders, 2, function(name)\n"
            "          ngx.shared.require_lens_probe:incr('searcher_calls', 1, 0)\n"
            "          if name == 'rl_openresty_custom' then\n"
            "            return function(module_name)\n"
            "              ngx.shared.require_lens_probe:incr('loader_calls', 1, 0)\n"
            "              return 'custom-result:' .. module_name\n"
            "            end, 'custom-data'\n"
            "          end\n"
            "          if name == 'rl_openresty_searcher_error' then\n"
            "            error('controlled searcher failure')\n"
            "          end\n"
            "          return '\\n\\tcustom searcher miss'\n"
            "        end)\n"
            "        package_table.loaded.require_lens_test_searcher = true\n"
            "      end\n"
            "    }\n"
            "    location /snapshot {\n"
            "      content_by_lua_block {\n"
            "        local rl = dofile(%s)\n"
            "        local adapter = dofile(%s)\n"
            "        assert(rl.register_adapter(adapter))\n"
            "        local result, err = rl.run_adapter('openresty-ngx-lua', 'snapshot', {}, {\n"
            "          allow_execution = true,\n"
            "        })\n"
            "        assert(result, err)\n"
            "        assert(result.outcome == 'ok', result.error or result.outcome)\n"
            "        ngx.header.content_type = 'application/json'\n"
            "        ngx.say(assert(rl.encode_json({\n"
            "          snapshot = result.data,\n"
            "          searcher_calls = ngx.shared.require_lens_probe:get('searcher_calls') or 0,\n"
            "          preload_calls = ngx.shared.require_lens_probe:get('preload_calls') or 0,\n"
            "        })))\n"
            "      }\n"
            "    }\n"
            "    location /trace {\n"
            "      content_by_lua_block {\n"
            "        local rl = dofile(%s)\n"
            "        assert(rl.enable_load_trace({ include_messages = true }))\n"
            "        local ok, value = pcall(require, 'rl_openresty_custom')\n"
            "        local trace = rl.disable_trace()\n"
            "        assert(ok, value)\n"
            "        ngx.header.content_type = 'application/json'\n"
            "        ngx.say(assert(rl.encode_json({\n"
            "          value = value, events = trace.events,\n"
            "          searcher_calls = ngx.shared.require_lens_probe:get('searcher_calls') or 0,\n"
            "          loader_calls = ngx.shared.require_lens_probe:get('loader_calls') or 0,\n"
            "        })))\n"
            "      }\n"
            "    }\n"
            "    location /load {\n"
            "      content_by_lua_block {\n"
            "        local rl = dofile(%s)\n"
            "        assert(rl.enable_load_trace())\n"
            "        local ok, value = pcall(require, 'rl_openresty_fixture')\n"
            "        local trace = rl.disable_trace()\n"
            "        assert(ok, value)\n"
            "        local loaded = rawget(package.loaded, 'rl_openresty_fixture')\n"
            "        ngx.header.content_type = 'application/json'\n"
            "        ngx.say(assert(rl.encode_json({\n"
            "          value = value, loaded = loaded ~= nil, truthy = not not loaded,\n"
            "          events = trace.events,\n"
            "        })))\n"
            "      }\n"
            "    }\n"
            "    location /trace-error {\n"
            "      content_by_lua_block {\n"
            "        local rl = dofile(%s)\n"
            "        assert(rl.enable_load_trace({ include_messages = true }))\n"
            "        local ok, value = pcall(require, 'rl_openresty_searcher_error')\n"
            "        local trace = rl.disable_trace()\n"
            "        ngx.header.content_type = 'application/json'\n"
            "        ngx.say(assert(rl.encode_json({\n"
            "          ok = ok, error_type = type(value), events = trace.events,\n"
            "        })))\n"
            "      }\n"
            "    }\n"
            "  }\n"
            "}\n" % (
                str(logs / "nginx.pid"), enabled,
                lua_quote(str(first / "?.lua") + ";" + str(second / "?.lua") + ";;"),
                port, lua_quote(str(diagnostics)), lua_quote(str(adapter_path)),
                lua_quote(str(diagnostics)), lua_quote(str(diagnostics)),
                lua_quote(str(diagnostics))),
            encoding="utf-8")

        env = {
            "HOME": str(root / "home"),
            "LC_ALL": "C",
            "PATH": "/usr/bin:/bin",
            "TZ": "UTC",
        }
        (root / "home").mkdir()
        output_path = root / "server.log"
        with output_path.open("wb") as output:
            process = subprocess.Popen(
                [str(binary), "-p", str(root) + "/", "-c", str(probe)],
                cwd=str(root), env=env, stdout=output, stderr=subprocess.STDOUT,
                start_new_session=(os.name == "posix"),
            )
            try:
                ready = False
                last_error = None
                for _ in range(100):
                    if process.poll() is not None:
                        break
                    try:
                        request(port, "/snapshot")
                        ready = True
                        break
                    except (OSError, http.client.HTTPException, ValueError) as exc:
                        last_error = exc
                        time.sleep(0.05)
                if not ready:
                    raise AssertionError("OpenResty did not start: %r" % last_error)

                initial = request(port, "/snapshot")
                snapshot = initial["snapshot"]
                assert snapshot["status"] == "ok"
                assert snapshot["observation"] == "cooperative-live"
                assert snapshot["runtime"]["family"] == "ngx_lua"
                assert snapshot["runtime"]["lua_version"] == "Lua 5.1"
                assert snapshot["runtime"]["jit_version"].startswith("LuaJIT 2.1.")
                assert snapshot["runtime"]["ngx_lua_version"] > 0
                assert snapshot["runtime"]["nginx_version"] > 0
                assert snapshot["runtime"]["subsystem"] == "http"
                assert snapshot["runtime"]["openresty_distribution"] \
                    == "not exposed by the public ngx_lua API"
                assert snapshot["package"]["searchers"]["field"] in {"loaders", "searchers"}
                assert str(first / "?.lua") in snapshot["package"]["path"]
                assert str(second / "?.lua") in snapshot["package"]["path"]
                assert initial["searcher_calls"] == 0
                assert initial["preload_calls"] == 0
                assert any(item["name"] == "rl_openresty_preloaded"
                           for item in snapshot["preload"])
                assert any(item["index"] == 2
                           for item in snapshot["package"]["searchers"]["entries"])
                assert not marker.exists(), "snapshot executed a target module"

                traced = request(port, "/trace")
                assert traced["value"] == "custom-result:rl_openresty_custom", traced
                assert traced["searcher_calls"] >= 1
                assert traced["loader_calls"] == 1
                assert any(event["kind"] == "searcher-start"
                           and event["module"] == "rl_openresty_custom"
                           for event in traced["events"])
                assert any(event["kind"] == "loader-finish"
                           and event["module"] == "rl_openresty_custom"
                           for event in traced["events"])

                failed = request(port, "/trace-error")
                assert failed["ok"] is False
                assert failed["error_type"] == "string"
                assert any(event["kind"] == "searcher-error"
                           and event["module"] == "rl_openresty_searcher_error"
                           for event in failed["events"])

                first_load = request(port, "/load")
                second_load = request(port, "/load")
                assert first_load["value"] == "first-path"
                assert second_load["value"] == "first-path"
                assert first_load["loaded"] and first_load["truthy"]
                if code_cache:
                    assert marker.read_text(encoding="utf-8").splitlines() == ["first"]
                    assert not any(event["kind"].startswith(("searcher-", "loader-"))
                                   for event in second_load["events"])
                else:
                    assert marker.read_text(encoding="utf-8").splitlines() == ["first", "first"]
                    assert any(event["kind"] == "loader-finish"
                               and event["module"] == "rl_openresty_fixture"
                               for event in second_load["events"])
                print("OpenResty %s lua_code_cache %s integration: PASS" %
                      (SUPPORTED, enabled))
            finally:
                if process.poll() is None:
                    process.send_signal(signal.SIGTERM)
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        if os.name == "posix":
                            os.killpg(process.pid, signal.SIGKILL)
                        else:
                            process.kill()
                        process.wait(timeout=5)
        log = output_path.read_bytes()
        if len(log) > 1024 * 1024:
            raise AssertionError("OpenResty server log exceeded 1 MiB")
        if process.returncode not in (0, -signal.SIGTERM):
            raise AssertionError("OpenResty exited with %d:\n%s" %
                                 (process.returncode, log.decode("utf-8", "replace")[-8000:]))


def integration(binary: Path) -> None:
    version_output = subprocess.run(
        [str(binary), "-V"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"}, timeout=10,
        check=False).stdout.decode("utf-8", "replace")
    match = re.search(r"nginx version: openresty/([0-9.]+)", version_output)
    if not match or match.group(1) != SUPPORTED:
        raise ValueError("expected OpenResty %s, got:\n%s" %
                         (SUPPORTED, version_output[:1000]))
    run_fixture(binary.resolve(), True)
    run_fixture(binary.resolve(), False)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--openresty", type=Path, required=True)
    args = parser.parse_args()
    if not args.openresty.is_file():
        parser.error("OpenResty executable does not exist: %s" % args.openresty)
    integration(args.openresty.resolve())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
