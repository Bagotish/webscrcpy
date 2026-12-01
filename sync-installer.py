#!/usr/bin/env python3
"""Embed wifi-bridge.mjs and mdns.mjs into the platform installers.

The installers write the helper to ~/.webscrcpy, so the embedded copies must
match the repo exactly or users run stale code. Run this after editing either
file:  python3 sync-installer.py

Idempotent: re-running replaces the existing blocks instead of duplicating them.
"""
import base64
from pathlib import Path


def read(path):
    return open(path).read().rstrip('\n').split('\n')


def replace_heredoc(lines, open_line, end_marker, payload):
    """Replace the body of a heredoc/here-string, keeping the open line."""
    start = next((i for i, l in enumerate(lines) if l.strip() == open_line), None)
    if start is None:
        raise SystemExit(f'marker not found: {open_line!r}')
    end = next((i for i, l in enumerate(lines[start + 1:], start + 1)
                if l.strip() == end_marker), None)
    if end is None:
        raise SystemExit(f'terminator not found for: {open_line!r}')
    lines[start + 1:end] = payload


def ensure_heredoc(lines, after_line, open_line, end_marker, payload):
    """Replace the block if present, otherwise append it after a known line."""
    if any(l.strip() == open_line for l in lines):
        replace_heredoc(lines, open_line, end_marker, payload)
        return
    idx = next(i for i, l in enumerate(lines) if l.strip() == after_line)
    block = ['', open_line] + payload + [end_marker]
    lines[idx + 1:idx + 1] = block


# Browser assets and the macOS Second Screen launcher and helpers.
MAC_ASSETS = [
    ('index.html', 'APP_PAGE_EOF', 'index.html'),
    ('app.js', 'APP_JS_EOF', 'app.js'),
    ('tango-bundle.js', 'TANGO_EOF', 'tango-bundle.js'),
    ('second-screen.sh', 'SECOND_SCREEN_SH_EOF', 'second-screen.sh'),
    ('second-screen.html', 'SECOND_SCREEN_PAGE_EOF', 'second-screen.html'),
    ('second-screen-stream.py', 'SECOND_SCREEN_STREAM_EOF', 'second-screen-stream.py'),
    ('second-screen-input.py', 'SECOND_SCREEN_INPUT_EOF', 'second-screen-input.py'),
]


def sync_sh():
    lines = open('install-mac.sh').read().split('\n')
    mdns = read('mdns.mjs')
    bridge = read('wifi-bridge.mjs')
    replace_heredoc(lines, "cat << 'MDNS_EOF' > \"$INSTALL_DIR/mdns.mjs\"", 'MDNS_EOF', mdns)
    replace_heredoc(lines, "cat << 'BRIDGE_EOF' > \"$INSTALL_DIR/wifi-bridge.mjs\"", 'BRIDGE_EOF', bridge)

    after = 'BRIDGE_EOF'
    for source, marker, target in MAC_ASSETS:
        payload = read(source)
        ensure_heredoc(
            lines, after,
            f"cat << '{marker}' > \"$INSTALL_DIR/{target}\"", marker, payload)
        after = marker

    # Decode the binary once, avoiding platform-specific base64 flags.
    ensure_heredoc(lines, after, 'cat << \'SERVER_B64_EOF\' | "$NODE_BIN" -e \'let s=""; process.stdin.on("data",c=>s+=c); process.stdin.on("end",()=>require("fs").writeFileSync(process.argv[1],Buffer.from(s,"base64")))\' "$INSTALL_DIR/scrcpy-server-v3.3.3"', 'SERVER_B64_EOF', [base64.b64encode(Path('scrcpy-server-v3.3.3').read_bytes()).decode()])

    open('install-mac.sh', 'w').write('\n'.join(lines))
    print(f'install-mac.sh: mdns.mjs ({len(mdns)}) + wifi-bridge.mjs ({len(bridge)})'
          f' + {len(MAC_ASSETS)} text assets and scrcpy server')


def sync_ps1():
    lines = open('install-windows.ps1').read().split('\n')
    mdns = read('mdns.mjs')
    bridge = read('wifi-bridge.mjs')

    # Insert the mdns here-string on first run; replace it on later runs.
    if not any(l.strip() == "$mdnsCode = @'" for l in lines):
        idx = next(i for i, l in enumerate(lines) if l.strip() == "$bridgeCode = @'")
        block = ["$mdnsCode = @'"] + mdns + [
            "'@",
            '',
            'Set-Content -Path "$installDir\\mdns.mjs" -Value $mdnsCode -Encoding UTF8',
            '',
        ]
        lines[idx:idx] = block

    replace_heredoc(lines, "$mdnsCode = @'", "'@", mdns)
    replace_heredoc(lines, "$bridgeCode = @'", "'@", bridge)

    # Windows ships the same browser assets, encoded to preserve exact bytes.
    start_marker = '# BEGIN WEB APP ASSETS'
    end_marker = '# END WEB APP ASSETS'
    if start_marker in lines:
        start = lines.index(start_marker)
        end = lines.index(end_marker)
        del lines[start:end + 1]
    else:
        start = lines.index('$bridgeFile = "$installDir\\wifi-bridge.mjs"') + 1
    block = [start_marker]
    for source in ['index.html', 'app.js', 'tango-bundle.js', 'scrcpy-server-v3.3.3']:
        encoded = base64.b64encode(Path(source).read_bytes()).decode()
        block.append(f'[IO.File]::WriteAllBytes("$installDir\\{source}", [Convert]::FromBase64String(\'{encoded}\'))')
    lines[start:start] = block + [end_marker]

    open('install-windows.ps1', 'w').write('\n'.join(lines))
    print(f'install-windows.ps1: mdns.mjs ({len(mdns)}) + wifi-bridge.mjs ({len(bridge)})')


if __name__ == '__main__':
    sync_sh()
    sync_ps1()
