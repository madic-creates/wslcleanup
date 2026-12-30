# WSL Disk Space Cleanup

A small Windows GUI for reclaiming disk space used by WSL 2 distributions.

![Main window with the list of distributions, the four actions and the log](screenshot01.png)

WSL 2 stores each distribution in a virtual disk (`ext4.vhdx`). This file grows as needed but does not normally shrink when you delete files inside Linux. This tool helps you find and remove unneeded data, then compacts the file so the space becomes available in Windows again.

It is based on the procedure in [WSL Disk Space Cleanup](https://helgeklein.com/blog/wsl-disk-space-cleanup/) by Helge Klein.

## Requirements

- Windows with WSL 2 and at least one installed distribution
- Windows PowerShell 5.1 (included in Windows)
- Admin rights for shrinking the VHDX
- Optional: `ncdu` inside the distribution, e.g. `sudo pacman -S ncdu` or `sudo apt install ncdu`

No installation or build is needed.

## Getting started

Keep both files in the same folder and double-click `WslCleanup.cmd`.

Before shrinking or moving a distribution for the first time, back it up:

```powershell
wsl --shutdown
wsl --export <distribution> D:\backup\<distribution>.tar
```

The target folder must exist and have enough free space.

## Usage

Select a distribution in the list, then work through the steps:

| Button | What it does |
|---|---|
| **1. Find large folders** | Opens `ncdu` in the home directory. Without `ncdu`, it shows the 30 largest folders using `du`. |
| **2. Clean up Docker** | Runs `docker system prune -a` as root inside the distribution. |
| **3. Shrink VHDX** | Shuts down WSL, compacts the VHDX with `diskpart` and shows the size before and after. |
| **Optional: Move** | Moves the distribution to another folder or drive with `wsl --manage <distribution> --move`. |

Steps 1 and 2 free space inside Linux only. Run step 3 afterwards to free it in Windows.

## Before you click

- **Docker cleanup cannot be undone.** It deletes all stopped containers, all images not used by a running container, unused networks and the build cache. Volumes are kept.
- **Shrinking and moving shut down WSL completely.** This affects all distributions and Docker Desktop. Save your work first.
- **Close programs that use WSL**, such as VS Code with the WSL extension or Docker Desktop. They can restart WSL immediately and lock the VHDX. The tool warns you about the ones it detects.
- **Do not interrupt a running operation.** The window cannot be closed until it has finished.

The tool itself runs without admin rights. Only the shrink step asks for them, through the Windows UAC prompt.

## Troubleshooting

**Shrinking fails because the file is in use by another process**
Another program restarted WSL. Close all VS Code windows, Docker Desktop and open WSL terminals, then try again. `wsl --list --running` shows whether WSL is still running.

**Little or no space is freed**
Delete data inside the distribution first (steps 1 and 2), then shrink again.

**Docker cleanup fails**
Docker must be installed and running inside the selected distribution.

**A dev container no longer starts after the cleanup**
Remove the container so it can be recreated:

```sh
docker rm -f <container>
```

**Moving fails**
The target folder must be empty or not exist yet. If the path contains spaces, try one without.

## Good to know

- Only distributions of the current Windows user are listed.
- Shrinking and moving work with WSL 2 only.
- Docker Desktop's own data disk is not listed.
- Output from `wsl` and `diskpart` appears in your Windows display language.

## Files

| File | Purpose |
|---|---|
| `WslCleanup.cmd` | Starts the GUI without a console window |
| `WslCleanup.ps1` | The application |

## License

Released under the [MIT License](LICENSE).
