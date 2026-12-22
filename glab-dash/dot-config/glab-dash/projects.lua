-- Where a GitLab project is checked out, from what Emacs already knows:
-- forge's database first, then projectile's known projects matched by their
-- `origin` remote.  A merge request gets a worktree beside its clone.

local M = {}

local home = os.getenv("HOME")
local forge_db = home .. "/.emacs.d/var/forge/database.sqlite"
local projectile_file = home .. "/.emacs.d/var/projectile/known-projects.el"

local function git(dir, ...)
  return glab.run({ "git", "-C", dir, ... })
end

local function is_dir(path)
  return (glab.run({ "test", "-d", path }))
end

local function host_of(url)
  return url:match("^%a[%w+.-]*://([^/]+)")
end

-- `git@host:group/proj.git`, `https://host/group/proj.git` and
-- `ssh://git@host:22/group/proj` alike, as host, "group/proj".
local function parse_remote(url)
  url = url:gsub("%s+$", "")
  local host, path = url:match("^%a[%w+.-]*://([^/]+)/(.+)$")
  if host then
    host = host:gsub("^.*@", ""):gsub(":%d+$", "")
  else
    host, path = url:match("^[^/@]+@([^:/]+):(.+)$")
  end
  if not host then
    return nil
  end
  return host, (path:gsub("^/", ""):gsub("/$", ""):gsub("%.git$", ""))
end

local function sql_string(s)
  return "'" .. s:gsub("'", "''") .. "'"
end

-- Forge stores each value as a printed elisp string, quotes included.
local function from_forge(host, project)
  local owner, name = project:match("^(.*)/([^/]+)$")
  if not owner then
    return nil
  end
  local sql = ("select worktree from repository where githost = %s and owner = %s and name = %s")
    :format(sql_string('"' .. host .. '"'), sql_string('"' .. owner .. '"'), sql_string('"' .. name .. '"'))
  local ok, out = glab.run({ "sqlite3", "-readonly", forge_db, sql })
  local dir = ok and out:match('^"(.-)"')
  return dir and is_dir(dir) and dir or nil
end

-- Built on first use: one `git remote get-url` per known project, as
-- { host =, project =, dir = }.  A clone added to projectile later is seen
-- after glab-dash restarts.
local clones

local function list_projectile_clones()
  if clones then
    return clones
  end
  clones = {}
  local f = io.open(projectile_file)
  if not f then
    return clones
  end
  local text = f:read("a")
  f:close()
  for dir in text:gmatch('"([~/][^"]*)"') do
    dir = dir:gsub("^~", home)
    local ok, url = git(dir, "remote", "get-url", "origin")
    if ok then
      local host, project = parse_remote(url)
      if host then
        clones[#clones + 1] = { host = host, project = project, dir = dir }
      end
    end
  end
  return clones
end

local function from_projectile(host, project)
  for _, clone in ipairs(list_projectile_clones()) do
    if clone.host == host and clone.project == project then
      return clone.dir
    end
  end
end

-- A project GitLab has moved keeps its old path in a clone's remote and in
-- forge, so the one clone on the host with the same repository name stands in.
local function from_name(host, project)
  local name = project:match("([^/]+)$")
  local found, seen = {}, {}
  local function add(dir)
    dir = dir:gsub("/$", "")
    if not seen[dir] and is_dir(dir) then
      seen[dir] = true
      found[#found + 1] = dir
    end
  end
  local sql = ("select worktree from repository where githost = %s and name = %s and worktree is not null")
    :format(sql_string('"' .. host .. '"'), sql_string('"' .. name .. '"'))
  local ok, out = glab.run({ "sqlite3", "-readonly", forge_db, sql })
  for dir in (ok and out or ""):gmatch('"([^"\n]+)"') do
    add(dir)
  end
  for _, clone in ipairs(list_projectile_clones()) do
    if clone.host == host and clone.project:match("([^/]+)$") == name then
      add(clone.dir)
    end
  end
  if #found > 1 then
    error("several clones named " .. name .. ": " .. table.concat(found, ", "))
  end
  return found[1]
end

function M.repo(item)
  local host = item.url and host_of(item.url)
  local dir = host
    and (from_forge(host, item.project) or from_projectile(host, item.project) or from_name(host, item.project))
  if not dir then
    error("no local clone of " .. item.project .. " in forge or projectile")
  end
  return (dir:gsub("/$", ""))
end

-- Listed in the clone's own `info/exclude`, so `.worktree/` never shows as
-- untracked and nothing is committed to the project to hide it.
local function exclude_worktrees(repo)
  local ok, common = git(repo, "rev-parse", "--path-format=absolute", "--git-common-dir")
  if not ok then
    return
  end
  local exclude = common:gsub("%s+$", "") .. "/info/exclude"
  local f = io.open(exclude)
  local text = f and f:read("a") or ""
  if f then
    f:close()
  end
  if not text:find("\n/%.worktree/\n") and not text:find("^/%.worktree/\n") then
    glab.run({ "mkdir", "-p", (exclude:gsub("/[^/]*$", "")) })
    f = assert(io.open(exclude, "a"))
    f:write((text == "" or text:sub(-1) == "\n") and "" or "\n", "/.worktree/\n")
    f:close()
  end
end

-- The worktree, the clone itself included, that has `branch` checked out.
local function find_checkout(repo, branch)
  local ok, out = git(repo, "worktree", "list", "--porcelain")
  if not ok then
    return nil
  end
  local dir
  for line in out:gmatch("[^\n]+") do
    dir = line:match("^worktree (.+)$") or dir
    if line == "branch refs/heads/" .. branch then
      return dir
    end
  end
end

-- Tracked changes only: untracked files do not stop a switch unless the
-- target branch has them, and then the switch fails and a worktree is used.
local function is_clean(repo)
  local ok, out = git(repo, "status", "--porcelain", "--untracked-files=no")
  return ok and out == ""
end

-- `checkout` is `git switch`'s or `git worktree add`'s argument list after
-- the target directory, if any: the MR's branch when it can be fetched,
-- detached at the MR's head otherwise (a fork).
local function fetch_mr(repo, item)
  local branch = item.source_branch
  if git(repo, "fetch", "origin", branch) then
    return { branch }
  end
  local ok, _, err = git(repo, "fetch", "origin", "refs/merge-requests/" .. item.iid .. "/head")
  if not ok then
    error(err)
  end
  return { "--detach", "FETCH_HEAD" }
end

-- An issue opens its project's clone.  A merge request opens, in order:
-- 1. its `<clone>/.worktree/mr-<iid>`, if an earlier open made one;
-- 2. the worktree, the clone included, that has its branch checked out;
-- 3. the clone itself, switched to the branch, when it has no tracked changes;
-- 4. a new `.worktree/mr-<iid>`, leaving the clone's changes alone.
-- An existing checkout is used as it is: it may hold uncommitted work.
function M.checkout(item)
  local repo = M.repo(item)
  if item.kind ~= "merge_request" then
    return repo
  end
  local wt = repo .. "/.worktree/mr-" .. item.iid
  if is_dir(wt) then
    return wt
  end
  local checked_out = find_checkout(repo, item.source_branch)
  if checked_out then
    return checked_out
  end

  local target = fetch_mr(repo, item)
  if is_clean(repo) and git(repo, "switch", table.unpack(target)) then
    -- A local branch from an earlier checkout may be behind what was fetched.
    git(repo, "merge", "--ff-only")
    return repo
  end

  exclude_worktrees(repo)
  local ok, _, err = git(repo, "worktree", "add", wt, table.unpack(target))
  if not ok then
    error(err)
  end
  git(wt, "merge", "--ff-only")
  return wt
end

function M.urlencode(s)
  return (s:gsub("[^%w%-._~/]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

return M
