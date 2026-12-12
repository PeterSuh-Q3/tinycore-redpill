#!/usr/bin/env python3
"""Exercise NIC ordering decisions with fake sysfs and commands; no real NICs."""
import os
import pty
import subprocess
import tempfile
from pathlib import Path

source = (Path(__file__).resolve().parents[1] / 'menu_m.sh').read_text()
function = source.split('function sortnetif() {', 1)[1].split('\nfunction nondtMappingInventory()', 1)[0]

with tempfile.TemporaryDirectory(prefix='sortnetif-test-') as tmp:
    root = Path(tmp)
    net = root / 'net'
    net.mkdir()
    for name in ('eth0', 'eth1'):
        (net / name).mkdir()
        (net / name / 'address').write_text('00:11:22:33:44:55\n')
    function = 'function sortnetif() {' + function.replace('/sys/class/net', str(net))
    script = root / 'test.sh'
    script.write_text('''#!/bin/bash
ethtool() { printf 'bus-info: %s\\n' "$(cat "$CASE_DIR/$2")"; }
gettext() { printf '%s' "$2"; }
backtitle() { printf test; }
dialog() { echo dialog >> "$CASE_DIR/log"; [ "$APPROVE" = yes ]; }
sudo() { echo "$*" >> "$CASE_DIR/log"; [ "$1 $2 $3" != 'ip route del' ]; }
sleep() { :; }
ip() { :; }
''' + function + '\nsortnetif\n')
    for case, buses, approval, expected_dialog, expected_link in (
        ('ordered', ('0000:00:1f.6', '0000:03:00.0'), 'yes', False, False),
        ('declined', ('0000:03:00.0', '0000:00:1f.6'), 'no', True, False),
        ('approved', ('0000:03:00.0', '0000:00:1f.6'), 'yes', True, True),
        ('invalid', ('usb-1', '0000:00:1f.6'), 'yes', False, False),
        ('duplicate', ('0000:00:1f.6', '0000:00:1f.6'), 'yes', False, False),
    ):
        directory = root / case
        directory.mkdir()
        for i, bus in enumerate(buses):
            (directory / f'eth{i}').write_text(bus)
        master, slave = pty.openpty()
        result = subprocess.run(['bash', str(script)], stdin=slave, stdout=slave,
                                stderr=subprocess.PIPE, env={**os.environ, 'CASE_DIR': str(directory),
                                'APPROVE': approval, 'TMP_PATH': str(directory)}, timeout=10)
        os.close(master)
        os.close(slave)
        log = (directory / 'log').read_text() if (directory / 'log').exists() else ''
        assert result.returncode == 0, (case, result.stderr, log)
        assert ('dialog' in log) == expected_dialog, (case, log)
        assert ('ip link set' in log) == expected_link, (case, log)
        if not expected_link:
            assert 'ip route' not in log and 'udhcpc' not in log, (case, log)
        print('PASS:', case)
