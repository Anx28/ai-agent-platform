#!/usr/bin/env python3
"""Динамический inventory из .run/vms.json, который оставляет up.sh.

Адреса ВМ меняются при каждой пересборке, поэтому статического файла нет.
Другой источник (проверка без ВМ): LIGHT_VMS_JSON=путь.
"""
import json
import os
import sys
from pathlib import Path

REQUIRED = ("postgres", "n8n", "wikijs", "ollama")
DOCKER_ROLES = ("n8n", "wikijs", "ollama")


def fail(message):
    print(f"inventory: {message}", file=sys.stderr)
    sys.exit(1)


def build(path):
    try:
        vms = json.loads(path.read_text())
    except FileNotFoundError:
        fail(f"нет {path} - сначала ./up.sh")
    except json.JSONDecodeError as error:
        fail(f"{path} не читается как JSON: {error}")

    missing = [role for role in REQUIRED if role not in vms]
    if missing:
        fail(f"в {path} нет ВМ: {', '.join(missing)}")

    hostvars = {}
    inventory = {
        "_meta": {"hostvars": hostvars},
        "all": {"children": ["postgres", "docker_hosts"]},
        "docker_hosts": {"children": list(DOCKER_ROLES)},
    }
    for role in REQUIRED:
        # имя хоста не совпадает с именем группы: иначе Ansible ругается на двусмысленность
        host = f"light-{role}"
        try:
            hostvars[host] = {
                "ansible_host": vms[role]["public_ip"],
                "private_ip": vms[role]["private_ip"],
            }
        except KeyError as error:
            fail(f"у ВМ {role} нет поля {error}")
        inventory[role] = {"hosts": [host]}
    return inventory


def main():
    default = Path(__file__).resolve().parents[2] / ".run" / "vms.json"
    path = Path(os.environ.get("LIGHT_VMS_JSON") or default)
    # все переменные хостов уже в _meta, по --host добавить нечего
    result = {} if "--host" in sys.argv else build(path)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
