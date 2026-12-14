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

local function success(stdout)
  return { ok = true, code = 0, stdout = stdout or "", stderr = "" }
end

-- A fake server and file system. `files` lists the paths that exist, and `windows` the review
-- session's tabs. `options.results` maps a command prefix to the result it gets, `options.pr` is
-- what `gh pr view` reports, and `options.client` stands in for rex.client, or is false for none.
local function fake(files, windows, options)
  local log = { commands = {}, calls = {} }

  options = options or {}

  local function exec(argv)
    local command = table.concat(argv, " ")

    log.commands[#log.commands + 1] = command

    for prefix, result in pairs(options.results or {}) do
      if command:sub(1, #prefix) == prefix then
        return result
      end
    end

    local program = argv[1]

    if program == "test" then
      return files[argv[3]] and success() or { ok = false, code = 1, stdout = "", stderr = "" }
    elseif program == "gh" then
      return success("PR")
    elseif program == "jj" and argv[6] == "log" then
      return success(argv[10]:match("fork_point") and "base1\n" or "head1\n")
    elseif program == "git" and argv[4] == "rev-parse" then
      return success("head1\n")
    elseif program == "git" and argv[4] == "merge-base" then
      return success("base1\n")
    end

    return success()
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

        return options.pr
          or { headRefName = "feature", baseRefName = "main", isCrossRepository = false }
      end,
    },
    client = {
      queue = function()
        error("no client is connected", 0)
      end,
    },
  }

  if options.client ~= nil then
    rex.client = options.client or nil
  end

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

function tests.updates_a_stale_clone_before_it_runs_jj()
  local log = fake({ [CLONE .. "/.jj"] = true }, {})
  local ok, result = run(pull())

  assert(ok, result)

  local first

  for _, command in ipairs(log.commands) do
    if command:sub(1, 3) == "jj " then
      first = first or command
    end
  end

  assert(first == JJ .. "workspace update-stale", "first jj command: " .. tostring(first))
end

function tests.opens_a_git_worktree_from_a_plain_git_clone()
  local log = fake({ [CLONE .. "/.git"] = true }, {})
  local ok, result = run(pull())

  assert(ok, result)
  assert(has_command(log, "git -C " .. CLONE .. " worktree prune"), "didn't prune worktrees")
  assert(
    has_command(log, "git -C " .. CLONE .. " worktree add --detach /reviews/api/7 head1"),
    "no worktree added"
  )
  assert(result.base == "base1", "wrong base")
end

function tests.forgets_a_workspace_whose_checkout_was_deleted()
  local files = { [CLONE .. "/.jj"] = true, [CLONE .. "/.git"] = true }
  local log = fake(files, {}, {
    results = {
      [JJ .. "workspace list"] = success("default\t" .. CLONE .. "\npr-7\t/reviews/api/7\n"),
    },
  })
  local ok, result = run(pull())

  assert(ok, result)
  assert(has_command(log, JJ .. "workspace forget pr-7"), "didn't forget the workspace")
  assert(has_command(log, "git -C " .. CLONE .. " worktree prune"), "didn't prune worktrees")
  assert(has_command(log, JJ .. "workspace add --name pr-7"), "no workspace added")
end

function tests.keeps_a_workspace_of_the_same_name_at_another_path()
  local log = fake({ [CLONE .. "/.jj"] = true }, {}, {
    results = { [JJ .. "workspace list"] = success("pr-7\t/old/7\n") },
  })
  local ok, err = run(pull())

  assert(not ok and err:find("jj workspace pr-7 is at /old/7, not /reviews/api/7", 1, true), err)
  assert(not has_command(log, JJ .. "workspace forget"), "forgot a workspace in use")
end

function tests.removes_the_empty_checkout_when_the_add_fails()
  local log = fake({ [CLONE .. "/.jj"] = true }, {}, {
    results = {
      [JJ .. "workspace add"] = { ok = false, code = 1, stdout = "", stderr = "disk full\n" },
    },
  })
  local ok, err = run(pull())

  assert(not ok and err:match("failed: disk full$"), err)
  assert(has_command(log, "rmdir /reviews/api/7"), "left the empty checkout")
  assert(find_call(log, "session.new_window") == nil, "opened a tab")
end

function tests.rejects_a_placeholder_a_setting_doesnt_take_before_running_anything()
  local cases = {
    { key = "prompt", value = "Review {prompt}" },
    { key = "checkout", value = "/reviews/{path}" },
    { key = "checkout", value = "/reviews/{head}" },
  }

  for _, case in ipairs(cases) do
    local log = fake({ [CLONE .. "/.jj"] = true }, {})
    local args = pull()

    args.settings[case.key] = case.value

    local ok, err = run(args)

    assert(not ok and err:match("isn't a placeholder this template takes"), err)
    assert(#log.commands == 0, case.value .. " ran " .. tostring(log.commands[1]))
  end
end

function tests.drops_a_trailing_slash_from_the_checkout()
  local log = fake({ [CLONE .. "/.jj"] = true }, {})
  local args = pull()

  args.settings.checkout = "/reviews/{repo}/{number}//"

  local ok, result = run(args)

  assert(ok, result)
  assert(result.path == "/reviews/api/7", result.path)
  assert(has_command(log, "mkdir -p /reviews/api/"), "wrong parent")
end

function tests.rejects_a_relative_checkout_before_running_anything()
  local log = fake({ [CLONE .. "/.jj"] = true }, {})
  local args = pull()

  args.settings.checkout = "reviews/{number}"

  local ok, err = run(args)

  assert(not ok and err:match("settings.checkout must be an absolute path"), err)
  assert(#log.commands == 0, "ran " .. tostring(log.commands[1]))
end

function tests.rejects_a_repo_or_number_that_isnt_valid()
  fake({}, {})

  local ok, err = run(pull({ repo = "a/b" }))

  assert(not ok and err:match("`repo` must be a GitHub repository name"), err)

  ok, err = run(pull({ number = 1.5 }))

  assert(not ok and err:match("`number` must be a pull request number"), err)
end

function tests.rejects_a_pull_request_from_a_fork()
  local log = fake({ [CLONE .. "/.jj"] = true }, {}, {
    pr = { headRefName = "feature", baseRefName = "main", isCrossRepository = true },
  })
  local ok, err = run(pull())

  assert(not ok and err:match("acme/api#7 comes from a fork"), err)
  assert(not has_command(log, JJ .. "git fetch"), "fetched")
end

function tests.reports_what_a_failed_command_printed()
  fake({ [CLONE .. "/.jj"] = true }, {}, {
    results = { gh = { ok = false, code = 1, stdout = "", stderr = "not logged in\n" } },
  })

  local ok, err = run(pull())

  assert(not ok and err:match("^`gh pr view 7 .*` failed: not logged in$"), err)
end

function tests.reports_a_command_that_timed_out()
  fake({ [CLONE .. "/.jj"] = true }, {}, {
    results = {
      [JJ .. "git fetch"] = { ok = false, timed_out = true, stdout = "", stderr = "" },
    },
  })

  local ok, err = run(pull())

  assert(not ok and err:match("git fetch .* failed: it timed out$"), err)
end

function tests.has_no_warning_when_the_app_switches_to_the_tab()
  local log = fake({ [CLONE .. "/.jj"] = true }, {}, {
    client = { queue = function() end },
  })
  local ok, result = run(pull())

  assert(ok, result)
  assert(result.warning == nil, result.warning)
  assert(find_call(log, "session.focus_window").window_id == "window:new", "didn't focus")
end

function tests.warns_when_no_app_is_connected()
  fake({ [CLONE .. "/.jj"] = true }, {}, { client = false })

  local ok, result = run(pull())

  assert(ok, result)
  assert(result.tab == "new", "didn't open the tab")
  assert(result.warning:match("no Rex app is connected"), result.warning)
end

function tests.focuses_an_open_tab_and_keeps_its_checkout()
  local files = { [CLONE .. "/.jj"] = true, ["/reviews/api/7"] = true }
  local log = fake(files, { { label = "acme/api#7", window_id = "window:old" } })
  local ok, result = run(pull())

  assert(ok, result)
  assert(result.tab == "existing" and not result.created, "made a new tab or checkout")
  assert(find_call(log, "session.new_window") == nil, "made a window")
  assert(find_call(log, "session.focus_window").window_id == "window:old", "didn't focus")
  assert(not has_command(log, JJ .. "workspace add"), "added a workspace")
end

function tests.leaves_the_tab_in_the_background_without_focus()
  local queued = false
  local log = fake({ [CLONE .. "/.jj"] = true }, {}, {
    client = {
      queue = function()
        queued = true
      end,
    },
  })
  local ok, result = run(pull({ focus = false }))

  assert(ok, result)
  assert(result.tab == "new", "didn't open the tab")
  assert(result.warning == nil, result.warning)
  assert(find_call(log, "session.focus_window") == nil, "focused the tab")
  assert(not queued, "switched the app to the tab")
end

function tests.rejects_a_focus_that_isnt_a_boolean()
  local log = fake({ [CLONE .. "/.jj"] = true }, {})
  local ok, err = run(pull({ focus = "no" }))

  assert(not ok and err:match("^`focus` must be true or false"), err)
  assert(#log.commands == 0, "ran a command")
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
