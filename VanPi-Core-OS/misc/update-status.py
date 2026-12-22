#!/usr/bin/env python3
"""Serve one update's progress and log independently of Node-RED."""

import json
import os
from pathlib import Path
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


PAGE = """<!doctype html>
<html lang="de"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>VAN PI Update</title>
<style>
body{margin:0;background:#101918;color:#e4eeeb;font:16px system-ui,sans-serif}
main{max-width:1000px;margin:40px auto;padding:0 24px}h1{font-size:30px}
progress{width:100%;height:12px;accent-color:#69d8ad}#status{font-size:20px}
ol{padding-left:24px;line-height:1.8}pre{background:#07100f;padding:20px;
height:40vh;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere;font-size:13px}
a{color:#91e7c4}#dashboard{display:block;width:fit-content;background:#91e7c4;
color:#07100f;text-decoration:none;padding:14px 22px;border-radius:6px;margin:28px 0}
[hidden]{display:none!important}.muted{color:#a1b7b0}#dashboard:disabled{opacity:.55;cursor:not-allowed}
</style><main><h1>VAN PI Update <span id="version"></span></h1>
<p id="status" role="status">Status wird geladen …</p><progress id="progress" value="0" max="14"></progress>
<ol id="steps"></ol><p id="connection" class="muted"></p>
<h2>Protokoll</h2><a href="/log" download="vanpi-update.log">Logdatei herunterladen</a>
<pre id="log" tabindex="0"></pre><button id="dashboard" type="button" hidden disabled>Zur&#252;ck zum Node-RED-Dashboard (60 s)</button></main>
<script>
const text=(id,value)=>document.getElementById(id).textContent=value;
let rebootTimer=null,dashboardTarget='';
function startDashboardCountdown(rebootAt){
 const button=document.getElementById('dashboard');
 if(rebootTimer)return;
 const tick=()=>{
  const remaining=Math.max(0,Math.ceil(rebootAt-Date.now()/1000));
  button.textContent=remaining?`Zurück zum Node-RED-Dashboard (${remaining} s)`:'Zurück zum Node-RED-Dashboard';
  button.disabled=remaining>0;
  if(remaining===0)clearInterval(rebootTimer);
 };
 button.onclick=()=>{if(!button.disabled)location.assign(dashboardTarget);};
 tick();rebootTimer=setInterval(tick,250);
}
async function poll(){
 try{
  const response=await fetch('/api/status',{cache:'no-store'});
  if(!response.ok)throw Error();
  const state=await response.json();
  text('version',state.version);text('status',state.message);
  const bar=document.getElementById('progress');bar.max=state.total;bar.value=state.step;
  document.getElementById('steps').replaceChildren(...state.history.map(step=>{
   const item=document.createElement('li');item.textContent=step;return item;
  }));
  const log=document.getElementById('log'),bottom=log.scrollHeight-log.scrollTop-log.clientHeight<50;
  log.textContent=state.log;if(bottom)log.scrollTop=log.scrollHeight;
  text('connection',state.result==='running'?'Wird alle zwei Sekunden aktualisiert.':
   state.result==='success'?'Neustart läuft. Dashboard-Link wird nach 60 Sekunden freigegeben.':'Details stehen im Protokoll.');
  const link=document.getElementById('dashboard');link.hidden=state.result!=='success';
  const target=new URL(location.href);target.port='1880';target.pathname='/ui';target.search='';target.hash='';
  dashboardTarget=target.href;if(state.result==='success')startDashboardCountdown(state.reboot_at);
 }catch{ text('connection','Verbindung unterbrochen. Der Status wird erneut abgefragt.'); }
 setTimeout(poll,2000);
}poll();
</script></html>"""


def write_state(directory, version, step, total, result, message):
    state_file = directory / "status.json"
    previous = json.loads(state_file.read_text(encoding="utf-8")) if state_file.exists() else {}
    history = previous.get("history", [])
    if result == "running" and step > previous.get("step", 0):
        history.append(message)
    state = dict(version=version, step=step, total=total, result=result,
                 message=message, history=history, updated=time.time())
    if result == "success":
        state["reboot_at"] = time.time() + 60
    temporary = directory / "status.json.tmp"
    temporary.write_text(json.dumps(state), encoding="utf-8")
    temporary.replace(state_file)


def serve(directory, port):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            route = self.path.split("?", 1)[0]
            if route == "/":
                data, kind = PAGE.encode("utf-8"), "text/html; charset=utf-8"
            elif route == "/api/status":
                state = json.loads((directory / "status.json").read_text(encoding="utf-8"))
                with (directory / "update.log").open("rb") as log:
                    log.seek(max(0, os.fstat(log.fileno()).st_size - 131072))
                    state["log"] = log.read().decode("utf-8", errors="replace")
                data, kind = json.dumps(state).encode(), "application/json; charset=utf-8"
            elif route == "/log":
                with (directory / "update.log").open("rb") as log:
                    length = os.fstat(log.fileno()).st_size
                    self.headers_for("text/plain; charset=utf-8", length)
                    # Bound the response to the size advertised while the log grows.
                    while length:
                        chunk = log.read(min(length, 65536))
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        length -= len(chunk)
                return
            else:
                self.send_error(404)
                return
            self.headers_for(kind, len(data))
            self.wfile.write(data)

        def headers_for(self, kind, length):
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(length))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Security-Policy",
                             "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'")
            self.end_headers()

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(("0.0.0.0", port), Handler) as server:
        (directory / "status-ready").touch()
        server.serve_forever()


if __name__ == "__main__":
    mode, folder, *arguments = sys.argv[1:]
    folder = Path(folder)
    if mode == "write":
        version, step, total, result, message = arguments
        write_state(folder, version, int(step), int(total), result, message)
    elif mode == "serve":
        serve(folder, int(arguments[0]))
