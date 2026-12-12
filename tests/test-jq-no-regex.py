#!/usr/bin/env python3
"""Check the actual Wi-Fi and MAC jq expressions without regex functions."""
import json
import re
import subprocess
from pathlib import Path

root = Path(__file__).resolve().parents[1]
expressions = []
for name in ('functions.sh', 'functions_t.sh'):
    source = (root / name).read_text()
    mac = re.search(r"mac_count=\"\$\(jq -r '([^']+)'", source).group(1)
    wifi = re.search(r"jq -e '([^']*\.wifi\.password\|explode[^']*)'", source).group(1)
    assert not re.search(r'\b(test|match|capture|sub|gsub|scan)\s*\(', mac + wifi)
    packages = re.findall(r'''(?:MSHELL_MANAGER_ASSET_JSON|SSI_ASSET_JSON)="\$\(jq -c '([^']+)' ''', source)
    assert len(packages) == 2 and not re.search(r'\b(test|match|capture|sub|gsub|scan)\s*\(', ''.join(packages))
    expressions.append((mac, wifi, *packages))
assert expressions[0] == expressions[1]
mac, wifi, manager, smart = expressions[0]

def jq(expression, document, option='-e'):
    return subprocess.run(['jq', option, expression], input=json.dumps(document),
                          text=True, capture_output=True)

doc = {'extra_cmdline': {'mac1': 'x', 'mac2': 'y', 'mac8': 'z',
                         'mac0': 'x', 'mac9': 'x', 'mac10': 'x', 'other': 1}}
result = jq(mac, doc, '-r')
assert result.returncode == 0 and result.stdout.strip() == '3', result.stderr
for ssid, password, valid in [
    ('test', 'abcdefgh', True), ('한글', ' !~abcde', True),
    ('x' * 32, 'a' * 63, True), ('', 'abcdefgh', False),
    ('x' * 33, 'abcdefgh', False), ('test', 'short', False),
    ('test', 'a' * 64, False), ('test', 'abcdefg\n', False),
    ('test', 'abcdefg\x7f', False), ('test', 'abcdefg한', False),
    ('test', None, False),
]:
    result = jq(wifi, {'wifi': {'ssid': ssid, 'password': password}})
    assert (result.returncode == 0) == valid, (ssid, repr(password), result.stderr)
packages = {'packages': {
    'mshell_manager': {'assets': [{'name': 'mshellmanager-x86_64-1.5.1.spk'},
                                   {'name': 'mshellmanager-x86_64-1.5x1.spk'}]},
    'syno_smart_info': {'assets': [{'name': 'Synosmartinfo-x86_64-2.0.3.spk'},
                                   {'name': 'Synosmartinfo-x86_64-2.0..spk'}]},
}}
for expression, version, package in [(manager, '1.5.1', 'mshellmanager'), (smart, '2.0.3', 'Synosmartinfo')]:
    result = jq(expression, packages, '-c')
    items = [json.loads(line) for line in result.stdout.splitlines()]
    assert len(items) == 1 and items[0]['version'] == version and items[0]['package_id'] == package, result.stderr
print('PASS: MAC keys, Wi-Fi boundaries and package metadata without jq regex')
