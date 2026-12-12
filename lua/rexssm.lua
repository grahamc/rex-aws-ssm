-- rexssm: connect Rex to machines in AWS through AWS Systems Manager (SSM).
--
-- Usage, in ~/.config/rex/init.lua:
--
--   require("rexssm").setup{}
--
-- See README.md for the options and the actions this adds.

local M = {}

-- The Nix package replaces this with the path of the rexssm helper.
local PACKAGED_BIN = "@rexssm@"

local HOME = os.getenv("HOME") or ""

local defaults = {
  -- The rexssm helper script. Found automatically when nil.
  bin = nil,
  -- The AWS profile to use. When nil, rexssm asks.
  profile = nil,
  -- The regions to search for instances. When nil, the profile's region.
  regions = nil,
  -- The region to use when the profile has none.
  region = nil,
  -- Push your public key with EC2 Instance Connect before each ssh connection.
  push_key = true,
  -- The public key to push. When nil, the first key in your ssh agent.
  public_key = nil,
  -- Where rexssm keeps its state, its ssh config, and its known_hosts.
  state_dir = nil,
  -- Also add a "Host i-* mi-*" ssh config entry that uses the default
  -- profile and region, so "ssh i-0123456789abcdef0" works.
  ssh_wildcard = false,
  -- The prefix of the ssh host aliases rexssm makes.
  alias_prefix = "rexssm-",
  -- The palette category of the actions.
  category = "AWS SSM",
  -- Seconds an aws command can take.
  timeout = 20,
}

local OPTIONS = {}
for _, k in ipairs({
  "bin", "profile", "regions", "region", "push_key", "public_key",
  "state_dir", "ssh_wildcard", "alias_prefix", "category", "timeout",
}) do
  OPTIONS[k] = true
end

local cfg = {}

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function expand(p)
  if p == "~" then
    return HOME
  end
  if p:sub(1, 2) == "~/" then
    return HOME .. p:sub(2)
  end
  return p
end

local function file_exists(p)
  local f = io.open(p, "r")
  if f then
    f:close()
    return true
  end
  return false
end

local function read_file(p)
  local f = io.open(p, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function mkdir_p(dir, mode)
  local argv = { "mkdir", "-p" }
  if mode then
    argv[#argv + 1] = "-m"
    argv[#argv + 1] = mode
  end
  argv[#argv + 1] = dir
  local r, err = rex.exec(argv)
  if not r then
    return nil, err
  end
  if not r.ok then
    return nil, trim(r.stderr)
  end
  return true
end

-- Write a file atomically.
local function write_file(p, s, mode)
  local tmp = p .. ".rexssm-tmp"
  local f, err = io.open(tmp, "w")
  if not f then
    return nil, err
  end
  f:write(s)
  f:close()
  if mode then
    rex.exec({ "chmod", mode, tmp })
  end
  local ok, rerr = os.rename(tmp, p)
  if not ok then
    os.remove(tmp)
    return nil, rerr
  end
  return true
end

local function is_symlink(p)
  local r = rex.exec({ "test", "-L", p })
  return r ~= nil and r.ok
end

local function this_dir()
  local src = debug.getinfo(1, "S").source or ""
  src = src:gsub("^@", "")
  return src:match("^(.*)/[^/]*$") or "."
end

local function shell_quote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function fail(msg)
  error("rexssm: " .. msg, 0)
end

-- Turn a label into a name that is safe in an ssh host alias and a URL.
local function slug(s)
  s = s:lower():gsub("[^a-z0-9]+", "-"):gsub("^-+", ""):gsub("-+$", "")
  if #s > 48 then
    s = s:sub(1, 48):gsub("-+$", "")
  end
  if s == "" then
    s = "host"
  end
  return s
end

---------------------------------------------------------------------------
-- Paths
---------------------------------------------------------------------------

local function state_dir()
  if cfg.state_dir then
    return expand(cfg.state_dir)
  end
  local xdg = os.getenv("XDG_STATE_HOME")
  if xdg and xdg ~= "" then
    return xdg .. "/rexssm"
  end
  return HOME .. "/.local/state/rexssm"
end

local function state_path()
  return state_dir() .. "/hosts.json"
end

local function ssh_config_path()
  return state_dir() .. "/ssh_config"
end

local function known_hosts_path()
  return state_dir() .. "/known_hosts"
end

local function user_ssh_config_path()
  return HOME .. "/.ssh/config"
end

local function bin()
  if cfg.bin then
    return expand(cfg.bin)
  end
  if PACKAGED_BIN:sub(1, 1) ~= "@" then
    return PACKAGED_BIN
  end
  local dir = this_dir()
  local parent = dir:match("^(.*)/[^/]+$") or "."
  for _, candidate in ipairs({ parent .. "/bin/rexssm", dir .. "/rexssm" }) do
    if file_exists(candidate) then
      return candidate
    end
  end
  fail("cannot find the rexssm helper. Set bin in require(\"rexssm\").setup{}.")
end

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------

local function load_state()
  local text = read_file(state_path())
  local state = text and rex.json.decode(text) or nil
  if type(state) ~= "table" then
    state = {}
  end
  if type(state.hosts) ~= "table" then
    state.hosts = {}
  end
  return state
end

local function save_state(state)
  local ok, err = mkdir_p(state_dir(), "700")
  if not ok then
    return nil, err
  end
  local text, jerr = rex.json.encode(state, { indent = true })
  if not text then
    return nil, jerr
  end
  return write_file(state_path(), text .. "\n", "600")
end

local function sorted_labels(state)
  local labels = {}
  for label in pairs(state.hosts) do
    labels[#labels + 1] = label
  end
  table.sort(labels, function(a, b)
    return a:lower() < b:lower()
  end)
  return labels
end

---------------------------------------------------------------------------
-- ssh config
---------------------------------------------------------------------------

local function proxy_command(h)
  local parts = { shell_quote(bin()), "proxy", "--alias", "%n" }
  if h.profile then
    parts[#parts + 1] = "--profile " .. shell_quote(h.profile)
  end
  if h.region then
    parts[#parts + 1] = "--region " .. shell_quote(h.region)
  end
  if h.push_key == false then
    parts[#parts + 1] = "--no-push-key"
  elseif cfg.public_key then
    parts[#parts + 1] = "--public-key " .. shell_quote(expand(cfg.public_key))
  end
  parts[#parts + 1] = "%h %p %r"
  return table.concat(parts, " ")
end

local function render_ssh_config(state)
  local out = {
    "# Generated by rexssm. Changes to this file are overwritten.",
    "# To use it, put this line at the top of ~/.ssh/config:",
    '#   Include "' .. ssh_config_path() .. '"',
    "",
  }
  for _, label in ipairs(sorted_labels(state)) do
    local h = state.hosts[label]
    out[#out + 1] = "# " .. label:gsub("\n", " ")
    out[#out + 1] = "Host " .. h.alias
    out[#out + 1] = "  HostName " .. h.instance
    out[#out + 1] = "  User " .. h.user
    out[#out + 1] = "  ProxyCommand " .. proxy_command(h)
    out[#out + 1] = "  HostKeyAlias " .. h.instance
    out[#out + 1] = '  UserKnownHostsFile "' .. known_hosts_path() .. '"'
    out[#out + 1] = "  StrictHostKeyChecking accept-new"
    out[#out + 1] = ""
  end
  if cfg.ssh_wildcard then
    out[#out + 1] = "Host i-* mi-*"
    out[#out + 1] = "  ProxyCommand "
      .. proxy_command({ profile = cfg.profile, region = cfg.region, push_key = cfg.push_key })
    out[#out + 1] = '  UserKnownHostsFile "' .. known_hosts_path() .. '"'
    out[#out + 1] = "  StrictHostKeyChecking accept-new"
    out[#out + 1] = ""
  end
  return table.concat(out, "\n")
end

local function write_ssh_config(state)
  local ok, err = mkdir_p(state_dir(), "700")
  if not ok then
    return nil, err
  end
  local text = render_ssh_config(state)
  if read_file(ssh_config_path()) == text then
    return true
  end
  return write_file(ssh_config_path(), text, "600")
end

local function include_line()
  return 'Include "' .. ssh_config_path() .. '"'
end

-- Report whether ~/.ssh/config includes our file before its first Host or
-- Match line. An Include after those applies only to that Host or Match.
local function has_include(text)
  local full = ssh_config_path()
  local short = full
  if full:sub(1, #HOME + 1) == HOME .. "/" then
    short = "~" .. full:sub(#HOME + 1)
  end
  for line in text:gmatch("[^\n]+") do
    local l = trim(line):lower()
    if l:match("^host[%s=]") or l:match("^match[%s=]") then
      return false
    end
    if l:match("^include[%s=]") then
      local raw = trim(line)
      if raw:find(full, 1, true) or raw:find(short, 1, true) then
        return true
      end
    end
  end
  return false
end

-- Make sure ~/.ssh/config includes our ssh config. Asks first.
-- Returns true when it does, or nil when the person said no.
local function ensure_include()
  local path = user_ssh_config_path()
  local text = read_file(path) or ""
  if has_include(text) then
    return true
  end
  if is_symlink(path) then
    fail(
      "~/.ssh/config is a link, so rexssm does not change it. "
        .. "Put this line at the top of it, then try again: "
        .. include_line()
    )
  end
  local answer, why = rex.ui.pick({
    title = "rexssm needs one line at the top of ~/.ssh/config",
    confirm = "Choose",
    items = {
      { id = "add", title = "Add it", subtitle = include_line(), icon = "plus" },
      {
        id = "skip",
        title = "Don't add it",
        subtitle = "Rex can't reach SSM hosts until you add the line yourself",
      },
    },
  })
  if answer == nil then
    if why == "cancelled" then
      return nil
    end
    fail("cannot ask to change ~/.ssh/config: " .. tostring(why))
  end
  if answer ~= "add" then
    return true
  end
  local ok, err = mkdir_p(HOME .. "/.ssh", "700")
  if not ok then
    fail("cannot make ~/.ssh: " .. tostring(err))
  end
  local new = "# Added by rexssm.\n" .. include_line() .. "\n\n" .. text
  ok, err = write_file(path, new, "600")
  if not ok then
    fail("cannot change ~/.ssh/config: " .. tostring(err))
  end
  return true
end

---------------------------------------------------------------------------
-- AWS
---------------------------------------------------------------------------

-- Read the profiles in the AWS config and credentials files.
local function list_profiles()
  local profiles, by_name = {}, {}
  local function get(name)
    local p = by_name[name]
    if not p then
      p = { name = name }
      by_name[name] = p
      profiles[#profiles + 1] = p
    end
    return p
  end

  local config = os.getenv("AWS_CONFIG_FILE") or (HOME .. "/.aws/config")
  local creds = os.getenv("AWS_SHARED_CREDENTIALS_FILE") or (HOME .. "/.aws/credentials")
  for _, file in ipairs({ { config, true }, { creds, false } }) do
    local text = read_file(expand(file[1])) or ""
    local cur = nil
    for line in text:gmatch("[^\n]+") do
      line = trim(line)
      local section = line:match("^%[(.-)%]$")
      if section then
        section = trim(section)
        local name
        if not file[2] or section == "default" then
          name = section
        else
          name = section:match("^profile%s+(.+)$")
        end
        cur = name and get(trim(name)) or nil
      elseif cur and not line:match("^[#;]") then
        local k, v = line:match("^([%w_]+)%s*=%s*(.-)$")
        if k == "region" then
          cur.region = v
        elseif k == "sso_account_id" then
          cur.account = v
        elseif k == "sso_role_name" then
          cur.role = v
        end
      end
    end
  end
  return profiles, by_name
end

local function needs_sso_login(msg)
  local m = msg:lower()
  return m:find("sso", 1, true) ~= nil
    and (m:find("expired", 1, true) or m:find("token", 1, true) or m:find("login", 1, true))
end

local function aws_start(t, args)
  local argv = { bin(), "aws" }
  for _, a in ipairs(args) do
    argv[#argv + 1] = a
  end
  argv[#argv + 1] = "--output"
  argv[#argv + 1] = "json"
  if t.profile then
    argv[#argv + 1] = "--profile"
    argv[#argv + 1] = t.profile
  end
  if t.region then
    argv[#argv + 1] = "--region"
    argv[#argv + 1] = t.region
  end
  return rex.exec.start(argv, { timeout = cfg.timeout, env = { AWS_PAGER = "" } })
end

-- Wait for an aws command. Returns the decoded JSON, or nil, an error
-- message, and whether an AWS SSO sign-in can fix the error.
local function aws_wait(h, start_err)
  if not h then
    return nil, start_err, false
  end
  local r, err = h:wait()
  if not r then
    return nil, err, false
  end
  if r.timed_out then
    return nil, "aws timed out", false
  end
  if not r.ok then
    local msg = trim(r.stderr ~= "" and r.stderr or r.stdout)
    return nil, msg, needs_sso_login(msg)
  end
  if trim(r.stdout) == "" then
    return {}
  end
  local v, jerr = rex.json.decode(r.stdout)
  if v == nil then
    return nil, "cannot read the aws output: " .. tostring(jerr), false
  end
  return v
end

local function in_local_session(ctx, what)
  if ctx.server then
    fail(what .. " needs a session on this computer. Switch to a local session and try again.")
  end
end

-- Open a tab in the action's session, and show it in the app that ran the
-- action.
local function open_window(ctx, label, command, opts)
  opts = opts or {}
  local options = { command = command }
  if opts.shell_none then
    options.shell = "none"
  end
  if opts.keep_open then
    options.exit = { on_completion = false }
  end
  local w, err = rex.session.new_window({
    window_label = label,
    layout = rex.layout.block({
      flavor = "com.superlogical.terminal.shell",
      options = options,
    }),
  })
  if not w then
    fail("cannot open a tab: " .. tostring(err))
  end
  if ctx.client_id and w.window_id then
    -- Raises an error when there is no client to ask, such as from the CLI.
    pcall(rex.client.queue, "session.select", {
      session_id = ctx.session_id,
      window_id = w.window_id,
    })
  end
  return w
end

-- Open a tab to sign in with AWS SSO. The caller then stops the action
-- without an error, so that the app still shows the tab.
local function sso_login_and_stop(ctx, profile)
  in_local_session(ctx, "AWS SSO sign-in")
  local cmd = { bin(), "login" }
  if profile then
    cmd[#cmd + 1] = "--profile"
    cmd[#cmd + 1] = profile
  end
  cmd[#cmd + 1] = "--then-say"
  open_window(ctx, "AWS sign-in", cmd, { shell_none = true, keep_open = true })
  rex.log(
    "info",
    "rexssm: AWS SSO sign-in needed for profile " .. (profile or "default")
  )
end

local function default_user(platform)
  local p = (platform or ""):lower()
  if p:find("ubuntu", 1, true) then
    return "ubuntu"
  elseif p:find("debian", 1, true) then
    return "admin"
  elseif p:find("nixos", 1, true) then
    return "root"
  elseif p:find("fedora", 1, true) then
    return "fedora"
  elseif p:find("centos", 1, true) then
    return "centos"
  elseif p:find("windows", 1, true) then
    return "Administrator"
  end
  return "ec2-user"
end

-- List the SSM managed instances in each region, named from their EC2 tags.
local function list_instances(ctx, profile, regions)
  local jobs = {}
  for _, region in ipairs(regions) do
    local t = { profile = profile, region = region }
    jobs[#jobs + 1] = {
      region = region,
      ssm = { aws_start(t, { "ssm", "describe-instance-information" }) },
      ec2 = {
        aws_start(t, {
          "ec2",
          "describe-instances",
          "--query",
          "Reservations[].Instances[].{id:InstanceId,name:Tags[?Key=='Name']|[0].Value,type:InstanceType}",
        }),
      },
    }
  end

  local instances = {}
  local errors = {}
  for _, job in ipairs(jobs) do
    local ssm, err, login = aws_wait(job.ssm[1], job.ssm[2])
    -- The EC2 call only adds names, so its errors do not count.
    local ec2 = aws_wait(job.ec2[1], job.ec2[2]) or {}
    if not ssm then
      if login then
        sso_login_and_stop(ctx, profile)
        return nil
      end
      errors[#errors + 1] = job.region .. ": " .. tostring(err)
    else
      local tags = {}
      for _, e in ipairs(ec2) do
        if type(e) == "table" and e.id then
          tags[e.id] = e
        end
      end
      for _, i in ipairs(ssm.InstanceInformationList or {}) do
        local e = tags[i.InstanceId] or {}
        local name = e.name or i.Name or i.ComputerName
        instances[#instances + 1] = {
          id = i.InstanceId,
          name = name,
          region = job.region,
          ping = i.PingStatus,
          platform = i.PlatformName,
          platform_version = i.PlatformVersion,
          ip = i.IPAddress,
          type = e.type,
        }
      end
    end
  end

  if #instances == 0 and #errors > 0 then
    fail("cannot list instances: " .. table.concat(errors, "; "))
  end
  table.sort(instances, function(a, b)
    local ao, bo = a.ping == "Online", b.ping == "Online"
    if ao ~= bo then
      return ao
    end
    return (a.name or a.id):lower() < (b.name or b.id):lower()
  end)
  return instances
end

---------------------------------------------------------------------------
-- Choosing what to connect to
---------------------------------------------------------------------------

local function ask_or_stop(answer, why)
  if answer ~= nil then
    return answer
  end
  if why == "cancelled" or why == "timeout" then
    return nil
  end
  fail("cannot ask: " .. tostring(why))
end

-- Ask for text that has a good default. Where nobody can be asked, such as
-- in a script, use the default.
local function ask_text(opts)
  local answer, why = rex.ui.input(opts)
  if answer == nil and (why == "unsupported" or why == "no_client") and opts.value then
    return opts.value
  end
  return ask_or_stop(answer, why)
end

local function choose_profile(args, state)
  if args.profile and args.profile ~= "" then
    return args.profile, true
  end
  if cfg.profile then
    return cfg.profile, true
  end
  local env = os.getenv("AWS_PROFILE")
  local profiles = list_profiles()
  if #profiles == 0 then
    return env, true -- nil uses the default credential chain.
  end
  if #profiles == 1 then
    return profiles[1].name, true
  end

  local first = state.last_profile or env
  local items = {}
  for _, p in ipairs(profiles) do
    local subtitle = {}
    if p.account then
      subtitle[#subtitle + 1] = p.account
    end
    if p.role then
      subtitle[#subtitle + 1] = p.role
    end
    local item = {
      id = p.name,
      title = p.name,
      subtitle = #subtitle > 0 and table.concat(subtitle, " · ") or nil,
      detail = p.region,
      icon = "person",
    }
    if p.name == first then
      table.insert(items, 1, item)
    else
      items[#items + 1] = item
    end
  end
  local answer = ask_or_stop(rex.ui.pick({
    title = "AWS profile",
    placeholder = "Filter profiles",
    items = items,
  }))
  if answer == nil then
    return nil, false
  end
  return answer, true
end

local function choose_regions(args, profile)
  if args.region and args.region ~= "" then
    return { args.region }
  end
  if cfg.regions and #cfg.regions > 0 then
    return cfg.regions
  end
  local _, by_name = list_profiles()
  local p = profile and by_name[profile]
  local region = (p and p.region)
    or cfg.region
    or os.getenv("AWS_REGION")
    or os.getenv("AWS_DEFAULT_REGION")
  if region and region ~= "" then
    return { region }
  end
  local answer = ask_or_stop(rex.ui.input({
    title = "AWS region",
    placeholder = "us-east-1",
  }))
  if answer == nil or trim(answer) == "" then
    return nil
  end
  return { trim(answer) }
end

-- Ask for the profile, the region, and the instance.
-- Returns a table with profile, region, and instance, or nil if cancelled.
local function choose_target(ctx, args, state)
  local profile, ok = choose_profile(args, state)
  if not ok then
    return nil
  end
  local regions = choose_regions(args, profile)
  if not regions then
    return nil
  end

  if args.instance and args.instance ~= "" then
    local target = { profile = profile, region = regions[1], id = args.instance }
    -- Look up the instance to learn its name and platform. Best effort.
    local found = list_instances(ctx, profile, regions)
    if not found then
      return nil
    end
    for _, i in ipairs(found) do
      if i.id == args.instance then
        target = i
        target.profile = profile
        break
      end
    end
    return target
  end

  local instances = list_instances(ctx, profile, regions)
  if not instances then
    return nil
  end
  local by_id = {}
  local items = {}
  for _, i in ipairs(instances) do
    by_id[i.id] = i
    local sub = { i.id }
    if i.platform then
      sub[#sub + 1] = i.platform .. (i.platform_version and (" " .. i.platform_version) or "")
    end
    if i.ip then
      sub[#sub + 1] = i.ip
    end
    if i.type then
      sub[#sub + 1] = i.type
    end
    local detail = i.ping ~= "Online" and i.ping or nil
    if #regions > 1 then
      detail = detail and (i.region .. " · " .. detail) or i.region
    end
    items[#items + 1] = {
      id = i.id,
      title = i.name or i.id,
      subtitle = table.concat(sub, " · "),
      detail = detail,
      icon = "server",
    }
  end
  if #items == 0 then
    fail(
      "no SSM managed instances in "
        .. table.concat(regions, ", ")
        .. " for profile "
        .. (profile or "default")
        .. ". Check the profile and the region, or pass instance=ID."
    )
  end

  state.last_profile = profile
  save_state(state)

  local answer = ask_or_stop(rex.ui.pick({
    title = "Instance (" .. (profile or "default") .. ", " .. table.concat(regions, ", ") .. ")",
    placeholder = "Filter instances, or type an instance ID",
    items = items,
    allow_other = true,
  }))
  if answer == nil then
    return nil
  end
  if type(answer) == "table" then
    local id = trim(answer.text or "")
    if not id:match("^m?i%-%x+$") then
      fail("not an instance ID: " .. id)
    end
    local target = by_id[id] or { id = id, region = regions[1] }
    target.profile = profile
    return target
  end
  local target = by_id[answer]
  target.profile = profile
  return target
end

local function choose_saved_host(args, title)
  local state = load_state()
  if args.label and args.label ~= "" then
    local h = state.hosts[args.label]
    if not h then
      fail("no rexssm host is called " .. args.label)
    end
    return state, args.label, h
  end
  local items = {}
  for _, label in ipairs(sorted_labels(state)) do
    local h = state.hosts[label]
    items[#items + 1] = {
      id = label,
      title = label,
      subtitle = h.user .. "@" .. h.instance .. " · " .. (h.profile or "default"),
      detail = h.region,
      icon = "server",
    }
  end
  if #items == 0 then
    fail("there are no rexssm hosts. Run \"AWS SSM: Add Instance as Rex Host\" first.")
  end
  local label = ask_or_stop(rex.ui.pick({ title = title, items = items }))
  if label == nil then
    return nil
  end
  return state, label, state.hosts[label]
end

local function install_rex(ctx, h)
  in_local_session(ctx, "Installing Rex")
  return open_window(ctx, "Install Rex: " .. h.alias, {
    "rex",
    "server",
    "install",
    "ssh://" .. h.alias,
  }, { keep_open = true })
end

---------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------

local function action_shell(ctx, args)
  in_local_session(ctx, "An SSM shell")
  local state = load_state()
  local t = choose_target(ctx, args, state)
  if not t then
    return
  end
  local cmd = { bin(), "shell" }
  if t.profile then
    cmd[#cmd + 1] = "--profile"
    cmd[#cmd + 1] = t.profile
  end
  if t.region then
    cmd[#cmd + 1] = "--region"
    cmd[#cmd + 1] = t.region
  end
  cmd[#cmd + 1] = t.id
  local w = open_window(ctx, t.name or t.id, cmd, { shell_none = true })
  return { instance = t.id, window_id = w.window_id, block_ids = w.block_ids }
end

local function action_add_host(ctx, args)
  local state = load_state()
  local t = choose_target(ctx, args, state)
  if not t then
    return
  end

  local label = args.label
  if not label or label == "" then
    label = ask_text({
      title = "Rex host label for " .. t.id,
      value = t.name or t.id,
      confirm = "Next",
    })
    if label == nil then
      return
    end
  end
  label = trim(label)
  if label == "" then
    fail("the label is empty")
  end
  if #label > 64 then
    fail("the label is longer than 64 characters")
  end

  local user = args.user
  if not user or user == "" then
    user = ask_text({
      title = "ssh user on " .. (t.name or t.id),
      value = default_user(t.platform),
      confirm = "Add Host",
    })
    if user == nil then
      return
    end
  end
  user = trim(user)
  if not user:match("^[%w._-]+$") then
    fail("not a valid user name: " .. user)
  end

  if ensure_include() == nil then
    return
  end

  -- Keep the host's alias and Rex ID when it is replaced.
  local old = state.hosts[label]
  local alias = old and old.alias
  if not alias then
    local base = cfg.alias_prefix .. slug(label)
    alias = base
    local taken = {}
    for _, h in pairs(state.hosts) do
      taken[h.alias] = true
    end
    local n = 2
    while taken[alias] do
      alias = base .. "-" .. n
      n = n + 1
    end
  end

  local host = {
    alias = alias,
    instance = t.id,
    name = t.name,
    profile = t.profile,
    region = t.region,
    user = user,
    push_key = cfg.push_key,
    host_id = old and old.host_id or nil,
  }

  local put = { label = label, endpoints = { "ssh://" .. alias }, icon = "server", added_from = "rexssm" }
  if host.host_id then
    put.id = host.host_id
  end
  local r, err = rex.call("hosts.put", { host = put })
  if not r then
    fail("cannot add the Rex host: " .. tostring(err))
  end
  host.host_id = r.host and r.host.id or host.host_id

  state.hosts[label] = host
  local ok, serr = save_state(state)
  if not ok then
    fail("cannot save " .. state_path() .. ": " .. tostring(serr))
  end
  ok, serr = write_ssh_config(state)
  if not ok then
    fail("cannot write " .. ssh_config_path() .. ": " .. tostring(serr))
  end

  local install = args.install
  if install == nil and ctx.origin ~= "api" and not ctx.server then
    local answer = ask_or_stop(rex.ui.pick({
      title = "Added " .. label .. ". Install Rex on it?",
      items = {
        {
          id = "install",
          title = "Install Rex",
          subtitle = "Runs rex server install ssh://" .. alias .. " in a new tab",
          icon = "package",
        },
        { id = "skip", title = "Not now", subtitle = "Rex must be on the instance to connect" },
      },
    }))
    install = answer == "install"
  end
  if install then
    install_rex(ctx, host)
  end

  return { label = label, alias = alias, endpoint = "ssh://" .. alias, host_id = host.host_id }
end

local function action_remove_host(ctx, args)
  local state, label, h = choose_saved_host(args, "Remove which rexssm host?")
  if not state then
    return
  end
  if h.host_id then
    local r, err = rex.call("hosts.remove", { id = h.host_id })
    if not r then
      fail("cannot remove the Rex host: " .. tostring(err))
    end
  end
  state.hosts[label] = nil
  local ok, err = save_state(state)
  if not ok then
    fail("cannot save " .. state_path() .. ": " .. tostring(err))
  end
  ok, err = write_ssh_config(state)
  if not ok then
    fail("cannot write " .. ssh_config_path() .. ": " .. tostring(err))
  end
  rex.exec({ "ssh-keygen", "-R", h.instance, "-f", known_hosts_path() }, { stdout = false, stderr = false })
  rex.exec({ "rm", "-f", known_hosts_path() .. ".old" })
  return { removed = label }
end

local function action_install(ctx, args)
  local _, label, h = choose_saved_host(args, "Install Rex on which rexssm host?")
  if not label then
    return
  end
  local w = install_rex(ctx, h)
  return { label = label, window_id = w.window_id }
end

local function action_login(ctx, args)
  in_local_session(ctx, "AWS SSO sign-in")
  local state = load_state()
  local profile, ok = choose_profile(args, state)
  if not ok then
    return
  end
  local cmd = { bin(), "login" }
  if profile then
    cmd[#cmd + 1] = "--profile"
    cmd[#cmd + 1] = profile
  end
  cmd[#cmd + 1] = "--then-say"
  local w = open_window(ctx, "AWS sign-in", cmd, { shell_none = true, keep_open = true })
  return { profile = profile, window_id = w.window_id }
end

---------------------------------------------------------------------------
-- Setup
---------------------------------------------------------------------------

function M.setup(opts)
  opts = opts or {}
  cfg = {}
  for k, v in pairs(defaults) do
    cfg[k] = v
  end
  for k, v in pairs(opts) do
    if not OPTIONS[k] then
      error("rexssm: unknown option " .. tostring(k), 2)
    end
    cfg[k] = v
  end

  -- Write the ssh config again, so that it uses the current helper path.
  local ok, err = pcall(function()
    local wok, werr = write_ssh_config(load_state())
    if not wok then
      error(werr, 0)
    end
  end)
  if not ok then
    rex.log("warn", "rexssm: cannot write " .. ssh_config_path() .. ": " .. tostring(err))
  end

  local category = cfg.category
  local target_args = {
    profile = "string?",
    region = "string?",
    instance = "string?",
  }

  rex.action({
    name = "ssm_shell",
    title = "AWS SSM: Open Shell on Instance",
    description = "Open a tab with an SSM session on an EC2 instance.",
    category = category,
    keywords = "aws ssm ec2 session manager shell instance",
    args = target_args,
    run = action_shell,
  })

  rex.action({
    name = "ssm_add_host",
    title = "AWS SSM: Add Instance as Rex Host",
    description = "Make an EC2 instance a Rex host that Rex reaches with ssh through SSM.",
    category = category,
    keywords = "aws ssm ec2 host server remote connect",
    args = {
      profile = "string?",
      region = "string?",
      instance = "string?",
      label = "string?",
      user = "string?",
      install = "boolean?",
    },
    run = action_add_host,
  })

  rex.action({
    name = "ssm_remove_host",
    title = "AWS SSM: Remove Rex Host",
    description = "Remove a Rex host that rexssm added.",
    category = category,
    keywords = "aws ssm ec2 host remove delete",
    args = { label = "string?" },
    run = action_remove_host,
  })

  rex.action({
    name = "ssm_install_rex",
    title = "AWS SSM: Install Rex on Host",
    description = "Run rex server install on a Rex host that rexssm added.",
    category = category,
    keywords = "aws ssm ec2 install server",
    args = { label = "string?" },
    run = action_install,
  })

  rex.action({
    name = "ssm_login",
    title = "AWS SSM: Sign In with AWS SSO",
    description = "Open a tab that runs aws sso login for a profile.",
    category = category,
    keywords = "aws sso login sign in credentials",
    args = { profile = "string?" },
    run = action_login,
  })
end

-- For tests.
M._internal = {
  has_include = has_include,
  render_ssh_config = render_ssh_config,
  list_profiles = list_profiles,
  default_user = default_user,
  slug = slug,
  needs_sso_login = needs_sso_login,
  config = function()
    return cfg
  end,
}

return M
