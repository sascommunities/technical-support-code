# get-k8s-info.sh Script

The get-k8s-info.sh script collects diagnostic and configuration data from various components of a Viya 4 deployment in Kubernetes. This includes:
- Software versions used in the deployment
- Output from kubectl get and kubectl describe for objects in the SAS deployment namespace and related namespaces (e.g., kube-system)
- YAML definition of Kubernetes objects
- Node descriptions and performance metrics (kubectl top)
- Pod logs
- Key-value pairs from Consul
- Deployment assets used to deploy the environment

It is a troubleshooting tool: the output file is meant to be sent to SAS Technical Support, who uses it to investigate the case.

The script doesn't change the SAS Viya deployment. It collects information with commands such as `kubectl get`, `kubectl describe`, `kubectl logs` and `kubectl exec`.

## User Responsibility for Final Sensitive Data Check

The script scans the collected information for sensitive data and redacts it before packaging the final .tgz file. However, final validation of the contents should be performed manually by the user.

**Note**: ConfigMaps are collected without changes, and the SAS license information is included. Pay special attention to them if you keep sensitive data in custom ConfigMaps.

## Prerequisites
- A standard GNU/Linux environment (GNU Bash 4.0+, GNU coreutils, sed, awk, tar, curl, openssl, procps, ncurses) — already satisfied by most Linux distributions. This rules out macOS, whose default `/bin/bash` (3.2) and BSD-based tools are not compatible.
- Prefer running the script on the machine or jumpbox that was used for the original deployment.
- Ensure access to the deployment files and to the Kubernetes cluster via `kubectl` (or `oc` on Red Hat OpenShift).
- Enough free disk space for the collected data, which stays uncompressed in a temporary folder until the .tgz file is created. See [Temporary Folder](#temporary-folder).

**Note**: If your jumpbox does not meet these prerequisites (for example, **macOS**, **Windows** or an older Bash version), see [README-container.md](README-container.md) for an alternative way to run the script inside a container, without installing any of these tools.

## Usage

**Note**: Some data may be unavailable depending on the permissions granted by the provided KUBECONFIG.

### Interactive Mode Example

Run the script without options to enter interactive mode:
```
./get-k8s-info.sh
```
You'll be prompted to provide:
```
# Case Number
 -> SAS Tech Support case number (leave blank if not known):
# Deployment Assets Directory
 -> Specify the path of the viya $deploy directory (<current directory>):
# Output Directory
 -> Specify the path where the script output file will be saved (<current directory>):
```

**Note**: Press ENTER to accept the default directory. The output directory can't be inside the $deploy directory. When the script runs from there, your home directory is the default.

When more than one Viya namespace is found, the script lists them and asks you to choose one:
```
Namespaces with a Viya deployment:

[0] dev
[1] prod

 -> Select the namespace where the information should be collected from:
```

In case the IaC (viya4-iac) or DaC (viya4-deployment) projects were used to deploy the environment, the script also asks for the following:
```
# IaC "terraform.tfvars" file
INFO: This infrastructure was created with a viya4-iac project.
 -> Path of its terraform.tfvars file (leave blank if not known):
# DaC "ansible-vars.yaml" file
INFO: Namespace 'prod' was deployed with the viya4-deployment project.
 -> Path of its ansible-vars.yaml file (leave blank if not known):
```

### Command-line Mode Example

The following example provides the information of the prompts above in the command line:
```
./get-k8s-info.sh --case CS0000000 --namespace prod --deploypath /home/user/viyadeployments/prod --out /tmp
```
- **-c | --case**<br>Case number, in the CS1234567 format. When not provided, the script asks for it, and uses CS0000000 if it's left blank. When --sastsdrive is specified, the case number is required.
- **-n | --namespace | --namespaces**<br>Namespace, or comma separated list of namespaces, from where information should be collected. By default, the script automatically detects the namespaces that contain a Viya deployment.
- **-p | --deploypath**<br>Path of the directory containing the deployment assets, including the 'site-config' directory and 'kustomization.yaml' file. Deployment asset collection can be suppressed by specifying '--deploypath unavailable'.
- **-o | --out**<br>Path of an existing directory where the final .tgz file will be created. It can't be inside the $deploy directory.

**Note**: The script may still ask for the IaC and DaC files, or if you want to update the script. To run it without any questions, also use the '--tfvars', '--ansiblevars' and '--no-update' options:
```
./get-k8s-info.sh --case CS0000000 --namespace prod --deploypath /home/user/viyadeployments/prod --out /tmp --tfvars unavailable --ansiblevars unavailable --no-update
```

#### Additional Options

You can specify options to control the script execution or collect additional information.
- **-d | --disabletags**<br>Used to disable specific actions from the script based on a debug tag provided. Available debug tags are:
  - 'backups': Captures information from the backup PVCs and generates reports with the status of past backups and restores.
  - 'config': Dumps all key-value pairs currently defined in Consul.
  - 'opensearch': Collects the health, indices and shards of the OpenSearch cluster.
  - 'performance': Collects performance-related data from Kubernetes nodes and designated pods.
  - 'postgres': Collects information from the internal PostgreSQL clusters (Crunchy Data), such as the 'patronictl list' and 'pgbackrest info' outputs, active sessions, and the size of databases and tables.
  - 'rabbitmq': Collects information about the RabbitMQ cluster and its queues from each RabbitMQ pod.

  **Note**: All debug tags are enabled by default.
```
./get-k8s-info.sh --disabletags 'postgres,config'
```
- **-i | --tfvars**<br>Used to provide the path for the TFVARS file that was used with the IaC project and include it in the script output file. Specify 'unavailable' to not be asked for it.
- **-a | --ansiblevars**<br>Used to provide the path for the "ansible-vars.yaml" file that was used with the DaC project and include it in the script output file. Specify 'unavailable' to not be asked for it.
- **-w | --workers**<br>Used to specify how many workers the script will use to execute 'kubectl' commands in parallel. If not specified, 5 workers are used by default.
- **-s | --sastsdrive**<br>Used to make the script try to send the final .tgz file to the SASTSDrive workspace of the case, through sftp. Only use this option after a SASTSDrive workspace was already created and the customer authorized by Tech Support to send files to SASTSDrive for the case. It should not be used by customers whose domain has SSO with SAS enabled, as the authentication won't work. If the script fails to send the .tgz file to SASTSDrive, the customer will still be able to collect the file from the --out directory to send it manually.
- **-u | --no-update**<br>Used to disable automatic update checks. By default, the script checks if a newer version is available on GitHub and offers to update itself. Using the latest version is highly recommended.
- **-v | --version**<br>Shows the version of the script.
- **-h | --help**<br>Shows the usage information and all the options available.

### Temporary Folder

The collected data is stored in a temporary folder, removed when the script finishes. It's created in `/tmp` or in the output directory, the one with more free space. Set the `TMPDIR` environment variable to use another location, outside of the $deploy directory:
```
TMPDIR=/path/to/folder ./get-k8s-info.sh
```
If the disk becomes full, the script stops and doesn't create the .tgz file, as its content would be incomplete.

### Automatic Debugging and Default Behavior

The script has some built-in debugging steps which are executed automatically:
- **Pod Logs**: All logs from all pods are collected by default.
- **Previous Logs**: If a pod has ever been restarted automatically by kubernetes, it will collect the previous logs from that pod automatically.
- **Restarting/Unhealthy CAS**: If the default CAS controller pod is not available or if it has just recently been started, the script will wait for up to 2 minutes and collect any log that is generated for the default CAS controller pod.
- **Time sync information**: A report with the current date and time from each k8s node is generated.
- **Redaction of Sensitive Data**: For files that can contain sensitive data (usually inside deployment assets, consul config dump or YAML object definitions), the script parses those files and redacts certificate, private keys, secrets, passwords and tokens with the string '{{ sensitive data removed }}'.

## Output

Upon completion, the script creates a .tgz file in the specified output directory:
- \<out\>/\<casenumber\>\_\<date\>\_\<time\>.tgz

The script also shows a summary of the environment, to be provided to SAS Technical Support when opening or updating the case.

If the script fails or is interrupted, the .tgz file is not created and the path of the script log is shown.

Before sending the .tgz file to SAS Technical Support, [check its content for sensitive data](#user-responsibility-for-final-sensitive-data-check). These are its directories:

| Directory | Content |
|---|---|
| `assets` | Deployment assets from the $deploy directory |
| `iac-dac-files` | The `terraform.tfvars` and `ansible-vars.yaml` files |
| `kubernetes` | Kubernetes objects, pod logs and the output of commands executed in the pods |
| `performance` | Performance-related data from nodes and pods |
| `reports` | Information prepared for SAS Technical Support from the collected data |
| `versions` | Versions of Kubernetes, Kustomize and other components |

## License

SPDX-License-Identifier: Apache-2.0

Copyright © 2026, SAS Institute Inc., Cary, NC, USA. All Rights Reserved.

## 👤 Author

Alexandre Gomes
Date: Dec 24, 2026
[GitHub Repository](https://github.com/sascommunities/technical-support-code/tree/main/fact-gathering/get-k8s-info-vk)