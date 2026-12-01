-- Runs review.lua against a stand-in for Rex's `rex` table, which records the commands it runs and
-- the server methods it calls.
--
--   lua test/review_test.lua review.lua

local SCRIPT = arg[1]
local HOME = os.getenv("HOME")

local function settings()
  return {
    repository = "~/src/{owner}/{repo}",
    checkout = "/reviews/{repo}/{number}",
    session = "review",
    prompt = "Review {owner}/{repo}#{number} in {path}.",
    layout = {
      split = {
        direction = "horizontal",
        before = { pane = { label = "diff", command = { "hunk", "diff", "{base}", "{head}" } } },
        after = { pane = { label = "agent", command = { "claude", "{prompt}" } } },
      },
    },
  }
end

-- A fake server and file system. `files` lists the paths that exist, and `windows` the review
-- session's tabs.
local function fake(files, windows)
  local log = { commands = {}, calls = {} }

  local function ok(stdout)
    return { ok = true, code = 0, stdout = stdout or "", stderr = "" }
  end

  local function exec(argv)
    log.commands[#log.commands + 1] = table.concat(argv, " ")

    local program = argv[1]

    if program == "test" then
      return files[argv[3]] and ok() or { ok = false, code = 1, stdout = "", stderr = "" }
    elseif program == "gh" then
      return ok("PR")
    elseif program == "jj" and argv[6] == "log" then
      return ok(argv[10]:match("fork_point") and "base1\n" or "head1\n")
    elseif program == "git" and argv[4] == "rev-parse" then
      return ok("head1\n")
    elseif program == "git" and argv[4] == "merge-base" then
      return ok("base1\n")
    end

    return ok()
  end

  local function call(method, args)
    log.calls[#log.calls + 1] = { method = method, args = args }

    if method == "session.list" then
      return { sessions = { { label = "review", session_id = "session:1" } } }
    elseif method == "session.view" then
      return { windows = windows }
    elseif method == "session.new_window" then
      return { window_id = "window:new", block_ids = {} }
    end

    return {}
  end

  rex = {
    exec = exec,
    call = call,
    json = {
      decode = function(text)
        assert(text == "PR", "unexpected JSON: " .. text)

        return { headRefName = "feature", baseRefName = "main", isCrossRepository = false }
      end,
    },
    client = {
      queue = function()
        error("no client is connected", 0)
      end,
    },
  }

  return log
end

local function run(args)
  rex.args = args

  return pcall(dofile, SCRIPT)
end

local function pull(extra)
  local args = { owner = "acme", repo = "api", number = 7, settings = settings() }

  for key, value in pairs(extra or {}) do
    args[key] = value
  end

  return args
end

local function find_call(log, method)
  for _, call in ipairs(log.calls) do
    if call.method == method then
      return call.args
    end
  end

  return nil
end

local function has_command(log, prefix)
  for _, command in ipairs(log.commands) do
    if command:sub(1, #prefix) == prefix then
      return true
    end
  end

  return false
end

local CLONE = HOME .. "/src/acme/api"
local JJ = "jj --repository " .. CLONE .. " --no-pager --color=never "
local tests = {}

function tests.rejects_an_owner_that_isnt_a_github_name()
  fake({}, {})

  local ok, err = run(pull({ owner = "../etc" }))

  assert(not ok and err:match("`owner` must be a GitHub owner"), err)
end

function tests.rejects_an_unknown_placeholder_before_running_anything()
  local log = fake({ [CLONE .. "/.jj"] = true }, {})
  local args = pull()

  args.settings.layout.split.after.pane.command = { "claude", "{title}" }

  local ok, err = run(args)

  assert(not ok and err:match("{title}"), err)
  assert(#log.commands == 0, "ran " .. tostring(log.commands[1]))
end

function tests.rejects_a_layout_node_without_split_or_pane()
  fake({}, {})

  local args = pull()

  args.settings.layout.split.before = { block = {} }

  local ok, err = run(args)

  assert(not ok and err:match("settings.layout.split.before must have"), err)
end

function tests.fails_without_a_clone()
  fake({}, {})

  local ok, err = run(pull())

  assert(not ok and err:find("No jj or git clone at " .. CLONE, 1, true), err)
end

function tests.opens_a_jj_workspace_in_a_new_tab()
  local log = fake({ [CLONE .. "/.jj"] = true }, {})
  local ok, result = run(pull())

  assert(ok, result)
  assert(result.tab == "new" and result.created and result.head == "head1", "wrong result")
  assert(result.warning:match("no client is connected"), "no warning")
  assert(
    has_command(log, JJ .. "workspace add --name pr-7 --revision head1 /reviews/api/7"),
    "no workspace added"
  )

  local window = find_call(log, "session.new_window")
  local diff = window.layout.split.before.block
  local agent = window.layout.split.after.block

  assert(window.window_label == "acme/api#7", window.window_label)
  assert(table.concat(diff.options.command, " ") == "hunk diff base1 head1", "wrong diff")
  assert(agent.options.command[2] == "Review acme/api#7 in /reviews/api/7.", "wrong prompt")
  assert(diff.options.cwd == "/reviews/api/7", "wrong cwd")
end

function tests.opens_a_git_worktree_from_a_plain_git_clone()
  local log = fake({ [CLONE .. "/.git"] = true }, {})
  local ok, result = run(pull())

  assert(ok, result)
  assert(
    has_command(log, "git -C " .. CLONE .. " worktree add --detach /reviews/api/7 head1"),
    "no worktree added"
  )
  assert(result.base == "base1", "wrong base")
end

function tests.focuses_an_open_tab_and_keeps_its_checkout()
  local files = { [CLONE .. "/.jj"] = true, ["/reviews/api/7"] = true }
  local log = fake(files, { { label = "acme/api#7", window_id = "window:old" } })
  local ok, result = run(pull())

  assert(ok, result)
  assert(result.tab == "existing" and not result.created, "made a new tab or checkout")
  assert(find_call(log, "session.new_window") == nil, "made a window")
  assert(find_call(log, "session.focus_window").window_id == "window:old", "didn't focus")
  assert(not has_command(log, JJ .. "workspace"), "added a workspace")
end

local failed = 0
local names = {}

for name in pairs(tests) do
  names[#names + 1] = name
end

table.sort(names)

for _, name in ipairs(names) do
  local ok, err = pcall(tests[name])

  print((ok and "ok   " or "FAIL ") .. name .. (ok and "" or (": " .. tostring(err))))
  failed = failed + (ok and 0 or 1)
end

os.exit(failed == 0 and 0 or 1)
