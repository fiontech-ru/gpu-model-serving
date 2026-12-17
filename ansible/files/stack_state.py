"""Refuse foreign Compose resources and record the identity of managed containers."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True).strip()


root = Path(sys.argv[1])
ports = json.loads(os.environ["SERVICE_PORTS"])
project = os.environ["COMPOSE_PROJECT_NAME"]
compose = root / "compose.yaml"
if root.is_symlink() or compose.is_symlink():
    sys.exit("Refusing a symlink in the deployment path")
if root.exists() and any(root.iterdir()):
    if not compose.is_file() or not compose.read_text().startswith(
        "# Managed by gpu-model-serving/ansible/deploy.yml\n"
    ):
        sys.exit(f"Refusing unmanaged project directory: {root}")

ids = docker("ps", "-aq", "--filter", f"label=com.docker.compose.project={project}").split()
states = {}
for obj in json.loads(docker("inspect", *ids)) if ids else []:
    labels = obj["Config"]["Labels"]
    service = labels.get("com.docker.compose.service")
    if (labels.get("lab.gpu.managed") != "ansible-v1" or service not in ports
            or service in states or not compose.is_file()
            or labels.get("com.docker.compose.project.working_dir") != str(root)):
        sys.exit(f"Unexpected container in project {project}: {obj['Name']}")
    state = obj["State"]
    states[service] = [obj["Id"], state["StartedAt"], obj["RestartCount"],
                       state["Status"], state.get("Health", {}).get("Status")]
    mappings = obj["NetworkSettings"].get("Ports") or {}
    binding = [{"HostIp": "127.0.0.1", "HostPort": str(ports[service])}]
    if state["Status"] == "running" and mappings.get("8000/tcp") != binding:
        sys.exit(f"Unexpected published port for {service}. Review the current deployment.")
    if mappings.get("8000/tcp") == binding:
        del ports[service]

for name, port in ports.items():
    with socket.socket() as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("127.0.0.1", port))
        except OSError as exc:
            sys.exit(f"Cannot publish {name} on 127.0.0.1:{port}: {exc}")
print(json.dumps(states, sort_keys=True))
