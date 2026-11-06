"""Run the SDK analysis-server protocol with an explicit D-drive cache.

This preserves the original full C drive; it does not modify the SDK or clear
existing caches. All diagnostics, including lint infos, are treated as failures.
"""
import argparse
import json
from pathlib import Path
import queue
import subprocess
import threading
import time

parser = argparse.ArgumentParser()
parser.add_argument('--workspace', type=Path, default=Path.cwd())
parser.add_argument('--cache', type=Path, required=True)
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
root = args.workspace.resolve()
assert root.drive.upper() == 'D:' and args.cache.resolve().drive.upper() == 'D:'
args.cache.mkdir(parents=True, exist_ok=True)
args.output.parent.mkdir(parents=True, exist_ok=True)
sdk = Path('D:/codex-toolchains/flutter/bin/cache/dart-sdk')
diagnostics = {}
messages = queue.Queue()
with args.output.with_suffix('.stderr.log').open('w', encoding='utf-8') as stderr:
    process = subprocess.Popen([str(sdk / 'bin/dart.exe'),
        str(sdk / 'bin/snapshots/analysis_server.dart.snapshot'),
        '--cache=' + str(args.cache.resolve()),
        '--packages=' + str(root / '.dart_tool/package_config.json'),
        '--protocol=analyzer', '--client-id=bandu-cache-isolated-check'],
        cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr,
        text=True, encoding='utf-8', bufsize=1)
    def read():
        for line in process.stdout:
            messages.put(line)
        messages.put(None)
    threading.Thread(target=read, daemon=True).start()
    def send(request):
        process.stdin.write(json.dumps(request) + '\n')
        process.stdin.flush()
    started = accepted = False
    analyzing = True
    started_at = time.monotonic()
    try:
        send({'id': 'status', 'method': 'server.setSubscriptions',
              'params': {'subscriptions': ['STATUS']}})
        send({'id': 'roots', 'method': 'analysis.setAnalysisRoots',
              'params': {'included': [str(root / p) for p in ('lib', 'test', 'integration_test', 'tool')],
                         'excluded': []}})
        while time.monotonic() - started_at < 300:
            try:
                line = messages.get(timeout=1)
            except queue.Empty:
                if process.poll() is not None:
                    raise RuntimeError('Analysis server exited before completion')
                continue
            if line is None:
                raise RuntimeError('Analysis server closed its stream')
            message = json.loads(line)
            if message.get('error'):
                raise RuntimeError(message['error'])
            if message.get('id') == 'roots':
                accepted = True
            if message.get('event') == 'analysis.errors':
                params = message['params']
                diagnostics[params['file']] = params['errors']
            if message.get('event') == 'server.error':
                raise RuntimeError(message['params'])
            if message.get('event') == 'server.status' and 'analysis' in message['params']:
                analyzing = message['params']['analysis']['isAnalyzing']
                started |= analyzing
            if accepted and started and not analyzing:
                break
        else:
            raise TimeoutError('Analysis did not complete within five minutes')
        errors = [dict(file=file, **error) for file, values in diagnostics.items() for error in values]
        result = {'verified': not errors, 'workspace': str(root),
                  'cache': str(args.cache.resolve()), 'diagnosticFiles': len(diagnostics),
                  'fatalIncludesInfos': True, 'diagnostics': errors,
                  'elapsedSeconds': round(time.monotonic() - started_at, 2)}
        args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding='utf-8')
        print(json.dumps({key: value for key, value in result.items() if key != 'diagnostics'}))
        for error in errors[:30]:
            print(f"{error['severity']} {error['location']['file']}:{error['location']['startLine']} {error['message']}")
    finally:
        if process.poll() is None:
            try:
                send({'id': 'stop', 'method': 'server.shutdown'})
                process.wait(timeout=10)
            except (BrokenPipeError, subprocess.TimeoutExpired):
                process.kill()
                process.wait(timeout=10)
    raise SystemExit(1 if errors else 0)
