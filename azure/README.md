# azure

These scripts make one Windows Server VM and one Microsoft Foundry resource in
Azure. Use them from Azure Cloud Shell with the Azure CLI.

This document is written in ASD-STE100 Simplified Technical English.

## 1. Purpose

The VM is a sandbox. Use it to test workloads that are dangerous to run on a
personal computer. Examples:

- AI agents that run tools, for example agent testbeds and agent frameworks
- Tests of agent behavior when an attacker injects instructions into a prompt
- Code and packages that you do not trust

The sandbox is ephemeral. Create it for a test, then delete it with the `down`
commands. They remove each resource that the scripts created, and the resource
group. The scripts do not keep a state file.

There are two scripts:

- `vm.sh` creates, configures and removes one Windows Server VM and its
  network resources.
- `foundry.sh` creates one Microsoft Foundry resource, deploys models to it,
  and writes the connection data to a file. It can copy that file to the VM.

On the VM, you work in VS Code with GitHub Copilot. Copilot can use the
Foundry models through its "bring your own key" function.

The scripts do not contain values for a specific environment. Put these values
in `azure.env`:

- Subscription identifiers
- Account and organization names
- Network addresses

Do not commit `azure.env` to git.

## 2. Files

| File                 | Contents                                                       |
| -------------------- | -------------------------------------------------------------- |
| `vm.sh`              | The VM script. It has one command for each step (Section 4)    |
| `foundry.sh`         | The Foundry script (Section 5)                                 |
| `lib.sh`             | Functions that both scripts use                                |
| `setup.ps1`          | The PowerShell script that you run in the VM                   |
| `azure.env.example`  | The variables that the scripts read. Copy it to `azure.env`    |
| `tests/run.sh`       | Tests for both scripts. They use a stub `az` and do not use Azure |
| `tests/stub-az.sh`   | The stub `az` that the tests use                               |

## 3. Before you start

1. Open Azure Cloud Shell in Bash mode. An ephemeral session is satisfactory.
   Cloud Shell contains `az`, `jq`, `awk`, `sort` and `base64`. The scripts use
   these tools.
2. Make sure that you have permission to create resources in the subscription
   or in the resource groups.
3. Make sure that the vCPU quota for the VM size family in `LOCATION` is large
   enough.
4. Clone the repository and make the configuration file:

   ```sh
   git clone https://github.com/DevParapalli/cloud && cd cloud/azure
   cp azure.env.example azure.env
   ```

5. Write the values for your environment in `azure.env`.

NOTE: A new subscription often has a quota of zero for some size families. The
`vm.sh up` command checks the quota before it creates resources.

## 4. The VM (vm.sh)

### 4.1 Create the VM

1. Show the sizes that the script can use:

   ```sh
   ./vm.sh sizes
   ```

2. Create the VM:

   ```sh
   ./vm.sh up
   ```

3. Type the admin password when the script asks for it.

### 4.2 Configure the VM

1. Connect to the VM with RDP. Use the `ADMIN_USER` account.
2. Open PowerShell as administrator.
3. Run `setup.ps1`:

   ```powershell
   C:\setup\setup.ps1 -GitName '<name>' -GitEmail '<email>'
   ```

4. Sign out and sign in again. This applies the changes to `PATH` and to
   Explorer.
5. Open VS Code. Sign in to GitHub to use Copilot.

`setup.ps1` installs Git and VS Code only. It does not install other programs.
Then it installs these VS Code extensions:

- `GitHub.copilot-chat`. This extension contains all of GitHub Copilot. The
  older `GitHub.copilot` extension is deprecated. Do not install it.
- `ms-vscode.powershell`.

To use different extensions, use the `-Extensions` parameter.

### 4.3 Commands

| Command              | Result                                                           |
| -------------------- | ---------------------------------------------------------------- |
| `sizes`              | Shows the sizes that agree with `VM_SIZE_PREFIX`, smallest first |
| `up`                 | Creates the VM and its network. Copies `setup.ps1` to the VM     |
| `stage`              | Copies `setup.ps1` to `C:\setup` again                           |
| `allow-ip <cidr>...` | Replaces the RDP source address ranges                           |
| `tag`                | Applies `MANAGED_BY` and `TAGS` to the resources again           |
| `status`             | Shows the size, the power state and the public IP address        |
| `start`              | Starts the VM                                                    |
| `stop`               | Stops and deallocates the VM. The compute cost stops             |
| `down [--yes]`       | Deletes the VM and the resources that `up` created               |

### 4.4 Remove the VM

1. Remove the VM:

   ```sh
   ./vm.sh down
   ```

2. Type the VM name to confirm.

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

### 5.2 Export the connection data

1. Write the connection data to files:

   ```sh
   ./foundry.sh export
   ```

   The script writes two files to `FOUNDRY_OUT_DIR`. The default is a directory
   in `/tmp`. Cloud Shell deletes `/tmp` when the session ends.

   - `foundry.env` contains the endpoints, the API key, the deployments, their
     capacity and rate limits, and the quota for each deployed model.
   - `copilot-models.json` contains the OpenAI-format deployments in the format
     that VS Code uses for Azure models. It does not contain the API key.

2. Optional: copy the two files to the VM:

   ```sh
   ./foundry.sh push
   ```

   The script writes them to `C:\setup`. Only Administrators and SYSTEM can
   read them.

3. On the VM, in PowerShell as administrator, set the values as user
   environment variables:

   ```powershell
   C:\setup\setup.ps1 -FoundryEnv C:\setup\foundry.env
   ```

4. In VS Code, add the models to Copilot:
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
| `export`                   | Writes `foundry.env` and `copilot-models.json`            |
| `push`                     | Copies the two files to `C:\setup` on the VM              |
| `clean`                    | Deletes the two files from Cloud Shell                    |
| `down [--yes] [--purge]`   | Deletes the resource. `--purge` also removes the soft-deleted copy |

### 5.4 Remove the resource

1. Remove the resource:

   ```sh
   ./foundry.sh down --purge
   ```

2. Type the resource name to confirm.

Azure keeps a deleted Foundry resource in a soft-deleted state. The name stays
reserved until you purge it. Use `--purge` if you want to use the same name
again.

## 6. Operation

### 6.1 Size selection (vm.sh)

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

If you set `VM_SIZE` to a size name, the script uses that size.

NOTE: Azure can refuse a size that the `sizes` command shows. If this occurs,
set `VM_SIZE` to a different size, or change `VM_SIZE_PREFIX`.

### 6.2 Network (vm.sh)

The `up` command creates the network security group before it creates the VM.
Thus the RDP port is never open to all addresses.

The group has one inbound rule. The rule permits TCP port 3389 from
`RDP_SOURCE` only.

The script refuses these sources: `*`, `Internet`, `Any` and `0.0.0.0/0`. To
use one of them, set `ALLOW_ANY_RDP=1`.

The public IP address is a static Standard SKU address. The address does not
change when you stop the VM.

### 6.3 Model deployments (foundry.sh)

Each entry in `FOUNDRY_DEPLOYMENTS` has the format `model[:version[:capacity]]`:

- If there is no version, the script uses the latest version in the catalog.
- If there is no capacity, the script uses the default capacity of
  `FOUNDRY_SKU` for that model.
- The deployment name is the model name.

If a deployment exists and its state is `Succeeded`, the script does not
deploy it again.

Anthropic models need three more values: `FOUNDRY_ORG_NAME`,
`FOUNDRY_INDUSTRY` and `FOUNDRY_COUNTRY`. The `az cognitiveservices account
deployment create` command cannot send these values. Thus the script sends an
Azure Resource Manager request with `az rest` for these models. The API version
is `FOUNDRY_API_VERSION`.

The `up` command always turns on project management. You cannot turn it on
after Azure creates the resource.

### 6.4 Tags

The scripts add these tags to each resource that they create:

- `managed-by`, with the value of `MANAGED_BY`. The default value is
  `cloud-azure-vm`.
- Each `key=value` entry in the `TAGS` array.

The `az vm create` command adds tags to the VM only. Thus `vm.sh up` then adds
the tags to the OS disk, the NIC, the public IP address, the virtual network,
the network security group and the auto-shutdown schedule. The `vm.sh tag`
command does this step again. Use it after you change `TAGS`.

The tag step merges the tags. It does not remove a tag that you remove from
`TAGS`.

The scripts add tags to a resource group only if a script creates the group.
They do not change the tags of a group that exists.

Do not put `managed-by` in `TAGS`. Use `MANAGED_BY`.

### 6.5 Configuration in the VM

The `az vm run-command` command runs as SYSTEM. As SYSTEM, winget does not
always operate correctly. Thus `vm.sh up` only writes `setup.ps1` to
`C:\setup`. You run the script yourself.

`setup.ps1` does these steps:

1. It installs each package in `-Packages` for all users. If a package has no
   installer for all users, it installs the package for the current user.
2. It does not install a package again if the package is already installed.
3. It installs each VS Code extension in `-Extensions` that is not installed.
4. It sets the time zone, long paths, Server Manager and Explorer.
5. It sets the global git settings.
6. With `-FoundryEnv`, it sets each `NAME='value'` line of the file as a user
   environment variable. It shows the names only, not the values.
7. It writes a log to `C:\setup\setup.log`.

When `foundry.sh push` copies a file, the run-command script contains the file
in Base64. After it writes the file, the script tries to delete its own copy
from the VM.

### 6.6 Removal

The `vm.sh down` command removes only the resources that `vm.sh up` created.
It finds them by name:

- The VM, its OS disk and its NIC
- The auto-shutdown schedule
- The public IP address
- The virtual network
- The network security group

Each `down` command removes its resource group only if these two conditions
are true:

- The `managed-by` tag of the resource group has the value of `MANAGED_BY`.
  The `up` commands add this tag only to a group that they create.
- The resource group is empty after the removal.

The `down` commands do not remove other resources in the resource group.

## 7. Secrets

The script does not keep the admin password. You type the password when the
script asks for it.

The Azure CLI accepts the password only as an argument. Thus the password shows
in the Cloud Shell process list while `az vm create` runs.

`foundry.env` contains the Foundry API key. `foundry.sh clean` deletes it from
Cloud Shell. `foundry.sh down` deletes the resource, and the key then stops
operating.

Do not commit `azure.env`.
