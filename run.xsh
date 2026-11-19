
#!/usr/bin/env xonsh
import datetime
import shlex
import subprocess
import sys
import tomllib
import uuid
from pathlib import Path, PurePosixPath


def run(args, *, capture=False, check=True):
    result = subprocess.run(
        args,
        text=True,
        stdout=subprocess.PIPE if capture else None,
    )
    if check and result.returncode != 0:
        raise SystemExit(
            f"Command failed ({result.returncode}): {shlex.join(args)}"
        )
    return result


command = sys.argv[1:]
force = command[:1] == ["--force"]
if force:
    command = command[1:]
if command[:1] == ["--"]:
    command = command[1:]
if not command:
    raise SystemExit(
        "Usage: xonsh remote_run.xsh [--force] -- <command> [args...]"
    )

root = run(
    ["git", "rev-parse", "--show-toplevel"], capture=True, check=False
)
if root.returncode:
    raise SystemExit("Git repository not found")

repo = Path(root.stdout.strip()).resolve()
relative_dir = Path.cwd().resolve().relative_to(repo)

config_file = repo / "remote.toml"
if not config_file.is_file():
    config_file = Path.home() / ".config/sync-run/remote.toml"

with config_file.open("rb") as f:
    config = tomllib.load(f)

ssh_config = config["ssh"]
target = (
    f'{ssh_config["user"]}@{ssh_config["host"]}'
    if ssh_config.get("user") else ssh_config["host"]
)

ssh_options = []
if "port" in ssh_config:
    ssh_options += ["-p", str(ssh_config["port"])]
if "identity_file" in ssh_config:
    ssh_options += [
        "-i",
        str(Path(ssh_config["identity_file"]).expanduser()),
    ]

ssh_transport = shlex.join(["ssh", *ssh_options])
remote_base = PurePosixPath(config["remote"]["base_dir"])
if not remote_base.is_absolute() or ".." in remote_base.parts:
    raise SystemExit("remote.base_dir must be an absolute directory")

remote_dir = str(remote_base / repo.name)
remote_workdir = str(PurePosixPath(remote_dir) / relative_dir.as_posix())
local_source = f"{repo}/"
remote_source = f"{target}:{remote_dir}/"


def ssh(shell, *, tty=False, capture=False, check=True):
    return run(
        ["ssh", *ssh_options, "-tt" if tty else "-T", target, shell],
        capture=capture,
        check=check,
    )


rsync_options = [
    "-azc",
    "--delete-after",
    "--itemize-changes",
    "--filter=:- .gitignore",
    "--exclude=/.git",
    "-e", ssh_transport,
]


def sync(source, dest, *, dry=False, backup=None):
    extra = (
        (["--dry-run"] if dry else [])
        + ([f"--backup-dir={backup}"] if backup else [])
    )
    result = run(
        ["rsync", *rsync_options, *extra, source, dest],
        capture=dry,
    )
    return result.stdout or ""


print("[1/4] Check SSH and remote directory", flush=True)
exists = ssh(f"test -d {shlex.quote(remote_dir)}", check=False)
if exists.returncode not in (0, 1):
    raise SystemExit("Failed to connect via SSH")
ssh(f"mkdir -p {shlex.quote(remote_dir)}")

print("[2/4] Local -> remote", flush=True)
changes = sync(local_source, remote_source, dry=True)
print(changes or "No changes", end="" if changes.endswith("\n") else "\n")

if changes.strip():
    if exists.returncode == 0:
        answer = input(
            "Sync to remote, including overwriting/deleting files? [y/N] "
        )
        if answer.strip().lower() not in ("y", "yes"):
            raise SystemExit("Sync canceled")
    sync(local_source, remote_source)

print("Checking Git HEAD commits", flush=True)
local_head = run(
    ["git", "-C", str(repo), "rev-parse", "--verify", "HEAD"],
    capture=True,
).stdout.strip()

remote_git_dir = f"{remote_dir}/.git"
head_cmd = (
    f"test -d {shlex.quote(remote_git_dir)} && "
    f"git -C {shlex.quote(remote_dir)} rev-parse --verify HEAD"
)
remote_result = ssh(head_cmd, capture=True, check=False)
if remote_result.returncode == 255:
    raise SystemExit("SSH failed while checking remote HEAD")
remote_head = (
    remote_result.stdout.strip()
    if remote_result.returncode == 0 else None
)

if local_head != remote_head:
    print(f"Local HEAD: {local_head}")
    print(f"Remote HEAD: {remote_head or 'not found'}")

    if force:
        git_dir = repo / ".git"
        if not git_dir.is_dir():
            raise SystemExit("--force requires a local .git directory")

        print("--force: syncing .git", flush=True)
        run([
            "rsync", "-azc", "--delete", "--itemize-changes",
            "-e", ssh_transport,
            f"{git_dir}/", f"{target}:{remote_git_dir}/",
        ])

        result = ssh(head_cmd, capture=True, check=False)
        if result.returncode or result.stdout.strip() != local_head:
            raise SystemExit("Failed to align remote Git HEAD")
    else:
        print("Git HEAD commits differ; use --force to sync .git")
else:
    print("Git HEAD commits already match")

print("[3/4] Run in remote byobu", flush=True)
cmd = command[0] if len(command) == 1 else shlex.join(command)
session = f"remote-run-{uuid.uuid4().hex[:12]}"
status_file = f'"$HOME/.cache/sync-run/{session}.exit"'

script = (
    f"(cd {shlex.quote(remote_workdir)} && {cmd})\n"
    "rc=$?\n"
    f'printf "%s\\n" "$rc" > {status_file}\n'
    'exit "$rc"\n'
)

ssh('mkdir -p "$HOME/.cache/sync-run"')
start = shlex.join([
    "byobu-tmux", "new-session", "-s", session,
    "bash", "-c", script,
])
reattach = shlex.join([
    "ssh", *ssh_options, "-tt", target,
    shlex.join(["byobu-tmux", "attach-session", "-t", session]),
])

print(f"Session: {session}")
print(f"Reattach: {reattach}", flush=True)
ssh(start, tty=True, check=False)

# Keep waiting if F6 detached the byobu client.
wait = (
    f"until test -f {status_file}; do "
    f"byobu-tmux has-session -t {shlex.quote(session)} >/dev/null 2>&1 || exit 1; "
    "sleep 2; "
    f"done; cat {status_file}"
)
finished = ssh(wait, capture=True, check=False)
if finished.returncode or not finished.stdout.strip().isdigit():
    raise SystemExit(
        "Could not confirm remote completion; skipping result sync"
    )

returncode = int(finished.stdout.strip())
print(f"Remote command exit code: {returncode}")

print("[4/4] Remote -> local", flush=True)
changes = sync(remote_source, local_source, dry=True)
print(changes or "No changes", end="" if changes.endswith("\n") else "\n")

if changes.strip():
    backup_dir = (
        Path.home() / ".local/share/remote-run-backups"
        / f"{repo.name}-{datetime.datetime.now():%Y%m%d-%H%M%S-%f}"
    )
    backup_dir.mkdir(parents=True, exist_ok=True)
    sync(remote_source, local_source, backup=backup_dir)
    print(f"Backup directory: {backup_dir}")

raise SystemExit(returncode)
