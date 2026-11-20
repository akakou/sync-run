# sync-run

Syncs a Git repository to a remote host over SSH, runs a command there, and syncs the results back to your local machine.

## Requirements

- Local: Python 3.11+, Xonsh, Git, SSH, and rsync
- Remote: SSH access, Git, rsync, and an environment for the command you want to run

Install Xonsh with `pip install xonsh`.

## Configuration

`remote.toml` in the repository root takes priority. If it does not exist, `~/.config/sync-run/remote.toml` is used.

To create a repository-specific configuration:

```bash
cp /path/to/sync-run/remote.toml.example remote.toml
```

```toml
[ssh]
host = "compute.example.org"
user = "ubuntu"

[remote]
base_dir = "/home/ubuntu/work"
```

The remote directory is `base_dir/<repository-name>/`.
You can also set `ssh.port` and `ssh.identity_file` if needed.
Add `remote.toml` to `.gitignore`.

## Usage

Run from the root of a Git repository:

```bash
xonsh /path/to/sync-run/run.xsh -- python3 main.py
```

To also sync Git metadata (`.git`) to the remote host:

```bash
xonsh /path/to/sync-run/run.xsh --force -- python3 main.py
```

The workflow is **sync local → remote → run command → sync remote → local**.

> **Note:** Syncing may overwrite or delete files. Files on the local side are backed up to `~/.local/share/remote-run-backups/` before changes, but files on the remote side are not backed up.

## License

MIT ([LICENSE](LICENSE))
