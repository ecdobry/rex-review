-- Opens a GitHub pull request in a Rex review tab.
--
-- The native messaging host runs this with `rex do review.lua --json --args <json>`. The arguments
-- are the pull request ({ owner, repo, number }), `focus`, and the user's `settings`.
-- `focus = false` leaves the tab in the background; it defaults to true. The settings are:
--
--   repository  Where the local clone is, such as "~/src/{owner}/{repo}".
--   checkout    Where the pull request's checkout goes, such as "~/reviews/{repo}/{number}".
--   session     The label of the Rex session that holds review tabs.
--   prompt      Text that a layout command gets as {prompt}.
--   layout      The tab's panes, as a tree of `split` and `pane` nodes.
--
-- Every template takes {owner}, {repo} and {number}. `prompt` also takes {path}, {base} and
-- {head}, and `layout` also takes {prompt}. {path} is the checkout, {head} the pull request's head
-- commit, and {base} the commit GitHub diffs it against.
--
-- The clone must have GitHub as its `origin` remote. A clone with a .jj directory gets a jj
-- workspace. Any other git clone gets a git worktree. A pull request whose tab is open gets that
-- tab again, and a checkout that exists is opened as it is.

local SHELL = "com.superlogical.terminal.shell"

-- A GitHub owner or repository name, which also becomes part of a path.
local NAME = "^[%w][%w._-]*$"

local function fail(message)
  error(message, 0)
end

local function trim(text)
  return (text:gsub("%s+$", ""))
end

local function expand(path)
  if path == "~" or path:sub(1, 2) == "~/" then
    return os.getenv("HOME") .. path:sub(2)
  end

  return path
end

-- Fills each {key} in text from values, and fails on a key that values doesn't have.
local function fill(text, values)
  return (
    text:gsub("{(%w+)}", function(key)
      local value = values[key]

      if value == nil then
        fail(("%q has {%s}, which isn't a placeholder this template takes."):format(text, key))
      end

      return tostring(value)
    end)
  )
end

local function exec(argv, timeout)
  local result, err = rex.exec(argv, { timeout = timeout or 30 })

  if result == nil then
    fail(("Running %s failed: %s"):format(argv[1], tostring(err)))
  end

  return result
end

-- The command's output, or an error that names the command and says what it printed.
local function run(argv, timeout)
  local result = exec(argv, timeout)

  if not result.ok then
    local why = result.timed_out and "it timed out"
      or trim(result.stderr ~= "" and result.stderr or result.stdout)

    fail(("`%s` failed: %s"):format(table.concat(argv, " "), why))
  end

  return trim(result.stdout)
end

local function exists(path)
  return exec({ "test", "-e", path }).ok
end

local function call(method, args)
  local result, err = rex.call(method, args)

  if result == nil then
    fail(("%s failed: %s"):format(method, tostring(err)))
  end

  return result
end

local function check(args)
  if type(args.owner) ~= "string" or not args.owner:match(NAME) then
    fail(("`owner` must be a GitHub owner, not %s."):format(tostring(args.owner)))
  end

  if type(args.repo) ~= "string" or not args.repo:match(NAME) then
    fail(("`repo` must be a GitHub repository name, not %s."):format(tostring(args.repo)))
  end

  if type(args.number) ~= "number" or args.number < 1 or args.number % 1 ~= 0 then
    fail(("`number` must be a pull request number, not %s."):format(tostring(args.number)))
  end

  if type(args.settings) ~= "table" then
    fail("`settings` is missing. The native messaging host passes it from its configuration.")
  end

  for _, key in ipairs({ "repository", "checkout", "session", "prompt" }) do
    if type(args.settings[key]) ~= "string" or args.settings[key] == "" then
      fail(("settings.%s must be a non-empty string."):format(key))
    end
  end

  if args.focus ~= nil and type(args.focus) ~= "boolean" then
    fail(("`focus` must be true or false, not %s."):format(tostring(args.focus)))
  end
end

local function pull_request(args)
  local name = ("%s/%s"):format(args.owner, args.repo)
  local text = run({
    "gh",
    "pr",
    "view",
    ("%d"):format(args.number),
    "--repo",
    name,
    "--json",
    "headRefName,baseRefName,isCrossRepository",
  })
  local pr, err = rex.json.decode(text)

  if type(pr) ~= "table" then
    fail(("gh pr view printed something that isn't JSON: %s"):format(tostring(err)))
  end

  if pr.isCrossRepository then
    fail(("%s#%d comes from a fork, and only `origin` is fetched."):format(name, args.number))
  end

  return pr
end

-- A worktree whose directory was deleted stays registered, and git refuses to add one at its path.
local function prune_worktrees(repository)
  run({ "git", "-C", repository, "worktree", "prune" })
end

-- A revset string literal, so jj never reads a branch name as revset syntax.
local function literal(text)
  return '"' .. text:gsub('[\\"]', "\\%0") .. '"'
end

local jj = {}

function jj.run(repository, args, timeout)
  local argv = { "jj", "--repository", repository, "--no-pager", "--color=never" }

  for _, arg in ipairs(args) do
    argv[#argv + 1] = arg
  end

  return run(argv, timeout)
end

-- Returns the head commit, and the fork point that GitHub diffs it against.
function jj.fetch(repository, pr)
  -- A command in another workspace can rewrite the clone's working-copy commit, which leaves the
  -- clone stale. jj then refuses every command there, and `workspace add` has no flag to skip the
  -- check. update-stale keeps unsnapshotted edits in a new commit, and a fresh clone is left as is.
  jj.run(repository, { "workspace", "update-stale" })
  jj.run(repository, {
    "git",
    "fetch",
    "--remote",
    "origin",
    "--branch",
    "exact:" .. literal(pr.headRefName),
    "--branch",
    "exact:" .. literal(pr.baseRefName),
  }, 300)

  local function commit(revset)
    return jj.run(repository, {
      "log",
      "--no-graph",
      "--ignore-working-copy",
      "-r",
      revset,
      "-T",
      "commit_id",
    })
  end

  local head = commit(literal(pr.headRefName) .. "@origin")
  local base = commit(("latest(fork_point(%s | %s@origin))"):format(head, literal(pr.baseRefName)))

  return head, base
end

-- A workspace whose directory was deleted stays registered, and blocks a new one with its name.
-- Only a workspace registered at `path` is forgotten, since one elsewhere may still be in use.
function jj.forget_stale(repository, path, name)
  local listed = jj.run(repository, {
    "workspace",
    "list",
    "--ignore-working-copy",
    "-T",
    'name ++ "\\t" ++ if(root, root) ++ "\\n"',
  })

  local elsewhere =
    "jj workspace %s is at %s, not %s. Run `jj --repository %s workspace forget %s`."

  for found, root in listed:gmatch("([^\t\n]+)\t([^\n]*)") do
    if found == name then
      if root ~= path then
        local where = root ~= "" and root or "a path jj didn't record"

        fail(elsewhere:format(name, where, path, repository, name))
      end

      jj.run(repository, { "workspace", "forget", name })
    end
  end

  -- jj makes a git worktree for each workspace in a colocated repository.
  if exists(repository .. "/.git") then
    prune_worktrees(repository)
  end
end

-- jj names each workspace, and the name must be unique in the repository.
function jj.add(repository, path, head, number)
  local name = ("pr-%d"):format(number)

  jj.forget_stale(repository, path, name)
  jj.run(repository, { "workspace", "add", "--name", name, "--revision", head, path }, 600)
end

local git = {}

function git.run(repository, args, timeout)
  local argv = { "git", "-C", repository }

  for _, arg in ipairs(args) do
    argv[#argv + 1] = arg
  end

  return run(argv, timeout)
end

function git.fetch(repository, pr)
  local head_ref = "refs/remotes/origin/" .. pr.headRefName
  local base_ref = "refs/remotes/origin/" .. pr.baseRefName

  git.run(repository, {
    "fetch",
    "origin",
    ("+refs/heads/%s:%s"):format(pr.headRefName, head_ref),
    ("+refs/heads/%s:%s"):format(pr.baseRefName, base_ref),
  }, 300)

  local head = git.run(repository, { "rev-parse", "--verify", head_ref .. "^{commit}" })
  local base = git.run(repository, { "merge-base", head, base_ref })

  return head, base
end

function git.add(repository, path, head)
  prune_worktrees(repository)
  git.run(repository, { "worktree", "add", "--detach", path, head }, 600)
end

-- jj comes first, since a colocated jj repository also has a .git directory.
local function backend(repository)
  if exists(repository .. "/.jj") then
    return jj
  end

  if exists(repository .. "/.git") then
    return git
  end

  fail(
    ("No jj or git clone at %s. Clone the repository there, or change settings.repository."):format(
      repository
    )
  )
end

-- The checkout's absolute path, without a trailing slash.
local function checkout_path(settings, values)
  local path = expand(fill(settings.checkout, values)):gsub("/+$", "")

  if path:sub(1, 1) ~= "/" then
    fail(
      ("settings.checkout must be an absolute path or start with ~/, not %q."):format(
        settings.checkout
      )
    )
  end

  return path
end

local function check_out(vcs, repository, values, number)
  if exists(values.path) then
    return false
  end

  run({ "mkdir", "-p", values.path:match("^(.*/)[^/]+$") })

  local ok, err = pcall(vcs.add, repository, values.path, values.head, number)

  if not ok then
    -- A failed add can leave an empty directory, which the next run would open as the checkout.
    exec({ "rmdir", values.path })
    error(err, 0)
  end

  return true
end

-- The ID of the session labelled `label`, which is made when there is none.
local function session(label)
  local listed = call("session.list", {}).sessions or {}

  for _, found in ipairs(listed) do
    if found.label == label then
      return found.session_id
    end
  end

  return call("session.create", { label = label }).session_id
end

local function find_tab(session_id, label)
  local view = call("session.view", { session_id = session_id })

  for _, window in ipairs(view.windows or {}) do
    if window.label == label then
      return window.window_id
    end
  end

  return nil
end

-- Turns the settings' layout into the layout session.new_window takes.
local function build(node, values, where)
  if type(node) ~= "table" then
    fail(("settings.layout%s must be an object with `split` or `pane`."):format(where))
  end

  if node.pane ~= nil then
    local command = node.pane.command
    local options = { cwd = values.path }

    if command ~= nil and type(command) ~= "table" then
      fail(("settings.layout%s.pane.command must be a list of strings."):format(where))
    end

    if command ~= nil then
      options.command = {}

      for i, arg in ipairs(command) do
        options.command[i] = fill(tostring(arg), values)
      end
    end

    return { block = { flavor = SHELL, label = node.pane.label, options = options } }
  end

  if node.split ~= nil then
    return {
      split = {
        direction = node.split.direction,
        ratio = node.split.ratio,
        before = build(node.split.before, values, where .. ".split.before"),
        after = build(node.split.after, values, where .. ".split.after"),
      },
    }
  end

  fail(("settings.layout%s must have `split` or `pane`."):format(where))
end

-- Brings the tab to the front. Only the Rex app can switch to it, so a failure is a warning: the
-- tab is open either way.
local function show(session_id, window_id)
  call("session.focus_window", { session_id = session_id, window_id = window_id })

  if rex.client == nil then
    return "The Rex app didn't switch to the tab: no Rex app is connected."
  end

  local ok, err = pcall(rex.client.queue, "session.select", {
    session_id = session_id,
    window_id = window_id,
  })

  if ok then
    return nil
  end

  -- The error starts with the file and line that raised it.
  local why = tostring(err):gsub("^[^:]+:%d+: ", "")

  return ("The Rex app didn't switch to the tab: %s"):format(why)
end

-- Fills the templates that are filled after the fetch, with stand-ins for the values they get, so
-- a bad setting fails before anything changes.
local function preflight(settings, values)
  local probe = { path = "", base = "", head = "" }

  for key, value in pairs(values) do
    probe[key] = value
  end

  fill(settings.prompt, probe)
  probe.prompt = ""
  build(settings.layout, probe, "")
end

local function open(args)
  check(args)

  local settings = args.settings
  local values = { owner = args.owner, repo = args.repo, number = args.number }
  local repository = expand(fill(settings.repository, values))
  local path = checkout_path(settings, values)

  preflight(settings, values)

  local vcs = backend(repository)
  local pr = pull_request(args)

  values.head, values.base = vcs.fetch(repository, pr)
  values.path = path

  local created = check_out(vcs, repository, values, args.number)
  local session_id = session(settings.session)
  local label = ("%s/%s#%d"):format(args.owner, args.repo, args.number)

  -- A script acts only on the sessions it's attached to.
  call("session.attach", { session_id = session_id })

  local window_id = find_tab(session_id, label)
  local tab = "existing"

  if window_id == nil then
    values.prompt = fill(settings.prompt, values)
    window_id = call("session.new_window", {
      session_id = session_id,
      window_label = label,
      layout = build(settings.layout, values, ""),
    }).window_id
    tab = "new"
  end

  local warning = nil

  if args.focus ~= false then
    warning = show(session_id, window_id)
  end

  return {
    session_id = session_id,
    window_id = window_id,
    path = values.path,
    head = values.head,
    base = values.base,
    created = created,
    tab = tab,
    warning = warning,
  }
end

return open(rex.args)
