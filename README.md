# rexssm

rexssm is a [Rex](https://www.superlogical.com/rex) plugin.
It connects Rex to machines in AWS through AWS Systems Manager (SSM).
The machines do not need a public IP address or an open SSH port.

rexssm adds these actions to the Rex command palette:

| Action | Name | What it does |
| --- | --- | --- |
| AWS SSM: Open Shell on Instance | `ssm_shell` | Opens a tab with an SSM shell on an instance. |
| AWS SSM: Add Instance as Rex Host | `ssm_add_host` | Makes an instance a Rex host. Rex connects to it with ssh through SSM. |
| AWS SSM: Install Rex on Host | `ssm_install_rex` | Runs `rex server install` on a host that rexssm added. |
| AWS SSM: Remove Rex Host | `ssm_remove_host` | Removes a host that rexssm added. |
| AWS SSM: Sign In with AWS SSO | `ssm_login` | Opens a tab that runs `aws sso login`. |

Each action asks for the AWS profile and then shows the SSM managed instances in a list.
The list shows the `Name` tag, the instance ID, the platform, and the IP address of each instance.

## How it works

Rex connects to `ssh://` hosts with your system `ssh`, so Rex uses your ssh config.
When you add a host, rexssm writes an ssh config entry such as this one:

```sshconfig
Host rexssm-web-1
  HostName i-0123456789abcdef0
  User ubuntu
  ProxyCommand '/path/to/rexssm' proxy --alias %n --profile 'dev' --region 'us-east-2' %h %p %r
  HostKeyAlias i-0123456789abcdef0
  UserKnownHostsFile "~/.local/state/rexssm/known_hosts"
  StrictHostKeyChecking accept-new
```

Then rexssm adds a Rex host with the endpoint `ssh://rexssm-web-1`.

For each connection, the `rexssm proxy` command does these steps:

1. It makes sure that the AWS credentials work.
   If the AWS SSO token is expired, it starts `aws sso login`, which opens your browser.
2. It pushes your public key to the instance with EC2 Instance Connect.
   The key is valid for 60 seconds.
   The key is the first key in the ssh agent of the host, or the `.pub` file of an `IdentityFile`.
   If the push fails, ssh uses the keys that the instance already has, such as its EC2 key pair.
3. It starts `aws ssm start-session` with the `AWS-StartSSHSession` document.

The `ssm_shell` action does not use ssh.
It starts `aws ssm start-session` in a new tab.

When an action opens a tab, the Rex app that ran the action shows that tab.

## Requirements

- Rex on macOS or Linux.
- The `aws` CLI v2 and the `session-manager-plugin`.
  The Nix package includes both.
- Instances that run the SSM agent and have an instance profile that allows SSM.
- For Rex hosts: an SSH server on the instance.
  To push keys, the instance must also have the EC2 Instance Connect package.
  Amazon Linux and Ubuntu have it.
  On other systems, put your key on the instance, for example with an EC2 key pair.
- For Rex hosts: Rex on the instance.
  The "Install Rex on Host" action installs it on Linux with systemd.

Your IAM identity needs these permissions:

- `ssm:DescribeInstanceInformation` and `ec2:DescribeInstances`, to list instances.
- `ssm:StartSession` on the instances and on the `AWS-StartSSHSession` document.
- `ec2-instance-connect:SendSSHPublicKey`, to push keys.

## Install

### With Home Manager

Add the flake to your inputs:

```nix
inputs.rexssm.url = "github:DeterminateSystems/rexssm";
```

Import the module and enable it:

```nix
imports = [ inputs.rexssm.homeManagerModules.default ];
programs.rexssm.enable = true;
```

The module installs the `rexssm` command and puts `rexssm.lua` in `~/.config/rex`.
If Home Manager writes your ssh config, the module also adds the `Include` line to it.

Then add this line to `~/.config/rex/init.lua`:

```lua
require("rexssm").setup{}
```

### With Nix, without Home Manager

Install the package:

```sh
nix profile install github:DeterminateSystems/rexssm
```

Then add these lines to `~/.config/rex/init.lua`:

```lua
package.path = os.getenv("HOME") .. "/.nix-profile/share/rex/lua/?.lua;" .. package.path
require("rexssm").setup{}
```

### Without Nix

Install the `aws` CLI v2 and the `session-manager-plugin`.
Clone this repository.
Then add these lines to `~/.config/rex/init.lua`:

```lua
package.path = "/path/to/rexssm/lua/?.lua;" .. package.path
require("rexssm").setup{
  -- Not necessary when the clone keeps bin/ beside lua/.
  bin = "/path/to/rexssm/bin/rexssm",
}
```

Rex runs `rexssm` with the `PATH` of the Rex server.
If `aws` is not on that `PATH`, set `REXSSM_AWS` to its full path for the Rex server, or install the Nix package.

### Reload Rex

Reload the configuration:

```sh
rex config reload
```

## The ssh config

rexssm writes its ssh config to `~/.local/state/rexssm/ssh_config`.
ssh reads it only if `~/.ssh/config` includes it before the first `Host` or `Match` line:

```sshconfig
Include "~/.local/state/rexssm/ssh_config"
```

When you add the first host, rexssm asks to add this line for you.
If `~/.ssh/config` is a link, for example into the Nix store, rexssm does not change it.
Then add the line yourself.

rexssm writes the ssh config again each time Rex loads `init.lua`.
This keeps the path to the `rexssm` command correct after a package upgrade.

## Options

Give options to `setup`:

```lua
require("rexssm").setup{
  profile = "dev",
  regions = { "us-east-1", "us-east-2" },
  push_key = true,
}
```

| Option | Default | Description |
| --- | --- | --- |
| `profile` | ask | The AWS profile. If you do not set it, rexssm asks when there are two or more profiles. |
| `regions` | the profile's region | The regions to search for instances. rexssm searches them at the same time. |
| `region` | none | The region to use when the profile has no region. If there is none, rexssm asks. |
| `push_key` | `true` | Push your public key with EC2 Instance Connect before each ssh connection. |
| `public_key` | the first key in the ssh agent | A public key file to push. |
| `bin` | found automatically | The path of the `rexssm` command. |
| `state_dir` | `$XDG_STATE_HOME/rexssm` | Where rexssm keeps `hosts.json`, `ssh_config`, and `known_hosts`. |
| `ssh_wildcard` | `false` | Also write a `Host i-* mi-*` entry, so `ssh ec2-user@i-0123456789abcdef0` works. It uses the `profile` and `region` options. |
| `alias_prefix` | `rexssm-` | The prefix of the ssh host aliases. |
| `category` | `AWS SSM` | The command palette category of the actions. |
| `timeout` | `20` | The number of seconds that an `aws` command can take. |

## Use from the command line or a key

Each action takes its answers as arguments.
If you give an answer as an argument, the action does not ask for it:

```sh
rex do ssm_shell profile=dev region=us-east-2 instance=i-0123456789abcdef0
rex do ssm_add_host profile=dev instance=i-0123456789abcdef0 label=web-1 user=ubuntu install=false
rex do ssm_remove_host label=web-1
```

To bind a key:

```lua
rex.bind("shift+cmd+s", "ssm_shell")
```

## The rexssm command

The plugin uses the `rexssm` command.
You can also use it directly:

```text
rexssm proxy [OPTIONS] HOST PORT USER   ssh ProxyCommand through AWS SSM
rexssm shell [OPTIONS] TARGET           interactive SSM shell on TARGET
rexssm login [OPTIONS]                  sign in with AWS SSO
rexssm aws ARGS...                      run the aws CLI that rexssm uses
```

## Troubleshooting

Rex shows a short error when the ProxyCommand fails.
Rex shares ssh connections, so it does not show the messages of the proxy.
To see them, connect with ssh in a terminal:

```sh
ssh -v rexssm-web-1 true
```

Some known problems:

- **"AWS SSO sign-in needed".**
  Run "AWS SSM: Sign In with AWS SSO", then try again.
- **"Permission denied (publickey)".**
  The instance did not accept your key.
  Make sure that the instance has the EC2 Instance Connect package, or put your key on the instance.
  Make sure that the user is correct.
  To change the user, add the host again with the same label.
- **"TargetNotConnected".**
  The SSM agent on the instance is not connected.
  The list shows such instances with their status, for example `ConnectionLost`.
- **The shell tab opens on the wrong machine.**
  `ssm_shell` opens its tab in the current session.
  If the session is on a remote host, the action stops with an error.
  Switch to a local session first.

## Development

```sh
nix develop
nix flake check
TEST_TMP=$(mktemp -d) lua tests/unit.lua
```

To try an action without reloading the configuration:

```sh
rex do ~/.config/rex/init.lua --action ssm_shell profile=dev
```
