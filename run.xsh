#!/usr/bin/env xonsh
import datetime
import shlex
import sys
import tomllib
from pathlib import Path, PurePosixPath

command = sys.argv[1:]
force = False

if command and command[0] == "--force":
    force = True
    command = command[1:]

if command and command[0] == "--":
    command = command[1:]

if not command:
    raise SystemExit(
        "Usage: xonsh remote_run.xsh [--force] -- <command> [args...]"
    )

git_result = !(git rev-parse --show-toplevel)
if git_result.returncode != 0:
    raise SystemExit("Git repository not found")

repo = Path(git_result.out.strip()).resolve()
relative_dir = Path.cwd().resolve().relative_to(repo)

config_path = repo / "remote.toml"

if not config_path.is_file():
    config_path = (
        Path.home()
        / ".config"
        / "sync-run"
        / "remote.toml"
    )

with config_path.open("rb") as file:
    config = tomllib.load(file)

ssh_config = config["ssh"]
host = ssh_config["host"]
user = ssh_config.get("user")

if user:
    target = f"{user}@{host}"
else:
    target = host

remote_path = PurePosixPath(config["remote"]["base_dir"])
if not remote_path.is_absolute() or ".." in remote_path.parts:
    raise SystemExit("remote.base_dir must be an absolute directory")

remote_dir = str(remote_path / repo.name)
remote_workdir = str(
    PurePosixPath(remote_dir) / relative_dir.as_posix()
)

ssh_options = []
if "port" in ssh_config:
    ssh_options.extend([
        "-p",
        str(ssh_config["port"]),
    ])

if "identity_file" in ssh_config:
    identity_file = Path(ssh_config["identity_file"]).expanduser()
    ssh_options.extend([
        "-i",
        str(identity_file),
    ])

ssh_transport = shlex.join(["ssh", *ssh_options])
rsync_options = [
    "-azc",
    "--delete-after",
    "--itemize-changes",
    "--filter=:- .gitignore",
    "--exclude=/.git",
    "-e",
    ssh_transport,
]

local_source = f"{repo}/"
remote_source = f"{target}:{remote_dir}/"

print("[1/4] Check the SSH connection and remote directory", flush=True)
exists_command = f"test -d {shlex.quote(remote_dir)}"
exists_result = !(@thread ssh @(ssh_options) @(target) @(exists_command))

if exists_result.returncode not in (0, 1):
    error_text = exists_result.errors or ""
    print(error_text, file=sys.stderr)
    raise SystemExit("Failed to connect via SSH or check the remote directory")

remote_exists = exists_result.returncode == 0
mkdir_command = f"mkdir -p {shlex.quote(remote_dir)}"
$[ssh @(ssh_options) @(target) @(mkdir_command)]

print("[2/4] Local -> remote: preview changes", flush=True)
preview = !(rsync @(rsync_options) --dry-run @(local_source) @(remote_source))
if preview.returncode != 0:
    raise SystemExit("Failed to preview rsync changes")

changes = preview.out or ""
if changes.strip():
    print(changes, end="")
    if not changes.endswith("\n"):
        print()

    if remote_exists:
        answer = input("Sync to remote, including overwriting or deleting files? [y/N] ")
        answer = answer.strip().lower()

        if answer not in ("y", "yes"):
            raise SystemExit("Sync canceled")

    $[rsync @(rsync_options) @(local_source) @(remote_source)]
else:
    print("No changes")

print("Checking Git HEAD commits", flush=True)
local_head_result = !(git -C @(str(repo)) rev-parse --verify HEAD)
if local_head_result.returncode != 0:
    raise SystemExit("Failed to read the local HEAD commit")

local_head = local_head_result.out.strip()
remote_git_dir = f"{remote_dir}/.git"
remote_head_command = (
    f"test -d {shlex.quote(remote_git_dir)} && "
    f"git -C {shlex.quote(remote_dir)} rev-parse --verify HEAD"
)
remote_head_result = !(@thread ssh @(ssh_options) @(target) @(remote_head_command))

if remote_head_result.returncode == 255:
    raise SystemExit("SSH failed while checking the remote HEAD commit")

if remote_head_result.returncode == 0:
    remote_head = remote_head_result.out.strip()
else:
    remote_head = None

if local_head != remote_head:
    print(f"Local HEAD:  {local_head}")
    print(f"Remote HEAD: {remote_head or 'not found'}")

    if force:
        git_dir = repo / ".git"
        if not git_dir.is_dir():
            raise SystemExit("--force requires a local .git directory")

        print("--force: syncing .git to the remote host", flush=True)
        git_rsync_options = [
            "-azc",
            "--delete",
            "--itemize-changes",
            "-e",
            ssh_transport,
        ]
        local_git_source = f"{git_dir}/"
        remote_git_source = f"{target}:{remote_git_dir}/"
        $[rsync @(git_rsync_options) @(local_git_source) @(remote_git_source)]

        remote_head_result = !(@thread ssh @(ssh_options) @(target) @(remote_head_command))
        remote_head = remote_head_result.out.strip()
        if remote_head_result.returncode != 0 or remote_head != local_head:
            raise SystemExit("Failed to align the remote HEAD commit")

        print("Git HEAD commits are aligned")
    else:
        print("Git HEAD commits differ; use --force to sync .git")
else:
    print("Git HEAD commits already match")

print("[3/4] Run the command on the remote host", flush=True)
if len(command) == 1:
    command_line = command[0]
else:
    command_line = shlex.join(command)

quoted_dir = shlex.quote(remote_workdir)
remote_command = f"cd {quoted_dir} && {command_line}"
result = ![@error_ignore ssh @(ssh_options) @(target) @(remote_command)]
returncode = result.returncode
print(f"Remote command exit code: {returncode}")

print("[4/4] Remote -> local: sync command results", flush=True)
preview = !(rsync @(rsync_options) --dry-run @(remote_source) @(local_source))
if preview.returncode != 0:
    raise SystemExit("Failed to preview rsync changes")

changes = preview.out or ""
if changes.strip():
    print(changes, end="")
    if not changes.endswith("\n"):
        print()

    backup_root = (
        Path.home()
        / ".local"
        / "share"
        / "remote-run-backups"
    )
    timestamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    backup_dir = backup_root / f"{repo.name}-{timestamp}"
    backup_dir.mkdir(parents=True, exist_ok=True)

    backup_option = f"--backup-dir={backup_dir}"
    $[rsync @(rsync_options) @(backup_option) @(remote_source) @(local_source)]
    print(f"Backup directory for overwritten or deleted local files: {backup_dir}")
else:
    print("No changes")

raise SystemExit(returncode)
