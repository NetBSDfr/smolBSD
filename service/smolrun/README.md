# 📦 smolrun service

## About

This service boots, executes **one command** given by the host through
QEMU `fw_cfg`, and halts. The command runs inside the host directory
shared with `-w` (mounted at `/mnt`), so it can operate on real files.

Two ways to drive it:

- directly with `startnb.sh` and `-e CMD=...`, which shows the whole
  console (boot messages included);
- with the **`scripts/smolrun.sh` wrapper**, which prints only the
  command's output, propagates its exit code, shares the current
  directory automatically, and supports interactive terminal (TUI)
  programs.

It carries the default sets only (`base`, `etc`, `smolset`) and needs
no `options.mk`.

## Usage

### 🔨 Build the image

```sh
$ bmake SERVICE=smolrun build
```

producing `images/smolrun-amd64.img`.

### 🖥️ Non-interactive commands (wrapper, recommended)

The wrapper finds the project tree, shares `$PWD` as `/mnt`, extracts
the output between console markers, and exits with the **same status**
as the guest command:

```sh
$ cd /path/to/project
$ scripts/smolrun.sh ls                 # ls of $PWD, executed in the VM
$ scripts/smolrun.sh ps axuwww          # runs in the guest: guest ps output
$ scripts/smolrun.sh sh -c 'exit 3'; echo $?
3
```

Arguments that start with `/` are **host** paths: the share is widened
to cover them, and they are rewritten under `/mnt` inside the guest,

```sh
$ scripts/smolrun.sh cat /etc/hostname  # the host's /etc/hostname
```

VM resources can be tuned by passing `startnb.sh` flags through `-x`:

```sh
$ scripts/smolrun.sh -x "-c 2 -m 1024" build.sh
```

### 🎨 Interactive / TUI programs

Capture mode gives the command no terminal and no input, so anything
interactive needs `-t`, which passes your terminal through to the VM
(the `TERM` type and the window size travel to the guest; the serial
console has no size of its own and TUIs render invisibly without
it):

```sh
$ scripts/smolrun.sh -t top
$ scripts/smolrun.sh -t vi NOTES.md     # edits ./NOTES.md via /mnt
$ scripts/smolrun.sh -t share/bin/maki  # an agent binary from the share
```

Terminal mode has no output capture and no exit code propagation.

### ⚙️ Directly, without the wrapper

```sh
$ ./startnb.sh -i images/smolrun-amd64.img -e CMD=ls -w $(pwd)
$ ./startnb.sh -i images/smolrun-amd64.img -e 'CMD="ls -la | wc -l"' -w /boot
```

Multi-word commands need the inner double quotes; without them the
host shell splits the value. A comma separates several variables
(`-e CMD=ls,OTHER=1`), so no argument may contain one — and no
newline.

### Limitations

- no comma or newline in command arguments (`fw_cfg` transport)
- no terminal resize propagation: launch size only, in `-t` mode
- `SMOLRUN_HOME` and `SMOLRUN_IMG` override the project root and the
  image used by the wrapper
