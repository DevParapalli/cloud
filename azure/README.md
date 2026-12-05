# azure

These scripts make a development VM and a Microsoft Foundry resource in Azure.
Use them from Azure Cloud Shell with the Azure CLI.

This document is written in ASD-STE100 Simplified Technical English.

## 1. Purpose

The scripts make a repeatable development environment. One command creates a
VM with your tools, your git identity and your repositories. One command
removes it. You can remove the VM and make it again in some minutes.

| Script        | Function                                                          |
| ------------- | ----------------------------------------------------------------- |
| `sandbox.sh`  | Creates, sets up and removes the VM, its network and Bastion      |
| `foundry.sh`  | Creates a Foundry resource, deploys models, and sends the connection data to the VM |
| `clean.sh`    | Finds and removes all that the other scripts left                 |

The VM operates Windows Server 2025 or Ubuntu Server 24.04 LTS. It has no
public IP address. You connect to it through Azure Bastion, in the browser.
The VM can connect to the internet, but the internet cannot connect to the
VM. Thus you can also use the VM for workloads that you do not want on your
own computer.

All values for your environment are in one file, `azure.env`. The scripts do
not keep a state file. Do not commit `azure.env` to git.

## 2. Files

| File                   | Contents                                                 |
| ---------------------- | -------------------------------------------------------- |
| `sandbox.sh`           | The VM script (Section 4)                                |
| `foundry.sh`           | The Foundry script (Section 5)                           |
| `clean.sh`             | The clean-up script (Section 6)                          |
| `lib.sh`               | Functions that the scripts use                           |
| `setup-windows.ps1`    | The dev setup that runs on a Windows VM                  |
| `setup-linux.sh`       | The dev setup that runs on an Ubuntu VM                  |
| `azure.env.example`    | All the variables. Copy it to `azure.env`                |
| `tests/run.sh`         | Tests for the scripts. They use a stub `az` and do not use Azure |
| `tests/stub-az.sh`     | The stub `az` that the tests use                         |

## 3. Before you start

1. Open Azure Cloud Shell in Bash mode. An ephemeral session is satisfactory.
2. Clone the repository and make the configuration file:

   ```sh
   git clone https://github.com/DevParapalli/cloud && cd cloud/azure
   cp azure.env.example azure.env
   ```

3. Write the values for your environment in `azure.env`. Each variable has a
   comment that tells what it does.
4. Make sure that you have permission to create resources in the subscription.
5. Make sure that the vCPU quota for the VM size family in `LOCATION` is large
   enough. `sandbox.sh up` checks the quota before it creates resources.

## 4. The VM (sandbox.sh)

### 4.1 Create the VM

1. Show the sizes that the script can use:

   ```sh
   ./sandbox.sh sizes
   ```

2. Create the VM:

   ```sh
   ./sandbox.sh up
   ```

3. Type the password for `ADMIN_USER` when the script asks for it.
4. Open the link that the script shows. Select Connect via Bastion. Sign in
   as `ADMIN_USER`.

If Bastion Developer is not available in `LOCATION`, the script shows a
warning and makes all the other resources. Then add a Bastion host to the VM
network in the Azure portal.

### 4.2 The dev setup on Windows

The setup starts automatically when you sign in for the first time. A
PowerShell window shows the progress. The setup does these steps:

1. It installs the packages in `WINDOWS_WINGET_PACKAGES`. The default packages are
   Git, VS Code, Typst, uv, pnpm and Starship. uv manages Python versions.
   pnpm manages Node.js versions: `pnpm env use --global lts`.
2. It installs the VS Code extensions in `WINDOWS_VSCODE_EXTENSIONS`. The defaults are
   GitHub Copilot Chat, PowerShell, Tinymist (Typst), Python, Ruff, Even
   Better TOML, YAML, ShellCheck and EditorConfig.
3. It sets the time zone, long paths, Server Manager and Explorer.
4. It installs `WINDOWS_NERD_FONT` (default FiraCode Nerd Font) and sets it
   as the VS Code terminal font. It adds Starship to the PowerShell profile,
   with the `catppuccin-powerline` preset (`WINDOWS_STARSHIP_PRESET`).
5. It sets the git identity and stores `GIT_TOKEN` in Git Credential Manager.
6. It clones `GIT_REPOS` to `Desktop\Projects`.
7. It runs `WINDOWS_SETUP_HOOK`, if you set it.

After a successful setup, the script removes the token from
`C:\setup\setup-config.json` and does not start again. If a step fails, the
setup starts again at the next sign-in. The log is `C:\setup\setup.log`.

To run the setup again, sign in and run, in PowerShell as administrator:

```powershell
C:\setup\setup-windows.ps1
```

`GitHub.copilot-chat` contains all of GitHub Copilot. The older
`GitHub.copilot` extension is deprecated. Do not add it.

### 4.3 The dev setup on Ubuntu

cloud-init runs the setup at the first start of the VM. The setup does these
steps:

1. It installs the packages in `LINUX_APT_PACKAGES`. The defaults include git,
   tmux, build-essential, ripgrep and fd-find.
2. It installs Neovim from the official release, and the LazyVim starter
   configuration. The plugins install when you start `nvim` for the first
   time.
3. It installs uv in `/usr/local/bin`. uv manages Python versions.
4. It installs the GitHub Copilot CLI. Start it with `copilot`. It asks you to
   sign in with `/login` at the first start.
5. It installs `LINUX_NERD_FONT` (default FiraCode Nerd Font) and Starship.
   Starship uses the `no-nerd-font` preset (`LINUX_STARSHIP_PRESET`), which
   shows only plain characters.
6. It sets the git identity and stores `GIT_TOKEN` in `~/.git-credentials`
   (mode 600).
7. It installs pnpm for `ADMIN_USER`. pnpm manages Node.js versions:
   `pnpm env use --global lts`.
8. It clones `GIT_REPOS` to `~/projects`.
9. It makes each SSH sign-in join the same tmux session, `main`. A Bastion
   session that closes does not stop the programs in tmux. tmux uses the
   Catppuccin theme with its default settings.
10. It runs `LINUX_SETUP_HOOK`, if you set it.

NOTE: In a Bastion session, your browser draws the terminal text with the
fonts of your own computer. Thus Ubuntu uses the Starship preset without Nerd
Font symbols. Windows uses the `catppuccin-powerline` preset, because RDP
draws the text on the VM, which has the Nerd Font.

The log is `/var/log/sandbox-setup.log`. To run the setup again:

```sh
./sandbox.sh stage
```

These tmux keys are sufficient for most work. Push `Ctrl-b`, release it, then
push the key:

| Key   | Result                                   |
| ----- | ---------------------------------------- |
| `%`   | Split the pane left and right            |
| `"`   | Split the pane top and bottom            |
| Arrow | Go to the next pane in that direction    |
| `z`   | Make the pane full size, or normal again |
| `c`   | Make a new window                        |
| `d`   | Detach. The programs continue            |

In LazyVim, push `Space` and wait. A menu shows all the commands.

### 4.4 Commands

| Command          | Result                                                          |
| ---------------- | --------------------------------------------------------------- |
| `sizes`          | Shows the sizes that agree with `VM_SIZE_PREFIX`, smallest first |
| `up`             | Creates the network, the VM and Bastion. Starts the dev setup   |
| `stage`          | Sends the dev setup again. Windows: it runs at the next sign-in. Ubuntu: it runs now |
| `connect`        | Shows the Azure portal link for a Bastion session               |
| `tag`            | Applies `MANAGED_BY` and `TAGS` to the resources again          |
| `status`         | Shows the OS, the size, the power state and the private IP address |
| `start`          | Starts the VM                                                   |
| `stop`           | Stops and deallocates the VM. The compute cost stops            |
| `down [--yes]`   | Deletes the VM, Bastion and the network that `up` created       |

## 5. The Foundry resource (foundry.sh)

### 5.1 Create the resource and deploy models

1. Create the Foundry resource:

   ```sh
   ./foundry.sh up
   ```

2. Show the models that the resource can deploy. To show only some models,
   add a filter:

   ```sh
   ./foundry.sh models gpt
   ```

3. Deploy the models:

   ```sh
   ./foundry.sh deploy
   ```

   - If `FOUNDRY_DEPLOYMENTS` contains models, the script deploys them and
     does not ask questions.
   - If `FOUNDRY_DEPLOYMENTS` is empty, the script shows a numbered list. Type
     the numbers of the models, with a space between them. The script then
     shows a `FOUNDRY_DEPLOYMENTS=(...)` line. Put this line in `azure.env` to
     deploy the same models again without the list.

4. Show the deployments and their rate limits:

   ```sh
   ./foundry.sh list
   ```

### 5.2 Send the connection data to the VM

1. Write the connection data to files in Cloud Shell:

   ```sh
   ./foundry.sh export
   ```

   The script writes two files to `FOUNDRY_OUT_DIR`. The default is a directory
   in `/tmp`. Cloud Shell deletes `/tmp` when the session ends.

   - `foundry-connection.env` contains the endpoints, the API key, the
     deployments, their capacity and rate limits, and the quota for each
     deployed model.
   - `copilot-models.json` contains the OpenAI-format deployments in the format
     that VS Code uses for Azure models. It does not contain the API key.

2. Copy the files to the VM:

   ```sh
   ./foundry.sh push-to-sandbox
   ```

   The script uses the VM values in `azure.env`. If they are empty, or if the
   VM does not exist, the script stops and copies nothing.

   - Windows: the files go to `C:\setup`. Only Administrators and SYSTEM can
     read them.
   - Ubuntu: `foundry-connection.env` goes to `~/.config/foundry` (mode 600).
     Each new login shell reads the values.

3. Windows only: on the VM, in PowerShell as administrator, set the values as
   user environment variables:

   ```powershell
   C:\setup\setup-windows.ps1 -FoundryEnv C:\setup\foundry-connection.env
   ```

4. Windows only: add the models to Copilot in VS Code:
   1. Run the command `Chat: Manage Language Models`.
   2. Select `Add Models`, then select `Azure`.
   3. When VS Code opens `chatLanguageModels.json`, paste the contents of
      `C:\setup\copilot-models.json`.
   4. When VS Code asks for the key, paste the value of `FOUNDRY_API_KEY`.

5. Remove the files from Cloud Shell:

   ```sh
   ./foundry.sh clean
   ```

NOTE: Copilot uses the Foundry models only for chat and agent mode. Inline
suggestions always use the GitHub Copilot service.

### 5.3 Commands

| Command                    | Result                                                    |
| -------------------------- | --------------------------------------------------------- |
| `up`                       | Creates the resource, and the project if `FOUNDRY_PROJECT` is set |
| `models [filter]`          | Shows the latest version of each model that you can deploy |
| `deploy`                   | Deploys `FOUNDRY_DEPLOYMENTS`, or asks which models to use |
| `list`                     | Shows the deployments, capacity, state and rate limits    |
| `undeploy <name>`          | Deletes one deployment                                    |
| `export`                   | Writes `foundry-connection.env` and `copilot-models.json` |
| `push-to-sandbox`          | Copies the files to the VM                                |
| `clean`                    | Deletes the files from Cloud Shell                        |
| `down [--yes] [--purge]`   | Deletes the resource. `--purge` also removes the soft-deleted copy |

## 6. Clean-up (clean.sh)

Use `clean.sh` after the `down` commands, or in their place. It finds:

- The resource groups `RG` and `FOUNDRY_RG`, with all their contents.
- Resource groups and resources with the tag `managed-by=<MANAGED_BY>`, in
  all of the subscription.
- A soft-deleted Foundry resource with the name `FOUNDRY_NAME`. The script
  purges it, so that you can use the name again.
- The exported Foundry files in Cloud Shell.

1. Show what the script will delete:

   ```sh
   ./clean.sh --dry-run
   ```

2. Delete it:

   ```sh
   ./clean.sh
   ```

3. Type `delete` to confirm.

The script deletes each resource group that it shows with all its contents,
also resources that the scripts did not create.

## 7. Operation

### 7.1 Size selection

If `VM_SIZE` is `auto`, the script selects one size. The size must agree with
these conditions:

- The name starts with `VM_SIZE_PREFIX`.
- The size has `VM_MIN_MEMORY_GB` of memory or more.
- The size is available to the subscription in `LOCATION`.
- The size supports Hyper-V generation 2.

From these sizes, the script selects the size with the fewest vCPUs. If two
sizes have the same number of vCPUs, it selects the size with less memory.
The script does not select constrained-core sizes. The names of these sizes
contain `-`. Their cost is the same as the cost of the full-core size.

If you set `VM_SIZE` to a size name, the script uses that size. Azure can
refuse a size that the `sizes` command shows. If this occurs, set `VM_SIZE`
to a different size, or change `VM_SIZE_PREFIX`.

### 7.2 Network

- The VM has a private IP address only.
- Subnets in new Azure virtual networks have no route to the internet. The
  script turns on default outbound access for the VM subnet. Thus the VM can
  download packages. This costs nothing.
- The network security group permits RDP (Windows) or SSH (Ubuntu) to the
  private address. Only the virtual network and Bastion can reach that
  address.
- Bastion Developer is free. It uses shared infrastructure, and it does not
  need a subnet or a public IP address. You connect through the Azure portal.
  It connects to one VM at a time.

### 7.3 How the values get to the VM

The setup scripts in the repository do not change. `sandbox.sh` writes the
values from `azure.env` to a separate data file and sends the data file with
the script:

- Windows: `setup-config.json` (JSON, written with `jq`).
- Ubuntu: `setup.env` (Bash assignments, written with `printf %q`).

Thus a value with quotes, `/`, `&` or spaces cannot change the script.

Windows receives the files through `az vm run-command`, which runs as SYSTEM.
As SYSTEM, winget does not always operate correctly. Thus the setup runs in a
task at the sign-in of `ADMIN_USER`, as that user, with administrator rights.

Ubuntu receives the files in cloud-init custom data. `sandbox.sh stage` sends
them through `az vm run-command`.

### 7.4 Tags

The scripts add these tags to each resource that they create:

- `managed-by`, with the value of `MANAGED_BY`. The default value is
  `cloud-azure`.
- Each `key=value` entry in the `TAGS` array.

The tag step merges the tags. It does not remove a tag that you remove from
`TAGS`. The scripts add tags to a resource group only if a script creates the
group. Do not put `managed-by` in `TAGS`. Use `MANAGED_BY`.

### 7.5 Removal

`sandbox.sh down` deletes the VM with its OS disk and NIC, the auto-shutdown
schedule, Bastion, the virtual network and the network security group. It
finds them by name.

Each `down` command removes its resource group only if these two conditions
are true:

- The `managed-by` tag of the group has the value of `MANAGED_BY`.
- The group is empty after the removal.

`clean.sh` removes the groups without these conditions (Section 6).

## 8. Secrets

- The scripts do not keep the VM password. You type it when `up` asks for it.
  The Azure CLI accepts the password only as an argument. Thus the password
  shows in the Cloud Shell process list while `az vm create` runs.
- `GIT_TOKEN` must be a personal access token. GitHub and Azure DevOps do not
  accept account passwords for git over HTTPS. After a successful setup, the
  scripts remove the token from the data file on the VM. The token stays in
  the git credential store of `ADMIN_USER`.
- `foundry-connection.env` contains the Foundry API key. `foundry.sh clean`
  deletes it from Cloud Shell. `foundry.sh down` deletes the resource, and
  the key then stops operating.
- Do not commit `azure.env`.
