-- Unit tests for lua/rexssm.lua. They run in plain Lua 5.1 with a stub of
-- the rex table:
--
--   lua tests/unit.lua
--
-- TEST_TMP must name an empty directory that the tests can write in.

local tmp = assert(os.getenv("TEST_TMP"), "set TEST_TMP")
local home = tmp .. "/home"
os.execute("mkdir -p '" .. home .. "/.aws'")

-- Fake the environment that the module reads at load.
local real_getenv = os.getenv
local env = {
  HOME = home,
  AWS_CONFIG_FILE = home .. "/.aws/config",
  AWS_SHARED_CREDENTIALS_FILE = home .. "/.aws/credentials",
}
os.getenv = function(name)
  if env[name] ~= nil then
    return env[name]
  end
  if name == "XDG_STATE_HOME" or name == "AWS_PROFILE" or name == "AWS_REGION" then
    return nil
  end
  return real_getenv(name)
end

local actions = {}
local function quote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end
rex = {
  action = function(a)
    actions[a.name] = a
  end,
  log = function() end,
  exec = function(argv)
    local parts = {}
    for i, a in ipairs(argv) do
      parts[i] = quote(a)
    end
    local code = os.execute(table.concat(parts, " ") .. " >/dev/null 2>&1")
    return { ok = code == 0, code = code, stdout = "", stderr = "" }
  end,
  json = {
    decode = function()
      return nil, "no json in tests"
    end,
  },
}

package.path = "./lua/?.lua;" .. package.path
local rexssm = require("rexssm")
local I = rexssm._internal

local failures = 0
local function check(name, got, want)
  if got ~= want then
    failures = failures + 1
    io.stderr:write(("FAIL %s\n  got:  %s\n  want: %s\n"):format(name, tostring(got), tostring(want)))
  else
    print("ok   " .. name)
  end
end

local function write(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

-- setup registers the actions and writes the ssh config.
rexssm.setup({ bin = "/opt/rexssm/bin/rexssm", state_dir = home .. "/state", ssh_wildcard = true })
for _, name in ipairs({ "ssm_shell", "ssm_add_host", "ssm_remove_host", "ssm_install_rex", "ssm_login" }) do
  check("action " .. name, actions[name] ~= nil, true)
end
check("unknown option", pcall(rexssm.setup, { bogus = true }), false)
rexssm.setup({ bin = "/opt/rexssm/bin/rexssm", state_dir = home .. "/state" })

local f = io.open(home .. "/state/ssh_config")
check("setup writes ssh_config", f ~= nil, true)
if f then
  f:close()
end

-- slug
check("slug simple", I.slug("Web 1"), "web-1")
check("slug trims", I.slug("--Prod/DB!!"), "prod-db")
check("slug empty", I.slug("!!!"), "host")
check("slug long", #I.slug(string.rep("a", 100)), 48)

-- default_user
check("user ubuntu", I.default_user("Ubuntu"), "ubuntu")
check("user amazon", I.default_user("Amazon Linux"), "ec2-user")
check("user nixos", I.default_user("NixOS"), "root")
check("user debian", I.default_user("Debian GNU/Linux"), "admin")
check("user nil", I.default_user(nil), "ec2-user")

-- needs_sso_login
check("sso expired", I.needs_sso_login("Error when retrieving token from sso: Token has expired") and true, true)
check("sso missing", I.needs_sso_login("Error loading SSO Token: Token for x does not exist") and true, true)
check("not sso", I.needs_sso_login("An error occurred (AccessDeniedException)") and true or false, false)

-- list_profiles
write(
  home .. "/.aws/config",
  table.concat({
    "[default]",
    "region = us-west-2",
    "",
    "[profile dev]",
    "sso_session = corp",
    "sso_account_id = 111122223333",
    "sso_role_name = Admin",
    "region=us-east-2",
    "",
    "[sso-session corp]",
    "sso_region = us-east-1",
    "region = ap-south-1",
    "",
    "[profile prod]",
    "# region = nowhere",
    "region = eu-west-1",
  }, "\n")
)
write(home .. "/.aws/credentials", "[legacy]\naws_access_key_id = x\n[prod]\naws_secret_access_key = y\n")
local profiles, by_name = I.list_profiles()
check("profiles count", #profiles, 4)
check("profiles order", profiles[1].name .. "," .. profiles[2].name .. "," .. profiles[3].name .. "," .. profiles[4].name,
  "default,dev,prod,legacy")
check("profile region", by_name.dev.region, "us-east-2")
check("profile account", by_name.dev.account, "111122223333")
check("profile role", by_name.dev.role, "Admin")
check("sso-session is not a profile", by_name.corp, nil)
check("comment ignored", by_name.prod.region, "eu-west-1")

-- has_include
local inc = home .. "/state/ssh_config"
check("include at top", I.has_include('Include "' .. inc .. '"\nHost *\n  User x\n'), true)
check("include with tilde", I.has_include("include ~/" .. inc:sub(#home + 2) .. "\n"), true)
check("include after Host", I.has_include('Host *\n  User x\nInclude "' .. inc .. '"\n'), false)
check("include other", I.has_include("Include ~/.ssh/other\n"), false)
check("include empty", I.has_include(""), false)

-- render_ssh_config
local text = I.render_ssh_config({
  hosts = {
    web = {
      alias = "rexssm-web",
      instance = "i-0123",
      user = "ubuntu",
      profile = "it's",
      region = "us-east-2",
      push_key = true,
    },
    db = { alias = "rexssm-db", instance = "mi-0456", user = "root", push_key = false },
  },
})
check("render host", text:find("\nHost rexssm-web\n  HostName i-0123\n  User ubuntu\n", 1, true) ~= nil, true)
check(
  "render proxy",
  text:find(
    "ProxyCommand '/opt/rexssm/bin/rexssm' proxy --alias %n --profile 'it'\\''s' --region 'us-east-2' %h %p %r",
    1,
    true
  ) ~= nil,
  true
)
check("render no push", text:find("proxy --alias %n --no-push-key %h %p %r", 1, true) ~= nil, true)
check("render sorted", text:find("rexssm-db", 1, true) < text:find("rexssm-web", 1, true), true)
check("render no wildcard", text:find("Host i-*", 1, true), nil)

if failures > 0 then
  io.stderr:write(failures .. " failed\n")
  os.exit(1)
end
print("all passed")
