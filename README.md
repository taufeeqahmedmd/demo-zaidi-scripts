# FinCore Systems: Puppet control repository

Puppet capstone: a primary server, two load balancers, four web servers and two database
servers, built on Azure with one command. It uses the Roles and Profiles pattern, five-tier
Hiera with eyaml secrets, custom facts, exported resources and r10k.

> **Status:** not yet run on Azure or on any Linux server. The deployment scripts were tested
> against a simulated Azure CLI, and the Puppet code has not been parsed or compiled. Treat the
> first run as the first test.

## Deploy

Open [Azure Cloud Shell](https://shell.azure.com) (Bash) and run:

```bash
git clone https://github.com/taufeeqahmedmd/demo-zaidi-scripts.git fincore && bash fincore/azure/deploy.sh
```

The repository must be public: the primary server clones it without a password. The script
shows what it will create and asks before creating it. Keep the Cloud Shell tab active,
because it disconnects when idle. If it disconnects or a step fails, run `bash fincore/azure/deploy.sh` again; finished work
is reused.

| Option | Effect |
|---|---|
| `-l <region>` | Azure region (default `eastus`) |
| `--lab` | 5 VMs instead of 9: puppet, lb01, web01, web02, db01 |
| `--add web05` | Add one node to a running lab |
| `-g <name>` | Resource group (default `rg-fincore-puppet`) |
| `-y` | Do not ask for confirmation |

**Training labs and restricted subscriptions**

Before deploying, check what the subscription allows. This creates and changes nothing:

```bash
bash fincore/azure/probe.sh
```

It lists your resource groups, permissions, policies, vCPU quota, available VM sizes and
images, and saves the details to `~/fincore-probe.txt`. The deploy script expects to create
its own resource group.

**Before you start**

- **vCPU quota.** The full lab needs about 10 to 18 vCPUs, depending on which VM sizes the
  region offers; `--lab` needs about 6 to 10. A free trial (4 vCPUs) is too small. The
  script checks this before creating anything, unless Azure reports no quota figures; then
  it says so and Azure enforces the limit when the VMs are created.
- **Resource providers.** On a subscription that has never run VMs, the script first
  registers `Microsoft.Compute`, `Microsoft.Network` and `Microsoft.MarketplaceOrdering`.
  This is free and can take several minutes. Your account needs permission to register them.
- **Cost.** VMs, disks and a NAT gateway are billed until deleted:
  `bash fincore/azure/destroy.sh`
- **Marketplace.** The script accepts the free Rocky Linux 9 image terms on your
  subscription.

## What gets built

| Host | OS | Role | Services |
|---|---|---|---|
| `puppet.fincore.internal` | Rocky 9 | `role::puppet_primary` | OpenVox Server, PuppetDB, r10k, eyaml keys, CA |
| `lb01`, `lb02` | Rocky 9 | `role::load_balancer` | HAProxy, pool built from exported resources |
| `web01` to `web04` | Ubuntu 22.04 | `role::web_server` | Nginx, PHP-FPM, Python 3, two virtual hosts |
| `db01`, `db02` | Rocky 9 | `role::db_server` | PostgreSQL 16, nightly backup |

The VMs have private addresses only. Outbound traffic goes through a NAT gateway, names
resolve through an Azure private DNS zone, and setup runs through `az vm run-command`.

## How secrets stay out of GitHub

The data files here contain `ENC[PKCS7,REPLACE_ME]`. On the primary, `fincore-sync`:

1. generates a random value for each one and encrypts it with that server's eyaml key;
2. commits the encrypted values to an **internal** Git repository on the primary, with
   `production`, `staging` and `development` branches;
3. runs r10k, which deploys those branches as Puppet environments.

The private key and the plaintext never leave the primary, and no secret, encrypted or not,
is pushed to GitHub.

To change code: push to GitHub, then run on the primary (or from Cloud Shell):

```bash
az vm run-command invoke -g rg-fincore-puppet -n puppet --command-id RunShellScript \
  --scripts '/usr/local/sbin/fincore-sync' --query 'value[0].message' -o tsv
```

## Certificates and roles

Each agent puts its role in the `pp_role` certificate extension. The primary signs a request
only during a deployment, only with that run's one-time token, and only if the role matches
the host name, so a web server cannot ask for database secrets (`azure/node/autosign.rb`).

## Evidence for the four phases

`deploy.sh` runs `verify.sh` at the end and saves `~/fincore-evidence.txt`.

| Phase | Checked |
|---|---|
| 1 | `r10k deploy`, parser and EPP validation, `puppet-lint`, second agent run changes nothing |
| 2 | `puppet lookup --explain`, database login with the decrypted password, no plaintext in Git |
| 3 | Web nodes in the HAProxy pool, both virtual hosts, custom facts, monitoring targets |
| 4 | Broken `sshd_config` and stopped Nginx are repaired by one agent run |

To show a new node joining the pool: `bash fincore/azure/deploy.sh --add web05`.

## Terminal access for a demonstration

To SSH in from one address only, give the primary a public IP, then delete the lab when done:

```bash
RG=rg-fincore-puppet
az network public-ip create -g $RG -n pip-puppet --sku Standard -o none
az network nic ip-config update -g $RG --nic-name puppetVMNic -n ipconfigpuppet \
  --public-ip-address pip-puppet -o none
az network nsg rule create -g $RG --nsg-name nsg-fincore -n ssh-admin --priority 100 \
  --access Allow --protocol Tcp --destination-port-ranges 22 \
  --source-address-prefixes <public-ip-you-connect-from> -o none
ssh -A azureuser@$(az network public-ip show -g $RG -n pip-puppet --query ipAddress -o tsv)
```

From the primary, `ssh azureuser@web01.fincore.internal` reaches the other nodes.

## Design choices that differ from the brief

- **OpenVox 8 instead of Puppet Enterprise.** OpenVox is the community fork of open source
  Puppet. Its packages download without a licence or API key, which an unattended setup
  needs. The language, `puppet` commands, PuppetDB, r10k and eyaml work the same way. There
  is no web console.
- **r10k deploys from the internal repository,** not straight from GitHub, so that encrypted
  secrets have somewhere to live.
- **All nodes run in `production`,** so that load balancers and web servers share a pool.
  The `staging` and `development` environments are deployed and can be inspected with
  `puppet lookup --environment`.
- **Monitoring** is represented by one JSON target file per node on the primary; the brief
  names no monitoring tool.
- `data/roles/` is added as the second of the five Hiera tiers.

## Repository layout

```text
environment.conf  hiera.yaml  Puppetfile
data/             common, environments/, os/, roles/, nodes/
manifests/site.pp one role per node
site/profile/     manifests, templates, facts.d (external fact), lib/facter (Ruby fact)
site/role/        roles containing only include statements
azure/            deploy, verify, destroy and the scripts run on each VM
```

## Limits of this lab

HTTP and PostgreSQL traffic is not encrypted, the load balancers share no virtual IP, the
databases are not replicated, backups stay on the database server and only IPv4 firewall
rules are managed. These would need work before real production use.

## Troubleshooting

- **A node fails:** the script prints the end of its log. The full log is
  `/var/log/fincore-bootstrap.log` on that VM, and the last agent run is in
  `/var/log/fincore-agent.log`.
- **"run command extension execution is in progress":** an earlier run is still working on
  that VM. Wait a few minutes and run the script again.
- **No size is offered, or none fits the quota:** run `probe.sh`, then try another region
  with `-l`, use `--lab`, or set `NODE_SIZE` and `PRIMARY_SIZE`.
